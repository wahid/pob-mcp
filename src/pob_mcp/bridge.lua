-- pob_mcp bridge: boots Path of Building headlessly and exposes a small JSON API.
-- Loaded by pob_mcp/engine.py inside an embedded LuaJIT (lupa), with the
-- working directory set to PoB's `src` folder.
---@diagnostic disable: lowercase-global

local POB_INFLATE, POB_DEFLATE = ...   -- zlib helpers supplied by Python

-------------------------------------------------------------------------------
-- Environment shims
-------------------------------------------------------------------------------
arg = {}
package.path = "../runtime/lua/?.lua;../runtime/lua/?/init.lua;./?.lua;" .. package.path

-- Never write to stdout: it carries the MCP protocol.
local function errprint(...)
	local parts = {}
	for i = 1, select("#", ...) do parts[#parts + 1] = tostring((select(i, ...))) end
	io.stderr:write(table.concat(parts, "\t"), "\n")
end
print = errprint

-- PoB's bundled runtime uses a C utf8 module; the stdlib string functions are a
-- good-enough stand-in for headless use (only number formatting and text
-- caret movement use it).
do
	local u = {}
	for _, k in ipairs({ "find", "gsub", "match", "sub", "reverse", "len", "lower", "upper",
		"gmatch", "byte", "char", "format", "rep" }) do
		u[k] = string[k]
	end
	u.next = function(s, i, d)
		local n = (i or 0) + (d or 1)
		if n < 1 or n > #s then return nil end
		return n
	end
	package.preload["lua-utf8"] = function() return u end
end

-- PoB ships a patched LuaJIT that accepts compound assignment (`x += 1`,
-- `s ..= "x"`). Stock LuaJIT does not, so rewrite those lines on load.
local raw_loadfile = loadfile
local function fixCompound(src)
	-- mid-line forms after a keyword: `then depth += 1 elseif`, `do line += 1 end`
	for _, kw in ipairs({ "then", "do", "else" }) do
		src = src:gsub("(%f[%w]" .. kw .. "%s+)([%a_][%w_%.]*)%s*([%+%-%*/])=%s*([%w_%.]+)", "%1%2 = %2 %3 (%4)")
	end
	return (src:gsub("([\n\r])([ \t]*)([%a_][%w_%.%[%]\"']*)[ \t]*(%.%.)=[ \t]*([^\n\r]+)", "%1%2%3 = %3 %4 (%5)")
		:gsub("([\n\r])([ \t]*)([%a_][%w_%.%[%]\"']*)[ \t]*([%+%-%*/%%%^])=[ \t]*([^\n\r]+)", "%1%2%3 = %3 %4 (%5)"))
end
local function readAll(name)
	local h = io.open(name, "rb")
	if not h then return nil end
	local s = h:read("*a")
	h:close()
	return s
end
-- PoB for PoE2 also uses safe navigation (`a?.b`, `a?.[k]`), which stock LuaJIT lacks:
-- rewrite it to `(a or {}).b` / `(a or {})[k]` outside string literals and comments.
-- Safe navigation: `a?.b`, `a?.[k]`, and method calls `a?:m()` / `a?.:m()`, where the operand
-- can be any primary expression (`(x or y)?.:lower()`, `f(x).y?.z`). Fields become
-- `(a or {}).b`; method calls go through an object whose methods all return nil.
__pob_nilobj = setmetatable({}, { __index = function() return function() return nil end end })
local function fixSafeNav(src)
	-- a copy with string and comment contents blanked, so positions line up but `?`, brackets
	-- and quotes inside literals are ignored
	local mask, i, n = {}, 1, #src
	while i <= n do
		local c = src:sub(i, i)
		local lit_end, keep = nil, 0
		if c == '"' or c == "'" then
			local j = i + 1
			while j <= n do
				local d = src:sub(j, j)
				if d == "\\" then j = j + 2
				elseif d == c or d == "\n" then break
				else j = j + 1 end
			end
			lit_end, keep = math.min(j, n), 1
		elseif c == "[" and src:match("^%[=*%[", i) then
			local eq = src:match("^%[(=*)%[", i)
			local _, e = src:find("]" .. eq .. "]", i, true)
			lit_end, keep = e or n, 1
		elseif c == "-" and src:sub(i, i + 1) == "--" then
			local eq = src:match("^%-%-%[(=*)%[", i)
			local e
			if eq then
				_, e = src:find("]" .. eq .. "]", i, true)
			else
				e = (src:find("\n", i, true) or n + 1) - 1
			end
			lit_end = e or n
		end
		if lit_end then
			-- strings keep their quotes (so they still read as an operand); comments go blank
			local len = lit_end - i + 1
			if keep == 1 and len >= 2 then
				mask[#mask + 1] = c .. ("_"):rep(len - 2) .. src:sub(lit_end, lit_end)
			else
				mask[#mask + 1] = src:sub(i, lit_end):gsub("[^\n]", " ")
			end
			i = lit_end + 1
		else
			mask[#mask + 1] = c
			i = i + 1
		end
	end
	local m = table.concat(mask)
	if not m:find("?", 1, true) then return src end
	local closer = { [")"] = "(", ["]"] = "[", ["}"] = "{" }
	local function operandStart(q)
		local j = q - 1
		while j >= 1 do
			local c = m:sub(j, j)
			if closer[c] then
				local depth, open = 0, closer[c]
				while j >= 1 do
					local d = m:sub(j, j)
					if d == c then depth = depth + 1 elseif d == open then depth = depth - 1 end
					if depth == 0 then break end
					j = j - 1
				end
				j = j - 1
			elseif c == '"' or c == "'" then
				local k = j - 1
				while k >= 1 and m:sub(k, k) ~= c do k = k - 1 end
				j = k - 1
			elseif c:match("[%w_%.:]") then
				j = j - 1
			else
				break
			end
		end
		return j + 1
	end
	local function edit(str, s, q, skip, open, close)
		return str:sub(1, s - 1) .. open .. str:sub(s, q - 1) .. close .. str:sub(q + skip)
	end
	local guard = 0
	while true do
		local q = m:find("?", 1, true)
		if not q or guard > 10000 then break end
		guard = guard + 1
		local after = m:sub(q + 1, q + 2)
		local skip, close
		if after == ".:" then skip, close = 2, " or __pob_nilobj)"      -- a?.:m()  -> (a or nil-obj):m()
		elseif after:sub(1, 1) == ":" then skip, close = 1, " or __pob_nilobj)" -- a?:m()
		elseif after:sub(1, 1) == "." then skip, close = 1, " or {})"   -- a?.b / a?.[k]
		else break end
		local s = operandStart(q)
		if after == ".[" then skip = 2 end   -- a?.[k] -> (a or {})[k]
		src = edit(src, s, q, skip, "(", close)
		m = edit(m, s, q, skip, "(", close)
	end
	return src
end

-- ...and `continue` inside loops: `goto __continue_N` with `::__continue_N::` placed just
-- before the loop's closing `end` (LuaJIT allows jumping past locals to the end of a block).
local function fixContinue(src)
	local i, n = 1, #src
	local stack, edits, counter = {}, {}, 0
	local prevTok
	while i <= n do
		local c = src:sub(i, i)
		if c:match("%s") then
			i = i + 1
		elseif c == "-" and src:sub(i, i + 1) == "--" then
			local eq = src:match("^%-%-%[(=*)%[", i)
			if eq then
				local _, e = src:find("]" .. eq .. "]", i, true)
				i = (e or n) + 1
			else
				i = (src:find("\n", i, true) or n) + 1
			end
		elseif c == '"' or c == "'" then
			local j = i + 1
			while j <= n do
				local d = src:sub(j, j)
				if d == "\\" then j = j + 2
				elseif d == c or d == "\n" then break
				else j = j + 1 end
			end
			i = j + 1
			prevTok = "str"
		elseif c == "[" and src:match("^%[=*%[", i) then
			local eq = src:match("^%[(=*)%[", i)
			local _, e = src:find("]" .. eq .. "]", i, true)
			i = (e or n) + 1
			prevTok = "str"
		elseif c:match("[%a_]") then
			local s0, e0 = src:find("^[%a_][%w_]*", i)
			local word = src:sub(s0, e0)
			-- `x.continue`, `::continue::` and an existing `goto continue` are not the keyword
			local isField = prevTok == "." or prevTok == ":" or prevTok == "goto"
			if not isField then
				if word == "function" or word == "if" then
					stack[#stack + 1] = { kind = word }
				elseif word == "while" or word == "for" then
					stack[#stack + 1] = { kind = "pending" }
				elseif word == "do" then
					local top = stack[#stack]
					if top and top.kind == "pending" then top.kind = "loop" else stack[#stack + 1] = { kind = "do" } end
				elseif word == "repeat" then
					stack[#stack + 1] = { kind = "repeat" }
				elseif word == "end" or word == "until" then
					local top = table.remove(stack)
					if top and top.label then
						edits[#edits + 1] = { pos = s0, text = "::" .. top.label .. ":: " }
					end
				elseif word == "continue" and src:sub(e0 + 1):match("^%s*[^%s=]") ~= nil
					and not src:sub(e0 + 1):match("^%s*=[^=]") then
					local loop
					for k = #stack, 1, -1 do
						local b = stack[k]
						if b.kind == "loop" or b.kind == "repeat" then loop = b break end
						if b.kind == "function" then break end
					end
					if loop then
						if not loop.label then counter = counter + 1 loop.label = "__continue_" .. counter end
						edits[#edits + 1] = { pos = s0, len = #word, text = "goto " .. loop.label }
					end
				end
			end
			prevTok = word
			i = e0 + 1
		else
			prevTok = c
			i = i + 1
		end
	end
	if #edits == 0 then return src end
	table.sort(edits, function(a, b) return a.pos > b.pos end)
	for _, ed in ipairs(edits) do
		src = src:sub(1, ed.pos - 1) .. ed.text .. src:sub(ed.pos + (ed.len or 0))
	end
	return src
end

-- ...and short lambdas, `|a, b| -> expr`: `function(a, b) return expr end`. The expression
-- runs to the first `,` `}` `)` `]` or line end at its own bracket depth.
local function fixLambda(src)
	return (src:gsub("|([%w_,%s]*)|%s*%->", function(args)
		return "\0LAMBDA(" .. args .. ")\0"
	end):gsub("%zLAMBDA%(([^)]*)%)%z([^\n]*)", function(args, rest)
		local depth, cut = 0, #rest + 1
		for k = 1, #rest do
			local ch = rest:sub(k, k)
			if ch == "(" or ch == "{" or ch == "[" then depth = depth + 1
			elseif ch == ")" or ch == "}" or ch == "]" then
				if depth == 0 then cut = k break end
				depth = depth - 1
			elseif ch == "," and depth == 0 then cut = k break end
		end
		return "function(" .. args .. ") return " .. rest:sub(1, cut - 1) .. " end" .. rest:sub(cut)
	end))
end

local function loadFixed(name)
	local src = readAll(name)
	if not src then return nil end
	src = "\n" .. src:gsub("^#[^\n]*", "")
	local f = loadstring(src, "@" .. name)
	if f then return f end
	f = loadstring(fixCompound(src), "@" .. name)
	if f then return f end
	f = loadstring(fixCompound(fixSafeNav(src)), "@" .. name)
	if f then return f end
	local f3, err = loadstring(fixLambda(fixContinue(fixCompound(fixSafeNav(src)))), "@" .. name)
	if not f3 then errprint("pob_mcp: could not load " .. name .. ": " .. tostring(err)) end
	return f3
end
function loadfile(name, ...)
	local f, err = raw_loadfile(name, ...)
	if f or not name then return f, err end
	local f2 = loadFixed(name)
	if f2 then return f2 end
	return f, err
end
function dofile(name)
	local f = assert(loadfile(name))
	return f()
end
-- Same fix for require()
table.insert(package.loaders, 2, function(modName)
	local path = package.searchpath(modName, package.path)
	if not path then return nil end
	local f, err = raw_loadfile(path)
	if f then return f end
	local f2 = loadFixed(path)
	if f2 then return f2 end
	error(err)
end)

-------------------------------------------------------------------------------
-- Boot PoB (mirrors HeadlessWrapper.lua without its blocking io.read)
-------------------------------------------------------------------------------
dofile("_SimpleGraphic.def.lua")
print = errprint
function GetVirtualScreenSize() return 1920, 1080 end
function Inflate(data)
	local ok, res = pcall(POB_INFLATE, data)
	if ok and res then return res end
	return nil, "inflate failed"
end
function Deflate(data)
	local ok, res = pcall(POB_DEFLATE, data)
	if ok and res then return res end
	return nil, "deflate failed"
end

__callbackTable__ = {}
function runCallback(name, ...)
	if __callbackTable__[name] then
		return __callbackTable__[name](...)
	elseif __mainObject__ and __mainObject__[name] then
		return __mainObject__[name](__mainObject__, ...)
	end
end

local l_require = require
function require(name)
	if name == "lcurl.safe" then return end
	return l_require(name)
end

dofile("Launch.lua")
__mainObject__.continuousIntegrationMode = false
runCallback("OnInit")
runCallback("OnFrame")
if __mainObject__.promptMsg then
	error("Path of Building failed to start: " .. tostring(__mainObject__.promptMsg))
end

local main = __mainObject__.main
local json = require("dkjson")

local function B() return main.modes["BUILD"] end

-------------------------------------------------------------------------------
-- Helpers
-------------------------------------------------------------------------------
local function cleanText(s)
	if type(s) ~= "string" then return s end
	return (s:gsub("%^x%x%x%x%x%x%x", ""):gsub("%^%d", ""))
end

local function num(v)
	if type(v) ~= "number" then return v end
	if v ~= v then return nil end
	if v == math.huge then return "inf" end
	if v == -math.huge then return "-inf" end
	return v
end

local function frame()
	runCallback("OnFrame")
	if __mainObject__.promptMsg then
		-- PoB traps errors and shows them in a popup; surface them instead
		local msg = cleanText(__mainObject__.promptMsg)
		__mainObject__.promptMsg = nil
		error(msg, 0)
	end
end

local function rebuild()
	local build = B()
	build.buildFlag = true
	-- In auto-level mode PoB re-estimates the level after calculating, which needs
	-- another pass for stats to match the new level
	for _ = 1, 3 do
		local level = build.characterLevel
		frame()
		if build.characterLevel == level then break end
		build.buildFlag = true
	end
end

local function output()
	return B().calcsTab.mainOutput or {}
end

local SUMMARY_KEYS = {
	-- offence
	"FullDPS", "CombinedDPS", "TotalDPS", "TotalDotDPS", "WithBleedDPS", "WithIgniteDPS", "WithPoisonDPS",
	"AverageHit", "AverageDamage", "Speed", "HitChance", "CritChance", "CritMultiplier",
	"ImpaleDPS", "CullingDPS", "TotalPoisonDPS", "IgniteDPS", "BleedDPS",
	-- pools
	"Life", "LifeUnreserved", "EnergyShield", "Mana", "ManaUnreserved", "Ward",
	"LifeRegenRecovery", "EnergyShieldRegenRecovery", "ManaRegenRecovery", "LifeLeechGainRate",
	-- defence
	"TotalEHP", "PhysicalMaximumHitTaken", "FireMaximumHitTaken", "ColdMaximumHitTaken",
	"LightningMaximumHitTaken", "ChaosMaximumHitTaken",
	"Armour", "Evasion", "PhysicalDamageReduction", "MeleeEvadeChance",
	"FireResist", "ColdResist", "LightningResist", "ChaosResist",
	"FireResistOverCap", "ColdResistOverCap", "LightningResistOverCap", "ChaosResistOverCap",
	"BlockChance", "SpellBlockChance", "SpellSuppressionChance", "AttackDodgeChance",
	"SpellDodgeChance",
	-- misc
	"Str", "Dex", "Int", "ReqStr", "ReqDex", "ReqInt",
	"MovementSpeedMod", "EffectiveMovementSpeedMod", "PowerChargesMax", "FrenzyChargesMax",
	"EnduranceChargesMax", "ManaCost", "LifeCost",
	-- minion builds (absent otherwise)
	"Minion.CombinedDPS", "Minion.TotalDPS", "Minion.TotalDotDPS", "Minion.Life", "Minion.EnergyShield",
	"Minion.FireResist", "Minion.ColdResist", "Minion.LightningResist", "Minion.ChaosResist",
}

local function pickStats(keys)
	local out = output()
	local res = {}
	for _, k in ipairs(keys) do
		local v = out
		for part in tostring(k):gmatch("[^%.]+") do  -- "Minion.CombinedDPS" reads out.Minion.CombinedDPS
			if type(v) ~= "table" then v = nil break end
			v = v[part]
		end
		if type(v) == "number" or type(v) == "string" or type(v) == "boolean" then
			res[k] = num(v)
		end
	end
	return res
end

local function allStats(filter)
	local out = output()
	local res = {}
	local pat = filter and filter:lower()
	for k, v in pairs(out) do
		if type(k) == "string" and (type(v) == "number" or type(v) == "boolean" or type(v) == "string") then
			if not pat or k:lower():find(pat, 1, true) then
				res[k] = num(v)
			end
		end
	end
	-- Minion stats as "Minion.<name>"
	if type(out.Minion) == "table" then
		for k, v in pairs(out.Minion) do
			local key = "Minion." .. tostring(k)
			if type(k) == "string" and (type(v) == "number" or type(v) == "boolean")
				and (not pat or key:lower():find(pat, 1, true)) then
				res[key] = num(v)
			end
		end
	end
	return res
end

local function socketGroupLabel(group)
	if group.displayLabel then return cleanText(group.displayLabel) end
	if group.label and group.label ~= "" then return group.label end
	local names = {}
	for _, g in ipairs(group.gemList or {}) do
		if g.gemData and not g.gemData.grantedEffect.support then
			names[#names + 1] = g.gemData.name
		end
	end
	return table.concat(names, ", ")
end

local function mainSkillName()
	local build = B()
	local group = build.skillsTab.socketGroupList[build.mainSocketGroup]
	if not group then return nil end
	local env = build.calcsTab.mainEnv
	if env and env.player and env.player.mainSkill and env.player.mainSkill.activeEffect then
		local eff = env.player.mainSkill.activeEffect
		return eff.grantedEffect and eff.grantedEffect.name or socketGroupLabel(group)
	end
	return socketGroupLabel(group)
end

-- Passive points at the current level, assuming every quest reward was taken
-- which game this PoB is for (PoB for PoE2's live target version is 0_x)
local function gameId()
	return tostring(liveTargetVersion or ""):match("^0_") and "poe2" or "poe1"
end

-- Passive points for the character level: one per level after the first plus quest points
-- (PoE1: 23; PoE2: from PoB's quest table, which also sets the weapon-set points)
local function pointBudget()
	local build = B()
	local extra = build.calcsTab and build.calcsTab.mainOutput and build.calcsTab.mainOutput.ExtraPoints or 0
	local level = build.characterLevel or 1
	local quest = gameId() == "poe2" and (build.maxWeaponSets or 24) or 23
	return math.min(level - 1, 99) + quest + extra
end

-- Points spent on the tree as the game charges them. In PoE2 a passive allocated to a weapon
-- set uses that set's points, and a passive in both sets is paid once: PoB charges
-- used - min(set 1, set 2) to the normal pool.
local function pointsUsed(spec)
	local used, ascUsed, _, _, w1, w2 = spec:CountAllocNodes()
	if gameId() == "poe2" then
		return used - math.min(w1 or 0, w2 or 0), ascUsed, w1 or 0, w2 or 0
	end
	return used, ascUsed
end

-- Uniques by lower-case title: PoB for PoE1 keeps that index, PoB for PoE2 doesn't
local function uniqueByTitle(title)
	local db = main.uniqueDB
	if not db.byTitle then
		db.byTitle = {}
		for _, item in pairs(db.list) do
			if item.title then db.byTitle[item.title:lower()] = db.byTitle[item.title:lower()] or item end
		end
	end
	return db.byTitle[tostring(title or ""):lower()]
end

local function info()
	local build = B()
	local spec = build.spec
	local used, ascUsed, w1, w2 = 0, 0, nil, nil
	if spec then used, ascUsed, w1, w2 = pointsUsed(spec) end
	local weaponSets
	if w1 then
		local extraW = build.calcsTab and build.calcsTab.mainOutput and build.calcsTab.mainOutput.PassivePointsToWeaponSetPoints or 0
		weaponSets = { set1Used = w1, set2Used = w2, perSetAvailable = (build.maxWeaponSets or 24) + extraW }
	end
	return {
		game = gameId(),
		weaponSetPassives = weaponSets,
		name = build.buildName,
		className = spec and spec.curClassName,
		ascendancy = spec and spec.curAscendClassName,
		level = build.characterLevel,
		bandit = gameId() == "poe1" and (build.bandit or (build.configTab and build.configTab.input.bandit)) or nil,
		treeVersion = spec and spec.treeVersion,
		targetVersion = build.targetVersion,
		mainSkill = mainSkillName(),
		mainSocketGroup = build.mainSocketGroup,
		passivePointsUsed = used,
		ascendancyPointsUsed = ascUsed,
		passivePointsAvailable = pointBudget(),
		passivePointsRemaining = pointBudget() - used,
		ascendancyPointsAvailable = 8,
	}
end

local function resolveNode(ref)
	local spec = B().spec
	local id = tonumber(ref)
	if id and spec.nodes[id] then return spec.nodes[id] end
	local want = tostring(ref):lower()
	-- Several nodes can share a name (e.g. "Life Mastery"): prefer allocated, then
	-- the one with the shortest path from the current tree
	local best, bestScore
	for _, node in pairs(spec.nodes) do
		if node.dn and node.dn:lower() == want then
			local score = node.alloc and -1 or (node.path and #node.path or 10000)
			if node.ascendancyName and node.ascendancyName ~= spec.curAscendClassName then score = score + 20000 end
			if not bestScore or score < bestScore then best, bestScore = node, score end
		end
	end
	return best
end

-- Points a node costs: its path, or 1 when an Intuitive Leap-like jewel covers it
function pathCostOf(node)
	if not node.path then return nil end
	if node.intuitiveLeapLikesAffecting and #node.intuitiveLeapLikesAffecting > 0 then return 1 end
	return #node.path
end

-- PoB's calculator fails when asked to remove a runegraft (a mastery node that is not a
-- mastery type): hide its type for the duration of the calculation
-- A runegraft sits on a mastery node and is only kept (and saved) with a mastery selection;
-- any free effect of that mastery will do, the runegraft's own modifier replaces it
function keepRunegraft(node)
	if not (node and node.alloc and node.type == "Mastery" and node.overrideType == "AlternateMastery") then return end
	local spec = B().spec
	if spec.masterySelections[node.id] then return end
	for _, effect in ipairs(node.masteryEffects or {}) do
		if not isValueInTable(spec.masterySelections, effect.effect) then
			spec.masterySelections[node.id] = effect.effect
			break
		end
	end
	spec:BuildAllDependsAndPaths()
end

function calcWithRemoval(calcFunc, override, useFull)
	local hidden = {}
	for n in pairs(override.removeNodes or {}) do
		if type(n) == "table" and n.type == "Mastery" and n.overrideType == "AlternateMastery" then
			hidden[#hidden + 1] = n
			n.type = "Runegraft"
		end
	end
	local ok, out = pcall(calcFunc, override, useFull)
	for _, n in ipairs(hidden) do n.type = "Mastery" end
	if not ok then error(out, 0) end
	return out
end

local function nodeInfo(node)
	return {
		id = node.id,
		name = node.dn,
		type = node.type,
		allocated = node.alloc and true or false,
		ascendancy = node.ascendancyName,
		pathCost = pathCostOf(node),
		stats = node.sd,
	}
end

-------------------------------------------------------------------------------
-- API (each function returns a JSON string)
-------------------------------------------------------------------------------
local API = {}

function API.new_build()
	main:SetMode("BUILD", false, "New build")
	frame()
	return info()
end

function API.load_xml(p)
	main:SetMode("BUILD", false, p.name or "Imported build", p.xml)
	frame()
	if __mainObject__.promptMsg then
		local msg = cleanText(__mainObject__.promptMsg)
		__mainObject__.promptMsg = nil
		error(msg)
	end
	local build = B()
	if not build.spec then error("Build failed to load (invalid XML?)") end
	return info()
end

function API.export_xml()
	return { xml = B():SaveDB("code") }
end

function API.summary()
	local res = info()
	res.stats = pickStats(SUMMARY_KEYS)
	return res
end

function API.stats(p)
	if p.keys and #p.keys > 0 then
		return pickStats(p.keys)
	end
	return allStats(p.filter)
end

function API.skills()
	local build = B()
	local groups = {}
	for i, group in ipairs(build.skillsTab.socketGroupList) do
		local gems = {}
		for j, g in ipairs(group.gemList or {}) do
			gems[#gems + 1] = {
				index = j,
				name = g.gemData and g.gemData.name or g.nameSpec,
				level = g.level,
				quality = g.quality,
				enabled = g.enabled ~= false,
				support = g.gemData and g.gemData.grantedEffect and g.gemData.grantedEffect.support or false,
				error = g.errMsg,
			}
		end
		groups[#groups + 1] = {
			index = i,
			label = socketGroupLabel(group),
			slot = group.slot,
			enabled = group.enabled ~= false,
			includeInFullDPS = group.includeInFullDPS or false,
			isMain = (i == build.mainSocketGroup),
			source = group.source,
			gems = gems,
		}
	end
	return { mainSocketGroup = build.mainSocketGroup, groups = groups }
end

function API.items()
	local itemsTab = B().itemsTab
	local res = {}
	for _, slot in ipairs(itemsTab.orderedSlots) do
		if slot.selItemId and slot.selItemId ~= 0 and not slot.nodeId then
			local item = itemsTab.items[slot.selItemId]
			if item then
				res[#res + 1] = {
					slot = slot.slotName,
					id = item.id,
					name = item.name,
					rarity = item.rarity,
					base = item.baseName,
					raw = item:BuildRaw(),
				}
			end
		end
	end
	-- Tree-socketed jewels
	for nodeId, itemId in pairs(B().spec.jewels or {}) do
		local item = itemsTab.items[itemId]
		local node = B().spec.nodes[nodeId]
		if item and node and node.alloc then
			res[#res + 1] = {
				slot = "Jewel socket " .. nodeId,
				id = item.id,
				name = item.name,
				rarity = item.rarity,
				base = item.baseName,
				raw = item:BuildRaw(),
			}
		end
	end
	return { items = res }
end

function API.slots()
	local names = {}
	local itemsTab = B().itemsTab
	local spec = B().spec
	for _, slot in ipairs(itemsTab.orderedSlots) do
		local shown = true
		if slot.IsShown then
			local ok, res = pcall(slot.IsShown, slot)
			shown = not ok or res
		end
		if not slot.nodeId and shown then names[#names + 1] = slot.slotName end
	end
	local sockets = {}
	for nodeId, slot in pairs(itemsTab.sockets) do
		local node = spec.nodes[nodeId]
		if node and node.alloc then
			sockets[#sockets + 1] = { slot = slot.slotName, nodeId = nodeId,
				occupied = slot.selItemId ~= 0 and slot.selItemId ~= nil }
		end
	end
	table.sort(sockets, function(a, b) return a.nodeId < b.nodeId end)
	return { slots = names, allocatedJewelSockets = sockets,
		note = "Allocate a jewel socket node on the tree to get more 'Jewel <id>' slots" }
end

function API.tree(p)
	local spec = B().spec
	p = p or {}
	local keystones, notables, ascendancy, masteries = {}, {}, {}, {}
	local smallCount = 0
	for _, node in pairs(spec.allocNodes) do
		if node.ascendancyName then
			if node.type ~= "AscendClassStart" and not node.isAscendancyStart then
				ascendancy[#ascendancy + 1] = node.dn
			end
		elseif node.type == "Keystone" then
			keystones[#keystones + 1] = node.dn
		elseif node.type == "Notable" then
			notables[#notables + 1] = node.dn
		elseif node.type == "Mastery" then
			local eff = spec.masterySelections and spec.masterySelections[node.id]
			local text = node.dn
			if eff and spec.tree.masteryEffects and spec.tree.masteryEffects[eff] then
				text = text .. ": " .. table.concat(spec.tree.masteryEffects[eff].sd or {}, " / ")
			end
			masteries[#masteries + 1] = text
		elseif node.type == "Normal" then
			smallCount = smallCount + 1
		end
	end
	table.sort(keystones); table.sort(notables); table.sort(ascendancy); table.sort(masteries)
	-- jewels whose strength depends on how far their socket is from the class start
	local distanceJewels = {}
	local itemsTab = B().itemsTab
	for id, node in pairs(spec.allocNodes) do
		if node.type == "Socket" and id < 65536 then
			local slot = itemsTab.slots["Jewel " .. id]
			local item = slot and itemsTab.items[slot.selItemId]
			if item and item.jewelData and item.jewelData.jewelIncEffectFromClassStart then
				distanceJewels[#distanceJewels + 1] = { socket = id, jewel = item.name, distance = node.distanceToClassStart or 0,
					effectPct = (node.distanceToClassStart or 0) * item.jewelData.jewelIncEffectFromClassStart }
			end
		end
	end
	local used, ascUsed = pointsUsed(spec)
	return {
		className = spec.curClassName,
		ascendancy = spec.curAscendClassName,
		treeVersion = spec.treeVersion,
		pointsUsed = used,
		ascendancyPointsUsed = ascUsed,
		keystones = keystones,
		notables = notables,
		ascendancyNodes = ascendancy,
		masteries = masteries,
		smallPassives = smallCount,
		distanceJewels = #distanceJewels > 0 and distanceJewels or nil,
		nodes = p.nodes and (function()
			local list = {}
			for id, node in pairs(spec.allocNodes) do
				if node.type ~= "ClassStart" and node.type ~= "AscendClassStart" then
					list[#list + 1] = { id = id, name = node.dn, type = node.type, stats = table.concat(node.sd or {}, " / ") }
				end
			end
			table.sort(list, function(a, b) return a.id < b.id end)
			return list
		end)() or nil,
		url = spec:EncodeURL("https://www.pathofexile.com/passive-skill-tree/"),
	}
end

function API.find_nodes(p)
	local spec = B().spec
	local q = (p.query or ""):lower()
	local res = {}
	for _, node in pairs(spec.nodes) do
		if node.dn and (node.type == "Notable" or node.type == "Keystone" or node.type == "Socket" or p.include_small or node.ascendancyName) then
			local hit = node.dn:lower():find(q, 1, true)
			if not hit and p.search_stats then
				for _, line in ipairs(node.sd or {}) do
					if line:lower():find(q, 1, true) then hit = true break end
				end
			end
			if hit and (not node.ascendancyName or node.ascendancyName == spec.curAscendClassName) then
				res[#res + 1] = nodeInfo(node)
			end
		end
	end
	-- Unallocated nodes first, cheapest path first; allocated nodes last
	table.sort(res, function(a, b)
		if a.allocated ~= b.allocated then return not a.allocated end
		if (a.pathCost or 999) ~= (b.pathCost or 999) then return (a.pathCost or 999) < (b.pathCost or 999) end
		return a.name < b.name
	end)
	local limit = p.limit or 25
	while #res > limit do table.remove(res) end
	return { nodes = res }
end

function API.config(p)
	local configTab = B().configTab
	local res = {}
	for k, v in pairs(configTab.input) do
		if not p.filter or k:lower():find(p.filter:lower(), 1, true) then
			res[k] = num(v)
		end
	end
	return { input = res }
end

function API.config_options(p)
	local res = {}
	local q = p.query and p.query:lower()
	for _, varData in ipairs(LoadModule("Modules/ConfigOptions")) do
		if varData.var and varData.type then
			local label = cleanText(varData.label or "")
			if not q or varData.var:lower():find(q, 1, true) or label:lower():find(q, 1, true) then
				local entry = { var = varData.var, type = varData.type, label = label, section = nil }
				if varData.list then
					entry.choices = {}
					for _, c in ipairs(varData.list) do
						entry.choices[#entry.choices + 1] = { value = c.val, label = cleanText(c.label) }
					end
				end
				res[#res + 1] = entry
			end
		end
	end
	return { options = res }
end

-------------------------------------------------------------------------------
-- Edits. Each edit is a table { op = "...", ... }. Returns a list of notes.
-------------------------------------------------------------------------------
local EDIT = {}

-- "Strength" / "str" / 1 -> 1 (PoE2 attribute node picks)
local function attributeIndex(v)
	if v == nil then return nil end
	local n = tonumber(v)
	if n and n >= 1 and n <= 3 then return math.floor(n) end
	local s = tostring(v):lower()
	if s:match("^str") then return 1 elseif s:match("^dex") then return 2 elseif s:match("^int") then return 3 end
	error("attribute must be Strength, Dexterity or Intelligence (got " .. tostring(v) .. ")", 0)
end
local ATTR_NAMES = { "Strength", "Dexterity", "Intelligence" }

-- PoE2: the attribute that attribute nodes on newly allocated paths take (PoB remembers the
-- last one chosen, and starts with Strength)
local function withAttribute(e, notes)
	local idx = attributeIndex(e.attribute)
	if not idx then return end
	if gameId() ~= "poe2" then error("attribute is for Path of Exile 2 attribute nodes", 0) end
	B().spec.attributeIndex = idx
	notes[#notes + 1] = "Attribute nodes on the new path take " .. ATTR_NAMES[idx]
end

function EDIT.set_attribute(e, notes)
	local spec = B().spec
	if gameId() ~= "poe2" or not spec.SwitchAttributeNode then error("set_attribute is for Path of Exile 2 attribute nodes", 0) end
	local idx = attributeIndex(e.attribute)
	if not idx then error("set_attribute needs attribute (Strength, Dexterity or Intelligence)", 0) end
	local targets = {}
	local refs = e.nodes or { e.node }
	if e.node == "all" or (e.nodes == nil and e.node == nil) then
		for id, node in pairs(spec.allocNodes) do if node.isAttribute then targets[#targets + 1] = node end end
	else
		for _, ref in ipairs(refs) do
			local n = resolveNode(ref)
			if not n then error("Passive node not found: " .. tostring(ref)) end
			if not n.isAttribute then error(n.dn .. " is not an attribute node") end
			if not n.alloc then error(n.dn .. " (" .. n.id .. ") is not allocated") end
			targets[#targets + 1] = n
		end
	end
	if e.count then
		-- only switch this many (the first ones by id that don't already have it)
		table.sort(targets, function(a, b) return a.id < b.id end)
		local left, keep = tonumber(e.count), {}
		for _, n in ipairs(targets) do
			local o = spec.hashOverrides[n.id]
			if left > 0 and not (o and o.dn == ATTR_NAMES[idx]) then keep[#keep + 1] = n left = left - 1 end
		end
		targets = keep
	end
	for _, n in ipairs(targets) do spec:SwitchAttributeNode(n.id, idx) end
	spec.attributeIndex = idx
	spec:BuildAllDependsAndPaths()
	spec:AddUndoState()
	notes[#notes + 1] = ("%d attribute node%s set to %s"):format(#targets, #targets == 1 and "" or "s", ATTR_NAMES[idx])
end

function EDIT.allocate_node(e, notes)
	withAttribute(e, notes)
	local spec = B().spec
	local node = resolveNode(e.node)
	if not node then error("Passive node not found: " .. tostring(e.node)) end
	if node.alloc then notes[#notes + 1] = node.dn .. " already allocated" return end
	if not node.path then error("Passive node is not reachable: " .. node.dn) end
	local cost = #node.path
	local used, ascUsed = pointsUsed(spec)
	if node.ascendancyName and node.ascendancyName == spec.curAscendClassName then
		if ascUsed + cost > 8 then
			error(("%s costs %d ascendancy point%s (incl. path) but only %d of 8 are left. Deallocate another ascendancy notable first.")
				:format(node.dn, cost, cost == 1 and "" or "s", 8 - ascUsed), 0)
		end
	elseif not node.ascendancyName and used + cost > pointBudget() then
		notes[#notes + 1] = ("Warning: this goes over the passive point budget (%d of %d used after this)"):format(used + cost, pointBudget())
	end
	spec:AllocNode(node)
	keepRunegraft(node)
	spec:AddUndoState()
	notes[#notes + 1] = ("Allocated %s (%d point%s incl. path)"):format(node.dn, cost, cost == 1 and "" or "s")
end

function EDIT.deallocate_node(e, notes)
	local spec = B().spec
	local node = resolveNode(e.node)
	if not node then error("Passive node not found: " .. tostring(e.node)) end
	if not node.alloc then notes[#notes + 1] = node.dn .. " was not allocated" return end
	local n = #(node.depends or {})
	spec:DeallocNode(node)
	spec:AddUndoState()
	notes[#notes + 1] = ("Deallocated %s (%d node%s removed incl. dependents)"):format(node.dn, n, n == 1 and "" or "s")
end

function EDIT.equip_item(e, notes)
	local itemsTab = B().itemsTab
	local slot = itemsTab.slots[e.slot]
	if not slot then error("Unknown item slot: " .. tostring(e.slot) .. " (see list_item_slots)") end
	local text = e.item_text:gsub("\r\n", "\n")
	local item = new("Item"):Item(text)
	if not item.base then error("Could not parse item text (unknown base type?)") end
	item:NormaliseQuality()
	item:BuildModList()
	itemsTab:AddItem(item, true)
	slot:SetSelItemId(item.id)
	itemsTab:PopulateSlots()
	itemsTab:AddUndoState()
	notes[#notes + 1] = ("Equipped %s in %s"):format(item.name or "item", e.slot)
end

function EDIT.unequip_slot(e, notes)
	local itemsTab = B().itemsTab
	local slot = itemsTab.slots[e.slot]
	if not slot then error("Unknown item slot: " .. tostring(e.slot)) end
	slot:SetSelItemId(0)
	itemsTab:PopulateSlots()
	itemsTab:AddUndoState()
	notes[#notes + 1] = "Emptied " .. e.slot
end

local function getGroup(idx)
	local skillsTab = B().skillsTab
	local group = skillsTab.socketGroupList[tonumber(idx) or -1]
	if not group then error("No socket group with index " .. tostring(idx) .. " (see get_skills)", 0) end
	return group
end

-- Accepts "Mirage Archer", "Mirage Archer Support", any case
local function normalizeGemName(name)
	if type(name) ~= "string" then return name end
	local data = B().data
	local want = name:lower():gsub("^%s+", ""):gsub("%s+$", "")
	local stripped = want:gsub(" support$", "")
	for _, gem in pairs(data.gems) do
		local n = gem.name:lower()
		if n == want or n == stripped or n == stripped .. " support" then return gem.name end
	end
	return name
end

-- `touched`: the gems this edit added or changed. Only their errors stop the edit; a gem
-- already in the group may carry PoB's own complaint (e.g. PoE2's main- and off-hand
-- "Spear Stab" share a name) and that is not this edit's fault.
-- PoE2 has gems that share a name (main- and off-hand "Spear Stab"), which PoB's name lookup
-- rejects as ambiguous: pin such a gem to the main-hand one by id
local function pinGemId(g)
	if g.gemData or g.gemId or type(g.nameSpec) ~= "string" then return end
	local want, found = g.nameSpec:lower(), {}
	for id, gem in pairs(B().data.gems) do
		if gem.name:lower() == want then found[#found + 1] = { id = id, gem = gem } end
	end
	if #found < 2 then return end
	table.sort(found, function(a, b)
		local ao, bo = a.id:find("OffHand") ~= nil, b.id:find("OffHand") ~= nil
		if ao ~= bo then return bo end
		return a.id < b.id
	end)
	g.gemId, g.skillId = found[1].id, found[1].gem.grantedEffectId
end

local function finishGroup(group, touched)
	local skillsTab = B().skillsTab
	for _, g in ipairs(group.gemList) do
		if touched == nil or touched[g] then pinGemId(g) end
	end
	skillsTab:ProcessSocketGroup(group)
	skillsTab:AddUndoState()
	for _, g in ipairs(group.gemList) do
		if g.errMsg and (touched == nil or touched[g]) then
			error(("Gem '%s': %s"):format(tostring(g.nameSpec), cleanText(g.errMsg)))
		end
	end
end

function EDIT.add_gem(e, notes)
	local group = getGroup(e.group)
	local gem = {
		nameSpec = normalizeGemName(e.gem), level = e.level or 20, quality = e.quality or 0,
		qualityId = "Default", enabled = true, enableGlobal1 = true, enableGlobal2 = true, count = 1,
	}
	table.insert(group.gemList, gem)
	finishGroup(group, { [gem] = true })
	notes[#notes + 1] = ("Added %s to group %s"):format(e.gem, tostring(e.group))
end

function EDIT.remove_gem(e, notes)
	local group = getGroup(e.group)
	local idx = tonumber(e.gem_index)
	if not idx then
		for i, g in ipairs(group.gemList) do
			local n = g.gemData and g.gemData.name or g.nameSpec
			if n and n:lower() == tostring(e.gem):lower() then idx = i break end
		end
	end
	if not idx or not group.gemList[idx] then error("Gem not found in group " .. tostring(e.group)) end
	local removed = group.gemList[idx]
	table.remove(group.gemList, idx)
	finishGroup(group, {})
	notes[#notes + 1] = ("Removed %s from group %s"):format(removed.nameSpec or "gem", tostring(e.group))
end

function EDIT.replace_gem(e, notes)
	local group = getGroup(e.group)
	local target
	for _, g in ipairs(group.gemList) do
		local n = g.gemData and g.gemData.name or g.nameSpec
		if (e.gem_index and tonumber(e.gem_index) == _) or (n and e.old_gem and n:lower() == e.old_gem:lower()) then
			target = g break
		end
	end
	if not target then error("Gem to replace not found in group " .. tostring(e.group)) end
	local old = target.nameSpec
	target.nameSpec = normalizeGemName(e.new_gem)
	target.gemId = nil
	target.skillId = nil
	if e.level then target.level = e.level end
	if e.quality then target.quality = e.quality end
	finishGroup(group, { [target] = true })
	notes[#notes + 1] = ("Replaced %s with %s in group %s"):format(tostring(old), e.new_gem, tostring(e.group))
end

function EDIT.set_gem(e, notes)
	local group = getGroup(e.group)
	local g = group.gemList[tonumber(e.gem_index) or -1]
	if not g then error("No gem at index " .. tostring(e.gem_index)) end
	if e.level ~= nil then g.level = e.level end
	if e.quality ~= nil then g.quality = e.quality end
	if e.enabled ~= nil then g.enabled = e.enabled end
	finishGroup(group, { [g] = true })
	notes[#notes + 1] = ("Updated gem %s in group %s"):format(g.nameSpec or "?", tostring(e.group))
end

function EDIT.set_main_skill(e, notes)
	local group = getGroup(e.group)
	local build = B()
	build.mainSocketGroup = tonumber(e.group)
	if e.skill_part then group.mainActiveSkill = tonumber(e.skill_part) end
	notes[#notes + 1] = "Main skill group set to " .. tostring(e.group) .. " (" .. socketGroupLabel(group) .. ")"
end

function EDIT.set_group_enabled(e, notes)
	local group = getGroup(e.group)
	if e.enabled ~= nil then group.enabled = e.enabled end
	if e.include_in_full_dps ~= nil then group.includeInFullDPS = e.include_in_full_dps end
	B().skillsTab:AddUndoState()
	notes[#notes + 1] = "Updated group " .. tostring(e.group)
end

function EDIT.set_config(e, notes)
	local configTab = B().configTab
	local v = e.value
	if v == json.null then v = nil end
	configTab.input[e.var] = v
	if configTab.UpdateControls then configTab:UpdateControls() end
	configTab:BuildModList()
	configTab:AddUndoState()
	notes[#notes + 1] = ("Config %s = %s"):format(e.var, tostring(v))
end

function EDIT.set_level(e, notes)
	local build = B()
	build.characterLevel = math.max(1, math.min(100, tonumber(e.level)))
	build.characterLevelAutoMode = false
	if build.controls and build.controls.characterLevel then
		build.controls.characterLevel:SetText(tostring(build.characterLevel))
	end
	build.configTab:BuildModList()
	notes[#notes + 1] = "Character level set to " .. build.characterLevel
end

function EDIT.add_custom_mod(e, notes)
	-- Appends lines to the Config tab's custom modifiers box
	local configTab = B().configTab
	local cur = configTab.input.customMods or ""
	configTab.input.customMods = (cur ~= "" and (cur .. "\n") or "") .. e.mod
	configTab:BuildModList()
	configTab:AddUndoState()
	notes[#notes + 1] = "Added custom modifier: " .. e.mod
end

-- Skill groups granted by passives or items appear and disappear as the tree changes, which
-- shifts the index of every group after them. Keep the main skill pointing at the same group.
local function currentMainGroup()
	local b = B()
	return b.skillsTab.socketGroupList[b.mainSocketGroup]
end

function keepMainGroup(group)
	if not group then return end
	local b = B()
	if b.skillsTab.socketGroupList[b.mainSocketGroup] == group then return end
	for i, g in ipairs(b.skillsTab.socketGroupList) do
		if g == group then
			b.mainSocketGroup = i
			b.buildFlag = true
			rebuild()
			return
		end
	end
end

local MAIN_CHANGING_OPS = { set_main_skill = true, create_socket_group = true, delete_socket_group = true }

local function applyEdits(edits)
	local notes = {}
	for i, e in ipairs(edits or {}) do
		local fn = EDIT[e.op]
		if not fn then error(("Edit #%d: unknown op '%s'"):format(i, tostring(e.op))) end
		local mainBefore = currentMainGroup()
		local ok, err = pcall(fn, e, notes)
		if not ok then
			err = tostring(err):gsub("^[^\n:]+%.lua:%d+: ", "")
			error(("Edit #%d (%s) failed: %s"):format(i, e.op, err), 0)
		end
		if not MAIN_CHANGING_OPS[e.op] then
			rebuild()
			keepMainGroup(mainBefore)
		end
	end
	rebuild()
	return notes
end

local function diff(before, after, keys)
	local res = setmetatable({}, { __jsontype = "object" }) -- "{}" rather than "[]" when nothing changed
	for _, k in ipairs(keys) do
		local a, b = before[k], after[k]
		if type(a) == "number" and type(b) == "number" then
			if math.abs(b - a) > 1e-6 then
				res[k] = { before = a, after = b, change = b - a,
					pct = (a ~= 0) and ((b - a) / math.abs(a) * 100) or nil }
			end
		elseif a ~= b then
			res[k] = { before = a, after = b }
		end
	end
	return res
end

function API.apply_edits(p)
	local before = pickStats(SUMMARY_KEYS)
	local notes = applyEdits(p.edits)
	local after = pickStats(SUMMARY_KEYS)
	return { notes = notes, changes = diff(before, after, SUMMARY_KEYS), info = info() }
end

function API.compare_edits(p)
	local build = B()
	local snapshot = build:SaveDB("code")
	local name = build.buildName
	local keys = SUMMARY_KEYS
	if p.extra_stats then
		keys = {}
		for _, k in ipairs(SUMMARY_KEYS) do keys[#keys + 1] = k end
		for _, k in ipairs(p.extra_stats) do keys[#keys + 1] = k end
	end
	local before = pickStats(keys)
	local ok, notesOrErr = pcall(applyEdits, p.edits)
	local after = ok and pickStats(keys) or nil
	-- Always restore the original build
	main:SetMode("BUILD", false, name, snapshot)
	frame()
	if not ok then error(notesOrErr, 0) end
	return { notes = notesOrErr, changes = diff(before, after, keys) }
end

-------------------------------------------------------------------------------
-- Optimisation: passive ranking, support gem ranking, warnings
-------------------------------------------------------------------------------

-- Reads a stat from an output table; "Minion.CombinedDPS" style paths allowed.
local function readStat(out, stat)
	local v = out
	for part in stat:gmatch("[^%.]+") do
		if type(v) ~= "table" then return nil end
		v = v[part]
	end
	if type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge then return v end
	return nil
end

local function usesFullDPS()
	for _, group in ipairs(B().skillsTab.socketGroupList) do
		if group.includeInFullDPS and group.enabled ~= false then return true end
	end
	return false
end

-- Picks the stat to optimise when the caller doesn't name one.
local function defaultMetric()
	local out = output()
	if usesFullDPS() and (out.FullDPS or 0) > 0 then return "FullDPS" end
	if out.Minion and (readStat(out, "Minion.CombinedDPS") or 0) > 0 then return "Minion.CombinedDPS" end
	return "CombinedDPS"
end

local function metricInfo(p)
	local metric = (p.metric and p.metric ~= "") and p.metric or defaultMetric()
	local useFull = metric == "FullDPS"
	local calcFunc, base = B().calcsTab:GetMiscCalculator()
	local baseVal = readStat(base, metric)
	if baseVal == nil then
		error(("Unknown or non-numeric stat '%s' (see get_stats for names; minion stats use 'Minion.<Stat>')"):format(metric), 0)
	end
	return metric, useFull, calcFunc, baseVal
end

local function gainEntry(entry, val, baseVal)
	entry.value = val
	entry.gain = val and (val - baseVal) or nil
	entry.pct = (val and baseVal ~= 0) and ((val - baseVal) / math.abs(baseVal) * 100) or nil
	return entry
end

function API.rank_passives(p)
	local build = B()
	local spec = build.spec
	local metric, useFull, calcFunc, baseVal = metricInfo(p)
	local mode = p.mode or "add"
	local maxCost = p.max_path_cost or 8
	local limit = p.limit or 15
	local granted = build.calcsTab.mainEnv.grantedPassives or {}
	local results = {}
	local evaluated = 0
	local cache = {}

	local function wanted(node)
		if not node.dn or node.modKey == "" or granted[node.id] then return false end
		if node.type == "Mastery" or node.type == "ClassStart" or node.type == "AscendClassStart" or node.isAscendancyStart then
			return false
		end
		if node.ascendancyName then
			return p.include_ascendancy and node.ascendancyName == spec.curAscendClassName
		end
		if node.type == "Normal" then return p.include_small or false end
		return node.type == "Notable" or node.type == "Keystone"
	end

	if mode == "add" then
		for _, node in pairs(spec.nodes) do
			if not node.alloc and node.path and #node.path > 0 and #node.path <= maxCost and wanted(node) then
				-- Single-node value (cached by identical mods), then the full path
				local key = node.modKey
				if not cache[key] then
					cache[key] = readStat(calcFunc({ addNodes = { [node] = true } }, useFull), metric)
					evaluated = evaluated + 1
				end
				local nodeVal = cache[key]
				local pathVal = nodeVal
				local cost = #node.path
				if cost > 1 then
					local set = {}
					for _, pn in ipairs(node.path) do set[pn] = true end
					pathVal = readStat(calcFunc({ addNodes = set }, useFull), metric)
					evaluated = evaluated + 1
				end
				local e = gainEntry({ id = node.id, name = node.dn, type = node.type, cost = cost,
					ascendancy = node.ascendancyName, stats = node.sd }, pathVal, baseVal)
				e.nodeOnlyGain = nodeVal and (nodeVal - baseVal) or nil
				e.gainPerPoint = e.gain and e.gain / cost or nil
				results[#results + 1] = e
			end
		end
		local sortKey = p.sort == "total" and "gain" or "gainPerPoint"
		table.sort(results, function(a, b) return (a[sortKey] or -math.huge) > (b[sortKey] or -math.huge) end)
	elseif mode == "remove" then
		for _, node in pairs(spec.allocNodes) do
			if wanted(node) then
				local set, n = {}, 0
				for _, dn in ipairs(node.depends or { node }) do set[dn] = true n = n + 1 end
				local val = readStat(calcWithRemoval(calcFunc, { removeNodes = set }, useFull), metric)
				evaluated = evaluated + 1
				local e = gainEntry({ id = node.id, name = node.dn, type = node.type, pointsRefunded = n,
					ascendancy = node.ascendancyName, stats = node.sd }, val, baseVal)
				e.lossPerPoint = e.gain and (-e.gain / math.max(n, 1)) or nil
				results[#results + 1] = e
			end
		end
		-- Least valuable first: smallest loss per refunded point
		table.sort(results, function(a, b)
			local la, lb = a.lossPerPoint or math.huge, b.lossPerPoint or math.huge
			if la ~= lb then return la < lb end
			return (a.pointsRefunded or 0) > (b.pointsRefunded or 0)
		end)
	else
		error("mode must be 'add' or 'remove'", 0)
	end

	local total = #results
	while #results > limit do table.remove(results) end
	return { metric = metric, base = baseVal, mode = mode, candidates = total,
		calculations = evaluated, results = results }
end

function API.rank_support_gems(p)
	local build = B()
	local skillsTab = build.skillsTab
	local group = getGroup(p.group or build.mainSocketGroup)
	local metric, useFull, calcFunc, baseVal = metricInfo(p)
	local limit = p.limit or 15
	local gemList = group.gemList

	-- Supports that can affect the group's active skills (same test PoB's gem picker uses)
	local skills = group.displaySkillList or {}
	if not skills[1] then error("Socket group has no active skill to support", 0) end
	local replaceIdx = tonumber(p.replace_gem_index)
	if replaceIdx and not gemList[replaceIdx] then error("No gem at index " .. replaceIdx, 0) end

	-- Effects already in the link (incl. awakened/normal pairs), except the one being replaced
	local inGroup = {}
	for i, g in ipairs(gemList) do
		if g.gemData and i ~= replaceIdx then
			local ge = g.gemData.grantedEffect
			inGroup[ge.id] = true
			if ge.plusVersionOf then inGroup[ge.plusVersionOf] = true end
		end
	end
	local slotIdx = replaceIdx or (#gemList + 1)
	local saved = gemList[slotIdx] and copyTable(gemList[slotIdx], true)

	local results, checked = {}, 0
	for gemId, gemData in pairs(build.data.gems) do
		local ge = gemData.grantedEffect
		local exceptional = (ge.plusVersionOf ~= nil) or (gemData.tagString or ""):match("Exceptional") ~= nil
		local isTrigger = (gemData.tagString or ""):lower():find("trigger", 1, true) ~= nil
			or (gemData.name:match("^Cast ") ~= nil)
		if ge.support and not ge.legacy and not inGroup[ge.id]
			and not (ge.plusVersionOf and inGroup[ge.plusVersionOf])
			and (p.include_exceptional ~= false or not exceptional)
			and (p.include_triggers or not isTrigger) then
			local ok = false
			for _, s in ipairs(skills) do
				if calcLib.canGrantedEffectSupportActiveSkill(ge, s) then ok = true break end
			end
			if ok then
				local level = skillsTab:ProcessGemLevel(gemData)
				gemList[slotIdx] = {
					level = level, quality = p.quality or 20, qualityId = "Default", count = 1,
					enabled = true, enableGlobal1 = true, enableGlobal2 = true,
					gemId = gemId, nameSpec = gemData.name, skillId = gemData.grantedEffectId,
					gemData = gemData,
				}
				local okCalc, out = pcall(calcFunc, nil, useFull)
				checked = checked + 1
				if okCalc then
					results[#results + 1] = gainEntry({ name = gemData.name, level = level,
						exceptional = exceptional }, readStat(out, metric), baseVal)
				end
			end
		end
	end
	-- Restore the group
	gemList[slotIdx] = saved
	if saved == nil then gemList[slotIdx] = nil end
	skillsTab:ProcessSocketGroup(group)

	table.sort(results, function(a, b) return (a.value or -math.huge) > (b.value or -math.huge) end)

	-- How much each current support contributes (value lost if disabled)
	local current = {}
	if p.include_current ~= false then
		for i, g in ipairs(gemList) do
			if g.gemData and g.gemData.grantedEffect.support and g.enabled ~= false then
				g.enabled = false
				local okCalc, out = pcall(calcFunc, nil, useFull)
				g.enabled = true
				if okCalc then
					local v = readStat(out, metric)
					current[#current + 1] = { index = i, name = g.gemData.name,
						contribution = v and (baseVal - v) or nil,
						pct = (v and v ~= 0) and ((baseVal - v) / math.abs(v) * 100) or nil }
				end
			end
		end
		table.sort(current, function(a, b) return (a.contribution or 0) < (b.contribution or 0) end)
		skillsTab:ProcessSocketGroup(group)
	end

	local total = #results
	while #results > limit do table.remove(results) end
	return {
		metric = metric, base = baseVal, group = p.group or build.mainSocketGroup,
		label = socketGroupLabel(group),
		mode = replaceIdx and ("replace gem " .. replaceIdx .. " (" .. tostring(saved and saved.nameSpec) .. ")") or "add to group",
		candidates = total, results = results, currentSupports = current,
	}
end

function API.warnings()
	local build = B()
	local out = output()
	local res = {}
	local seen = {}
	local function add(kind, msg)
		msg = cleanText(msg)
		if not seen[msg] then
			seen[msg] = true
			res[#res + 1] = { kind = kind, message = msg }
		end
	end

	-- PoB's own sidebar warnings
	if build.RefreshStatList then pcall(build.RefreshStatList, build) end
	for _, line in ipairs(build.controls and build.controls.warnings and build.controls.warnings.lines or {}) do
		add("pob", line)
	end

	-- Extra checks
	for _, elem in ipairs({ "Fire", "Cold", "Lightning" }) do
		local env = build.calcsTab.mainEnv
		local max = env and env.player.modDB:Sum("BASE", nil, elem .. "ResistMax") or 75
		if max == 0 then max = 75 end
		local r = out[elem .. "Resist"]
		if type(r) == "number" and r < max then
			add("resist", ("%s resistance is %d%% (cap %d%%)"):format(elem, r, max))
		end
	end
	if type(out.ChaosResist) == "number" and out.ChaosResist < 0 then
		add("resist", ("Chaos resistance is negative (%d%%)"):format(out.ChaosResist))
	end
	for _, attr in ipairs({ "Str", "Dex", "Int" }) do
		local have, need = out[attr], out["Req" .. attr]
		if type(have) == "number" and type(need) == "number" and need > have then
			add("requirement", ("%s requirement not met: need %d, have %d"):format(attr, need, have))
		end
	end
	for _, pool in ipairs({ "Life", "Mana" }) do
		local unres = out[pool .. "Unreserved"]
		if type(unres) == "number" and unres < 0 then
			add("reservation", ("%s is over-reserved (%d unreserved)"):format(pool, unres))
		end
	end
	local lifeRes = out.LifeReservedPercent
	if type(lifeRes) == "number" and lifeRes >= 40 and (out.Life or 0) > 1 then
		add("reservation", ("%d%% of life is reserved (%d unreserved). Max hit and EHP only use the unreserved part; "
			.. "fine for a deliberate low-life build, otherwise move reservations to mana."):format(lifeRes, out.LifeUnreserved or 0))
	end
	for _, group in ipairs(build.skillsTab.socketGroupList) do
		for _, g in ipairs(group.gemList or {}) do
			if g.errMsg then
				add("gem", ("Group %s: %s"):format(socketGroupLabel(group), g.errMsg))
			end
		end
	end
	local used, ascUsed = pointsUsed(build.spec)
	if used > pointBudget() then
		add("points", ("%d passive points allocated but only %d available at level %d"):format(used, pointBudget(), build.characterLevel))
	end
	if ascUsed > 8 then add("points", ("%d ascendancy points allocated (max 8)"):format(ascUsed)) end
	local env = build.calcsTab.mainEnv
	local skill = env and env.player and env.player.mainSkill
	if skill and skill.infoMessage then add("info", skill.infoMessage) end
	if skill and skill.disableReason then add("skill", "Main skill disabled: " .. skill.disableReason) end

	return { count = #res, warnings = res }
end

-------------------------------------------------------------------------------
-- Item mod pools (used by create_rare, list_item_mods, fix_gaps, trade weights)
-------------------------------------------------------------------------------

local function findBase(name)
	local data = B().data
	if data.itemBases[name] then return name, data.itemBases[name] end
	local want = tostring(name):lower()
	for n, b in pairs(data.itemBases) do
		if n:lower() == want then return n, b end
	end
end

-- A blank rare of the given base, used to ask PoB which mods can roll on it
local function blankRare(baseName, ilvl)
	local item = new("Item"):Item(("Rarity: RARE\nBlank\n%s\nCrafted: true\nItem Level: %d"):format(baseName, ilvl or 86))
	if item.base then item:Craft() end -- sets the affix limits
	return item
end

-- Natural explicit mods for an item (no unique-only, corrupted, influence or
-- veiled mods unless the item has that influence)
local function modPool(item, ilvl)
	local data = B().data
	local natural = item.affixes == data.itemMods.Item and data.itemMods.Explicit or item.affixes
	local list = {}
	for modId, mod in pairs(natural or {}) do
		if (mod.type == "Prefix" or mod.type == "Suffix") and mod.weightKey
			and item:GetModSpawnWeight(mod) > 0 then
			list[#list + 1] = { id = modId, mod = mod, allowed = (mod.level or 1) <= (ilvl or 86) }
		end
	end
	-- Tier 1 = highest level in its group for this base
	local byGroup = {}
	for _, m in ipairs(list) do
		local g = (m.mod.group or m.id) .. "|" .. m.mod.type
		byGroup[g] = byGroup[g] or {}
		table.insert(byGroup[g], m)
	end
	for _, g in pairs(byGroup) do
		table.sort(g, function(a, b) return (a.mod.level or 0) > (b.mod.level or 0) end)
		for i, m in ipairs(g) do m.tier = i end
	end
	return list, byGroup
end

local function modText(mod)
	local t = {}
	for _, line in ipairs(mod) do t[#t + 1] = line end
	return table.concat(t, " / ")
end

function API.list_item_mods(p)
	local baseName = findBase(p.base)
	if not baseName then error("Unknown item base: " .. tostring(p.base) .. " (see search_item_bases)", 0) end
	local ilvl = p.item_level or 86
	local item = blankRare(baseName, ilvl)
	local _, byGroup = modPool(item, ilvl)
	local q = p.query and p.query:lower()
	local groups = {}
	for _, list in pairs(byGroup) do
		local top = list[1]
		local include = not p.mod_type or top.mod.type:lower() == p.mod_type:lower()
		if include and q then
			include = false
			for _, m in ipairs(list) do
				if modText(m.mod):lower():find(q, 1, true) or (m.mod.group or ""):lower():find(q, 1, true) then include = true break end
			end
		end
		if include then
			local tiers = {}
			for _, m in ipairs(list) do
				if m.allowed and #tiers < (p.tiers or 3) then
					tiers[#tiers + 1] = { id = m.id, tier = m.tier, level = m.mod.level, text = modText(m.mod) }
				end
			end
			if #tiers > 0 then
				groups[#groups + 1] = { group = top.mod.group, type = top.mod.type, tags = top.mod.modTags, tiers = tiers }
			end
		end
	end
	table.sort(groups, function(a, b)
		if a.type ~= b.type then return a.type < b.type end
		return (a.group or "") < (b.group or "")
	end)
	local crafted
	if p.include_crafted then
		crafted = {}
		for _, m in ipairs(B().data.masterMods or {}) do
			if m.types and m.types[item.type] and (not q or modText(m):lower():find(q, 1, true)) then
				crafted[#crafted + 1] = { type = m.type, text = modText(m), level = m.level }
			end
		end
	end
	return {
		base = baseName, itemLevel = ilvl,
		limits = { prefixes = item.affixLimit / 2, suffixes = item.affixLimit / 2 },
		note = "Use the tier ids in create_rare's `affixes`. Tier 1 is the best; tiers above the item level are left out.",
		groups = groups, crafted = crafted,
	}
end

-- "+(115-129) to maximum Life" -> Lua pattern capturing numbers, plus the ranges
local function templatePattern(tmpl)
	local ranges = {}
	local s = tmpl:gsub("%((%-?[%d%.]+)%-(%-?[%d%.]+)%)", function(a, b)
		ranges[#ranges + 1] = { tonumber(a), tonumber(b) }
		return "\1"
	end)
	s = s:gsub("[%^%$%(%)%%%.%[%]%*%+%-%?]", "%%%0")
	s = s:gsub("\1", "(%%-?[%%d%%.]+)")
	return "^" .. s .. "$", ranges
end

local function lineMatches(tmpl, line)
	local pat, ranges = templatePattern(tmpl)
	local caps = { line:match(pat) }
	if #caps == 0 then
		-- templates without ranges match literally
		return #ranges == 0 and tmpl:lower() == line:lower()
	end
	for i, r in ipairs(ranges) do
		local v = tonumber(caps[i])
		local lo, hi = math.min(r[1], r[2]), math.max(r[1], r[2])
		if not v or v < lo - 0.001 or v > hi + 0.001 then return false end
	end
	return true
end

-- Matches free-text mod lines to the item's mod pool.
-- Returns matched affixes {id, type, group, lines}, and the unmatched lines.
local function matchModLines(item, lines, ilvl)
	local pool = modPool(item, ilvl)
	table.sort(pool, function(a, b)
		if #a.mod ~= #b.mod then return #a.mod > #b.mod end
		return (a.mod.level or 0) > (b.mod.level or 0)
	end)
	local used, matched = {}, {}
	for _, m in ipairs(pool) do
		if m.allowed then
			local idx = {}
			for _, tmpl in ipairs(m.mod) do
				local found
				for i, line in ipairs(lines) do
					if not used[i] and not idx[i] and lineMatches(tmpl, line) then found = i break end
				end
				if not found then idx = nil break end
				idx[found] = true
			end
			if idx and next(idx) then
				local ls = {}
				for i in pairs(idx) do used[i] = true ls[#ls + 1] = lines[i] end
				matched[#matched + 1] = { id = m.id, type = m.mod.type, group = m.mod.group, lines = ls }
			end
		end
	end
	local unmatched = {}
	for i, line in ipairs(lines) do if not used[i] then unmatched[#unmatched + 1] = line end end
	return matched, unmatched
end

local function affixProblems(matched, limit)
	local problems, nP, nS, groups = {}, 0, 0, {}
	for _, m in ipairs(matched) do
		if m.type == "Prefix" then nP = nP + 1 else nS = nS + 1 end
		if groups[m.group] then problems[#problems + 1] = "two mods from the same group (" .. tostring(m.group) .. ")" end
		groups[m.group] = true
	end
	if nP > limit then problems[#problems + 1] = ("%d prefixes (max %d)"):format(nP, limit) end
	if nS > limit then problems[#problems + 1] = ("%d suffixes (max %d)"):format(nS, limit) end
	return problems, nP, nS
end

-------------------------------------------------------------------------------
-- Build creation: character, tree, skills, items
-------------------------------------------------------------------------------

local function findClass(name)
	local spec = B().spec
	local want = tostring(name):lower()
	for classId, class in pairs(spec.tree.classes) do
		if class.name:lower() == want then return classId, class end
	end
	return nil
end

local function findAscendancy(name)
	local spec = B().spec
	local want = tostring(name):lower()
	for classId, class in pairs(spec.tree.classes) do
		for ascId, asc in pairs(class.classes or {}) do
			if ascId ~= 0 and asc.name and asc.name:lower() == want then
				return classId, ascId, asc
			end
		end
	end
	return nil
end

local function selectClass(classId, notes)
	local spec = B().spec
	if spec.curClassId == classId then return end
	local used = spec:CountAllocNodes()
	if used > 0 and not spec:IsClassConnected(classId) then
		spec:ResetNodes()
		notes[#notes + 1] = "Passive tree reset (new class start is not connected to the old tree)"
	end
	spec:SelectClass(classId)
	spec:AddUndoState()
end

function API.list_classes()
	local spec = B().spec
	local res = {}
	for classId, class in pairs(spec.tree.classes) do
		local ascs = {}
		for ascId, asc in pairs(class.classes or {}) do
			if ascId ~= 0 and asc.name then ascs[#ascs + 1] = asc.name end
		end
		table.sort(ascs)
		res[#res + 1] = { id = classId, name = class.name, ascendancies = ascs,
			base = { str = class.base_str, dex = class.base_dex, int = class.base_int } }
	end
	table.sort(res, function(a, b) return a.id < b.id end)
	return { treeVersion = spec.treeVersion, classes = res }
end

function EDIT.set_class(e, notes)
	local classId, class = findClass(e.class_name)
	if not classId then error("Unknown class: " .. tostring(e.class_name) .. " (see list_classes)") end
	selectClass(classId, notes)
	notes[#notes + 1] = "Class set to " .. class.name
end

function EDIT.set_ascendancy(e, notes)
	local spec = B().spec
	local want = tostring(e.ascendancy):lower()
	if want == "none" or want == "" then
		spec:SelectAscendClass(0)
		spec:AddUndoState()
		notes[#notes + 1] = "Ascendancy cleared"
		return
	end
	local classId, ascId, asc = findAscendancy(e.ascendancy)
	if not classId then error("Unknown ascendancy: " .. tostring(e.ascendancy) .. " (see list_classes)") end
	if classId ~= spec.curClassId then
		selectClass(classId, notes)
		notes[#notes + 1] = "Class set to " .. spec.tree.classes[classId].name
	end
	spec:SelectAscendClass(ascId)
	spec:AddUndoState()
	notes[#notes + 1] = "Ascendancy set to " .. asc.name
end

-- Masteries ------------------------------------------------------------------

local function masteryOptions(node)
	local spec = B().spec
	local opts = {}
	for _, effect in ipairs(node.masteryEffects or {}) do
		local data = spec.tree.masteryEffects[effect.effect]
		local takenBy = isValueInTable(spec.masterySelections, effect.effect)
		opts[#opts + 1] = {
			effectId = effect.effect,
			text = table.concat(data and data.sd or effect.stats or {}, " / "),
			selected = spec.masterySelections[node.id] == effect.effect,
			available = (not takenBy) or takenBy == node.id,
		}
	end
	return opts
end

function API.list_mastery_effects(p)
	local spec = B().spec
	local res = {}
	if p.node then
		local node = resolveNode(p.node)
		if not node or node.type ~= "Mastery" then error("Not a mastery node: " .. tostring(p.node), 0) end
		res[1] = { id = node.id, name = node.dn, allocated = node.alloc or false,
			pathCost = pathCostOf(node), effects = masteryOptions(node) }
	else
		-- Every mastery that can be allocated right now (adjacent to an allocated notable)
		local seen = {}
		for _, node in pairs(spec.nodes) do
			if node.type == "Mastery" and node.masteryEffects and #node.masteryEffects > 0
				and (node.alloc or (node.path and #node.path == 1)) and not seen[node.dn] then
				seen[node.dn] = true
				res[#res + 1] = { id = node.id, name = node.dn, allocated = node.alloc or false,
					effects = masteryOptions(node) }
			end
		end
		table.sort(res, function(a, b) return a.name < b.name end)
	end
	return { masteries = res }
end

function EDIT.set_mastery(e, notes)
	local spec = B().spec
	local node = resolveNode(e.node)
	if not node or node.type ~= "Mastery" then error("Not a mastery node: " .. tostring(e.node)) end
	if not node.alloc and not node.path then
		error(node.dn .. " is not reachable; allocate an adjacent notable first")
	end
	local chosen
	local wantId = tonumber(e.effect)
	local wantText = tostring(e.effect or ""):lower()
	for _, opt in ipairs(masteryOptions(node)) do
		if opt.effectId == wantId or (not wantId and opt.text:lower():find(wantText, 1, true)) then
			chosen = opt
			break
		end
	end
	if not chosen then error("No effect matching '" .. tostring(e.effect) .. "' on " .. node.dn .. " (see list_mastery_effects)") end
	if not chosen.available then error("That effect is already used on another " .. node.dn) end
	local effect = spec.tree.masteryEffects[chosen.effectId]
	node.sd = effect.sd
	node.allMasteryOptions = false
	spec.tree:ProcessStats(node)
	spec.masterySelections[node.id] = effect.id
	local cost = 0
	if not node.alloc then
		cost = #node.path
		spec:AllocNode(node)
	end
	spec:AddUndoState()
	notes[#notes + 1] = ("%s: %s%s"):format(node.dn, chosen.text,
		cost > 0 and (" (%d passive point%s)"):format(cost, cost == 1 and "" or "s") or "")
end

-- Skills ----------------------------------------------------------------------

function API.search_gems(p)
	local data = B().data
	local q = (p.query or ""):lower()
	local res = {}
	for gemId, gem in pairs(data.gems) do
		local ge = gem.grantedEffect
		if ge and not ge.legacy and (p.include_vaal or not gem.name:match("^Vaal ")) then
			local isSupport = ge.support and true or false
			if p.support == nil or p.support == isSupport then
				local tags = gem.tagString or ""
				local lname = gem.name:lower()
				-- 0 exact, 1 name prefix, 2 name contains, 3 tag match
				local rank = (q == "" and 2) or (lname == q or lname == q .. " support") and 0
					or (lname:sub(1, #q) == q and 1) or (lname:find(q, 1, true) and 2)
					or (tags:lower():find(q, 1, true) and 3) or nil
				local ok = rank ~= nil
				if ok and p.tags then
					for _, t in ipairs(p.tags) do
						if not tags:lower():find(t:lower(), 1, true) then ok = false break end
					end
				end
				if ok then
					res[#res + 1] = {
						rank = rank,
						name = gem.name, support = isSupport, tags = tags,
						maxLevel = gem.naturalMaxLevel,
						attribute = (gem.reqStr or 0) >= 50 and "str" or (gem.reqDex or 0) >= 50 and "dex"
							or (gem.reqInt or 0) >= 50 and "int" or "none",
						description = ge.description and cleanText(ge.description) or nil,
					}
				end
			end
		end
	end
	table.sort(res, function(a, b)
		if a.rank ~= b.rank then return a.rank < b.rank end
		return a.name < b.name
	end)
	for _, r in ipairs(res) do r.rank = nil end
	local total = #res
	local limit = p.limit or 30
	while #res > limit do table.remove(res) end
	return { total = total, gems = res }
end

function EDIT.create_socket_group(e, notes)
	local build = B()
	local skillsTab = build.skillsTab
	if e.slot and not build.itemsTab.slots[e.slot] then
		error("Unknown slot: " .. tostring(e.slot) .. " (see list_item_slots)")
	end
	local group = { label = e.label or "", enabled = e.enabled ~= false, slot = e.slot,
		includeInFullDPS = e.include_in_full_dps or false, gemList = {} }
	for _, name in ipairs(e.gems or {}) do
		group.gemList[#group.gemList + 1] = {
			nameSpec = normalizeGemName(name), level = 20, quality = e.quality or 20, qualityId = "Default",
			enabled = true, enableGlobal1 = true, enableGlobal2 = true, count = 1,
		}
	end
	table.insert(skillsTab.socketGroupList, group)
	local idx = #skillsTab.socketGroupList
	skillsTab:ProcessSocketGroup(group)
	for _, g in ipairs(group.gemList) do
		if g.errMsg then
			table.remove(skillsTab.socketGroupList, idx)
			error(("Gem '%s': %s"):format(tostring(g.nameSpec), cleanText(g.errMsg)))
		end
		-- Use the gem's normal max level rather than a blanket 20
		if g.gemData and not e.level then g.level = skillsTab:ProcessGemLevel(g.gemData) end
		if e.level then g.level = e.level end
	end
	skillsTab:ProcessSocketGroup(group)
	skillsTab:AddUndoState()
	if e.set_main or #skillsTab.socketGroupList == 1 then
		build.mainSocketGroup = idx
		notes[#notes + 1] = ("Created group %d (%s) and made it the main skill"):format(idx, socketGroupLabel(group))
	else
		notes[#notes + 1] = ("Created group %d (%s)"):format(idx, socketGroupLabel(group))
	end
end

function EDIT.delete_socket_group(e, notes)
	local build = B()
	local list = build.skillsTab.socketGroupList
	local idx = tonumber(e.group)
	local group = getGroup(idx)
	local label = socketGroupLabel(group)
	table.remove(list, idx)
	if build.mainSocketGroup == idx then build.mainSocketGroup = 1
	elseif build.mainSocketGroup > idx then build.mainSocketGroup = build.mainSocketGroup - 1 end
	build.skillsTab:AddUndoState()
	notes[#notes + 1] = ("Deleted group %d (%s); later groups shift up by one"):format(idx, label)
end

-- Items -------------------------------------------------------------------------

local function itemSlotType(item)
	return item.base and (item.base.type) or item.type
end

function API.search_uniques(p)
	local q = (p.query or ""):lower()
	local wantType = p.item_type and p.item_type:lower()
	local res = {}
	for _, item in pairs(main.uniqueDB.list) do
		local t = itemSlotType(item) or ""
		if not wantType or t:lower():find(wantType, 1, true) then
			local hit = q == "" or item.title:lower():find(q, 1, true) or item.baseName:lower():find(q, 1, true)
			local lines = {}
			for _, ml in ipairs(item.explicitModLines or {}) do
				lines[#lines + 1] = cleanText(ml.line)
				if not hit and p.search_mods and ml.line:lower():find(q, 1, true) then hit = true end
			end
			if hit then
				res[#res + 1] = { name = item.title, base = item.baseName, type = t,
					levelReq = item.requirements and item.requirements.level or nil,
					variants = item.variantList, mods = p.include_mods ~= false and lines or nil }
			end
		end
	end
	table.sort(res, function(a, b) return a.name < b.name end)
	local total = #res
	local limit = p.limit or 20
	while #res > limit do table.remove(res) end
	return { total = total, uniques = res }
end

function API.search_item_bases(p)
	local q = (p.query or ""):lower()
	local wantType = p.item_type and p.item_type:lower()
	local res = {}
	for name, base in pairs(B().data.itemBases) do
		local t = base.type or ""
		if (not wantType or t:lower():find(wantType, 1, true) or (base.subType or ""):lower():find(wantType, 1, true))
			and (q == "" or name:lower():find(q, 1, true)) and not base.hidden then
			local entry = { name = name, type = t, subType = base.subType, implicit = base.implicit,
				levelReq = base.req and base.req.level or nil }
			if base.armour then
				entry.defences = {}
				for k, v in pairs(base.armour) do
					if type(v) == "number" then entry.defences[k] = v end
				end
			end
			if base.weapon then
				entry.weapon = {}
				for k, v in pairs(base.weapon) do
					if type(v) == "number" then entry.weapon[k] = v end
				end
			end
			res[#res + 1] = entry
		end
	end
	table.sort(res, function(a, b)
		if (a.levelReq or 0) ~= (b.levelReq or 0) then return (a.levelReq or 0) > (b.levelReq or 0) end
		return a.name < b.name
	end)
	local total = #res
	local limit = p.limit or 25
	while #res > limit do table.remove(res) end
	return { total = total, bases = res }
end

function setFlaskActive(slotName, state)
	local itemsTab = B().itemsTab
	local slot = itemsTab.slots[slotName]
	if not slot then error("Unknown item slot: " .. tostring(slotName)) end
	slot.active = state
	if slot.controls and slot.controls.activate then slot.controls.activate.state = state end
	if itemsTab.activeItemSet and itemsTab.activeItemSet[slotName] then
		itemsTab.activeItemSet[slotName].active = state
	end
end

local function equipParsed(item, slotName, notes, what)
	local itemsTab = B().itemsTab
	local slot = itemsTab.slots[slotName]
	if not slot then error("Unknown item slot: " .. tostring(slotName) .. " (see list_item_slots)") end
	if slot.nodeId and not B().spec.nodes[slot.nodeId].alloc then
		error(slotName .. " is a tree jewel socket that is not allocated")
	end
	if not itemsTab:IsItemValidForSlot(item, slotName) then
		error(("%s can't go in %s"):format(item.name or "Item", slotName))
	end
	itemsTab:AddItem(item, true)
	slot:SetSelItemId(item.id)
	if slotName:match("^Flask %d$") then
		-- Flasks only count in PoB's calculations while their slot is switched on
		setFlaskActive(slotName, true)
	end
	itemsTab:PopulateSlots()
	itemsTab:AddUndoState()
	notes[#notes + 1] = ("Equipped %s%s in %s"):format(item.name or "item", what or "", slotName)
end

-- Error for an affix id that isn't in a base's pool; points to tier ids when a group name was given
local function badAffixError(id, baseName, pool)
	local tiers = {}
	for mid, m in pairs(pool) do
		if m.mod.group == id then tiers[#tiers + 1] = { id = mid, tier = m.tier } end
	end
	if #tiers > 0 then
		table.sort(tiers, function(a, b) return a.tier < b.tier end)
		local ids = {}
		for i = 1, math.min(3, #tiers) do ids[#ids + 1] = tiers[i].id end
		error(("%s is a mod group, not a mod id. Use a tier id, e.g. %s (see list_item_mods)"):format(id, table.concat(ids, ", ")), 0)
	end
	error(("%s can't roll on %s (see list_item_mods)"):format(id, baseName), 0)
end

function EDIT.create_flask(e, notes)
	local baseName, base = findBase(e.base)
	if not baseName or not base.flask then
		error("Unknown flask base: " .. tostring(e.base) .. " (see search_item_bases with item_type Flask)")
	end
	local itemsTab = B().itemsTab
	local slotName = e.slot
	if not slotName then
		for i = 1, 5 do
			local sl = itemsTab.slots["Flask " .. i]
			if sl and (not sl.selItemId or sl.selItemId == 0) then slotName = "Flask " .. i break end
		end
		slotName = slotName or "Flask 1"
	end
	local ilvl = e.item_level or 86
	local probe = new("Item"):Item(("Rarity: MAGIC\n%s\nItem Level: %d"):format(baseName, ilvl))
	local pool = {}
	for _, m in ipairs((modPool(probe, ilvl))) do pool[m.id] = m end
	local lines = { "Rarity: MAGIC", baseName, "Crafted: true" }
	local nP, nS = 0, 0
	for _, a in ipairs(e.affixes or {}) do
		local id, roll = tostring(a), 1
		if type(a) == "table" then id, roll = tostring(a.id), tonumber(a.roll) or 0.5 end
		local m = pool[id]
		if not m then badAffixError(id, baseName, pool) end
		if not m.allowed then error(("%s needs item level %d"):format(id, m.mod.level)) end
		if m.mod.type == "Prefix" then nP = nP + 1 else nS = nS + 1 end
		lines[#lines + 1] = ("%s: {range:%s}%s"):format(m.mod.type, tostring(roll), id)
	end
	if nP > 1 or nS > 1 then error("A magic flask has at most one prefix and one suffix") end
	lines[#lines + 1] = "Quality: " .. tostring(e.quality or 20)
	lines[#lines + 1] = "Item Level: " .. tostring(ilvl)
	local implicits = e.implicits or {}
	lines[#lines + 1] = "Implicits: " .. tostring(#implicits)
	for _, l in ipairs(implicits) do lines[#lines + 1] = l end
	local item = new("Item"):Item(table.concat(lines, "\n"))
	if #(e.affixes or {}) > 0 then item:Craft() end
	item:NormaliseQuality()
	item:BuildModList()
	equipParsed(item, slotName, notes)
	if e.enabled == false then setFlaskActive(slotName, false) end
end

function EDIT.set_flask_active(e, notes)
	local slotName = e.slot or (e.socket and ("Flask " .. tostring(e.socket)))
	if not slotName or not tostring(slotName):match("^Flask %d$") then error("set_flask_active needs slot 'Flask 1'..'Flask 5'") end
	setFlaskActive(slotName, e.enabled ~= false)
	notes[#notes + 1] = ("%s %s"):format(slotName, e.enabled ~= false and "switched on" or "switched off")
end

function EDIT.reset_tree(e, notes)
	local build = B()
	local spec, itemsTab = build.spec, build.itemsTab
	local keep = {}
	for _, k in ipairs(e.keep or { "ascendancy", "keystones", "jewels" }) do keep[k] = true end
	-- What to put back, in an order that keeps paths valid
	local asc, keys, sockets, cluster = {}, {}, {}, {}
	for id, node in pairs(spec.allocNodes) do
		if node.type ~= "ClassStart" and node.type ~= "AscendClassStart" then
			if node.ascendancyName then
				if keep.ascendancy then asc[#asc + 1] = id end
			elseif id >= 65536 then
				if keep.jewels and (node.type == "Notable" or node.type == "Keystone" or node.type == "Socket") then cluster[#cluster + 1] = id end
			elseif node.type == "Keystone" then
				if keep.keystones then keys[#keys + 1] = id end
			elseif node.type == "Socket" then
				local slot = itemsTab.slots["Jewel " .. id]
				if keep.jewels and slot and slot.selItemId and slot.selItemId ~= 0 then sockets[#sockets + 1] = id end
			end
		end
	end
	-- Jewels that grow with distance from the class start (Split Personality): keep the
	-- route the build used to reach them, since a shorter route makes the jewel weaker
	local routes = {}
	if keep.jewels then
		local startId = spec.curClass.startNodeId
		for _, id in ipairs(sockets) do
			local slot = itemsTab.slots["Jewel " .. id]
			local item = slot and itemsTab.items[slot.selItemId]
			if item and item.jewelData and item.jewelData.jewelIncEffectFromClassStart then
				local prev, queue, o, found = { [id] = false }, { spec.nodes[id] }, 1, nil
				while o <= #queue and not found do
					local node = queue[o]; o = o + 1
					for _, other in ipairs(node.linked) do
						if other.id == startId then found = node break end
						if other.alloc and node.type ~= "Mastery" and other.type ~= "ClassStart" and other.type ~= "AscendClassStart" and prev[other.id] == nil then
							prev[other.id] = node.id; queue[#queue + 1] = other
						end
					end
				end
				local chain = {}
				local cur = found and found.id
				while cur do chain[#chain + 1] = cur; cur = prev[cur] or nil end
				routes[#routes + 1] = chain  -- class start side first, socket last
			end
		end
	end
	local before = spec:CountAllocNodes()
	spec:ResetNodes()
	spec:BuildAllDependsAndPaths()
	local kept, failed = 0, {}
	local function put(list)
		table.sort(list)
		-- one at a time with fresh paths: a stale path can leave a node disconnected, and
		-- BuildAllDependsAndPaths would then silently drop it
		for _, id in ipairs(list) do
			local node = spec.nodes[id]
			if node and not node.alloc then
				if node.path then spec:AllocNode(node) spec:BuildAllDependsAndPaths() end
				if node.alloc then kept = kept + 1 else failed[id] = node.dn or tostring(id) end
			end
		end
	end
	put(asc)
	local routed = 0
	for _, chain in ipairs(routes) do
		for _, nid in ipairs(chain) do
			local node = spec.nodes[nid]
			if node and not node.alloc and node.path then spec:AllocNode(node) routed = routed + 1 end
		end
		spec:BuildAllDependsAndPaths()
	end
	put(sockets)
	itemsTab:PopulateSlots()
	build.buildFlag = true
	rebuild()
	spec:BuildAllDependsAndPaths()
	put(cluster)  -- cluster jewel subgraphs exist once their sockets are allocated
	-- sockets inside a large cluster's subgraph reuse tree socket ids: they only exist once
	-- the cluster is back, so place them (and anything in them) on a second pass
	put(sockets)
	put(cluster)
	put(keys)
	spec:AddUndoState()
	rebuild()
	local after = spec:CountAllocNodes()
	notes[#notes + 1] = ("Reset the tree (%d points before, %d now): kept %d ascendancy, %d jewel socket, %d cluster and %d keystone picks with their paths")
		:format(before, after, #asc, #sockets, #cluster, #keys)
	if routed > 0 then notes[#notes + 1] = ("Kept the original %d-node route to %d distance-scaling jewel(s) (Split Personality)"):format(routed, #routes) end
	local missing = {}
	for id, name in pairs(failed) do
		if not (spec.nodes[id] and spec.nodes[id].alloc) then missing[#missing + 1] = name end
	end
	if #missing > 0 then notes[#notes + 1] = "Could not re-allocate: " .. table.concat(missing, ", ") end
end

-- A timeless jewel item with this seed and conqueror (name: "Elegant Hubris", conqueror: "Cadiro")
local function makeTimeless(name, conqueror, seed)
	local e = { name = name, conqueror = conqueror, seed = seed }
	local want = tostring(e.name or ""):lower()
	local src = uniqueByTitle(want)
	if not src or src.baseName ~= "Timeless Jewel" then
		error("Not a timeless jewel: " .. tostring(e.name) .. (gameId() == "poe2" and " (Heroic Tragedy, Undying Hate)"
			or " (Lethal Pride, Brutal Restraint, Glorious Vanity, Elegant Hubris, Militant Faith, Heroic Tragedy)"), 0)
	end
	local raw = src:BuildRaw()
	seed = tonumber(e.seed)
	if not seed then error("equip_timeless needs a numeric seed", 0) end
	local conq = tostring(e.conqueror or ""):lower()
	local out, found, conquerors = {}, false, {}
	for line in raw:gmatch("[^\n]+") do
		local variantLine = line:match("^{variant:[%d,]+}(.*)$")
		local text = variantLine or line
		if text:find("%(%d+%-%d+%)") and (text:find("under ") or text:find("name of ") or text:find("commemorate ")
				or text:find("by ") or text:find("Templar ") or text:find("akhara of ") or text:find("tribute to ")) then
			local who = text:match("under (.+)$") or text:match("name of (.+)$") or text:match("commemorate (.+)$")
				or text:match("akhara of (.+)$") or text:match("by High Templar (.+)$") or text:match("tribute to (.+)$")
				or text:match("by the line of (.+)$") or text:match("by (.+)$")
			if who then conquerors[#conquerors + 1] = who end
			if not found and who and (conq == "" or who:lower():find(conq, 1, true)) then
				local lo, hi = text:match("%((%d+)%-(%d+)%)")
				lo, hi = tonumber(lo), tonumber(hi)
				if seed < lo or seed > hi then error(("Seed %d is outside %d-%d for %s"):format(seed, lo, hi, src.title), 0) end
				out[#out + 1] = (text:gsub("%(%d+%-%d+%)", tostring(seed), 1))
				found = true
			end
		elseif not line:match("^Variant:") and not line:match("^Selected Variant:") and not variantLine then
			out[#out + 1] = line
		end
	end
	if not found then
		error(("No conqueror matching '%s' for %s. Options: %s"):format(tostring(e.conqueror), src.title, table.concat(conquerors, ", ")), 0)
	end
	local item = new("Item"):Item(table.concat(out, "\n"))
	item:BuildModList()
	return item, src.title
end

function EDIT.equip_timeless(e, notes)
	local item = makeTimeless(e.name, e.conqueror, e.seed)
	local seed = tonumber(e.seed)
	local slotName = e.slot
	if not slotName and e.node then
		local node = resolveNode(e.node)
		if not node then error("Passive node not found: " .. tostring(e.node)) end
		slotName = "Jewel " .. node.id
	end
	if not slotName then error("equip_timeless needs a slot ('Jewel <node id>') or node (an allocated jewel socket)") end
	equipParsed(item, slotName, notes, (" (seed %d)"):format(seed))
end

function EDIT.equip_unique(e, notes)
	local want = tostring(e.name):lower()
	local src = uniqueByTitle(want)
	if not src then
		for _, item in pairs(main.uniqueDB.list) do
			if item.title:lower() == want or item.name:lower():find(want, 1, true) == 1 then src = item break end
		end
	end
	if not src then error("Unique not found: " .. tostring(e.name) .. " (see search_uniques)") end
	local item = new("Item"):Item(src:BuildRaw())
	local note = ""
	if e.variant and item.variantList then
		local vi = tonumber(e.variant)
		if not vi then
			for i, v in ipairs(item.variantList) do
				if v:lower():find(tostring(e.variant):lower(), 1, true) then vi = i break end
			end
		end
		if not vi or not item.variantList[vi] then error("Variant not found: " .. tostring(e.variant)) end
		item.variant = vi
		note = " (" .. item.variantList[vi] .. ")"
	end
	item:NormaliseQuality()
	item:BuildModList()
	equipParsed(item, e.slot, notes, note)
end

local function makeRare(e, notes)
	local data = B().data
	local baseName, base = findBase(e.base)
	if not baseName then error("Unknown item base: " .. tostring(e.base) .. " (see search_item_bases)") end
	local ilvl = e.item_level or 86
	local lines = { "Rarity: " .. (e.rarity or "RARE"), e.name or "Crafted Item", baseName }
	local hasAffixes = e.affixes and #e.affixes > 0
	if hasAffixes then
		-- Exact affixes by mod id (from list_item_mods), validated against the pool
		local probe = blankRare(baseName, ilvl)
		local pool = {}
		for _, m in ipairs(modPool(probe, ilvl)) do pool[m.id] = m end
		local limit = probe.affixLimit / 2
		local nP, nS, groups = 0, 0, {}
		lines[#lines + 1] = "Crafted: true"
		for _, a in ipairs(e.affixes) do
			local id = type(a) == "table" and (a.id or a.mod_id) or a
			local roll = type(a) == "table" and a.roll or 0.5
			local m = pool[id]
			if not m then badAffixError(id, baseName, pool) end
			if not m.allowed then error(("Mod %s needs item level %d"):format(id, m.mod.level)) end
			if groups[m.mod.group] then error("Two mods from the same group: " .. tostring(m.mod.group)) end
			groups[m.mod.group] = true
			if m.mod.type == "Prefix" then nP = nP + 1 else nS = nS + 1 end
			lines[#lines + 1] = ("%s: {range:%s}%s"):format(m.mod.type, tostring(roll), id)
		end
		if nP > limit or nS > limit then
			error(("Too many affixes: %d prefixes and %d suffixes (max %d each)"):format(nP, nS, limit))
		end
	end
	lines[#lines + 1] = "Item Level: " .. tostring(ilvl)
	if e.quality then lines[#lines + 1] = "Quality: " .. tostring(e.quality) end
	if e.sockets then lines[#lines + 1] = "Sockets: " .. e.sockets end
	local implicits = e.implicits
	if implicits == nil and base.implicit then
		implicits = {}
		for line in base.implicit:gmatch("[^\n]+") do implicits[#implicits + 1] = itemLib.applyRange(line, 1) end
	end
	lines[#lines + 1] = "Implicits: " .. tostring(#(implicits or {}))
	for _, l in ipairs(implicits or {}) do lines[#lines + 1] = l end
	for _, l in ipairs(e.mods or {}) do lines[#lines + 1] = l end
	for _, l in ipairs(e.crafted or {}) do lines[#lines + 1] = "{crafted}" .. l end
	local item = new("Item"):Item(table.concat(lines, "\n"))
	if not item.base then error("Could not build item from base " .. baseName) end
	if hasAffixes then item:Craft() end

	-- Mod lines PoB can't parse at all
	local unsupported = {}
	for _, ml in ipairs(item.explicitModLines or {}) do
		if ml.extra then unsupported[#unsupported + 1] = ml.line end
	end
	-- Free-text mods: check they can roll on this base, and affix limits
	local warnings = {}
	if e.mods and #e.mods > 0 then
		local matched, unmatched = matchModLines(blankRare(baseName, ilvl), e.mods, ilvl)
		local problems = affixProblems(matched, item.affixLimit > 0 and item.affixLimit / 2 or 3)
		if hasAffixes then
			local probe = blankRare(baseName, ilvl)
			local _, nP, nS = affixProblems(matched, 99)
			local tot = #e.affixes + nP + nS + #unmatched
			if tot > (probe.affixLimit or 6) then problems[#problems + 1] = ("%d explicit mods in total (max %d)"):format(tot, probe.affixLimit or 6) end
		end
		for _, line in ipairs(unmatched) do
			warnings[#warnings + 1] = "not a natural mod for this base/item level: " .. line
		end
		for _, pr in ipairs(problems) do warnings[#warnings + 1] = pr end
		if e.strict and #warnings > 0 then
			error("Item can't exist: " .. table.concat(warnings, "; ") .. ". Use list_item_mods to pick valid mods, or set strict=false.")
		end
	end
	if e.crafted and #e.crafted > 1 then warnings[#warnings + 1] = "only one crafted (bench) mod is allowed" end

	item:NormaliseQuality()
	item:BuildModList()
	if #unsupported > 0 then
		notes[#notes + 1] = "Warning: PoB does not understand these mod lines: " .. table.concat(unsupported, " | ")
	end
	if #warnings > 0 then
		notes[#notes + 1] = "Warning: this item may not be craftable: " .. table.concat(warnings, "; ")
	end
	return item
end

function EDIT.create_rare(e, notes)
	local item = makeRare(e, notes)
	local n = #notes
	equipParsed(item, e.slot, notes)
	-- keep the "Equipped ..." note first, as before
	if n > 0 and #notes == n + 1 then
		table.insert(notes, 1, table.remove(notes))
	end
end

-- Greedy passive allocation ----------------------------------------------------

local function weightedScore(weights, bases, out)
	local score = 0
	for stat, w in pairs(weights) do
		local v = readStat(out, stat)
		local b = bases[stat]
		if v and b then
			if b ~= 0 then
				score = score + w * (v - b) / math.abs(b) * 100
			elseif v > 0 then
				score = score + w * 100
			end
		end
	end
	return score
end

-- Large-neighbourhood search on top of the greedy fill: drop a few low-value branches the
-- optimiser added, refill the freed points with the same targets, keep it if it's better.
local function lnsImprove(p, res, protected)
	local build = B()
	local spec = build.spec
	local weights = res.weights
	local targets = {}
	for k, v in pairs(p.targets or {}) do targets[k] = tonumber(v) end
	for k, row in pairs(res.validity or {}) do targets[k] = row.target end
	local function feasible(out)
		for stat, t in pairs(targets) do
			if (readStat(out, stat) or 0) < t then return false end
		end
		return true
	end
	local base0 = output()
	local bases = {}
	for stat in pairs(weights) do bases[stat] = readStat(base0, stat) end
	local function value(out)
		return weightedScore(weights, bases, out)
	end
	local function allocNeighbours(node, exclude)
		local n = {}
		for _, other in ipairs(node.linked) do
			if other.alloc and not (exclude and exclude[other.id]) then n[#n + 1] = other end
		end
		return n
	end
	local function branchOf(leaf)
		local set, cost, cur = { [leaf.id] = leaf }, 1, leaf
		while true do
			local nb = allocNeighbours(cur, set)
			if #nb ~= 1 then break end
			local nxt = nb[1]
			if protected[nxt.id] or nxt.type == "Notable" or nxt.type == "Keystone" or nxt.type == "Socket"
				or nxt.type == "ClassStart" or nxt.ascendancyName or #allocNeighbours(nxt, set) ~= 2 then break end
			set[nxt.id] = nxt
			cost = cost + 1
			cur = nxt
		end
		return set, cost
	end
	-- progress toward the targets: each target as a share of its minimum, capped just above 1
	local function targetProgress(out)
		local s = 0
		for stat, t in pairs(targets) do
			local v = readStat(out, stat) or 0
			if t > 0 then s = s + math.min(v / t, 1.02) elseif v >= t then s = s + 1 end
		end
		return s
	end
	local function setEffect(node, effectId)
		local eff = spec.tree.masteryEffects[effectId]
		node.sd = eff.sd
		node.allMasteryOptions = false
		spec.tree:ProcessStats(node)
		spec.masterySelections[node.id] = effectId
	end
	-- Re-pick the effects of allocated masteries. A swap costs no points, but the greedy fixes
	-- each effect when it allocates the mastery and never looks again. mode "value": keep a
	-- swap that stays feasible and raises the weighted score. mode "targets": move toward the
	-- targets (after a drop, so the refill needs fewer points for them)
	local function repickMasteries(mode)
		local swaps = 0
		for id, node in pairs(spec.allocNodes) do
			if node.type == "Mastery" and node.masteryEffects and #node.masteryEffects > 1
				and node.overrideType ~= "AlternateMastery" and not protected[id] and id < 65536 then
				local cur = spec.masterySelections[id]
				local out = output()
				local bestA, bestB, bestEff
				if mode == "value" then
					bestA = feasible(out) and value(out) or nil
				else
					bestA, bestB = targetProgress(out), value(out)
				end
				if bestA then
					for _, opt in ipairs(masteryOptions(node)) do
						if opt.available and opt.effectId ~= cur then
							setEffect(node, opt.effectId)
							rebuild()
							local o = output()
							if mode == "value" then
								local v = feasible(o) and value(o) or nil
								if v and v > bestA + 0.05 then bestA, bestEff = v, opt.effectId end
							else
								local a, b = targetProgress(o), value(o)
								if a > bestA + 1e-4 or (math.abs(a - bestA) <= 1e-4 and b > bestB + 0.05) then
									bestA, bestB, bestEff = a, b, opt.effectId
								end
							end
						end
					end
					setEffect(node, bestEff or cur)
					rebuild()
					if bestEff then swaps = swaps + 1 end
				end
			end
		end
		return swaps
	end
	local rounds, kept = p.lns_rounds or 0, {}
	local debugLog = {}
	local deadline = os.clock() + (p.lns_seconds or 120)
	if p.lns_repick ~= false and feasible(output()) then
		local n = repickMasteries("value")
		if n > 0 then kept[#kept + 1] = { round = 0, masterySwaps = n } end
	end
	-- lns_infeasible: also search from a tree that misses a target. Infeasible trees score
	-- far below any feasible one, ranked by how close they get to the targets
	local function score(out)
		if feasible(out) then return value(out) end
		if p.lns_infeasible then return -1e9 + targetProgress(out) * 1e6 end
		return nil
	end
	local current = score(output())
	-- start from the tree as given: with lns_temperature, accepted sideways moves can leave
	-- the search on a worse tree, and it must still end on the best one it saw
	local best, bestState = current or -math.huge, current and spec:CreateUndoState() or nil
	math.randomseed(p.seed or 1)
	local seed = 0
	for round = 1, rounds do
		if os.clock() > deadline or not current then break end
		local calcFunc = build.calcsTab:GetMiscCalculator()
		local branches = {}
		for id, node in pairs(spec.allocNodes) do
			if not protected[id] and not node.ascendancyName and node.type ~= "ClassStart" and id < 65536
				and #allocNeighbours(node) == 1 then
				local set, cost = branchOf(node)
				local rm = {}
				for _, n in pairs(set) do rm[n] = true end
				branches[#branches + 1] = { leaf = node, set = set, cost = cost,
					loss = -value(calcWithRemoval(calcFunc, { removeNodes = rm }, false)) }
			end
		end
		if #branches == 0 then break end
		table.sort(branches, function(a, b) return a.loss < b.loss end)
		-- every third round drops a random set instead of the cheapest: the cheapest branches
		-- are usually the ones holding the targets, and the refill just puts them back
		if (p.lns_drop or "mixed") == "mixed" and round % 3 == 0 then
			for i = #branches, 2, -1 do
				local j = math.random(i)
				branches[i], branches[j] = branches[j], branches[i]
			end
		end
		-- remove k of the cheapest branches, varying which ones each round
		seed = seed + 1
		local k = 1 + (round % math.min(p.lns_max_drop or 5, #branches))
		local pool = math.min(#branches, k + 4)
		local state = spec:CreateUndoState()
		local countBefore = spec:CountAllocNodes()
		local beforeSet = {}
		if p.lns_debug then for id in pairs(spec.allocNodes) do beforeSet[id] = true end end
		local freed, removed = 0, {}
		-- region move (every second round): remove a node with everything that only connects
		-- to the tree through it, 6 to lns_region_max points at once. Leaf drops only reach a
		-- few points, and a tree whose targets and damage compete for the same points can
		-- only get better by moving a whole region elsewhere
		local regionNotables
		if p.lns_region ~= false and round % 2 == 0 then
		-- lns_regions > 1: clear up to that many separate regions at once, so damage given up
		-- in one place can pay for cheaper defence in another within a single move
		local nRegions = math.random(1, math.max(1, p.lns_regions or 1))
		for _ = 1, nRegions do
			local cands = {}
			for id, node in pairs(spec.allocNodes) do
				if not protected[id] and not node.ascendancyName and id < 65536
					and node.type ~= "ClassStart" and node.type ~= "Keystone" and node.type ~= "Socket" then
					local size, okRoot = #node.depends, true
					if size >= 6 and size <= (p.lns_region_max or 24) then
						for _, d in ipairs(node.depends) do
							if protected[d.id] or d.ascendancyName or d.type == "Socket" or d.type == "Keystone"
								or d.type == "ClassStart" or d.id >= 65536 then okRoot = false break end
						end
						if okRoot then cands[#cands + 1] = node end
					end
				end
			end
			if #cands > 0 then
				local root = cands[math.random(#cands)]
				regionNotables = regionNotables or {}
				for _, d in ipairs(root.depends) do
					if d.type == "Notable" then regionNotables[#regionNotables + 1] = d.dn end
					removed[#removed + 1] = d.dn
				end
				spec:DeallocNode(root)
			end
		end
		end
		for i = 1, (regionNotables and 0 or pool) do
			if #removed >= k then break end
			if ((i + seed) % 3 ~= 0) or (pool - i < k - #removed) then
				local b = branches[i]
				if b.leaf.alloc then
					removed[#removed + 1] = b.leaf.dn
					spec:DeallocNode(b.leaf)
					for _, n in pairs(b.set) do if n.alloc then spec:DeallocNode(n) end end
					freed = freed + b.cost
				end
			end
		end
		spec:BuildAllDependsAndPaths()
		rebuild()
		-- count what actually came off: deallocating can take dependent nodes with it
		freed = countBefore - spec:CountAllocNodes()
		if p.lns_repick ~= false then repickMasteries("targets") end
		local q = {}
		for kk, v in pairs(p) do q[kk] = v end
		q.points, q.lns_rounds, q.refine, q.anoint = freed, 0, true, false
		q.max_seconds = math.min(p.max_seconds or 40, 30)
		-- lns_refills > 1: refill the same gap several times, the first greedily and the rest
		-- with pick_noise, and keep the best feasible result. A plain greedy refill rebuilds
		-- the tree that was just dropped; randomised ones can swap a group of notables at once
		local refills = p.lns_refills or 1
		local dropped = spec:CreateUndoState()
		local droppedValue = value(output())
		local ok, v, bestFill
		for r = 1, refills do
			if r > 1 then
				spec:RestoreUndoState(dropped)
				spec:BuildAllDependsAndPaths()
				rebuild()
				-- after a region drop, the second refill on bans the region's notables, so
				-- the points have to grow somewhere else; the third on also adds noise
				if regionNotables and #regionNotables > 0 then
					local av = {}
					for _, n in ipairs(p.avoid or {}) do av[#av + 1] = n end
					for _, n in ipairs(regionNotables) do av[#av + 1] = n end
					q.avoid = av
					q.pick_noise = r > 2 and (p.lns_noise or 0.3) or nil
				else
					q.pick_noise = p.lns_noise or 0.3
				end
			end
			local okR, resR = pcall(autoAllocate, q)
			-- the greedy picks a mastery's effect for the step it is allocated in (and the
			-- target-first re-pick above may have moved one): settle them for damage again,
			-- or a refill of the very same nodes scores lower than the tree it came from
			if okR and p.lns_repick ~= false then repickMasteries("value") end
			local o = output()
			local vR = okR and score(o) or nil
			if p.lns_debug then
				local unmet = {}
				for stat, t in pairs(targets) do
					local x = readStat(o, stat) or 0
					if x < t then unmet[#unmet + 1] = stat .. "=" .. math.floor(x / math.max(t, 1) * 1000) / 1000 end
				end
				debugLog[#debugLog + 1] = { round = round, refill = r, ok = okR, value = value(o), current = current,
					freed = freed, feasible = feasible(o), unmet = unmet, region = regionNotables ~= nil,
					avoidList = q.avoid, regionNotables = regionNotables,
					stages = okR and type(resR) == "table" and resR.stages or nil,
					stopped = okR and type(resR) == "table" and resR.stoppedBecause or tostring(resR),
					added = okR and type(resR) == "table" and resR.allocated and #resR.allocated or nil,
					addedNames = (function() local t = {} if okR and type(resR) == "table" then for _, a in ipairs(resR.allocated or {}) do t[#t + 1] = a.name end end return t end)(),
					removed = removed, droppedValue = droppedValue,
					gone = (function() local t = {} for id in pairs(beforeSet) do local n = spec.nodes[id] if not spec.allocNodes[id] and n and n.type ~= "Normal" then t[#t + 1] = n.dn end end return t end)(),
					new = (function() local t = {} for id, n in pairs(spec.allocNodes) do if not beforeSet[id] and n.type ~= "Normal" then t[#t + 1] = n.dn end end return t end)() }
			end
			if vR and (not v or vR > v) then ok, v, bestFill = true, vR, spec:CreateUndoState() end
			if not ok then ok = okR end
		end
		q.pick_noise, q.avoid = nil, p.avoid
		if refills > 1 and bestFill then
			spec:RestoreUndoState(bestFill)
			spec:BuildAllDependsAndPaths()
			rebuild()
		end
		-- lns_temperature > 0 (in % of the weighted score) also accepts some worse feasible
		-- trees early on, to leave a plateau; the best tree seen is restored at the end
		local temp = (p.lns_temperature or 0) * (1 - round / rounds)
		local sideways = ok and v and temp > 0 and v <= current + 0.05 and math.random() < math.exp((v - current) / temp)
		if ok and v and (v > current + 0.05 or sideways) then
			if v > best + 0.05 then
				kept[#kept + 1] = { round = round, removed = removed, gainPct = math.floor((v - best) * 100 + 0.5) / 100 }
				best = v
				bestState = spec:CreateUndoState()
			end
			current = v
			if p.lns_repick ~= false and feasible(output()) and repickMasteries("value") > 0 then
				current = score(output()) or current
				if current > best + 0.05 then best = current bestState = spec:CreateUndoState() end
			end
		else
			spec:RestoreUndoState(state)
			spec:BuildAllDependsAndPaths()
			rebuild()
		end
	end
	if bestState and current < best then
		spec:RestoreUndoState(bestState)
		spec:BuildAllDependsAndPaths()
		rebuild()
	end
	return kept, debugLog
end

-- Remove the cheapest branches the optimiser added (lowest weighted loss per point) until
-- about `points` points are free; returns the points actually freed
local function dropCheapBranches(points, protected, weights)
	local build = B()
	local spec = build.spec
	local calcFunc, base = build.calcsTab:GetMiscCalculator()
	local bases = {}
	for stat in pairs(weights) do bases[stat] = readStat(base, stat) end
	local function allocNeighbours(node, exclude)
		local n = {}
		for _, other in ipairs(node.linked) do
			if other.alloc and not (exclude and exclude[other.id]) then n[#n + 1] = other end
		end
		return n
	end
	local branches = {}
	for id, node in pairs(spec.allocNodes) do
		if not protected[id] and not node.ascendancyName and node.type ~= "ClassStart" and id < 65536
			and #allocNeighbours(node) == 1 then
			local set, cost, cur = { [node.id] = node }, 1, node
			while true do
				local nb = allocNeighbours(cur, set)
				if #nb ~= 1 then break end
				local nxt = nb[1]
				if protected[nxt.id] or nxt.type == "Notable" or nxt.type == "Keystone" or nxt.type == "Socket"
					or nxt.type == "ClassStart" or nxt.ascendancyName or #allocNeighbours(nxt, set) ~= 2 then break end
				set[nxt.id] = nxt
				cost = cost + 1
				cur = nxt
			end
			local rm = {}
			for _, n in pairs(set) do rm[n] = true end
			local loss = -weightedScore(weights, bases, calcWithRemoval(calcFunc, { removeNodes = rm }, false))
			branches[#branches + 1] = { leaf = node, set = set, perPoint = loss / cost }
		end
	end
	table.sort(branches, function(a, b) return a.perPoint < b.perPoint end)
	local before = spec:CountAllocNodes()
	for _, b in ipairs(branches) do
		if before - spec:CountAllocNodes() >= points then break end
		if b.leaf.alloc then
			spec:DeallocNode(b.leaf)
			for _, n in pairs(b.set) do if n.alloc then spec:DeallocNode(n) end end
		end
	end
	spec:BuildAllDependsAndPaths()
	rebuild()
	return before - spec:CountAllocNodes()
end

-- require: picks the caller wants in the tree whatever the optimiser thinks of them, as node
-- names/ids or {node=..., effect=...} for a mastery. They are allocated before the search,
-- nearest first (so their paths share nodes instead of each taking its own shortest path from
-- the start), paid for out of `points`, and never dropped by the LNS.
local function allocateRequired(p)
	local spec = B().spec
	local pending, ids, notes = {}, {}, {}
	for _, ref in ipairs(p.require or {}) do
		local want = type(ref) == "table" and ref.node or ref
		local node = resolveNode(want)
		if not node then error("require: passive node not found: " .. tostring(want), 0) end
		pending[#pending + 1] = { node = node, effect = type(ref) == "table" and ref.effect or nil }
		ids[#ids + 1] = node.id
	end
	local before = spec:CountAllocNodes()
	-- notables and keystones first, masteries once a notable next to them is in
	table.sort(pending, function(a, b) return (a.node.type == "Mastery" and 1 or 0) < (b.node.type == "Mastery" and 1 or 0) end)
	while #pending > 0 do
		local bi, bc
		for i, r in ipairs(pending) do
			local c = r.node.alloc and 0 or (r.node.path and #r.node.path or math.huge)
			if r.node.type == "Mastery" and c > 0 then c = c + 1000 end
			if not bc or c < bc then bi, bc = i, c end
		end
		local r = table.remove(pending, bi)
		if r.node.type == "Mastery" then
			if r.effect then
				for _, n in ipairs(applyEdits({ { op = "set_mastery", node = r.node.id, effect = r.effect } })) do notes[#notes + 1] = n end
			elseif not r.node.alloc then
				for _, n in ipairs(applyEdits({ { op = "allocate_node", node = r.node.id } })) do notes[#notes + 1] = n end
			end
		elseif not r.node.alloc then
			if not r.node.path then error("require: " .. r.node.dn .. " is not reachable", 0) end
			for _, n in ipairs(applyEdits({ { op = "allocate_node", node = r.node.id } })) do notes[#notes + 1] = n end
		end
	end
	local spent = spec:CountAllocNodes() - before
	if p.points then
		if spent > p.points then
			error(("require: the required picks cost %d points, more than the %d given"):format(spent, p.points), 0)
		end
		p.points = p.points - spent
	end
	return ids, spent, notes
end

local autoAllocateMain
function API.auto_allocate(p)
	-- profile: count PoB recalculations and the time they take during this call
	local calcsTab, had, prof = B().calcsTab, nil, nil
	if p.profile then
		had = rawget(calcsTab, "GetMiscCalculator")
		local orig = calcsTab.GetMiscCalculator
		prof = { calcs = 0, calcSeconds = 0, calculators = 0 }
		local t0 = os.clock()
		rawset(calcsTab, "GetMiscCalculator", function(self, ...)
			prof.calculators = prof.calculators + 1
			local t = os.clock()
			local f, base = orig(self, ...)
			prof.calcSeconds = prof.calcSeconds + (os.clock() - t)
			return function(...)
				local t1 = os.clock()
				local r = f(...)
				prof.calcs = prof.calcs + 1
				prof.calcSeconds = prof.calcSeconds + (os.clock() - t1)
				return r
			end, base
		end)
		prof.t0 = t0
	end
	local ok, res = pcall(autoAllocateMain, p)
	if prof then
		rawset(calcsTab, "GetMiscCalculator", had)
		prof.totalSeconds = os.clock() - prof.t0
		prof.t0 = nil
		prof.msPerCalc = prof.calcs > 0 and math.floor(prof.calcSeconds / prof.calcs * 1e5 + 0.5) / 100 or nil
		prof.calcShare = prof.totalSeconds > 0 and math.floor(prof.calcSeconds / prof.totalSeconds * 1000 + 0.5) / 1000 or nil
		if ok and type(res) == "table" then res.profile = prof end
	end
	if not ok then error(res, 0) end
	return res
end

autoAllocateMain = function(p)
	local requiredIds, requiredSpent, requiredNotes
	if p.require and #p.require > 0 then
		requiredIds, requiredSpent, requiredNotes = allocateRequired(p)
		p.lns_keep = p.lns_keep or {}
		for _, id in ipairs(requiredIds) do p.lns_keep[#p.lns_keep + 1] = id end
	end
	local mainAtStart = B().skillsTab.socketGroupList[B().mainSocketGroup]
	local countAtStart = B().spec:CountAllocNodes()
	local protected = {}
	-- lns_keep: nodes (names or ids) that stay fixed even with lns_from_current
	local keep = {}
	for _, ref in ipairs(p.lns_keep or {}) do
		local n = resolveNode(ref)
		if n then keep[n.id] = true end
	end
	for id, node in pairs(B().spec.allocNodes) do
		if keep[id] then protected[id] = true end
		-- lns_from_current: improve the tree as it is; only the picks reset_tree keeps
		-- (ascendancy, keystones, jewel sockets) are fixed, every other node may be dropped
		if not p.lns_from_current or node.ascendancyName or node.type == "Keystone"
			or node.type == "Socket" or node.type == "ClassStart" or id >= 65536 then
			protected[id] = true
		end
	end
	local ok, res
	if p.target_mode == "slack" and p.targets and next(p.targets) then
		-- slack estimates can be optimistic: retry with a wider margin, then targets-first
		local spec = B().spec
		local start = spec:CreateUndoState()
		local tries = {}
		for _, m in ipairs({ p.slack_margin or 1.25, (p.slack_margin or 1.25) * 2, (p.slack_margin or 1.25) * 4, false }) do
			local q = {}
			for k, v in pairs(p) do q[k] = v end
			if m then q.slack_margin = m else q.target_mode = "first" end
			ok, res = pcall(autoAllocate, q)
			if not ok then break end
			local met = true
			for _, row in pairs(res.targets or {}) do met = met and row.met end
			for _, row in pairs(res.validity or {}) do met = met and row.met end
			tries[#tries + 1] = { margin = m or "targets-first", targetsMet = met }
			if met or m == false then break end
			spec:RestoreUndoState(start)
			spec:BuildAllDependsAndPaths()
			rebuild()
		end
		if ok then res.slackTries = tries end
	elseif p.target_mode == "repair" and p.targets and next(p.targets) then
		-- damage first with the whole budget, then trade the cheapest damage branches for
		-- the targets until every target is met
		local spec = B().spec
		local start = spec:CreateUndoState()
		local q = {}
		for k, v in pairs(p) do q[k] = v end
		q.targets, q.target_mode, q.anoint = {}, "first", false
		ok, res = pcall(autoAllocate, q)
		local function feasible()
			local out = output()
			for stat, t in pairs(p.targets) do if (readStat(out, stat) or 0) < tonumber(t) then return false end end
			for stat, row in pairs(res.validity or {}) do if (readStat(out, stat) or 0) < row.target then return false end end
			return true
		end
		local rounds, budget = 0, p.points or 0
		local step = math.max(3, math.floor(budget * 0.1))
		while ok and not feasible() and rounds < (p.repair_rounds or 15) do
			rounds = rounds + 1
			local freed = dropCheapBranches(step, protected, res.weights)
			if freed <= 0 then break end
			local r = {}
			for k, v in pairs(p) do r[k] = v end
			r.points, r.target_mode, r.lns_rounds, r.anoint = freed, "first", 0, false
			r.max_seconds = math.min(p.max_seconds or 40, 40)
			pcall(autoAllocate, r)
		end
		if ok and not feasible() then
			-- could not repair: fall back to targets-first from the start
			spec:RestoreUndoState(start)
			spec:BuildAllDependsAndPaths()
			rebuild()
			local r = {}
			for k, v in pairs(p) do r[k] = v end
			r.target_mode = "first"
			ok, res = pcall(autoAllocate, r)
			if ok then res.repair = { rounds = rounds, fellBack = true } end
		elseif ok then
			res.repair = { rounds = rounds }
		end
		if ok then
			-- report the final state against the real targets
			local out = output()
			res.targets = {}
			for stat, t in pairs(p.targets) do
				local v = readStat(out, stat) or 0
				res.targets[stat] = { target = tonumber(t), value = num(v), met = v >= tonumber(t) }
			end
			for stat, row in pairs(res.validity or {}) do
				local v = readStat(out, stat) or 0
				row.value, row.met = num(v), v >= row.target
			end
		end
	else
		ok, res = pcall(autoAllocate, p)
	end
	if ok and (p.lns_rounds or 0) > 0 then
		local ok2, kept, debugLog = pcall(lnsImprove, p, res, protected)
		-- spend anything a round left over
		local left = (p.points or 0) - (B().spec:CountAllocNodes() - countAtStart)
		if ok2 and p.points and left > 0 then
			local q = {}
			for k, v in pairs(p) do q[k] = v end
			q.points, q.lns_rounds, q.anoint = left, 0, false
			q.max_seconds = math.min(p.max_seconds or 40, 60)
			pcall(autoAllocate, q)
		end
		if not ok2 then res.lnsError = tostring(kept) end
		if p.lns_debug then res.lnsDebug = debugLog end
		if ok2 then
			res.lns = kept
			local after = {}
			for stat in pairs(res.weights) do after[stat] = readStat(output(), stat) end
			for stat, row in pairs(res.targets or {}) do
				local v = readStat(output(), stat) or 0
				row.value, row.met = num(v), v >= row.target
				after[stat] = num(v)
			end
			for stat, row in pairs(res.validity or {}) do
				local v = readStat(output(), stat) or 0
				row.value, row.met = num(v), v >= row.target
			end
			res.stats = after
			res.pointsSpent = B().spec:CountAllocNodes() - (res.pointsSpentBase or 0)
		else
			res.lnsError = tostring(kept)
		end
		B().spec:AddUndoState()
	end
	for _, node in pairs(B().spec.allocNodes) do keepRunegraft(node) end
	keepMainGroup(mainAtStart)
	if not ok then error(res, 0) end
	if requiredIds then
		res.required = { points = requiredSpent, notes = requiredNotes }
	end
	return res
end

function autoAllocate(p)
	local build = B()
	local spec = build.spec
	-- Nodes an Intuitive Leap-like jewel (Impossible Escape, Thread of Hope) covers are
	-- allocated on their own, without the path PoB still reports for them
	local function P(node)
		if not node.path then return nil end
		if node.intuitiveLeapLikesAffecting and #node.intuitiveLeapLikesAffecting > 0 then return { node } end
		return node.path
	end
	-- Jewels like Unnatural Instinct reward leaving small passives in their radius unallocated,
	-- but PoB's shortest path may run straight through them. For those, a second route that
	-- avoids the radius is computed and the better of the two is used.
	local function radiusAvoidSet()
		local avoidSet, any = {}, false
		for id, node in pairs(spec.allocNodes) do
			if node.type == "Socket" then
				local slot = build.itemsTab.slots["Jewel " .. id]
				local item = slot and build.itemsTab.items[slot.selItemId]
				local wantsUnalloc = false
				if item then
					for _, ml in ipairs(item.explicitModLines or {}) do
						if (ml.line or ""):find("Unallocated") then wantsUnalloc = true break end
					end
				end
				local radius = wantsUnalloc and item.jewelRadiusIndex and node.nodesInRadius and node.nodesInRadius[item.jewelRadiusIndex]
				if radius then
					for nid, n in pairs(radius) do
						if n.type == "Normal" and not n.alloc then avoidSet[nid] = true any = true end
					end
				end
			end
		end
		return any and avoidSet or nil
	end
	local function altPaths(avoidSet)
		-- Dijkstra from the allocated tree; a small passive in an avoided radius costs 1.5
		local dist, prev, buckets = {}, {}, {}
		local function push(n, d) buckets[d] = buckets[d] or {} table.insert(buckets[d], n) end
		for _, n in pairs(spec.allocNodes) do
			if not (n.intuitiveLeapLikesAffecting and #n.intuitiveLeapLikesAffecting > 0 and not n.connectedToStart) then
				dist[n.id] = 0 push(n, 0)
			end
		end
		local maxD = ((p.max_path_cost or 6) + 2) * 2
		for d = 0, maxD do
			local list = buckets[d]
			local i = 1
			while list and i <= #list do
				local node = list[i]; i = i + 1
				if dist[node.id] == d then
					for _, other in ipairs(node.linked) do
						if not other.alloc and node.type ~= "Mastery" and other.type ~= "ClassStart" and other.type ~= "AscendClassStart"
							and not other.ascendancyName and not node.ascendancyName then
							local nd = d + (avoidSet[other.id] and 3 or 2)
							if nd <= maxD and (dist[other.id] == nil or nd < dist[other.id]) then
								dist[other.id] = nd prev[other.id] = node push(other, nd)
							end
						end
					end
				end
			end
		end
		return function(node)
			if not dist[node.id] or node.alloc then return nil end
			local path, cur = {}, node
			while cur and not cur.alloc do path[#path + 1] = cur cur = prev[cur.id] end
			return path
		end
	end
	local itemsTab = build.itemsTab
	local weights = p.weights
	if not weights or next(weights) == nil then weights = { [defaultMetric()] = 1, TotalEHP = 0.5 } end
	local budget = p.points or (pointBudget() - pointsUsed(spec))
	local maxCost = p.max_path_cost or 6
	local shortlist = p.shortlist or 12
	local deadline = os.clock() + (p.max_seconds or 40)
	local chosen, spent, stopReason = {}, 0, nil
	local startAlloc, startCount = {}, spec:CountAllocNodes()
	for id in pairs(spec.allocNodes) do startAlloc[id] = true end
	local includeKeystones = p.include_keystones
	-- small passives are often the cheapest way to reach life/defense targets
	local includeSmall = p.include_small
	if includeSmall == nil then includeSmall = p.targets ~= nil and next(p.targets) ~= nil end
	local granted = {}
	local avoid = {}
	for _, n in ipairs(p.avoid or {}) do avoid[tostring(n):lower()] = true end
	-- a candidate's path may cross an avoided notable, which would allocate it anyway
	local function pathAvoided(path)
		if not p.avoid then return false end
		for _, n in ipairs(path) do
			if n.type == "Notable" and not n.alloc and avoid[(n.dn or ""):lower()] then return true end
		end
		return false
	end
	-- Minimum targets, e.g. { PhysicalMaximumHitTaken = 10000 }: met first, then kept
	local targets = {}
	for stat, v in pairs(p.targets or {}) do targets[stat] = tonumber(v) end
	-- Keep the build usable: reservations must fit and attribute requirements must be met
	local validity = {}
	if p.keep_valid ~= false then
		local out0 = output()
		for _, attr in ipairs({ "Str", "Dex", "Int" }) do
			local req = tonumber(out0["Req" .. attr])
			if req and req > 0 and targets[attr] == nil then targets[attr] = req validity[attr] = true end
		end
		for _, pool in ipairs({ "Mana", "Life" }) do
			local key = pool .. "Unreserved"
			if tonumber(out0[key]) and (out0[pool .. "Reserved"] or 0) > 0 and targets[key] == nil then
				targets[key] = 0 validity[key] = true
			end
		end
	end
	local targetsGivenUp = false
	-- Jewels to place in sockets the optimiser opens (create_rare specs), and masteries
	local jewelItems, nextJewel = {}, 1
	for _, js in ipairs(p.jewels or {}) do
		local tmp = {}
		jewelItems[#jewelItems + 1] = makeRare(js, tmp)
	end
	local useMasteries = p.masteries ~= false
	local function withMastery(node, effectId, fn)
		local saved, savedAll = node.sd, node.allMasteryOptions
		node.sd = spec.tree.masteryEffects[effectId].sd
		node.allMasteryOptions = false
		spec.tree:ProcessStats(node)
		local ok, a, b = pcall(fn)
		node.sd, node.allMasteryOptions = saved, savedAll
		spec.tree:ProcessStats(node)
		if not ok then error(a, 0) end
		return a, b
	end

	-- Validate stats up front
	do
		local _, base = build.calcsTab:GetMiscCalculator()
		for _, tbl in ipairs({ weights, targets }) do
			for stat in pairs(tbl) do
				if readStat(base, stat) == nil then
					error(("Unknown or non-numeric stat '%s'"):format(stat), 0)
				end
			end
		end
	end

	-- Score while some target is unmet: progress toward the unmet targets (each one as a
	-- share of its remaining gap), with the weighted stats only as a tie-break. Once all
	-- targets are met: the weighted stats, and a candidate that breaks a target is rejected.
	local function unmetTargets(out)
		local list = {}
		for stat, t in pairs(targets) do
			local v = readStat(out, stat) or 0
			if v < t then list[stat] = v end
		end
		return list
	end
	-- target_mode "slack": spend on the weighted stats while the points left exceed what the
	-- targets still need (estimated from the best target progress per point seen last step)
	local slackMode, bestTargetRate = false, nil
	local useSlack = p.target_mode == "slack"
	local function scoreOut(bases, baseUnmet, out)
		local ws = weightedScore(weights, bases, out)
		if not targetsGivenUp and next(baseUnmet) then
			local ts = 0
			for stat, bv in pairs(baseUnmet) do
				local t = targets[stat]
				local v = math.min(readStat(out, stat) or 0, t)
				ts = ts + (v - bv) / (t - bv) * 100
			end
			if slackMode then
				-- enough spare points to still reach the targets later: chase the weighted
				-- stats now, but never with a node that moves the targets backwards
				if ts < -1e-9 then return -math.huge, ts end
				return ws + ts * 1e-3, ts
			end
			if p.target_weight then
				-- blended: damage and progress toward the targets both count
				return ws + p.target_weight * ts, ts + (ws > 0 and 1e-6 or 0)
			end
			return ts * 1000 + ws * 0.01, ts
		end
		for stat, t in pairs(targets) do
			if (bases[stat] or 0) >= t and (readStat(out, stat) or 0) < t then return -math.huge end
		end
		return ws
	end

	local fast = p.fast ~= false
	local refreshEvery = p.refresh_every or 4
	local step, stale, targetsChanged = 0, {}, false
	local lastUnmetCount
	local grace = false
	while spent < budget do
		if os.clock() > deadline then
			if not grace and p.finish ~= false then
				-- out of time with points left: finish quickly on the estimates already made
				-- (no full refreshes, short exact shortlist) rather than leave points unspent
				grace = true
				deadline = os.clock() + math.max(10, (p.max_seconds or 40) * 0.25)
				shortlist = math.min(shortlist, 4)
				refreshEvery = math.huge
			else
				stopReason = "time limit reached; progress is kept, call auto_allocate again to continue"
				break
			end
		end
		local calcFunc, base = build.calcsTab:GetMiscCalculator()
		granted = build.calcsTab.mainEnv.grantedPassives or {}
		local bases = {}
		for stat in pairs(weights) do bases[stat] = readStat(base, stat) end
		for stat in pairs(targets) do bases[stat] = readStat(base, stat) end
		local baseUnmet = unmetTargets(base)
		local unmetCount = 0
		for _ in pairs(baseUnmet) do unmetCount = unmetCount + 1 end
		targetsChanged = lastUnmetCount ~= nil and unmetCount ~= lastUnmetCount
		lastUnmetCount = unmetCount
		local remaining = budget - spent
		if useSlack and unmetCount > 0 and not targetsGivenUp then
			-- ts sums the share (in %) of each unmet target's gap a node closes
			local needed = bestTargetRate and bestTargetRate > 0 and (100 * unmetCount / bestTargetRate) or math.huge
			local want = remaining > needed * (p.slack_margin or 1.25) + 1
			if want ~= slackMode then slackMode = want targetsChanged = true end
		elseif slackMode then
			slackMode = false targetsChanged = true
		end
		local useFull = weights.FullDPS ~= nil

		-- Pass 1: node on its own (cached by identical mods), normalised by path cost.
		-- Between full refreshes, estimates from earlier steps are reused (pass 2 is exact).
		step = step + 1
		local refresh = (not fast and not grace) or (refreshEvery ~= math.huge and step % refreshEvery == 1) or (targetsChanged and not grace)
		if refresh then stale = {} end
		local cands, cache = {}, {}
		local stepRate
		for _, node in pairs(spec.nodes) do
			if not node.alloc and P(node) and #P(node) > 0 and #P(node) <= math.min(maxCost, remaining)
				and node.dn and node.modKey ~= "" and not granted[node.id] and not node.ascendancyName
				and (node.type == "Notable" or (p.include_keystones and node.type == "Keystone")
					-- a runegraft sits on a mastery node but is one fixed modifier
					or (node.type == "Mastery" and node.overrideType == "AlternateMastery")
					or (includeSmall and node.type == "Normal"))
				and not avoid[node.dn:lower()] and not pathAvoided(P(node)) then
				local key = node.modKey
				if cache[key] == nil then
					if stale[key] ~= nil then
						cache[key] = stale[key]
					else
						local sc, ts = scoreOut(bases, baseUnmet, calcFunc({ addNodes = { [node] = true } }, useFull))
						cache[key] = sc
						stale[key] = sc
						if ts then stale["ts" .. key] = ts end
					end
				end
				local ts = stale["ts" .. key]
				if useSlack and ts and (not stepRate or ts / #P(node) > stepRate) then stepRate = ts / #P(node) end
				cands[#cands + 1] = { node = node, est = cache[key] / #P(node) }
			end
		end
		if useMasteries and remaining >= 1 then
			for _, node in pairs(spec.nodes) do
				if node.type == "Mastery" and node.overrideType ~= "AlternateMastery" and not node.alloc and P(node) and #P(node) >= 1
					and #P(node) <= math.min(p.mastery_reach or 6, maxCost, remaining)
					and node.masteryEffects and #node.masteryEffects > 0 and not avoid[(node.dn or ""):lower()]
					and not pathAvoided(P(node)) then
					-- a mastery further away is scored with the path that reaches it
					local set = {}
					for _, pn in ipairs(P(node)) do set[pn] = true end
					for _, opt in ipairs(masteryOptions(node)) do
						if opt.available then
							local mkey = "m" .. node.id .. ":" .. opt.effectId .. ":" .. #P(node)
							local sc = stale[mkey]
							if sc == nil then
								sc = withMastery(node, opt.effectId, function()
									return scoreOut(bases, baseUnmet, calcFunc({ addNodes = set }, useFull))
								end)
								sc = sc / #P(node)
								stale[mkey] = sc
							end
							cands[#cands + 1] = { node = node, est = sc, mastery = opt.effectId, text = opt.text }
						end
					end
				end
			end
		end
		-- Whole clusters: the unallocated notables of one tree group taken together, so
		-- notables that are weak alone but strong together (crit chance + multi) get seen
		if p.bundles ~= false then
			local groups = {}
			for _, node in pairs(spec.nodes) do
				if node.type == "Notable" and not node.alloc and node.group and P(node) and #P(node) > 0
					and not node.ascendancyName and not node.isProxy and not avoid[(node.dn or ""):lower()]
					and not pathAvoided(P(node)) then
					groups[node.group] = groups[node.group] or {}
					table.insert(groups[node.group], node)
				end
			end
			for _, members in pairs(groups) do
				if #members >= 2 then
					local set, cost = {}, 0
					for _, m in ipairs(members) do
						for _, pn in ipairs(P(m)) do
							if not set[pn] then set[pn] = true cost = cost + 1 end
						end
					end
					if cost <= math.min(remaining, maxCost * 2) then
						local sc = scoreOut(bases, baseUnmet, calcFunc({ addNodes = set }, useFull))
						cands[#cands + 1] = { node = members[1], members = members, bundleSet = set,
							bundleCost = cost, est = sc / cost }
					end
				end
			end
		end
		local jewel = jewelItems[nextJewel]
		if jewel then
			for _, node in pairs(spec.nodes) do
				if node.type == "Socket" and not node.alloc and not node.ascendancyName and not node.isProxy and P(node) and #P(node) > 0
					and #P(node) <= math.min(maxCost, remaining) and itemsTab.slots["Jewel " .. node.id] then
					local set = {}
					for _, pn in ipairs(P(node)) do set[pn] = true end
					local sc = scoreOut(bases, baseUnmet, calcFunc({ addNodes = set,
						repSlotName = "Jewel " .. node.id, repItem = jewel }, useFull))
					cands[#cands + 1] = { node = node, est = sc / #P(node), jewel = true, exact = sc / #P(node) }
				end
			end
		end
		if #cands == 0 then stopReason = "no reachable candidates within budget" break end
		if useSlack and next(baseUnmet) then bestTargetRate = stepRate end
		table.sort(cands, function(a, b) return a.est > b.est end)

		-- Pass 2: exact value of the whole path for the shortlist
		local best, bestScore, bestTarget, bestCand
		local scored = {}
		local avoidSet = p.reroute ~= false and radiusAvoidSet() or nil
		local altOf = avoidSet and altPaths(avoidSet) or nil
		for i = 1, math.min(shortlist, #cands) do
			local c = cands[i]
			local node = c.node
			local sc, ts
			if c.members then
				sc, ts = scoreOut(bases, baseUnmet, calcFunc({ addNodes = c.bundleSet }, useFull))
				sc = sc / c.bundleCost
			elseif c.mastery then
				local set = {}
				for _, pn in ipairs(P(node)) do set[pn] = true end
				sc, ts = withMastery(node, c.mastery, function()
					return scoreOut(bases, baseUnmet, calcFunc({ addNodes = set }, useFull))
				end)
				sc = sc / #P(node)
			else
				local set = {}
				for _, pn in ipairs(P(node)) do set[pn] = true end
				local override = { addNodes = set }
				if c.jewel then override.repSlotName, override.repItem = "Jewel " .. node.id, jewel end
				sc, ts = scoreOut(bases, baseUnmet, calcFunc(override, useFull))
				sc = sc / #P(node)
				c.usePath = nil
				local alt = altOf and P(node) == node.path and altOf(node)
				if alt and #alt > 0 and #alt <= math.min(maxCost, remaining) then
					local differs = #alt ~= #node.path
					local aset = {}
					for _, pn in ipairs(alt) do aset[pn] = true if not set[pn] then differs = true end end
					if differs then
						local o2 = { addNodes = aset }
						if c.jewel then o2.repSlotName, o2.repItem = "Jewel " .. node.id, jewel end
						local sc2, ts2 = scoreOut(bases, baseUnmet, calcFunc(o2, useFull))
						sc2 = sc2 / #alt
						if sc2 > sc then sc, ts, c.usePath = sc2, ts2, alt end
					end
				end
			end
			if not bestScore or sc > bestScore then best, bestScore, bestTarget, bestCand = node, sc, ts, c end
			if p.pick_noise then scored[#scored + 1] = { node, sc, ts, c } end
		end
		-- pick_noise (0-1): choose at random among the candidates scoring within that share
		-- of the best, so LNS refills explore other near-best trees instead of the same one
		if p.pick_noise and bestScore and bestScore > 0 and #scored > 1 then
			local rcl = {}
			for _, e in ipairs(scored) do
				if e[2] > 0 and e[2] >= bestScore * (1 - p.pick_noise) then rcl[#rcl + 1] = e end
			end
			local e = rcl[math.random(#rcl)]
			best, bestScore, bestTarget, bestCand = e[1], e[2], e[3], e[4]
		end
		if not targetsGivenUp and not slackMode and next(baseUnmet) and (not best or (bestTarget or 0) <= 0) then
			-- Nothing on the tree moves the unmet targets: carry on with the weights only
			targetsGivenUp = true
			stale = {}
			goto continue
		end
		if not best or bestScore <= 0 then stopReason = "no remaining node improves the weighted stats" break end

		local cost = bestCand.members and bestCand.bundleCost or (bestCand.usePath and #bestCand.usePath) or #P(best)
		local extra
		if bestCand.members then
			local names = {}
			for _, m in ipairs(bestCand.members) do
				if not m.alloc and m.path then spec:AllocNode(m) end
				names[#names + 1] = m.dn
			end
			spec:BuildAllDependsAndPaths()
			extra = "cluster: " .. table.concat(names, ", ")
		elseif bestCand.mastery then
			EDIT.set_mastery({ node = best.id, effect = bestCand.mastery }, {})
			extra = bestCand.text
		else
			spec:AllocNode(best, bestCand.usePath)
			if bestCand.usePath then spec:BuildAllDependsAndPaths() end
			keepRunegraft(best)
			if bestCand.jewel then
				rebuild()
				equipParsed(jewel, "Jewel " .. best.id, {})
				extra = "socketed " .. (jewel.name or "jewel")
				nextJewel = nextJewel + 1
			end
		end
		spent = spec:CountAllocNodes() - startCount
		rebuild()
		local drawback
		if bestCand.mastery and extra then
			local t = extra:lower()
			if t:find("lose ") or t:find("less ") or t:find("reduced ") or t:find("cannot ") or t:find("take ") then
				drawback = "Check this mastery: it has a drawback PoB may not model (costs, losses on use)"
			end
		end
		chosen[#chosen + 1] = { name = best.dn, type = best.type, cost = cost, effect = extra, check = drawback,
			forTargets = (not targetsGivenUp and not slackMode and next(baseUnmet) ~= nil) or nil,
			scorePerPoint = math.floor(bestScore * 100 + 0.5) / 100 }
		::continue::
	end
	spec:AddUndoState()

	-- Refinement: swap the least valuable branch the optimiser added for a better one elsewhere,
	-- keeping every target met. Greedy filling can't undo early choices; this can.
	local swaps = {}
	if p.refine ~= false and #chosen > 0 then
		local protected = {}
		for id in pairs(startAlloc) do protected[id] = true end
		local function allocNeighbours(node, exclude)
			local n = {}
			for _, other in ipairs(node.linked) do
				if other.alloc and not (exclude and exclude[other.id]) then n[#n + 1] = other end
			end
			return n
		end
		-- A leaf the optimiser added, plus the chain of path nodes only it needed
		local function branchOf(leaf)
			local set, cost = { [leaf.id] = leaf }, 1
			local cur = leaf
			while true do
				local nb = allocNeighbours(cur, set)
				if #nb ~= 1 then break end
				local nxt = nb[1]
				if protected[nxt.id] or nxt.type == "Notable" or nxt.type == "Keystone" or nxt.type == "Socket"
					or nxt.type == "ClassStart" or nxt.ascendancyName then break end
				local onward = allocNeighbours(nxt, set)
				if #onward ~= 2 then break end  -- a junction: other branches still need it
				set[nxt.id] = nxt
				cost = cost + 1
				cur = nxt
			end
			return set, cost
		end
		local floors = {}
		local function meetsTargets(out)
			for stat, t in pairs(floors) do
				if (readStat(out, stat) or 0) < t then return false end
			end
			return true
		end
		local refineDeadline = os.clock() + (p.refine_seconds or math.max(10, (p.max_seconds or 40) * 0.5))
		local tabu, tabuCount = {}, 0
		for _ = 1, p.max_swaps or 30 do
			if os.clock() > refineDeadline then break end
			local calcFunc2, base2 = build.calcsTab:GetMiscCalculator()
			calcFunc = calcFunc2
			local bases2 = {}
			for stat in pairs(weights) do bases2[stat] = readStat(base2, stat) end
			-- a swap may not push any target stat below its target, or below where it is now if unmet
			for stat, t in pairs(targets) do
				local v = readStat(base2, stat) or 0
				floors[stat] = math.min(t, v)
			end
			-- Removable branches, cheapest loss first
			local removals = {}
			for id, node in pairs(spec.allocNodes) do
				if not protected[id] and not node.ascendancyName and node.type ~= "ClassStart"
					and #allocNeighbours(node) == 1 and id < 65536 then
					local set, cost = branchOf(node)
					local rm = {}
					for _, n in pairs(set) do rm[n] = true end
					local out = calcWithRemoval(calcFunc, { removeNodes = rm }, useFull)
					local loss = -weightedScore(weights, bases2, out)
					removals[#removals + 1] = { leaf = node, set = set, cost = cost, loss = loss, ok = meetsTargets(out) }
				end
			end
			table.sort(removals, function(a, b) return a.loss < b.loss end)
			-- Candidate additions (notables, keystones excluded unless allowed)
			local adds = {}
			for _, node in pairs(spec.nodes) do
				if not node.alloc and node.path and #node.path > 0 and #node.path <= maxCost and not tabu[node.id]
					and (node.type == "Notable" or (includeKeystones and node.type == "Keystone"))
					and not node.ascendancyName and not node.isProxy and not avoid[(node.dn or ""):lower()]
					and not pathAvoided(P(node)) then
					adds[#adds + 1] = node
				end
			end
			-- Value of each addition on its own; keep the most valuable (not per point)
			local scored = {}
			for _, node in ipairs(adds) do
				local addSet = {}
				for _, pn in ipairs(node.path) do addSet[pn] = true end
				local g = weightedScore(weights, bases2, calcFunc({ addNodes = addSet }, useFull))
				if g > 0 then scored[#scored + 1] = { node = node, gain = g } end
			end
			table.sort(scored, function(x, y) return x.gain > y.gain end)
			local best
			for ai = 1, math.min(p.refine_candidates or 15, #scored) do
				local node = scored[ai].node
				local need = #node.path
				local onPath = {}
				for _, pn in ipairs(node.path) do onPath[pn.id] = true end
				-- Free enough points from the cheapest branches that don't touch this path
				local union, freed, leaves = {}, 0, {}
				for _, r in ipairs(removals) do
					if freed >= need then break end
					local clash = false
					for id in pairs(r.set) do if onPath[id] or union[id] then clash = true break end end
					if not clash then
						for id, n in pairs(r.set) do union[id] = n end
						freed = freed + r.cost
						leaves[#leaves + 1] = r
					end
				end
				if freed >= need then
					local addSet = {}
					for _, pn in ipairs(node.path) do addSet[pn] = true end
					local rm = {}
					for _, n in pairs(union) do rm[n] = true end
					local out = calcWithRemoval(calcFunc, { removeNodes = rm, addNodes = addSet }, useFull)
					if meetsTargets(out) then
						local gain = weightedScore(weights, bases2, out)
						if gain > 0.05 and (not best or gain > best.gain) then
							best = { leaves = leaves, union = union, freed = freed, add = node, gain = gain, cost = need }
						end
					end
				end
				if os.clock() > refineDeadline then break end
			end
			if not best then break end
			-- Apply: remove the branches from their leaves inwards, then take the new node.
			-- Deallocating can take dependent nodes with it, so verify the real result and
			-- revert unless it still meets every target, fits the budget and is better.
			local state = spec:CreateUndoState()
			local removedNames = {}
			for _, r in ipairs(best.leaves) do
				removedNames[#removedNames + 1] = r.leaf.dn
				if r.leaf.alloc then spec:DeallocNode(r.leaf) end
				for _, n in pairs(r.set) do if n.alloc then spec:DeallocNode(n) end end
			end
			spec:BuildAllDependsAndPaths()
			if best.add.path then spec:AllocNode(best.add) end
			rebuild()
			local realOut = output()
			local realGain = weightedScore(weights, bases2, realOut)
			local within = spec:CountAllocNodes() - startCount <= budget
			if meetsTargets(realOut) and within and realGain > 0.05 then
				swaps[#swaps + 1] = { removed = removedNames, freed = best.freed, added = best.add.dn,
					cost = best.cost, gainPct = math.floor(realGain * 100 + 0.5) / 100 }
			else
				spec:RestoreUndoState(state)
				spec:BuildAllDependsAndPaths()
				rebuild()
				tabu[best.add.id] = true
				if #swaps == 0 and next(tabu) and tabuCount >= 5 then break end
				tabuCount = tabuCount + 1
				if tabuCount > 8 then break end
			end
		end
		spent = spec:CountAllocNodes() - startCount
	end

	local anointNote
	if p.anoint then
		-- Problems an anoint must not introduce: running out of mana/life for reservations or costs
		local function resourceProblems()
			local n = 0
			local ok, w = pcall(API.warnings, {})
			for _, x in ipairs(ok and w.warnings or {}) do
				local m = x.message or ""
				if x.kind == "reservation" or m:find("enough Mana", 1, true) or m:find("enough Life", 1, true) then n = n + 1 end
			end
			return n
		end
		local before = resourceProblems()
		local amulet = itemsTab.slots.Amulet
		local amuletItem = amulet and amulet.selItemId ~= 0 and itemsTab.items[amulet.selItemId]
		local originalRaw = amuletItem and amuletItem:BuildRaw()
		local ok, r = pcall(API.rank_anoints, { weights = weights, limit = 8 })
		anointNote = ok and "No anoint improves the weighted stats without breaking mana/reservation"
			or ("Anoint ranking failed: " .. tostring(r))
		for _, cand in ipairs(ok and r.results or {}) do
			if (cand.score or 0) <= 0 then break end
			local ok2 = pcall(EDIT.anoint, { node = cand.name }, {})
			rebuild()
			if ok2 and resourceProblems() <= before then
				anointNote = "Anointed " .. cand.name
				break
			end
			if originalRaw then  -- put the amulet back as it was and try the next one
				local orig = new("Item"):Item(originalRaw)
				orig:BuildModList()
				equipParsed(orig, "Amulet", {})
				rebuild()
			end
		end
	end

	local after = {}
	for stat in pairs(weights) do after[stat] = readStat(output(), stat) end
	local res = { weights = weights, pointsBudget = budget, pointsSpent = spent, anoint = anointNote,
		pointsSpentBase = startCount,
		swaps = #swaps > 0 and swaps or nil,
		jewelsPlaced = (#jewelItems > 0) and (nextJewel - 1) or nil,
		allocated = chosen, stoppedBecause = stopReason or "budget used", stats = after, info = info() }
	if next(targets) then
		local status, valid = {}, {}
		for stat, t in pairs(targets) do
			local v = readStat(output(), stat) or 0
			local row = { target = t, value = num(v), met = v >= t }
			if validity[stat] then valid[stat] = row else status[stat] = row after[stat] = num(v) end
		end
		res.targets = next(status) and status or nil
		res.validity = next(valid) and valid or nil
		local anyUnmet = false
		for _, st in pairs(status) do if not st.met then anyUnmet = true end end
		for _, st in pairs(valid) do if not st.met then anyUnmet = true end end
		if targetsGivenUp then
			res.targetNote = "No passive node within reach of the remaining points moves the unmet targets, so those points went to the weights. "
				.. "Close the gap with gear, gems, flasks or config (or a larger max_path_cost)."
		elseif anyUnmet then
			res.targetNote = "The point budget ran out before every target was met. Close the gap with gear, gems, flasks or config, or free points elsewhere."
		end
	end
	return res
end

-------------------------------------------------------------------------------
-- Tree routing: condensed map, route alternatives, exact path allocation
-------------------------------------------------------------------------------

-- Same traversal rules as PoB's own pathing (PassiveSpec:BuildAllDependsAndPaths):
-- no passing through class starts, no continuing out of a mastery, no crossing
-- between the main tree and an ascendancy.
local function canStep(from, to, fromDist)
	return from.type ~= "Mastery"
		and to.type ~= "ClassStart" and to.type ~= "AscendClassStart"
		and (from.ascendancyName == to.ascendancyName or ((fromDist or 1) == 0 and not to.ascendancyName))
end

local KEY_TYPES = { Notable = true, Keystone = true, Socket = true, ClassStart = true }

local function isMainTree(node)
	-- Includes passives added by socketed cluster jewels; excludes the placeholder
	-- "proxy" nodes PoB keeps for empty cluster sockets
	return not node.ascendancyName and not node.isProxy
end

-- "+10 to Strength", "+10 to Strength" -> "2x +10 to Strength"
local function summariseStats(nodes)
	local counts, order = {}, {}
	for _, n in ipairs(nodes) do
		for _, line in ipairs(n.sd or {}) do
			if not counts[line] then order[#order + 1] = line counts[line] = 0 end
			counts[line] = counts[line] + 1
		end
	end
	local out = {}
	for _, line in ipairs(order) do
		out[#out + 1] = counts[line] > 1 and (counts[line] .. "x " .. line) or line
	end
	return out
end

local function adjacentMastery(node)
	for _, l in ipairs(node.linked or {}) do
		if l.type == "Mastery" then return l end
	end
end

-- Unit-cost BFS distance (in passive points) from a set of start nodes, main tree only
local function bfsDistances(starts, maxDist)
	local dist, queue, head = {}, {}, 1
	for _, n in ipairs(starts) do dist[n.id] = 0 queue[#queue + 1] = n end
	while head <= #queue do
		local n = queue[head]; head = head + 1
		local d = dist[n.id]
		if d < maxDist then
			for _, o in ipairs(n.linked or {}) do
				if not dist[o.id] and isMainTree(o) and o.type ~= "Mastery" and n.type ~= "Mastery" then
					dist[o.id] = d + 1
					queue[#queue + 1] = o
				end
			end
		end
	end
	return dist
end

function API.tree_map(p)
	local spec = B().spec
	-- Whole tree defaults to names only (~13k tokens); a region defaults to full stats
	local detail = p.detail or ((p.center or p.radius) and "stats" or "names")
	local withStats = detail ~= "names"

	-- Region filter
	local inRegion
	if p.center or p.radius then
		local starts = {}
		if p.center then
			local c = resolveNode(p.center)
			if not c then error("Node not found: " .. tostring(p.center), 0) end
			starts[1] = c
		else
			for _, n in pairs(spec.allocNodes) do
				if isMainTree(n) then starts[#starts + 1] = n end
			end
		end
		inRegion = bfsDistances(starts, p.radius or 10)
	end

	-- Graph contraction. Vertices: notables, keystones, jewel sockets, your class start,
	-- and small passives where paths branch or end (junctions). Edges: unbranched chains
	-- of small passives between two vertices.
	local myStart = spec.curClass and spec.nodes[spec.curClass.startNodeId]
	local function usable(n)
		if not isMainTree(n) or n.type == "Mastery" then return false end
		if n.type == "ClassStart" then return n == myStart end
		return true
	end
	local function nbs(n)
		local t = {}
		for _, o in ipairs(n.linked or {}) do if usable(o) then t[#t + 1] = o end end
		return t
	end
	local isVertex = {}
	for id, node in pairs(spec.nodes) do
		if usable(node) and (KEY_TYPES[node.type] or #nbs(node) ~= 2) then isVertex[id] = true end
	end

	local vlist = {}
	for id in pairs(isVertex) do
		local node = spec.nodes[id]
		if not inRegion or inRegion[id] then
			local vtype = node.type == "Normal" and "Junction" or node.type
			local v = { id = id, name = node.dn, type = vtype, allocated = node.alloc or nil }
			if withStats and node.type ~= "ClassStart" then v.stats = node.sd end
			local m = adjacentMastery(node)
			if m then v.mastery = m.dn end
			if inRegion then v.distance = inRegion[id] end
			if node.path and not node.alloc then v.pathCost = pathCostOf(node) end
			vlist[#vlist + 1] = v
		end
	end

	local edges, seen = {}, {}
	for id in pairs(isVertex) do
		local v = spec.nodes[id]
		if not inRegion or inRegion[id] then
			for _, first in ipairs(nbs(v)) do
				local chain, prev, cur = {}, v, first
				local guard = 0
				while cur and not isVertex[cur.id] and guard < 200 do
					chain[#chain + 1] = cur
					local nextNode
					for _, o in ipairs(nbs(cur)) do if o ~= prev then nextNode = o break end end
					prev, cur = cur, nextNode
					guard = guard + 1
				end
				if cur and cur.id ~= id and (not inRegion or inRegion[cur.id]) then
					local ids = {}
					for _, c in ipairs(chain) do ids[#ids + 1] = c.id end
					table.sort(ids)
					local a, b = math.min(id, cur.id), math.max(id, cur.id)
					local k = a .. ":" .. b .. ":" .. table.concat(ids, ",")
					if not seen[k] then
						seen[k] = true
						local allocCount = 0
						for _, c in ipairs(chain) do if c.alloc then allocCount = allocCount + 1 end end
						local edge = { a = a, b = b, smallNodes = #chain }
						if allocCount > 0 then edge.allocatedSmall = allocCount end
						if withStats and #chain > 0 then edge.stats = summariseStats(chain) end
						if detail == "full" and #chain > 0 then
							edge.smallIds = {}
							-- keep walking order from a to b
							local ordered = {}
							for _, c in ipairs(chain) do ordered[#ordered + 1] = c.id end
							if id ~= a then
								for i = 1, math.floor(#ordered / 2) do
									ordered[i], ordered[#ordered - i + 1] = ordered[#ordered - i + 1], ordered[i]
								end
							end
							edge.smallIds = ordered
						end
						edges[#edges + 1] = edge
					end
				end
			end
		end
	end
	table.sort(vlist, function(a, b) return a.id < b.id end)
	table.sort(edges, function(x, y) if x.a ~= y.a then return x.a < y.a end return x.b < y.b end)

	if p.format ~= "json" then
		-- Compact text: one line per vertex / edge
		local letter = { Notable = "N", Keystone = "K", Socket = "S", Junction = "J", ClassStart = "C" }
		local vl, el = {}, {}
		for _, v in ipairs(vlist) do
			local line = ("%d %s%s %s"):format(v.id, letter[v.type] or "?", v.allocated and "*" or "", v.name or "")
			if v.pathCost then line = line .. " +" .. v.pathCost end
			if v.mastery then line = line .. " [" .. v.mastery .. "]" end
			if v.stats and #v.stats > 0 then line = line .. " | " .. table.concat(v.stats, "; ") end
			vl[#vl + 1] = line
		end
		for _, e in ipairs(edges) do
			local line = ("%d-%d %d"):format(e.a, e.b, e.smallNodes)
			if e.allocatedSmall then line = line .. " (" .. e.allocatedSmall .. " alloc)" end
			if e.stats then line = line .. " | " .. table.concat(e.stats, "; ") end
			if e.smallIds then line = line .. " ids:" .. table.concat(e.smallIds, ",") end
			el[#el + 1] = line
		end
		return {
			legend = "VERTICES: '<id> <type><*=allocated> <name> +<points to reach from current tree> "
				.. "[adjacent mastery] | stats'. Types: N notable, K keystone, S jewel socket, J junction "
				.. "(small passive where paths branch), C your class start. EDGES: '<a>-<b> <n> | stats' = "
				.. "a and b are joined by an unbranched chain of n small passives (0 = adjacent) granting "
				.. "those stats. Each unallocated node costs 1 point. Allocate with allocate_path "
				.. "(ids) or get exact routes from find_routes.",
			region = inRegion and { center = p.center or "allocated tree", radius = p.radius or 10 } or "whole tree",
			vertexCount = #vlist, edgeCount = #edges,
			vertices = table.concat(vl, "\n"),
			edges = table.concat(el, "\n"),
		}
	end
	return {
		legend = "Vertices are notables, keystones, jewel sockets, your class start, and 'Junction' "
			.. "small passives where paths branch. An edge a-b is an unbranched chain of `smallNodes` "
			.. "small passives (0 = directly adjacent); `stats` is what that chain grants. Crossing an "
			.. "edge to an unallocated vertex costs smallNodes + 1 points, minus allocatedSmall. "
			.. "Every vertex and small passive costs 1 point; allocated ones are free.",
		region = inRegion and { center = p.center or "allocated tree", radius = p.radius or 10 } or "whole tree",
		vertexCount = #vlist, edgeCount = #edges,
		vertices = vlist, edges = edges,
	}
end

-- Minimal binary heap keyed on .d
local function heapPush(h, item)
	h[#h + 1] = item
	local i = #h
	while i > 1 do
		local parent = math.floor(i / 2)
		if h[parent].d <= h[i].d then break end
		h[parent], h[i] = h[i], h[parent]
		i = parent
	end
end
local function heapPop(h)
	local top = h[1]
	local last = table.remove(h)
	if #h > 0 then
		h[1] = last
		local i = 1
		while true do
			local l, r, s = i * 2, i * 2 + 1, i
			if h[l] and h[l].d < h[s].d then s = l end
			if h[r] and h[r].d < h[s].d then s = r end
			if s == i then break end
			h[s], h[i] = h[i], h[s]
			i = s
		end
	end
	return top
end

-- Cheapest path from any "free" node (allocated or already chosen) to target.
-- Node costs: 0 if free, else 1 + penalty. Returns the paid nodes, tree side first.
local function dijkstra(target, free, penalty, avoid)
	local spec = B().spec
	local dist, prev, h = {}, {}, {}
	for id, n in pairs(free) do
		dist[id] = 0
		heapPush(h, { d = 0, n = n })
	end
	while #h > 0 do
		local item = heapPop(h)
		local n, d = item.n, item.d
		if d == dist[n.id] then
			if n == target then break end
			for _, o in ipairs(n.linked or {}) do
				if not avoid[o.id] and canStep(n, o, free[n.id] and 0 or 1) then
					local cost = free[o.id] and 0 or (1 + (penalty[o.id] or 0))
					local nd = d + cost
					if nd < (dist[o.id] or math.huge) then
						dist[o.id] = nd
						prev[o.id] = n
						heapPush(h, { d = nd, n = o })
					end
				end
			end
		end
	end
	if not dist[target.id] then return nil end
	local path, cur = {}, target
	while cur and not free[cur.id] do
		table.insert(path, 1, cur)
		cur = prev[cur.id]
	end
	return path
end

local function routeThrough(stops, avoid, penalty)
	local spec = B().spec
	local free = {}
	for id, n in pairs(spec.allocNodes) do free[id] = n end
	local all = {}
	for _, stop in ipairs(stops) do
		if not free[stop.id] then
			local seg = dijkstra(stop, free, penalty, avoid)
			if not seg then return nil, stop end
			for _, n in ipairs(seg) do
				all[#all + 1] = n
				free[n.id] = n
			end
		end
	end
	return all
end

local function describeRoute(nodes)
	local picks, smalls, ids = {}, {}, {}
	for _, n in ipairs(nodes) do
		ids[#ids + 1] = n.id
		if n.type == "Normal" then smalls[#smalls + 1] = n
		else picks[#picks + 1] = { id = n.id, name = n.dn, type = n.type } end
	end
	return { cost = #nodes, nodeIds = ids, keyNodes = picks, smallNodeStats = summariseStats(smalls) }
end

function API.find_routes(p)
	local build = B()
	local spec = build.spec
	local target = resolveNode(p.target)
	if not target then error("Node not found: " .. tostring(p.target), 0) end
	if target.alloc then error(target.dn .. " is already allocated", 0) end

	local stops = {}
	for _, v in ipairs(p.via or {}) do
		local n = resolveNode(v)
		if not n then error("Via node not found: " .. tostring(v), 0) end
		stops[#stops + 1] = n
	end
	stops[#stops + 1] = target
	local avoid = {}
	for _, v in ipairs(p.avoid or {}) do
		local n = resolveNode(v)
		if not n then error("Avoid node not found: " .. tostring(v), 0) end
		if n == target then error("Can't avoid the target", 0) end
		avoid[n.id] = true
	end

	local want = p.alternatives or 3
	local maxExtra = p.max_extra_points or 4
	local penalty, routes, keys = {}, {}, {}
	local shortest
	for attempt = 1, want * 4 do
		local nodes, blocked = routeThrough(stops, avoid, penalty)
		if not nodes then
			if attempt == 1 then
				error(("No route to %s (blocked by the avoid list or not reachable from the tree)"):format(blocked.dn), 0)
			end
			break
		end
		local cost = #nodes
		shortest = shortest or cost
		if cost > shortest + maxExtra then break end
		local idsSorted = {}
		for _, n in ipairs(nodes) do idsSorted[#idsSorted + 1] = n.id end
		table.sort(idsSorted)
		local key = table.concat(idsSorted, ",")
		if not keys[key] then
			keys[key] = true
			routes[#routes + 1] = nodes
			if #routes >= want then break end
		end
		-- Discourage reusing this route's nodes so the next search finds a different one
		for _, n in ipairs(nodes) do
			local isStop = false
			for _, s in ipairs(stops) do if s == n then isStop = true end end
			if not isStop then penalty[n.id] = (penalty[n.id] or 0) + 1.5 end
		end
	end

	-- Optional evaluation with PoB's calculator
	local metrics = p.metrics
	if (not metrics or #metrics == 0) and p.evaluate ~= false then
		metrics = { defaultMetric(), "TotalEHP", "Life" }
	end
	local calcFunc, base
	if p.evaluate ~= false then calcFunc, base = build.calcsTab:GetMiscCalculator() end

	local out = {}
	for i, nodes in ipairs(routes) do
		local r = describeRoute(nodes)
		r.route = i
		r.extraPointsVsShortest = r.cost - shortest
		if calcFunc then
			local set = {}
			for _, n in ipairs(nodes) do set[n] = true end
			local res = calcFunc({ addNodes = set }, metrics[1] == "FullDPS")
			r.statChanges = {}
			for _, m in ipairs(metrics) do
				local b, a = readStat(base, m), readStat(res, m)
				if a and b then
					r.statChanges[m] = { change = a - b, pct = b ~= 0 and (a - b) / math.abs(b) * 100 or nil }
				end
			end
		end
		out[#out + 1] = r
	end
	return {
		target = { id = target.id, name = target.dn, type = target.type },
		via = #stops > 1 and (function() local t = {} for i = 1, #stops - 1 do t[i] = stops[i].dn end return t end)() or nil,
		routes = out,
		note = "Allocate a route with an allocate_path edit using its nodeIds.",
	}
end

function EDIT.allocate_path(e, notes)
	withAttribute(e, notes)
	local spec = B().spec
	local want = {}
	for _, ref in ipairs(e.nodes or {}) do
		local n = resolveNode(ref)
		if not n then error("Passive node not found: " .. tostring(ref)) end
		if n.type == "Mastery" then error(n.dn .. " is a mastery; use set_mastery for it") end
		if n.type == "ClassStart" or n.type == "AscendClassStart" then error("Can't allocate a start node: " .. n.dn) end
		if not n.alloc then want[#want + 1] = n end
	end
	if #want == 0 then notes[#notes + 1] = "All listed nodes were already allocated" return end

	-- Grow from the allocated tree; every listed node must connect via allocated
	-- nodes or other listed nodes, using PoB's traversal rules.
	local connected, remaining = {}, {}
	for id in pairs(spec.allocNodes) do connected[id] = true end
	for _, n in ipairs(want) do remaining[n.id] = n end
	local order = {}
	local progress = true
	while progress do
		progress = false
		for id, n in pairs(remaining) do
			for _, o in ipairs(n.linked or {}) do
				if connected[o.id] and canStep(o, n, 0) then
					connected[id] = true
					remaining[id] = nil
					order[#order + 1] = n
					progress = true
					break
				end
			end
		end
	end
	local bad = {}
	for _, n in pairs(remaining) do bad[#bad + 1] = ("%s (%d)"):format(n.dn, n.id) end
	if #bad > 0 then
		error("These nodes don't connect to the tree or to the other listed nodes: " .. table.concat(bad, ", ")
			.. ". Add the nodes in between (find_routes gives complete routes).")
	end

	local rebuildClusters = false
	for _, n in ipairs(order) do
		rebuildClusters = rebuildClusters or n.expansionJewel ~= nil
		n.alloc = true
		spec.allocNodes[n.id] = n
		if n.isMultipleChoiceOption then
			for _, opt in ipairs(n.linked[1].linked) do
				if opt.isMultipleChoiceOption and opt.alloc and opt ~= n then
					opt.alloc = false
					spec.allocNodes[opt.id] = nil
				end
			end
		end
	end
	if rebuildClusters then spec:BuildClusterJewelGraphs() else spec:BuildAllDependsAndPaths() end
	spec:AddUndoState()
	local named = {}
	for _, n in ipairs(order) do if n.type ~= "Normal" then named[#named + 1] = n.dn end end
	notes[#notes + 1] = ("Allocated %d node%s along the given path%s"):format(#order, #order == 1 and "" or "s",
		#named > 0 and (" incl. " .. table.concat(named, ", ")) or "")
end

-------------------------------------------------------------------------------
-- Shared helpers for temporary changes
-------------------------------------------------------------------------------

-- Runs fn() and then restores the build exactly as it was.
local function withRestore(fn)
	local build = B()
	local snapshot = build:SaveDB("code")
	local name = build.buildName
	local ok, res = pcall(fn)
	main:SetMode("BUILD", false, name, snapshot)
	frame()
	if not ok then error(res, 0) end
	return res
end

local function resistCap(elem)
	local env = B().calcsTab.mainEnv
	local cap = env and env.player.modDB:Sum("BASE", nil, elem .. "ResistMax")
	if not cap or cap == 0 then cap = 75 end
	return math.min(cap, 90)
end

-------------------------------------------------------------------------------
-- 1. Item mod pools and valid crafted rares
-------------------------------------------------------------------------------

-------------------------------------------------------------------------------
-- 2. Resist and attribute gap fixing
-------------------------------------------------------------------------------

local RES_ELEMS = { "Fire", "Cold", "Lightning" }
local ATTRS = { Str = "Strength", Dex = "Dexterity", Int = "Intelligence" }

local function currentGaps(p)
	local out = output()
	local gaps = {}
	for _, elem in ipairs(RES_ELEMS) do
		local cap = resistCap(elem)
		local total = out[elem .. "ResistTotal"] or out[elem .. "Resist"] or 0
		if total < cap then gaps[elem] = cap - total end
	end
	if p.chaos_target then
		local total = out.ChaosResistTotal or out.ChaosResist or 0
		if total < p.chaos_target then gaps.Chaos = p.chaos_target - total end
	end
	if p.attributes ~= false then
		for short in pairs(ATTRS) do
			local have, need = out[short] or 0, out["Req" .. short] or 0
			if need > have then gaps[short] = need - have end
		end
	end
	return gaps
end

-- What a mod line gives toward the gaps
local function lineContribution(line)
	local c = {}
	local l = line:lower()
	local v = tonumber(l:match("^%+(%d+)"))
	if not v then return c end
	if l:find("to all elemental resistances") then
		c.Fire, c.Cold, c.Lightning = v, v, v
	elseif l:find("resistance") then
		for _, elem in ipairs({ "Fire", "Cold", "Lightning", "Chaos" }) do
			if l:find(elem:lower()) then c[elem] = v end
		end
	elseif l:find("to all attributes") then
		c.Str, c.Dex, c.Int = v, v, v
	else
		for short, long in pairs(ATTRS) do
			if l:find(long:lower()) then c[short] = v end
		end
	end
	return c
end

local GAP_SLOTS = { "Helmet", "Body Armour", "Gloves", "Boots", "Amulet", "Ring 1", "Ring 2", "Belt", "Weapon 2" }

local function planGearGaps(gaps, roll, notes)
	local build = B()
	local itemsTab = build.itemsTab
	local edits = {}
	-- Collect rares with free suffixes and their candidate suffix mods
	local slots = {}
	for _, slotName in ipairs(GAP_SLOTS) do
		local slot = itemsTab.slots[slotName]
		local item = slot and slot.selItemId ~= 0 and itemsTab.items[slot.selItemId]
		if item and item.rarity == "RARE" and item.base and item.affixes then
			local lines = {}
			for _, ml in ipairs(item.explicitModLines or {}) do
				if not ml.crafted and not ml.implicit then lines[#lines + 1] = ml.line end
			end
			local matched, unmatched = matchModLines(item, lines, item.itemLevel or 86)
			local total = (item.affixLimit and item.affixLimit > 0) and item.affixLimit or 6
			local limit = total / 2
			local _, nP, nS = affixProblems(matched, limit)
			local free = math.min(limit - nS, total - nP - nS - #unmatched)
			if free > 0 then
				local usedGroups = {}
				for _, m in ipairs(matched) do usedGroups[m.group] = true end
				local cands = {}
				for _, m in ipairs(modPool(item, item.itemLevel or 86)) do
					if m.allowed and m.tier and m.mod.type == "Suffix" and #m.mod == 1 and not usedGroups[m.mod.group] then
						local line = itemLib.applyRange(m.mod[1], roll)
						local c = lineContribution(line)
						if next(c) then cands[#cands + 1] = { id = m.id, group = m.mod.group, line = line, contrib = c, tier = m.tier } end
					end
				end
				slots[#slots + 1] = { name = slotName, item = item, free = free, cands = cands, added = {}, usedGroups = usedGroups }
			end
		end
	end
	-- Greedy: the mod that covers the most remaining gap
	while next(gaps) do
		local best, bestSlot, bestCover
		for _, s in ipairs(slots) do
			if s.free > 0 then
				for _, c in ipairs(s.cands) do
					if not s.usedGroups[c.group] then
						local cover = 0
						for k, v in pairs(c.contrib) do
							if gaps[k] then cover = cover + math.min(v, gaps[k]) end
						end
						-- prefer higher tiers on ties
						cover = cover - c.tier * 0.01
						if cover > 0 and (not bestCover or cover > bestCover) then best, bestSlot, bestCover = c, s, cover end
					end
				end
			end
		end
		if not best then break end
		bestSlot.free = bestSlot.free - 1
		bestSlot.usedGroups[best.group] = true
		table.insert(bestSlot.added, best.line)
		for k, v in pairs(best.contrib) do
			if gaps[k] then
				gaps[k] = gaps[k] - v
				if gaps[k] <= 0 then gaps[k] = nil end
			end
		end
	end
	for _, s in ipairs(slots) do
		if #s.added > 0 then
			local raw = s.item:BuildRaw()
			for _, line in ipairs(s.added) do raw = raw .. "\n" .. line end
			edits[#edits + 1] = { op = "equip_item", slot = s.name, item_text = raw }
			notes[#notes + 1] = ("%s: add %s"):format(s.name, table.concat(s.added, ", "))
		end
	end
	return edits
end

local function planTreeGaps(gaps, maxCost, notes)
	local build = B()
	local spec = build.spec
	local edits = {}
	local keywords = { "resist", "strength", "dexterity", "intelligence", "attributes" }
	for _ = 1, 30 do
		if not next(gaps) then break end
		local calcFunc, base = build.calcsTab:GetMiscCalculator()
		local best, bestScore
		for _, node in pairs(spec.nodes) do
			if not node.alloc and node.path and #node.path > 0 and #node.path <= maxCost
				and node.type ~= "Mastery" and not node.ascendancyName and node.sd then
				local text = table.concat(node.sd, " "):lower()
				local relevant = false
				for _, k in ipairs(keywords) do if text:find(k, 1, true) then relevant = true break end end
				if relevant then
					local set = {}
					for _, pn in ipairs(node.path) do set[pn] = true end
					local out = calcFunc({ addNodes = set })
					local cover = 0
					for k, need in pairs(gaps) do
						local key = (k == "Str" or k == "Dex" or k == "Int") and k or (k .. "ResistTotal")
						local gain = (out[key] or 0) - (base[key] or 0)
						if gain > 0 then cover = cover + math.min(gain, need) end
					end
					local sc = cover / #node.path
					if sc > 0 and (not bestScore or sc > bestScore) then best, bestScore = node, sc end
				end
			end
		end
		if not best then break end
		local ids = {}
		for _, pn in ipairs(best.path) do ids[#ids + 1] = pn.id end
		spec:AllocNode(best)
		rebuild()
		edits[#edits + 1] = { op = "allocate_path", nodes = ids }
		notes[#notes + 1] = ("Tree: %s (%d point%s)"):format(best.dn, #ids, #ids == 1 and "" or "s")
		local fresh = currentGaps({ chaos_target = gaps.Chaos and (output().ChaosResistTotal or 0) + gaps.Chaos or nil })
		for k in pairs(gaps) do gaps[k] = fresh[k] end
	end
	return edits
end

function API.fix_gaps(p)
	local before = currentGaps(p)
	if not next(before) then return { gapsBefore = {}, edits = {}, note = "Nothing to fix: resists capped and attributes met" } end
	local mode = p.mode or "both"
	local roll = p.roll or 0.75
	local maxCost = p.max_tree_cost or 3
	return withRestore(function()
		local statsBefore = pickStats(SUMMARY_KEYS)
		local notes, edits = {}, {}
		local gaps = {}
		for k, v in pairs(before) do gaps[k] = v end
		if mode == "gear" or mode == "both" then
			for _, e in ipairs(planGearGaps(gaps, roll, notes)) do edits[#edits + 1] = e end
			if #edits > 0 then applyEdits(edits) end
			gaps = currentGaps(p)
		end
		if (mode == "tree" or mode == "both") and next(gaps) then
			for _, e in ipairs(planTreeGaps(gaps, maxCost, notes)) do edits[#edits + 1] = e end
		end
		local after = currentGaps(p)
		return {
			gapsBefore = before, gapsAfter = after, edits = edits, plan = notes,
			changes = diff(statsBefore, pickStats(SUMMARY_KEYS), SUMMARY_KEYS),
			note = #edits > 0 and "Preview only. Pass these edits to apply_changes, or call fix_gaps with apply=true."
				or "No free suffixes on rare gear and no cheap tree nodes found.",
		}
	end)
end

-------------------------------------------------------------------------------
-- 3. Trade stat weights for a slot
-------------------------------------------------------------------------------

local PSEUDO = {
	["3372524247"] = "pseudo.pseudo_total_fire_resistance",
	["4220027924"] = "pseudo.pseudo_total_cold_resistance",
	["1671376347"] = "pseudo.pseudo_total_lightning_resistance",
	["2923486259"] = "pseudo.pseudo_total_chaos_resistance",
	["4080418644"] = "pseudo.pseudo_total_strength",
	["3261801346"] = "pseudo.pseudo_total_dexterity",
	["328541901"] = "pseudo.pseudo_total_intelligence",
}

function API.trade_weights(p)
	local build = B()
	local itemsTab = build.itemsTab
	local slot = itemsTab.slots[p.slot]
	if not slot then error("Unknown slot: " .. tostring(p.slot), 0) end
	local current = slot.selItemId ~= 0 and itemsTab.items[slot.selItemId] or nil
	local baseName = p.base and findBase(p.base) or (current and current.baseName)
	if not baseName then error("Slot is empty; pass `base` to choose an item base", 0) end
	local function calcItem(extraLine)
		local raw = ("Rarity: RARE\nTest\n%s\nItem Level: 86\nImplicits: 0"):format(baseName)
		if extraLine then raw = raw .. "\n" .. extraLine end
		local it = new("Item"):Item(raw)
		it:BuildModList()
		return it
	end
	local blank = calcItem()
	local weights = p.weights
	if not weights or next(weights) == nil then weights = { [defaultMetric()] = 1, TotalEHP = 0.5 } end
	local calcFunc = build.calcsTab:GetMiscCalculator()
	local baseOut = calcFunc({ repSlotName = p.slot, repItem = blank })
	local bases = {}
	for stat in pairs(weights) do bases[stat] = readStat(baseOut, stat) end

	local results = {}
	local seen = {}
	local _, byGroup = modPool(blankRare(baseName, 86), 86)
	local bestPerGroup = {}
	for _, list in pairs(byGroup) do
		for _, m in ipairs(list) do
			if m.allowed then bestPerGroup[#bestPerGroup + 1] = m break end
		end
	end
	for _, m in ipairs(bestPerGroup) do
		if #m.mod == 1 and m.mod.tradeHashes and not seen[m.mod.group] then
			do
				local hash
				for h in pairs(m.mod.tradeHashes) do hash = tostring(h) end
				local line = itemLib.applyRange(m.mod[1], 1)
				local value = tonumber(line:match("([%d%.]+)"))
				if hash and value and value > 0 then
					seen[m.mod.group] = true
					local out = calcFunc({ repSlotName = p.slot, repItem = calcItem(line) })
					local score = 0
					for stat, w in pairs(weights) do
						local b, a = bases[stat], readStat(out, stat)
						if a and b then
							if b ~= 0 then score = score + w * (a - b) / math.abs(b) * 100
							elseif a > 0 then score = score + w * 100 end
						end
					end
					if score > 0.001 then
						results[#results + 1] = {
							tradeId = PSEUDO[hash] or ("explicit.stat_" .. hash),
							text = m.mod[1], exampleValue = value,
							weightPerUnit = score / value, scoreAtExample = score,
						}
					end
				end
			end
		end
	end
	table.sort(results, function(a, b) return a.scoreAtExample > b.scoreAtExample end)
	while #results > (p.max_stats or 25) do table.remove(results) end
	-- Normalise so the most valuable stat has weight 10 per unit-of-best-roll
	local top = results[1] and results[1].weightPerUnit or 1
	for _, r in ipairs(results) do r.weight = math.floor(r.weightPerUnit / top * 1000 + 0.5) / 100 end

	-- Weighted value of the current item, to use as a minimum
	local currentSum
	if current then
		currentSum = 0
		for _, ml in ipairs(current.explicitModLines or {}) do
			local v = tonumber(ml.line:match("([%d%.]+)"))
			if v then
				for _, r in ipairs(results) do
					if lineMatches(r.text, ml.line) then currentSum = currentSum + v * r.weight break end
				end
			end
		end
	end
	local tradeHelpers = require("Classes.TradeHelpers")
	local category = tradeHelpers.getTradeCategory(p.slot, current or blank)
	return {
		slot = p.slot, base = baseName, category = category, weightsUsed = weights,
		currentItem = current and current.name or nil, currentWeightedSum = currentSum,
		stats = results,
	}
end

-------------------------------------------------------------------------------
-- 4. Stat breakdowns and modifier sources
-------------------------------------------------------------------------------

local function describeSource(source)
	if type(source) ~= "string" then return tostring(source) end
	local spec = B().spec
	local nodeId = source:match("^Tree:(%d+)")
	if nodeId then
		local n = spec.nodes[tonumber(nodeId)]
		return "Tree: " .. (n and n.dn or nodeId)
	end
	local itemName = source:match("^Item:%d+:(.+)")
	if itemName then return "Item: " .. itemName end
	return (source:gsub(":", ": ", 1))
end

local function breakdownLines(b)
	local lines = {}
	if type(b) ~= "table" then return lines end
	for _, l in ipairs(b) do
		if type(l) == "string" then lines[#lines + 1] = cleanText(l) end
	end
	if type(b.damageTypes) == "table" and #b.damageTypes > 0 then
		-- Per source damage type (after conversion): base, increased and more, as in the Calcs tab
		lines[#lines + 1] = "Scaling by source damage type:"
		for _, r in ipairs(b.damageTypes) do
			local parts = {}
			if r.base then parts[#parts + 1] = "base " .. r.base end
			if r.inc then parts[#parts + 1] = "increased " .. r.inc end
			if r.more then parts[#parts + 1] = "more " .. r.more end
			if r.convSrc then parts[#parts + 1] = "converted/gained in " .. r.convSrc end
			if r.convDst then parts[#parts + 1] = "converts " .. r.convDst end
			if r.gainDst then parts[#parts + 1] = r.gainDst end
			local line = ("  %s: %s = %s"):format(tostring(r.source), table.concat(parts, ", "), tostring(r.total or "?"))
			lines[#lines + 1] = (line:gsub("(%d+%.%d%d)%d+", "%1"))
		end
	end
	if b.slots then
		for _, s in ipairs(b.slots) do
			lines[#lines + 1] = ("%s: %s"):format(tostring(s.label or s.slotName or "slot"), tostring(s.base or s.total or ""))
		end
	end
	return lines
end

function API.explain_stat(p)
	local build = B()
	-- The Calcs-tab environment is the one PoB builds breakdowns for
	local env = build.calcsTab.calcsEnv or build.calcsTab.mainEnv
	local player = env.player
	local stat = p.stat
	local res = { stat = stat, value = num(output()[stat]) }
	res.breakdown = breakdownLines(player.breakdown and player.breakdown[stat])
	local skill = player.mainSkill
	if #res.breakdown == 0 and skill and skill.breakdown then
		res.breakdown = breakdownLines(skill.breakdown[stat])
	end
	-- Hit damage per type (Physical, Lightning, ...) and per-hand stats live under MainHand/OffHand
	if #res.breakdown == 0 and player.breakdown then
		for _, hand in ipairs({ "MainHand", "OffHand" }) do
			local hb = player.breakdown[hand]
			local lines = breakdownLines(hb and hb[stat])
			if #lines > 0 then
				if #res.breakdown > 0 then res.breakdown[#res.breakdown + 1] = "" end
				res.breakdown[#res.breakdown + 1] = hand .. ":"
				for _, l in ipairs(lines) do res.breakdown[#res.breakdown + 1] = l end
				local ho = output()[hand]
				if res.value == nil and type(ho) == "table" then res.value = num(ho[stat]) end
			end
		end
	end
	-- Modifier sources
	local modName = p.mod_name or stat:gsub("^Total", ""):gsub("Unreserved$", "")
	local sources = {}
	for _, modType in ipairs({ "BASE", "INC", "MORE", "OVERRIDE" }) do
		local okA, rows = pcall(function()
			if skill and skill.skillModList and p.skill ~= false then
				return skill.skillModList:Tabulate(modType, skill.skillCfg, modName)
			end
			return player.modDB:Tabulate(modType, nil, modName)
		end)
		if okA then
			for _, row in ipairs(rows or {}) do
				if type(row.value) == "number" and row.value ~= 0 then
					sources[#sources + 1] = { type = modType, value = row.value, source = describeSource(row.mod.source),
						flags = (row.mod.flags ~= 0 or row.mod.keywordFlags ~= 0) and "conditional" or nil }
				end
			end
		end
	end
	table.sort(sources, function(a, b)
		if a.type ~= b.type then return a.type < b.type end
		return math.abs(a.value) > math.abs(b.value)
	end)
	local limit = p.limit or 40
	while #sources > limit do table.remove(sources) end
	res.modName = modName
	-- Totals by modifier type (PoB only writes a breakdown when there is something to combine)
	local base, inc, more = 0, 0, 1
	for _, src in ipairs(sources) do
		if not src.flags then
			if src.type == "BASE" then base = base + src.value
			elseif src.type == "INC" then inc = inc + src.value
			elseif src.type == "MORE" then more = more * (1 + src.value / 100) end
		end
	end
	res.totals = { base = base, increased = inc, moreMultiplier = math.floor(more * 1000 + 0.5) / 1000 }
	res.sources = sources
	if #res.breakdown == 0 and #sources == 0 then
		res.note = "No breakdown or sources found. Stat names are as in get_stats; try mod_name for the "
			.. "underlying modifier, e.g. stat 'CritChance' / mod_name 'CritChance', stat 'Life' / mod_name 'Life'."
	end
	return res
end

-------------------------------------------------------------------------------
-- 5. Scenarios
-------------------------------------------------------------------------------

local SCENARIO_PRESETS = {
	mapping = { enemyIsBoss = "None" },
	boss = { enemyIsBoss = "Pinnacle" },
	uber = { enemyIsBoss = "Uber" },
}
local SCENARIO_STATS = { "FullDPS", "CombinedDPS", "TotalDPS", "TotalDotDPS", "TotalEHP", "Life", "EnergyShield",
	"PhysicalMaximumHitTaken", "FireMaximumHitTaken", "ColdMaximumHitTaken", "LightningMaximumHitTaken",
	"ChaosMaximumHitTaken" }

function API.scenarios(p)
	local scen = p.scenarios
	if not scen or next(scen) == nil then scen = SCENARIO_PRESETS end
	local stats = (p.stats and #p.stats > 0) and p.stats or SCENARIO_STATS
	local out = {}
	for name, cfg in pairs(scen) do
		if type(cfg) == "string" then cfg = SCENARIO_PRESETS[cfg] or error("Unknown preset " .. cfg, 0) end
		out[name] = withRestore(function()
			local configTab = B().configTab
			for var, value in pairs(cfg) do configTab.input[var] = value end
			configTab:BuildModList()
			rebuild()
			return { config = cfg, stats = pickStats(stats) }
		end)
	end
	return { scenarios = out, presets = SCENARIO_PRESETS }
end

-------------------------------------------------------------------------------
-- 7. Tree specs and leveling plans
-------------------------------------------------------------------------------

local TREE_URL = "https://www.pathofexile.com/passive-skill-tree/"

function API.tree_specs()
	local treeTab = B().treeTab
	local res = {}
	for i, spec in ipairs(treeTab.specList) do
		local used, asc = pointsUsed(spec)
		res[#res + 1] = { index = i, title = spec.title or ("Tree " .. i), active = i == treeTab.activeSpec,
			pointsUsed = used, ascendancyPointsUsed = asc, className = spec.curClassName,
			ascendancy = spec.curAscendClassName }
	end
	return { specs = res }
end

local function findSpec(ref)
	local treeTab = B().treeTab
	local idx = tonumber(ref)
	if idx and treeTab.specList[idx] then return idx end
	for i, spec in ipairs(treeTab.specList) do
		if (spec.title or ""):lower() == tostring(ref):lower() then return i end
	end
	error("No tree spec " .. tostring(ref) .. " (see list_tree_specs)")
end

local function addSpec(title, copyFrom)
	local build = B()
	local treeTab = build.treeTab
	local src = copyFrom or build.spec
	local spec = new("PassiveSpec"):PassiveSpec(build, src.treeVersion)
	spec.title = title
	if copyFrom then
		spec:DecodeURL(src:EncodeURL(TREE_URL))
	else
		spec:SelectClass(src.curClassId)
		spec:SelectAscendClass(src.curAscendClassId)
	end
	table.insert(treeTab.specList, spec)
	return #treeTab.specList, spec
end

function EDIT.add_tree_spec(e, notes)
	local treeTab = B().treeTab
	local idx = addSpec(e.label or ("Tree " .. (#treeTab.specList + 1)), e.copy ~= false and B().spec or nil)
	treeTab:SetActiveSpec(idx)
	notes[#notes + 1] = ("Added tree spec %d (%s) and made it active"):format(idx, e.label or "")
end

function EDIT.switch_tree_spec(e, notes)
	local idx = findSpec(e.spec)
	B().treeTab:SetActiveSpec(idx)
	notes[#notes + 1] = "Active tree spec: " .. idx
end

function EDIT.rename_tree_spec(e, notes)
	local idx = findSpec(e.spec or B().treeTab.activeSpec)
	B().treeTab.specList[idx].title = e.label
	notes[#notes + 1] = ("Renamed spec %d to %s"):format(idx, e.label)
end

function EDIT.delete_tree_spec(e, notes)
	local treeTab = B().treeTab
	local idx = findSpec(e.spec)
	if #treeTab.specList == 1 then error("Can't delete the only tree spec") end
	table.remove(treeTab.specList, idx)
	treeTab:SetActiveSpec(math.min(treeTab.activeSpec == idx and 1 or treeTab.activeSpec, #treeTab.specList))
	notes[#notes + 1] = "Deleted spec " .. idx
end

local QUEST_POINTS = { { 1, 0 }, { 12, 2 }, { 22, 4 }, { 32, 6 }, { 40, 7 }, { 44, 9 }, { 50, 12 }, { 54, 15 }, { 60, 18 }, { 64, 20 }, { 67, 23 } }
local function pointsAtLevel(level)
	local q = 0
	for _, a in ipairs(QUEST_POINTS) do if level >= a[1] then q = a[2] end end
	return (level - 1) + q
end
local function ascPointsAtLevel(level)
	if level >= 75 then return 8 elseif level >= 68 then return 6 elseif level >= 55 then return 4
	elseif level >= 33 then return 2 end
	return 0
end

-- Allocates, greedily by weighted value per point, nodes of `allowed` reachable
-- through `allowed` nodes only, until `budget` points are spent.
local function growWithin(spec, allowed, budget, weights, ascBudget)
	local build = B()
	local spent, ascSpent = 0, 0
	local picked = {}
	while true do
		local calcFunc, base = build.calcsTab:GetMiscCalculator()
		local bases = {}
		for stat in pairs(weights) do bases[stat] = readStat(base, stat) end
		-- BFS from allocated nodes through allowed nodes only
		local prev, queue, head = {}, {}, 1
		for id, n in pairs(spec.allocNodes) do prev[id] = false queue[#queue + 1] = n end
		while head <= #queue do
			local n = queue[head]; head = head + 1
			for _, o in ipairs(n.linked or {}) do
				if prev[o.id] == nil and allowed[o.id] and canStep(n, o, n.alloc and 0 or 1) then
					prev[o.id] = n
					queue[#queue + 1] = o
				end
			end
		end
		local best, bestScore, bestPath
		for id, node in pairs(allowed) do
			if not node.alloc and prev[id] ~= nil and (node.type ~= "Normal" or node.ascendancyName) then
				local path, cur = {}, node
				while cur and not cur.alloc do table.insert(path, 1, cur) cur = prev[cur.id] end
				local isAsc = node.ascendancyName ~= nil
				local fits = isAsc and (ascSpent + #path <= ascBudget) or (not isAsc and spent + #path <= budget)
				if fits and #path > 0 then
					local set = {}
					for _, pn in ipairs(path) do set[pn] = true end
					local sc = weightedScore(weights, bases, calcFunc({ addNodes = set })) / #path
					if isAsc then sc = sc + 1000 end -- ascendancy points are free to spend
					if not bestScore or sc > bestScore then best, bestScore, bestPath = node, sc, path end
				end
			end
		end
		if not best then break end
		for _, pn in ipairs(bestPath) do
			pn.alloc = true
			spec.allocNodes[pn.id] = pn
		end
		spec:BuildAllDependsAndPaths()
		if best.ascendancyName then ascSpent = ascSpent + #bestPath else spent = spent + #bestPath end
		picked[#picked + 1] = best.dn
		rebuild()
	end
	-- Spend leftover points on remaining allowed nodes (travel/small nodes)
	local progress = true
	while progress and spent < budget do
		progress = false
		for id, node in pairs(allowed) do
			if spent >= budget then break end
			if not node.alloc and not node.ascendancyName then
				for _, o in ipairs(node.linked or {}) do
					if o.alloc and canStep(o, node, 0) then
						node.alloc = true
						spec.allocNodes[id] = node
						spent = spent + 1
						progress = true
						break
					end
				end
			end
		end
	end
	spec:BuildAllDependsAndPaths()
	rebuild()
	return spent, ascSpent, picked
end

function API.plan_leveling(p)
	local build = B()
	local treeTab = build.treeTab
	local finalIdx = treeTab.activeSpec
	local final = build.spec
	local levels = (p.levels and #p.levels > 0) and p.levels or { 30, 50, 70, 90 }
	table.sort(levels)
	local weights = p.weights
	if not weights or next(weights) == nil then weights = { [defaultMetric()] = 1, TotalEHP = 1 } end
	local allowed = {}
	for id, n in pairs(final.allocNodes) do
		if n.type ~= "Mastery" then allowed[id] = n end
	end
	local finalUsed = final:CountAllocNodes()
	local savedLevel, savedAuto = build.characterLevel, build.characterLevelAutoMode
	local plan = {}
	for _, level in ipairs(levels) do
		local budget = math.min(pointsAtLevel(level), finalUsed)
		local idx, spec = addSpec(("Level %d"):format(level), nil)
		treeTab:SetActiveSpec(idx)
		build.characterLevel = level
		build.characterLevelAutoMode = false
		rebuild()
		-- nodes are shared objects per spec; map allowed ids to this spec's nodes
		local allowedHere = {}
		for id in pairs(allowed) do allowedHere[id] = spec.nodes[id] end
		local spent, ascSpent, picked = growWithin(spec, allowedHere, budget, weights, ascPointsAtLevel(level))
		local stats = pickStats({ defaultMetric(), "Life", "TotalEHP" })
		plan[#plan + 1] = { spec = idx, level = level, pointsBudget = budget, pointsUsed = spent,
			ascendancyPoints = ascSpent, keyNodesInOrder = picked, stats = stats }
	end
	treeTab:SetActiveSpec(finalIdx)
	build.characterLevel, build.characterLevelAutoMode = savedLevel, savedAuto
	rebuild()
	return { plan = plan, finalSpec = finalIdx,
		note = "Each level gets its own tree spec, built only from nodes in the final tree. "
			.. "Stats are calculated at that level with current gear and gems. Switch with switch_tree_spec." }
end

-------------------------------------------------------------------------------
-- 8. Tree render data
-------------------------------------------------------------------------------

function API.tree_render(p)
	local spec = B().spec
	local highlight = {}
	for _, id in ipairs(p.highlight or {}) do
		local n = resolveNode(id)
		if n then highlight[n.id] = true end
	end
	local nodes, edges, seen = {}, {}, {}
	for id, n in pairs(spec.nodes) do
		if n.x and n.y then
			if isMainTree(n) then
				nodes[#nodes + 1] = { id, math.floor(n.x), math.floor(n.y),
					({ Normal = "n", Notable = "N", Keystone = "K", Socket = "S", Mastery = "M", ClassStart = "C" })[n.type] or "n",
					n.alloc and 1 or 0, highlight[id] and 1 or 0 }
				for _, o in ipairs(n.linked or {}) do
					if isMainTree(o) and o.x and n.type ~= "Mastery" and o.type ~= "Mastery" then
						local a, b = math.min(id, o.id), math.max(id, o.id)
						local k = a .. ":" .. b
						if not seen[k] then
							seen[k] = true
							edges[#edges + 1] = { a, b }
						end
					end
				end
			end
		end
	end
	local labels = {}
	for id, n in pairs(spec.nodes) do
		if isMainTree(n) and n.x and (n.type == "Keystone" or (n.alloc and n.type == "Notable") or highlight[id] and n.type ~= "Normal") then
			labels[#labels + 1] = { id, n.dn }
		end
	end
	return { nodes = nodes, edges = edges, labels = labels, className = spec.curClassName,
		ascendancy = spec.curAscendClassName }
end

-------------------------------------------------------------------------------
-- 9. Character import
-------------------------------------------------------------------------------

function API.import_character(p)
	local charData = json.decode(p.character_json)
	if type(charData) ~= "table" then error("Invalid character JSON", 0) end
	if charData.character then charData = charData.character end
	main:SetMode("BUILD", false, (charData.name or "Imported character"))
	frame()
	local build = B()
	build.importTab:ImportPassiveTreeAndJewels(charData, true)
	frame()
	if charData.equipment or charData.items then
		charData.equipment = charData.equipment or charData.items
		build.importTab:ImportItemsAndSkills(charData, true, true, false)
	end
	-- the importer leaves the main skill on the first group; pick the biggest linked group
	-- with an active gem (body armour and main weapon first), or the one holding p.main_skill
	local groups = build.skillsTab.socketGroupList
	local best, bestKey
	local want = p.main_skill and tostring(p.main_skill):lower()
	for i, group in ipairs(groups) do
		local active, n, hit = false, 0, false
		for _, gem in ipairs(group.gemList or {}) do
			n = n + 1
			local ge = gem.gemData and gem.gemData.grantedEffect
			if ge and not ge.support then
				active = true
				if want and (gem.nameSpec or ""):lower() == want then hit = true end
			end
		end
		if active and group.enabled ~= false then
			local main = (group.slot == "Body Armour" or group.slot == "Weapon 1") and 1 or 0
			local key = (hit and 1000 or 0) + n * 2 + main
			if not bestKey or key > bestKey then best, bestKey = i, key end
		end
	end
	if best then build.mainSocketGroup = best end
	rebuild()
	return info()
end

-------------------------------------------------------------------------------
-- Item sets and config sets
-------------------------------------------------------------------------------

local function findOrdered(orderList, sets, ref, what)
	local idx = tonumber(ref)
	if idx and orderList[idx] then return orderList[idx], idx end
	for i, id in ipairs(orderList) do
		local title = sets[id].title or ("Default")
		if title:lower() == tostring(ref):lower() then return id, i end
	end
	error(("No %s '%s'"):format(what, tostring(ref)))
end

function API.item_sets()
	local itemsTab = B().itemsTab
	local res = {}
	for i, id in ipairs(itemsTab.itemSetOrderList) do
		local set = itemsTab.itemSets[id]
		local equipped = 0
		for slotName, s in pairs(set) do
			if type(s) == "table" and s.selItemId and s.selItemId ~= 0 then equipped = equipped + 1 end
		end
		if id == itemsTab.activeItemSetId then
			equipped = 0
			for _, slot in pairs(itemsTab.slots) do
				if not slot.nodeId and slot.selItemId ~= 0 then equipped = equipped + 1 end
			end
		end
		res[#res + 1] = { index = i, title = set.title or "Default", active = id == itemsTab.activeItemSetId,
			equippedSlots = equipped }
	end
	return { itemSets = res }
end

local function isIn(list, v)
	for _, x in ipairs(list) do if x == v then return true end end
	return false
end

function EDIT.add_item_set(e, notes)
	local itemsTab = B().itemsTab
	local set = itemsTab:NewItemSet()
	set.title = e.label or ("Item set " .. (#itemsTab.itemSetOrderList + 1))
	if e.copy ~= false then
		for slotName, slot in pairs(itemsTab.slots) do
			if not slot.nodeId then set[slotName] = { selItemId = slot.selItemId, active = slot.active } end
		end
	end
	if not isIn(itemsTab.itemSetOrderList, set.id) then table.insert(itemsTab.itemSetOrderList, set.id) end   -- newer PoB adds it itself
	itemsTab:SetActiveItemSet(set.id)
	itemsTab:AddUndoState()
	notes[#notes + 1] = ("Added item set %d (%s)%s and made it active"):format(#itemsTab.itemSetOrderList, set.title,
		e.copy ~= false and ", copied from the current gear" or ", empty")
end

function EDIT.switch_item_set(e, notes)
	local itemsTab = B().itemsTab
	local id, i = findOrdered(itemsTab.itemSetOrderList, itemsTab.itemSets, e.set, "item set")
	itemsTab:SetActiveItemSet(id)
	notes[#notes + 1] = ("Active item set: %d (%s)"):format(i, itemsTab.itemSets[id].title or "Default")
end

function EDIT.rename_item_set(e, notes)
	local itemsTab = B().itemsTab
	local id = e.set and findOrdered(itemsTab.itemSetOrderList, itemsTab.itemSets, e.set, "item set") or itemsTab.activeItemSetId
	itemsTab.itemSets[id].title = e.label
	notes[#notes + 1] = "Renamed item set to " .. tostring(e.label)
end

function EDIT.delete_item_set(e, notes)
	local itemsTab = B().itemsTab
	if #itemsTab.itemSetOrderList == 1 then error("Can't delete the only item set") end
	local id, i = findOrdered(itemsTab.itemSetOrderList, itemsTab.itemSets, e.set, "item set")
	table.remove(itemsTab.itemSetOrderList, i)
	itemsTab.itemSets[id] = nil
	if itemsTab.activeItemSetId == id then
		itemsTab.activeItemSet = nil -- don't write the deleted set back
		itemsTab:SetActiveItemSet(itemsTab.itemSetOrderList[1])
	end
	notes[#notes + 1] = "Deleted item set " .. i
end

function API.config_sets()
	local configTab = B().configTab
	local res = {}
	for i, id in ipairs(configTab.configSetOrderList) do
		local set = configTab.configSets[id]
		local values = {}
		for k, v in pairs(set.input) do
			if v ~= nil and v ~= false and v ~= "" and k ~= "customMods" then values[k] = num(v) end
		end
		res[#res + 1] = { index = i, title = set.title or "Default", active = id == configTab.activeConfigSetId,
			values = values }
	end
	return { configSets = res }
end

function EDIT.add_config_set(e, notes)
	local configTab = B().configTab
	local set = configTab:NewConfigSet(nil, e.label or ("Config " .. (#configTab.configSetOrderList + 1)))
	if e.copy ~= false then
		for k, v in pairs(configTab.input) do set.input[k] = v end
		for k, v in pairs(configTab.placeholder) do set.placeholder[k] = v end
	end
	for k, v in pairs(e.values or {}) do
		if v == json.null then v = nil end
		set.input[k] = v
	end
	if not isIn(configTab.configSetOrderList, set.id) then table.insert(configTab.configSetOrderList, set.id) end   -- newer PoB adds it itself
	configTab:SetActiveConfigSet(set.id)
	configTab:AddUndoState()
	notes[#notes + 1] = ("Added config set %d (%s) and made it active"):format(#configTab.configSetOrderList, set.title)
end

function EDIT.switch_config_set(e, notes)
	local configTab = B().configTab
	local id, i = findOrdered(configTab.configSetOrderList, configTab.configSets, e.set, "config set")
	configTab:SetActiveConfigSet(id)
	notes[#notes + 1] = ("Active config set: %d (%s)"):format(i, configTab.configSets[id].title or "Default")
end

function EDIT.rename_config_set(e, notes)
	local configTab = B().configTab
	local id = e.set and findOrdered(configTab.configSetOrderList, configTab.configSets, e.set, "config set") or configTab.activeConfigSetId
	configTab.configSets[id].title = e.label
	notes[#notes + 1] = "Renamed config set to " .. tostring(e.label)
end

function EDIT.delete_config_set(e, notes)
	local configTab = B().configTab
	if #configTab.configSetOrderList == 1 then error("Can't delete the only config set") end
	local id, i = findOrdered(configTab.configSetOrderList, configTab.configSets, e.set, "config set")
	table.remove(configTab.configSetOrderList, i)
	configTab.configSets[id] = nil
	if configTab.activeConfigSetId == id then configTab:SetActiveConfigSet(configTab.configSetOrderList[1]) end
	notes[#notes + 1] = "Deleted config set " .. i
end

-------------------------------------------------------------------------------
-- Anoints
-------------------------------------------------------------------------------

local function anointsOn(item)
	local res = {}
	for _, list in ipairs({ item.enchantModLines or {}, item.implicitModLines or {}, item.explicitModLines or {} }) do
		for _, ml in ipairs(list) do
			local name = ml.line:match("^Allocates (.+)$")
			if name then res[#res + 1] = name end
		end
	end
	return res
end

local function withoutAnoints(item)
	local copy = new("Item"):Item(item:BuildRaw())
	for i = #copy.enchantModLines, 1, -1 do
		if copy.enchantModLines[i].line:match("^Allocates ") then table.remove(copy.enchantModLines, i) end
	end
	copy:BuildAndParseRaw()
	return copy
end

function API.rank_anoints(p)
	local build = B()
	local spec = build.spec
	local itemsTab = build.itemsTab
	local slotName = p.slot or "Amulet"
	local slot = itemsTab.slots[slotName]
	local item = slot and slot.selItemId ~= 0 and itemsTab.items[slot.selItemId] or nil
	if item and (not (item.base.type == "Amulet" or item.canBeAnointed) or item.base.subType == "Talisman") then
		error(("%s (%s) can't be anointed%s"):format(slotName, item.name or "item",
			item.base.subType == "Talisman" and ": talismans take no anoints" or ""), 0)
	end
	local weights = p.weights
	if not weights or next(weights) == nil then weights = { [defaultMetric()] = 1, TotalEHP = 0.5 } end
	local calcFunc = build.calcsTab:GetMiscCalculator()
	local current = item and anointsOn(item) or {}
	local baseOverride = {}
	if item and #current > 0 and p.replace_current ~= false then
		baseOverride = { repSlotName = slotName, repItem = withoutAnoints(item) }
	end
	local baseOut = calcFunc(baseOverride, weights.FullDPS ~= nil)
	local bases = {}
	for stat in pairs(weights) do bases[stat] = readStat(baseOut, stat) end
	local results = {}
	for _, node in pairs(spec.nodes) do
		if node.recipe and #node.recipe > 0 and node.type == "Notable" and not node.alloc and not node.ascendancyName then
			local override = { addNodes = { [node] = true } }
			for k, v in pairs(baseOverride) do override[k] = v end
			local out = calcFunc(override, weights.FullDPS ~= nil)
			local score = weightedScore(weights, bases, out)
			local changes = {}
			for stat in pairs(weights) do
				local a, b = readStat(out, stat), bases[stat]
				if a and b then changes[stat] = { change = a - b, pct = b ~= 0 and (a - b) / math.abs(b) * 100 or nil } end
			end
			results[#results + 1] = { name = node.dn, oils = node.recipe, score = score, changes = changes, stats = node.sd }
		end
	end
	table.sort(results, function(a, b) return a.score > b.score end)
	local limit = p.limit or 15
	while #results > limit do table.remove(results) end
	return {
		slot = slotName, item = item and item.name or nil, currentAnoints = current,
		comparedAgainst = (#current > 0 and p.replace_current ~= false) and "the item without its current anoint" or "the current build",
		weights = weights, results = results,
		note = "Apply with an anoint edit. Notables you already have allocated are left out.",
	}
end

function EDIT.anoint(e, notes)
	local build = B()
	local itemsTab = build.itemsTab
	local slotName = e.slot or "Amulet"
	local slot = itemsTab.slots[slotName]
	local item = slot and slot.selItemId ~= 0 and itemsTab.items[slot.selItemId]
	if not item then error("Nothing equipped in " .. slotName) end
	local node = resolveNode(e.node)
	if not node or not node.recipe or #node.recipe == 0 then error(tostring(e.node) .. " can't be anointed") end
	if not (item.base.type == "Amulet" or item.canBeAnointed) or item.base.subType == "Talisman" then
		error(slotName .. " item can't be anointed")
	end
	local newItem = withoutAnoints(item)
	table.insert(newItem.enchantModLines, 1, { crafted = true, line = "Allocates " .. node.dn })
	newItem:BuildAndParseRaw()
	itemsTab:AddItem(newItem, true)
	slot:SetSelItemId(newItem.id)
	itemsTab:PopulateSlots()
	itemsTab:AddUndoState()
	notes[#notes + 1] = ("Anointed %s with %s (oils: %s)"):format(slotName, node.dn, table.concat(node.recipe, ", "))
end

-------------------------------------------------------------------------------
-- Cluster jewels
-------------------------------------------------------------------------------

local CLUSTER_SOCKETS = { Large = 2, Medium = 1, Small = 0 }
local CLUSTER_NOTABLE_LIMIT = { Large = 3, Medium = 2, Small = 1 }

local function clusterJewelData(size)
	local name = (size or "Large"):gsub("^%l", string.upper) .. " Cluster Jewel"
	local jd = B().data.clusterJewels.jewels[name]
	if not jd then error("Cluster jewel size must be Large, Medium or Small", 0) end
	return name, jd
end

local function findClusterSkill(jd, ref)
	local want = tostring(ref):lower()
	for tag, sk in pairs(jd.skills) do
		local enchant = table.concat(sk.enchant or {}, " "):lower()
		if tag:lower() == want or sk.name:lower() == want or enchant:find(want, 1, true) then return tag, sk end
	end
end

-- Notables a cluster jewel with this enchant can roll
local function clusterNotables(skillTag, ilvl)
	local res = {}
	for modId, mod in pairs(B().data.itemMods.JewelCluster or {}) do
		local name = mod[1] and mod[1]:match("^1 Added Passive Skill is (.+)$")
		if name and (mod.level or 1) <= (ilvl or 84) then
			for i, key in ipairs(mod.weightKey or {}) do
				if key == skillTag then
					if (mod.weightVal[i] or 0) > 0 then res[name] = { modId = modId, type = mod.type, level = mod.level } end
					break
				end
			end
		end
	end
	return res
end

function API.cluster_jewel_options(p)
	local name, jd = clusterJewelData(p.size)
	local tree = B().spec.tree
	if not p.skill then
		local skills = {}
		for tag, sk in pairs(jd.skills) do
			skills[#skills + 1] = { name = sk.name, tag = tag, enchant = sk.enchant and sk.enchant[1] }
		end
		table.sort(skills, function(a, b) return a.name < b.name end)
		return { jewel = name, passives = { min = jd.minNodes, max = jd.maxNodes },
			sockets = CLUSTER_SOCKETS[jd.size], maxNotables = CLUSTER_NOTABLE_LIMIT[jd.size], skills = skills }
	end
	local tag, sk = findClusterSkill(jd, p.skill)
	if not tag then error("No " .. name .. " enchant matching '" .. tostring(p.skill) .. "'", 0) end
	local list = {}
	for nName, info in pairs(clusterNotables(tag, p.item_level)) do
		local node = tree.clusterNodeMap and tree.clusterNodeMap[nName]
		list[#list + 1] = { name = nName, affix = info.type, level = info.level, stats = node and node.sd or nil }
	end
	table.sort(list, function(a, b) return a.name < b.name end)
	return { jewel = name, skill = sk.name, enchant = sk.enchant and sk.enchant[1], notables = list,
		note = ("A %s can have up to %d notables (at most 2 prefix and 2 suffix notables)."):format(name,
			CLUSTER_NOTABLE_LIMIT[jd.size]) }
end

-- Nodes a socketed cluster jewel added (PoB's own subgraph record), incl. its nested sockets
local function clusterSubgraphNodes(socket)
	local spec = B().spec
	for _, sg in pairs(spec.subGraphs or {}) do
		if sg.parentSocket and sg.parentSocket.id == socket.id then
			local out = {}
			for _, n in ipairs(sg.nodes or {}) do
				if n.type ~= "Mastery" then out[#out + 1] = n end
			end
			return out
		end
	end
	return {}
end

function EDIT.create_cluster_jewel(e, notes)
	if gameId() ~= "poe1" then error("Cluster jewels don't exist in Path of Exile 2", 0) end
	local build = B()
	local spec = build.spec
	local socket = resolveNode(tostring(e.socket or ""):gsub("^Jewel ", ""))
	if not socket or not socket.expansionJewel then
		error("Not a cluster jewel socket: " .. tostring(e.socket) .. " (use find_passive_nodes 'Jewel Socket'; "
			.. "outer sockets take Large, Medium or Small jewels)")
	end
	local socketSize = socket.expansionJewel.size
	local size = e.size or ({ [2] = "Large", [1] = "Medium", [0] = "Small" })[socketSize]
	local name, jd = clusterJewelData(size)
	if jd.sizeIndex > socketSize then error(("%s doesn't fit this socket"):format(name)) end
	local tag, sk = findClusterSkill(jd, e.skill or "")
	if not tag then error("No " .. name .. " enchant matching '" .. tostring(e.skill) .. "' (see list_cluster_jewel_options)") end
	local ilvl = e.item_level or 84
	local passives = e.passives or jd.minNodes
	if passives < jd.minNodes or passives > jd.maxNodes then
		error(("%s has %d-%d passives"):format(name, jd.minNodes, jd.maxNodes))
	end
	local allowed = clusterNotables(tag, ilvl)
	local picked = e.notables or {}
	if #picked > CLUSTER_NOTABLE_LIMIT[jd.size] then
		error(("%s can have at most %d notables"):format(name, CLUSTER_NOTABLE_LIMIT[jd.size]))
	end
	local nPrefix, nSuffix = 0, 0
	for _, nName in ipairs(picked) do
		local found
		for an, info in pairs(allowed) do
			if an:lower() == tostring(nName):lower() then found = info nName = an break end
		end
		if not found then error(("%s can't roll on a %s with %s"):format(nName, name, sk.name)) end
		if found.type == "Prefix" then nPrefix = nPrefix + 1 else nSuffix = nSuffix + 1 end
	end
	if nPrefix > 2 or nSuffix > 2 then error("Too many prefix or suffix notables (max 2 of each)") end

	if not socket.alloc then
		if not socket.path then error("Socket is not reachable") end
		spec:AllocNode(socket)
	end
	local sockets = e.sockets or CLUSTER_SOCKETS[jd.size]
	local lines = { "Rarity: RARE", e.name or "Crafted Cluster", name, "Item Level: " .. ilvl }
	local implicit = { "{enchant}Adds " .. passives .. " Passive Skills" }
	if sockets > 0 then
		implicit[#implicit + 1] = ("{enchant}%d Added Passive Skill%s %s Jewel Socket%s"):format(sockets,
			sockets == 1 and "" or "s", sockets == 1 and "is a" or "are", sockets == 1 and "" or "s")
	end
	for _, l in ipairs(sk.enchant or {}) do implicit[#implicit + 1] = "{enchant}" .. l end
	lines[#lines + 1] = "Implicits: " .. #implicit
	for _, l in ipairs(implicit) do lines[#lines + 1] = l end
	for _, nName in ipairs(picked) do lines[#lines + 1] = "1 Added Passive Skill is " .. nName end
	for _, l in ipairs(e.mods or {}) do lines[#lines + 1] = l end
	local item = new("Item"):Item(table.concat(lines, "\n"))
	if not item.clusterJewel then error("PoB did not recognise the cluster jewel") end
	item:BuildModList()

	local itemsTab = build.itemsTab
	local slot = itemsTab.sockets[socket.id]
	itemsTab:AddItem(item, true)
	slot:SetSelItemId(item.id)
	itemsTab:PopulateSlots()
	itemsTab:AddUndoState()
	rebuild()
	spec = B().spec
	socket = spec.nodes[socket.id]

	-- Allocate the new passives
	local mode = e.allocate or "notables"
	local usedBefore = spec:CountAllocNodes()
	if mode == "all" then
		for _, n in ipairs(clusterSubgraphNodes(socket)) do
			if not n.alloc then
				n.alloc = true
				spec.allocNodes[n.id] = n
			end
		end
		spec:BuildAllDependsAndPaths()
	elseif mode == "notables" then
		-- cheapest first; paths change after each allocation
		for _ = 1, 10 do
			local best
			for _, n in ipairs(clusterSubgraphNodes(socket)) do
				if n.type == "Notable" and not n.alloc and n.path and (not best or #n.path < #best.path) then best = n end
			end
			if not best then break end
			spec:AllocNode(best)
		end
	end
	local count = spec:CountAllocNodes() - usedBefore
	spec:AddUndoState()
	notes[#notes + 1] = ("Socketed %s (%s, %d passives%s) in %s; %d passive point%s allocated"):format(name, sk.name,
		passives, #picked > 0 and (": " .. table.concat(picked, ", ")) or "", "Jewel " .. socket.id, count,
		count == 1 and "" or "s")
end

-------------------------------------------------------------------------------
-- Gear upgrades: the single mod changes per slot that gain the most
-------------------------------------------------------------------------------

local GEAR_SLOTS = { "Weapon 1", "Weapon 2", "Helmet", "Body Armour", "Gloves", "Boots",
	"Amulet", "Ring 1", "Ring 2", "Belt" }

-- A copy of `item` with explicit line `removeIdx` taken out (if any) and `addLine` added (if any)
local function itemVariant(item, removeIdx, addLine)
	local copy = new("Item"):Item(item:BuildRaw())
	copy.crafted = false  -- keep edited explicit lines instead of re-crafting from affix ids
	if removeIdx then table.remove(copy.explicitModLines, removeIdx) end
	if addLine then table.insert(copy.explicitModLines, { line = addLine, mods = {} }) end
	copy:BuildAndParseRaw()
	copy:BuildModList()
	return copy
end

function API.gear_upgrades(p)
	local build = B()
	local itemsTab = build.itemsTab
	local weights = p.weights
	if not weights or next(weights) == nil then weights = { [defaultMetric()] = 1, TotalEHP = 0.5 } end
	local maxTier = p.max_tier or 2
	local roll = p.roll or 0.5
	local perSlot = p.per_slot or 3
	local calcFunc, base = build.calcsTab:GetMiscCalculator()
	local useFull = weights.FullDPS ~= nil
	local bases = {}
	for stat in pairs(weights) do
		bases[stat] = readStat(base, stat)
		if bases[stat] == nil then error(("Unknown or non-numeric stat '%s'"):format(stat), 0) end
	end
	local keyStats = { defaultMetric(), "TotalEHP", "Life", "PhysicalMaximumHitTaken", "LightningMaximumHitTaken",
		"FireResist", "ColdResist", "LightningResist", "ChaosResist" }
	local function changesOf(out)
		local ch = {}
		for _, k in ipairs(keyStats) do
			local b, a = readStat(base, k), readStat(out, k)
			if b and a and math.abs(a - b) > 1e-6 then
				ch[k] = { before = num(b), after = num(a), pct = b ~= 0 and math.floor((a - b) / math.abs(b) * 10000 + 0.5) / 100 or nil }
			end
		end
		return ch
	end
	local wanted = {}
	for _, sl in ipairs(p.slots or {}) do wanted[sl] = true end
	local results, skipped = {}, {}
	for _, slotName in ipairs(GEAR_SLOTS) do
		local slot = itemsTab.slots[slotName]
		local item = slot and slot.selItemId and slot.selItemId ~= 0 and itemsTab.items[slot.selItemId]
		if (not p.slots or wanted[slotName]) and item then
			if item.rarity ~= "RARE" then
				skipped[#skipped + 1] = { slot = slotName, item = item.name, reason = item.rarity:lower() .. " item" }
			elseif item.corrupted or item.mirrored then
				skipped[#skipped + 1] = { slot = slotName, item = item.name,
					reason = (item.corrupted and "corrupted" or "mirrored") .. " (can't be modified; replace it instead)" }
			else
				-- What each current explicit line is worth, and which affix type it is
				local lines = {}
				for i, ml in ipairs(item.explicitModLines) do
					if not ml.crafted and not ml.fractured then lines[#lines + 1] = { idx = i, line = ml.line } end
				end
				local probe = blankRare(item.baseName, 86)
				local matched = matchModLines(probe, (function() local t = {} for _, l in ipairs(lines) do t[#t + 1] = l.line end return t end)(), 86)
				local typeOf, groupsPresent = {}, {}
				for _, m in ipairs(matched) do
					for _, ln in ipairs(m.lines) do typeOf[ln] = m.type end
					groupsPresent[m.group] = true
				end
				local count = { Prefix = 0, Suffix = 0 }
				for _, l in ipairs(lines) do
					l.type = typeOf[l.line]
					if l.type then count[l.type] = count[l.type] + 1 end
					local out = calcFunc({ repSlotName = slotName, repItem = itemVariant(item, l.idx, nil) }, useFull)
					l.value = -weightedScore(weights, bases, out)  -- score lost by removing it
				end
				local limit = (probe.affixLimit or 6) / 2
				local weakest = {}
				for _, l in ipairs(lines) do
					if l.type and (not weakest[l.type] or l.value < weakest[l.type].value) then weakest[l.type] = l end
				end
				-- Candidate mods: top tiers of each group not on the item yet
				local _, byGroup = modPool(probe, 86)
				local cands = {}
				for g, list in pairs(byGroup) do
					local grp = list[1].mod.group
					if not groupsPresent[grp] then
						for _, m in ipairs(list) do
							if m.allowed and m.tier <= maxTier and #m.mod == 1 then
								local text = itemLib.applyRange(m.mod[1], roll)
								local removeLine
								if count[m.mod.type] >= limit then removeLine = weakest[m.mod.type] end
								if count[m.mod.type] < limit or removeLine then
									local ok, out = pcall(calcFunc, { repSlotName = slotName,
										repItem = itemVariant(item, removeLine and removeLine.idx, text) }, useFull)
									if ok then
										local sc = weightedScore(weights, bases, out)
										if sc > 0 then
											local uncaps = {}
											for _, el in ipairs({ "Fire", "Cold", "Lightning" }) do
												local cap = resistCap(el)
												local b, a = readStat(base, el .. "Resist") or 0, readStat(out, el .. "Resist") or 0
												if b >= cap and a < cap then uncaps[#uncaps + 1] = ("%s resistance drops to %d%%"):format(el, a) end
											end
											cands[#cands + 1] = { slot = slotName, item = item.name, add = text, addId = m.id, tier = m.tier,
												type = m.mod.type, replaces = removeLine and removeLine.line or nil,
												score = math.floor(sc * 100 + 0.5) / 100, changes = changesOf(out),
												warning = #uncaps > 0 and (table.concat(uncaps, "; ") .. " (re-cap it elsewhere)") or nil }
										end
									end
								end
							end
						end
					end
				end
				table.sort(cands, function(a, b) return a.score > b.score end)
				for i = 1, math.min(perSlot, #cands) do results[#results + 1] = cands[i] end
			end
		end
	end
	table.sort(results, function(a, b) return a.score > b.score end)
	return { weights = weights, roll = roll, maxTier = maxTier, upgrades = results, skipped = skipped,
		note = "Each upgrade swaps one mod: the new mod goes in a free affix slot, or replaces the weakest mod of the same type (prefix/suffix). Score is the weighted % gain. Search the trade site for the item with the new mod (trade_search) to price it." }
end

-- Every unique that fits a gear slot and scores better there than what is equipped.
-- Uniques are built with PoB's default (mid) rolls and their latest variant.
function API.unique_upgrades(p)
	local build = B()
	local itemsTab = build.itemsTab
	local weights = p.weights
	if not weights or next(weights) == nil then weights = { [defaultMetric()] = 1, TotalEHP = 0.5 } end
	local calcFunc, base = build.calcsTab:GetMiscCalculator()
	local useFull = weights.FullDPS ~= nil
	local bases = {}
	for stat in pairs(weights) do
		bases[stat] = readStat(base, stat)
		if bases[stat] == nil then error(("Unknown or non-numeric stat '%s'"):format(stat), 0) end
	end
	local keyStats = { defaultMetric(), "TotalEHP", "Life", "PhysicalMaximumHitTaken", "LightningMaximumHitTaken" }
	local wanted
	if p.slots and #p.slots > 0 then
		wanted = {}
		for _, sl in ipairs(p.slots) do wanted[sl] = true end
	end
	local minScore = p.min_score or 0.5
	local maxLoss = p.max_loss or 5
	local level = build.characterLevel or 100
	local results, tested = {}, 0
	for _, slotName in ipairs(GEAR_SLOTS) do
		local slot = itemsTab.slots[slotName]
		if slot and (not wanted or wanted[slotName]) then
			local cur = slot.selItemId and slot.selItemId ~= 0 and itemsTab.items[slot.selItemId]
			for _, src in pairs(main.uniqueDB.list) do
				local okFit, fits = pcall(itemsTab.IsItemValidForSlot, itemsTab, src, slotName)
				local req = src.requirements and src.requirements.level or 0
				if okFit and fits and req <= level and not (cur and cur.title == src.title) then
					local okItem, item = pcall(function()
						local it = new("Item"):Item(src:BuildRaw())
						it:NormaliseQuality()
						it:BuildModList()
						return it
					end)
					if okItem then
						local ok, out = pcall(calcFunc, { repSlotName = slotName, repItem = item }, useFull)
						tested = tested + 1
						if ok then
							local sc = weightedScore(weights, bases, out)
							if sc >= minScore then
								local ch, worst = {}, 0
								for _, k in ipairs(keyStats) do
									local b, a = readStat(base, k), readStat(out, k)
									if b and a and b ~= 0 and math.abs(a - b) > 1e-6 then
										ch[k] = math.floor((a - b) / math.abs(b) * 1000 + 0.5) / 10
										worst = math.min(worst, ch[k])
									end
								end
								local warn = {}
								-- an "upgrade" may not cost more than max_loss % of any key stat
								if worst < -maxLoss then sc = -1 end
							end
							if sc >= minScore then
								local ch = {}
								for _, k in ipairs(keyStats) do
									local b, a = readStat(base, k), readStat(out, k)
									if b and a and b ~= 0 and math.abs(a - b) > 1e-6 then
										ch[k] = math.floor((a - b) / math.abs(b) * 1000 + 0.5) / 10
									end
								end
								local warn = {}
								for _, el in ipairs({ "Fire", "Cold", "Lightning" }) do
									local cap = resistCap(el)
									local b, a = readStat(base, el .. "Resist") or 0, readStat(out, el .. "Resist") or 0
									if b >= cap and a < cap then warn[#warn + 1] = ("%s resistance drops to %d%%"):format(el, a) end
								end
								local broken = false
								for _, attr in ipairs({ "Str", "Dex", "Int" }) do
									local have, need = readStat(out, attr) or 0, readStat(out, "Req" .. attr) or 0
									local wasShort = (readStat(base, "Req" .. attr) or 0) > (readStat(base, attr) or 0)
									if need > have then
										-- PoB keeps calculating gems and gear you no longer have the attributes
										-- for, so a swap that breaks a requirement is not a real upgrade
										if not wasShort then broken = true end
										warn[#warn + 1] = ("needs %d %s (has %d)"):format(need, attr, have)
									end
								end
								if not broken then results[#results + 1] = { slot = slotName, name = src.title, base = src.baseName,
									replaces = cur and cur.name or nil, score = math.floor(sc * 100 + 0.5) / 100,
									pct = ch, levelReq = req > 0 and req or nil,
									warning = #warn > 0 and table.concat(warn, "; ") or nil } end
							end
						end
					end
				end
			end
		end
	end
	table.sort(results, function(a, b) return a.score > b.score end)
	return { weights = weights, tested = tested, upgrades = results }
end

-------------------------------------------------------------------------------
-- Config audit: what each switched-on Configuration condition is worth
-------------------------------------------------------------------------------

-- Settings that describe the scenario rather than a condition the build must maintain
local CONFIG_SETUP_VARS = {
	bandit = true, enemyIsBoss = true, resistancePenalty = true, pantheonMajorGod = true,
	pantheonMinorGod = true, enemySizePreset = true, presetBossSkills = true, repeatMode = true,
	resourceGainMode = true, doomBlastSource = true, plagueBearerState = true, customMods = true,
	ChanceToIgnoreEnemyPhysicalDamageReductionMode = true, GamblesprintMovementSpeed = true,
	DisableEHPGainOnBlock = true, meleeDistance = true, projectileDistance = true,
}

function API.config_audit(p)
	local build = B()
	local configTab = build.configTab
	local labels, defaults = {}, {}
	for _, varData in ipairs(LoadModule("Modules/ConfigOptions")) do
		if varData.var then
			labels[varData.var] = cleanText(varData.label or varData.var)
			defaults[varData.var] = varData.defaultState or varData.defaultIndex and nil
		end
	end
	local stats = (p.stats and #p.stats > 0) and p.stats
		or { defaultMetric(), "TotalEHP", "PhysicalMaximumHitTaken", "LightningMaximumHitTaken" }
	local function read()
		local out, r = output(), {}
		for _, k in ipairs(stats) do r[k] = readStat(out, k) end
		return r
	end
	rebuild()
	local base = read()
	local vars = {}
	for var, v in pairs(configTab.input) do
		if not CONFIG_SETUP_VARS[var] and not var:match("^enemy") and labels[var] ~= nil
			and (v == true or (type(v) == "number" and v ~= 0)) then
			vars[#vars + 1] = var
		end
	end
	table.sort(vars)
	local rows, quiet = {}, {}
	for _, var in ipairs(vars) do
		local old = configTab.input[var]
		configTab.input[var] = (old == true) and false or nil
		configTab:BuildModList()
		rebuild()
		local now = read()
		configTab.input[var] = old
		local changes, biggest = {}, 0
		for _, k in ipairs(stats) do
			local b, a = base[k], now[k]
			if b and a and a ~= b then
				local pct = b ~= 0 and (a - b) / math.abs(b) * 100 or 0
				changes[k] = { before = num(b), after = num(a), pct = math.floor(pct * 100 + 0.5) / 100 }
				biggest = math.max(biggest, math.abs(pct))
			end
		end
		if next(changes) then
			rows[#rows + 1] = { var = var, label = labels[var], value = old, changes = changes, impact = biggest }
		else
			quiet[#quiet + 1] = var
		end
	end
	configTab:BuildModList()
	rebuild()
	table.sort(rows, function(a, b) return a.impact > b.impact end)
	for _, r in ipairs(rows) do r.impact = nil end
	return { stats = stats, base = base, conditions = rows, noEffect = quiet,
		note = "Each row switches one condition off (or back to its default) and shows the change. "
			.. "Keep a condition only if the build really maintains it in play." }
end

-------------------------------------------------------------------------------
-- Game-data overviews (read live from the tree data)
-------------------------------------------------------------------------------

function API.ascendancy_notables(p)
	local spec = B().spec
	local want = p.ascendancy and tostring(p.ascendancy):lower()
	local byAsc = {}
	for _, node in pairs(spec.nodes) do
		local asc = node.ascendancyName
		if asc and node.type == "Notable" and (not want or asc:lower() == want) then
			byAsc[asc] = byAsc[asc] or {}
			table.insert(byAsc[asc], { name = node.dn, stats = node.sd })
		end
	end
	-- Which class each ascendancy belongs to
	local classOf = {}
	for ascName, entry in pairs(spec.tree.ascendNameMap or {}) do
		classOf[ascName] = entry.class and entry.class.name
	end
	for _, class in pairs(spec.tree.classes) do
		for ascId, asc in pairs(class.classes or {}) do
			if ascId ~= 0 and asc.name and not classOf[asc.name] then classOf[asc.name] = class.name end
		end
	end
	local res = {}
	for asc, list in pairs(byAsc) do
		table.sort(list, function(a, b) return a.name < b.name end)
		local cls = classOf[asc]
		if not cls or cls == "alternate_ascendancies" then cls = "Bloodline (any class)" end
		res[#res + 1] = { ascendancy = asc, class = cls, notables = list }
	end
	table.sort(res, function(a, b)
		if (a.class or "") ~= (b.class or "") then return (a.class or "") < (b.class or "") end
		return a.ascendancy < b.ascendancy
	end)
	if want and #res == 0 then error("No ascendancy named " .. tostring(p.ascendancy) .. " (see list_classes)", 0) end
	return { treeVersion = spec.treeVersion, ascendancies = res }
end

-- Where each target stands and what holds it up. For every target: its value, how far above
-- (or below) the minimum it is, the value over the cap where PoB tracks one (block,
-- suppression, resists), its largest sources, and the allocated tree picks that hold it up
-- most (what the stat would drop to without each one). Targets are listed tightest first,
-- so the first rows are the ones a tree change is most likely to break.
function API.target_report(p)
	local build = B()
	local spec = build.spec
	local out = output()
	local targets = p.targets or {}
	local metric = p.metric or defaultMetric()
	local picks = {}
	for id, node in pairs(spec.allocNodes) do
		if (node.type == "Notable" or node.type == "Keystone" or node.type == "Mastery")
			and not node.ascendancyName then
			picks[#picks + 1] = node
		end
	end
	local calcFunc = build.calcsTab:GetMiscCalculator()
	local without = {}
	for _, node in ipairs(picks) do
		local ok, o = pcall(calcWithRemoval, calcFunc, { removeNodes = { [node] = true } }, false)
		if ok then without[node] = o end
	end
	local function holders(stat, value)
		local rows = {}
		for node, o in pairs(without) do
			local v = readStat(o, stat) or 0
			if value - v > 1e-6 then
				rows[#rows + 1] = { node = node.dn, id = node.id, type = node.type, without = num(v),
					dropPct = value ~= 0 and math.floor((value - v) / math.abs(value) * 1000 + 0.5) / 10 or nil }
			end
		end
		table.sort(rows, function(a, b) return (a.without or 0) < (b.without or 0) end)
		while #rows > (p.top or 5) do table.remove(rows) end
		return rows
	end
	local rows = {}
	for stat, t in pairs(targets) do
		t = tonumber(t) or 0
		local v = readStat(out, stat) or 0
		local row = { stat = stat, target = num(t), value = num(v), met = v >= t,
			slackPct = t ~= 0 and math.floor((v - t) / math.abs(t) * 1000 + 0.5) / 10 or nil }
		local over = readStat(out, stat .. "OverCap")
		local max = readStat(out, stat .. "Max")
		if over or max then row.cap = max and num(max) or nil; row.overCap = over and num(over) or nil end
		row.heldUpBy = holders(stat, v)
		local okE, ex = pcall(API.explain_stat, { stat = stat, limit = p.sources or 5 })
		if okE and ex then row.sources = ex.sources end
		rows[#rows + 1] = row
	end
	table.sort(rows, function(a, b) return (a.slackPct or 0) < (b.slackPct or 0) end)
	local mv = readStat(out, metric) or 0
	return {
		metric = { stat = metric, value = num(mv), heldUpBy = holders(metric, mv) },
		targets = rows,
		tightest = rows[1] and rows[1].stat or nil,
		note = "heldUpBy: the allocated notables, keystones and masteries the stat depends on most, with its value without each one",
	}
end

-- Compare the current tree with another build's (p.xml): picks only one of them has, and the
-- headline stats of both. The current build is left as it was.
function API.compare_trees(p)
	if not p.xml then error("compare_trees needs `xml` (the other build)", 0) end
	local keys = { "FullDPS", "CombinedDPS", "Life", "LifeUnreserved", "EnergyShield", "Mana", "ManaUnreserved",
		"TotalEHP", "PhysicalMaximumHitTaken", "FireMaximumHitTaken", "ColdMaximumHitTaken",
		"LightningMaximumHitTaken", "ChaosMaximumHitTaken", "BlockChance", "SpellBlockChance",
		"SpellSuppressionChance", "Armour", "Evasion" }
	for _, k in ipairs(p.stats or {}) do keys[#keys + 1] = k end
	local function snap()
		local t = API.tree({})
		return { tree = t, stats = pickStats(keys), points = B().spec:CountAllocNodes() }
	end
	local build = B()
	local name = build.buildName
	local mine = build:SaveDB("code")
	local a = snap()
	main:SetMode("BUILD", false, "compare", p.xml)
	frame()
	local okB, b = pcall(snap)
	main:SetMode("BUILD", false, name, mine)
	frame()
	if not okB then error("could not read the other build: " .. tostring(b), 0) end
	local function diffList(x, y)
		local inY, res = {}, {}
		for _, v in ipairs(y or {}) do inY[v] = true end
		for _, v in ipairs(x or {}) do if not inY[v] then res[#res + 1] = v end end
		return res
	end
	local res = { current = {}, other = {}, points = { current = a.points, other = b.points }, stats = {} }
	for _, k in ipairs({ "keystones", "notables", "masteries", "ascendancyNodes" }) do
		res.current[k] = diffList(a.tree[k], b.tree[k])
		res.other[k] = diffList(b.tree[k], a.tree[k])
	end
	for _, k in ipairs(keys) do
		local x, y = a.stats[k], b.stats[k]
		if x or y then
			res.stats[k] = { current = x, other = y,
				ratio = (type(x) == "number" and type(y) == "number" and y ~= 0) and math.floor(x / y * 1000 + 0.5) / 1000 or nil }
		end
	end
	res.ascendancy = { current = a.tree.ascendancy, other = b.tree.ascendancy }
	res.smallPassives = { current = a.tree.smallPassives, other = b.tree.smallPassives }
	res.note = "current/other list the picks only that build has; stats.ratio = current / other"
	return res
end

-- Names and types of tree nodes by id (p.ids), e.g. to read a downloaded character's passives
function API.node_names(p)
	local nodes = B().spec.tree.nodes
	local res = {}
	for _, id in ipairs(p.ids or {}) do
		local node = nodes[tonumber(id)]
		if node then
			res[tostring(id)] = { name = node.dn, type = node.type, ascendancy = node.ascendancyName or nil }
		end
	end
	return res
end

function API.keystones()
	local spec = B().spec
	local res = {}
	for _, node in pairs(spec.nodes) do
		if node.type == "Keystone" and not node.ascendancyName and not node.isProxy and not node.expansionSkill then
			res[#res + 1] = { name = node.dn, stats = node.sd, allocated = node.alloc or nil,
				pathCost = (not node.alloc and node.path) and pathCostOf(node) or nil }
		end
	end
	table.sort(res, function(a, b) return a.name < b.name end)
	return { treeVersion = spec.treeVersion, keystones = res }
end

-------------------------------------------------------------------------------
-- Exact tree optimiser support (optimizer.py): the tree as a graph with every node's
-- measured stat change, and a way to set a whole allocation at once
-------------------------------------------------------------------------------

-- Allocated nodes on the current route from the class start to every socket holding a jewel
-- that grows with distance (Split Personality): a shorter route would weaken the jewel
local function distanceRouteNodes()
	local build = B()
	local spec, itemsTab = build.spec, build.itemsTab
	local startId = spec.curClass.startNodeId
	local keep = {}
	for id, node in pairs(spec.allocNodes) do
		if node.type == "Socket" and id < 65536 then
			local slot = itemsTab.slots["Jewel " .. id]
			local item = slot and itemsTab.items[slot.selItemId]
			if item and item.jewelData and item.jewelData.jewelIncEffectFromClassStart then
				local prev, queue, o, found = { [id] = false }, { node }, 1, nil
				while o <= #queue and not found do
					local cur = queue[o]; o = o + 1
					for _, other in ipairs(cur.linked) do
						if other.id == startId then found = cur break end
						if other.alloc and cur.type ~= "Mastery" and other.type ~= "ClassStart" and other.type ~= "AscendClassStart" and prev[other.id] == nil then
							prev[other.id] = cur.id; queue[#queue + 1] = other
						end
					end
				end
				local c = found and found.id
				while c do keep[c] = true c = prev[c] or nil end
			end
		end
	end
	return keep
end

-- p.stats: stat names to measure. p.keep / p.require / p.avoid: node refs.
-- p.include_keystones: unallocated keystones become candidates.
-- p.radius: only nodes within this many links of the allocated tree (default: whole tree).
-- Returns the stats now, the point budget and one row per tree node:
--   {id, type, alloc, fixed, leap, links, d = deltas aligned with stats, m = mastery effects}
-- d is the change from adding the node to the current tree (unallocated) or what removing it
-- costs (allocated). Masteries carry one row per effect: {e, d, sel}.
function API.tree_model(p)
	local build = B()
	local spec = build.spec
	local calcFunc, base = build.calcsTab:GetMiscCalculator()
	local granted = build.calcsTab.mainEnv.grantedPassives or {}
	-- "@dps" is the build's main damage stat; with p.lenient, stats that are missing or not
	-- finite (a Chaos Inoculation build's chaos max hit) are left out instead of failing
	local stats, baseVals, dropped = {}, {}, {}
	for _, s in ipairs(p.stats or {}) do
		if s == "@dps" then s = defaultMetric() end
		local v = readStat(base, s)
		if v == nil then
			if not p.lenient then error(("Unknown or non-numeric stat '%s'"):format(s), 0) end
			dropped[#dropped + 1] = s
		else
			stats[#stats + 1] = s
			baseVals[#stats] = v
		end
	end
	local useFull = false
	for _, s in ipairs(stats) do if s == "FullDPS" then useFull = true end end
	local function delta(out, sign)
		local d, any = {}, false
		for i, s in ipairs(stats) do
			local v = (readStat(out, s) or 0) - baseVals[i]
			if sign < 0 then v = -v end
			if math.abs(v) < 1e-9 then v = 0 else any = true end
			d[i] = v
		end
		return any and d or nil
	end
	local refSet = function(list)
		local set = {}
		for _, ref in ipairs(list or {}) do
			local r = type(ref) == "table" and ref.node or ref
			local n = resolveNode(r)
			if not n then error("Unknown node: " .. tostring(r), 0) end
			set[n.id] = type(ref) == "table" and ref.effect or true
		end
		return set
	end
	if p.base_only then
		-- just the score's inputs (the timeless jewel finder scores trials with them)
		local base2 = {}
		for i, s in ipairs(stats) do base2[s] = baseVals[i] end
		return { stats = stats, dropped = #dropped > 0 and dropped or nil, base = base2, nodes = {},
			used = (pointsUsed(spec)), budget = pointBudget(), excludedPoints = 0, calcs = 0,
			required = { Str = num(base.ReqStr), Dex = num(base.ReqDex), Int = num(base.ReqInt) },
			reserved = { Mana = num(base.ManaReserved), Life = num(base.LifeReserved) } }
	end
	local keep, req, avoid = refSet(p.keep), refSet(p.require), refSet(p.avoid)
	local route = distanceRouteNodes()
	local startId = spec.curClass.startNodeId

	-- p.only: the model is limited to these nodes (leveling trees built from a final tree);
	-- p.mastery_effects = { [id] = effect }: those masteries offer just that effect
	local only
	if p.only then
		only = {}
		for _, id in ipairs(p.only) do only[tonumber(id)] = true end
	end
	-- which nodes the model covers
	local function inModel(node)
		if node.ascendancyName or node.isProxy or node.expansionSkill then return false end
		if node.id >= 65536 then return false end
		-- sockets inside a cluster jewel reuse tree socket ids but hang off the cluster
		if node.expansionJewel and node.expansionJewel.parent then return false end
		if node.type == "AscendClassStart" then return false end
		-- an allocated start of another class is a root too (Ascendant's "Path of the ...")
		if node.type == "ClassStart" then return node.id == startId or node.alloc == true end
		if granted[node.id] and not node.alloc then return false end
		if node.type == "Keystone" and not node.alloc and not p.include_keystones and not req[node.id]
			and not (only and only[node.id]) then return false end
		if node.type == "Mastery" and node.overrideType ~= "AlternateMastery" and not (node.masteryEffects and #node.masteryEffects > 0) then return false end
		if not node.linked or #node.linked == 0 then return false end
		return true
	end
	local within
	if p.radius then
		within = {}
		local frontier = {}
		for id, n in pairs(spec.allocNodes) do within[id] = true frontier[#frontier + 1] = n end
		for _ = 1, p.radius do
			local nxt = {}
			for _, n in ipairs(frontier) do
				for _, o in ipairs(n.linked) do
					if not within[o.id] then within[o.id] = true nxt[#nxt + 1] = o end
				end
			end
			frontier = nxt
		end
	end
	local fixedEffect = {}
	for id, e in pairs(p.mastery_effects or {}) do fixedEffect[tonumber(id)] = tonumber(e) end
	local model = {}
	for id, node in pairs(spec.nodes) do
		if inModel(node) and (not within or within[id] or req[id])
			and (not only or only[id] or node.alloc or node.type == "ClassStart") then
			model[id] = node
		end
	end

	local rows, excludedPoints, cache, calcs = {}, 0, {}, 0
	-- p.shard = { i, n }: measure only this process's share of the nodes (0-based i of n).
	-- Work is dealt out in id order to the least-loaded shard, so every process with the same
	-- build agrees on who measures what; the others' rows come back with skip = true.
	local shardI, shardN = p.shard and p.shard[1], p.shard and p.shard[2]
	local load = {}
	for i = 1, (shardN or 1) do load[i] = 0 end
	local function mine(cost)
		if not shardN then return true end
		local best = 1
		for i = 2, shardN do if load[i] < load[best] then best = i end end
		load[best] = load[best] + cost
		return best == shardI + 1
	end
	local modelIds = {}
	for id in pairs(model) do modelIds[#modelIds + 1] = id end
	table.sort(modelIds)
	for id, node in pairs(spec.allocNodes) do
		if not model[id] and not node.ascendancyName and node.type ~= "ClassStart" and node.type ~= "AscendClassStart" then
			excludedPoints = excludedPoints + 1
		end
	end
	-- PoE2: weapon-set passives stay as they are (fixed below); a passive in both sets is paid
	-- once, so min(set 1, set 2) of them don't cost normal points
	if gameId() == "poe2" then
		local _, _, _, _, w1, w2 = spec:CountAllocNodes()
		excludedPoints = excludedPoints - math.min(w1 or 0, w2 or 0)
	end
	local function calc(override)
		calcs = calcs + 1
		return calcWithRemoval(calcFunc, override, useFull)
	end
	-- PoE2 attribute nodes: travel nodes where you pick +5 Strength, Dexterity or Intelligence.
	-- The options are the same on every one, so each is measured once; the optimiser chooses
	-- how many of the allocated ones take each (p.attribute_of = { [id] = 1|2|3 } fixes some).
	local ATTR = { Strength = 1, Dexterity = 2, Intelligence = 3 }
	local attrOf = {}
	for id, i in pairs(p.attribute_of or {}) do attrOf[tonumber(id)] = tonumber(i) end
	local attrDeltas, attrCurrent, attrNames
	for _, id in ipairs(modelIds) do
		local node = model[id]
		if node.isAttribute then
			local tnode = spec.tree.nodes[id]
			if tnode and tnode.options and #tnode.options >= 3 then
				attrDeltas, attrCurrent, attrNames = {}, { 0, 0, 0 }, {}
				for i = 1, 3 do
					local opt = tnode.options[i]
					local fk = { id = 980000 + i, type = "Normal", sd = {}, dn = opt.name, name = opt.name, linked = {}, power = {} }
					for j, line in ipairs(opt.stats or opt.sd or {}) do fk.sd[j] = line end
					spec.tree:ProcessStats(fk)
					local d = delta(calc({ addNodes = { [fk] = true } }), 1)
					if not d then
						d = {}
						for k = 1, #stats do d[k] = 0 end
					end
					attrDeltas[i], attrNames[i] = d, opt.name
				end
			end
			break
		end
	end
	for _, id in ipairs(modelIds) do
		local node = model[id]
		local links = {}
		for _, o in ipairs(node.linked) do if model[o.id] then links[#links + 1] = o.id end end
		local fixed = node.type == "ClassStart"
			or (node.alloc and (node.type == "Keystone" or node.type == "Socket" or route[id] or keep[id]))
			or (node.alloc and node.allocMode and node.allocMode ~= 0)
		local row = {
			id = id, type = node.type, name = node.dn, alloc = node.alloc or false,
			fixed = fixed or false, require = req[id] and true or nil,
			avoid = avoid[id] and true or nil, links = links,
			leap = (node.intuitiveLeapLikesAffecting and #node.intuitiveLeapLikesAffecting > 0) or nil,
			weaponSet = (node.allocMode and node.allocMode ~= 0) and node.allocMode or nil,
		}
		-- a main-tree node next to an allocated ascendancy node (Ascendant's "Path of the ...")
		-- is a starting point: PoB paths through the ascendancy to the class start
		if node.type ~= "ClassStart" then
			for _, o in ipairs(node.linked) do
				if o.alloc and o.ascendancyName then row.entry = true break end
			end
		end
		if node.isAttribute and attrDeltas then
			local cur = 0
			if node.alloc then
				local o = spec.hashOverrides[id]
				cur = (o and ATTR[o.dn]) or 0
			end
			if attrOf[id] then
				row.d = attrDeltas[attrOf[id]]  -- this node's pick is given: a normal node
			else
				row.attr = cur  -- the optimiser picks (0: allocated without a pick)
				if node.alloc and cur > 0 then attrCurrent[cur] = attrCurrent[cur] + 1 end
			end
		elseif node.type == "Socket" and not node.alloc then
			-- an empty socket is worth nothing, but one whose jewel is still in its slot (after
			-- a tree reset, or in a leveling tree) gives that jewel back
			local slot = build.itemsTab.slots["Jewel " .. id]
			if slot and slot.selItemId and slot.selItemId ~= 0 and build.itemsTab.items[slot.selItemId] then
				if mine(1) then
					row.d = delta(calc({ addNodes = { [node] = true } }), 1)
					row.jewel = true
				else
					row.skip = true
				end
			end
		elseif node.type == "ClassStart" or node.type == "Socket" then
			-- no stats of their own
		elseif node.type == "Mastery" and node.overrideType ~= "AlternateMastery" and not mine(#node.masteryEffects + 1) then
			row.skip = true
		elseif node.type == "Mastery" and node.overrideType ~= "AlternateMastery" then
			row.m = {}
			local sel = spec.masterySelections[id]
			local dCur
			if node.alloc then dCur = delta(calc({ removeNodes = { [node] = true } }), -1) end
			for _, eff in ipairs(node.masteryEffects) do
				local e = eff.effect
				local d
				if fixedEffect[id] and fixedEffect[id] ~= e and not (node.alloc and e == sel) then
					e = nil
				elseif node.alloc and e == sel then
					d = dCur
				else
					local saved, savedAll = node.sd, node.allMasteryOptions
					node.sd = spec.tree.masteryEffects[e].sd
					node.allMasteryOptions = false
					spec.tree:ProcessStats(node)
					local ok, out = pcall(calc, node.alloc and {} or { addNodes = { [node] = true } })
					node.sd, node.allMasteryOptions = saved, savedAll
					spec.tree:ProcessStats(node)
					if not ok then error(out, 0) end
					d = delta(out, 1)
					if node.alloc then
						-- switching from the current effect: measured relative to the node with no effect
						local r, any = {}, false
						for i = 1, #stats do
							r[i] = (d and d[i] or 0) + (dCur and dCur[i] or 0)
							any = any or r[i] ~= 0
						end
						d = any and r or nil
					end
				end
				if e then
					local data = spec.tree.masteryEffects[e]
					row.m[#row.m + 1] = { e = e, d = d, sel = (node.alloc and e == sel) or nil,
						text = data and table.concat(data.sd or {}, " / ") or nil,
						want = (req[id] ~= nil and req[id] ~= true and tonumber(req[id]) == e) or nil }
				end
			end
		elseif node.alloc then
			if mine(1) then
				row.d = delta(calc({ removeNodes = { [node] = true } }), -1)
			else
				row.skip = true
			end
		else
			-- nodes with the same mods are measured once; the rest point at the first
			local key = node.modKey
			local owner = key and key ~= "" and cache[key]
			if owner then
				if shardN then row.same = owner.id else row.d = owner.d end
			else
				local rec = { id = id }
				if key and key ~= "" then cache[key] = rec end
				if mine(1) then
					rec.d = delta(calc({ addNodes = { [node] = true } }), 1)
					row.d = rec.d
				else
					row.skip = true
				end
			end
		end
		rows[#rows + 1] = row
	end
	local used = pointsUsed(spec)
	local base2 = {}
	for i, s in ipairs(stats) do base2[s] = baseVals[i] end
	return {
		stats = stats, dropped = #dropped > 0 and dropped or nil, base = base2, nodes = rows, root = startId,
		attributes = attrDeltas and { names = attrNames, d = attrDeltas, current = attrCurrent } or nil,
		used = used, budget = pointBudget(), excludedPoints = excludedPoints, calcs = calcs,
		required = { Str = num(base.ReqStr), Dex = num(base.ReqDex), Int = num(base.ReqInt) },
		reserved = { Mana = num(base.ManaReserved), Life = num(base.LifeReserved) },
	}
end

-- What groups of nodes are worth on the current tree. Each group: add = ids to allocate,
-- remove = ids to take out, masteries = { [id] = effect } (the effect a mastery in `add` would
-- have, or another effect for an allocated mastery). Returns the stats with each group applied.
function API.value_groups(p)
	local build = B()
	local spec = build.spec
	local calcFunc, base = build.calcsTab:GetMiscCalculator()
	local stats = {}
	for _, s in ipairs(p.stats or {}) do
		if s == "@dps" then s = defaultMetric() end
		stats[#stats + 1] = s
	end
	local useFull = false
	for _, s in ipairs(stats) do if s == "FullDPS" then useFull = true end end
	local function read(out)
		local r = {}
		for _, s in ipairs(stats) do r[s] = readStat(out, s) end
		return r
	end
	local results = {}
	for gi, g in ipairs(p.groups or {}) do
		local override = {}
		local add, remove = {}, {}
		for _, id in ipairs(g.add or {}) do
			local n = spec.nodes[tonumber(id)]
			if n and not n.alloc then add[n] = true end
		end
		for _, id in ipairs(g.remove or {}) do
			local n = spec.nodes[tonumber(id)]
			if n and n.alloc then remove[n] = true end
		end
		if next(add) then override.addNodes = add end
		if next(remove) then override.removeNodes = remove end
		local swapped = {}
		for id, e in pairs(g.masteries or {}) do
			local n = spec.nodes[tonumber(id)]
			local data = spec.tree.masteryEffects[tonumber(e)]
			if n and data and not remove[n] then
				swapped[#swapped + 1] = { n, n.sd, n.allMasteryOptions }
				n.sd = data.sd
				n.allMasteryOptions = false
				spec.tree:ProcessStats(n)
			end
		end
		local ok, out = pcall(calcWithRemoval, calcFunc, override, useFull)
		for _, sw in ipairs(swapped) do
			sw[1].sd, sw[1].allMasteryOptions = sw[2], sw[3]
			spec.tree:ProcessStats(sw[1])
		end
		if not ok then error(out, 0) end
		results[gi] = read(out)
	end
	return { base = read(base), groups = results }
end

-- Leveling stages for the exact planner: a new tree spec at `level` holding the nodes of the
-- previous stage, with that level's ascendancy points spent on the final tree's ascendancy
-- nodes. leveling_finish puts the final tree and level back.
function API.leveling_stage(p)
	local build = B()
	local treeTab = build.treeTab
	local final = treeTab.specList[p.final_spec]
	if not final then error("Unknown final spec", 0) end
	local level = p.level
	local idx, spec = addSpec(p.title or ("Level %d"):format(level), nil)
	-- jewels belong to a spec: carry the final tree's over, so a socket is worth its jewel
	for nodeId, itemId in pairs(final.jewels or {}) do
		if nodeId < 65536 then spec.jewels[nodeId] = itemId end
	end
	treeTab:SetActiveSpec(idx)
	build.characterLevel = level
	build.characterLevelAutoMode = false
	rebuild()
	if p.nodes and #p.nodes > 0 then
		API.set_tree({ nodes = p.nodes, masteries = p.masteries or {}, no_undo = true })
	end
	local ascAllowed = {}
	for id, n in pairs(final.allocNodes) do
		if n.ascendancyName and n.type ~= "AscendClassStart" then ascAllowed[id] = spec.nodes[id] end
	end
	local weights = p.weights
	if not weights or next(weights) == nil then weights = { [defaultMetric()] = 1, TotalEHP = 1 } end
	local _, ascSpent = growWithin(spec, ascAllowed, 0, weights, ascPointsAtLevel(level))
	local finalUsed = final:CountAllocNodes()
	return { spec = idx, level = level, budget = math.min(pointsAtLevel(level), finalUsed),
		used = spec:CountAllocNodes(), ascendancyPoints = ascSpent }
end

function API.leveling_finish(p)
	local build = B()
	build.treeTab:SetActiveSpec(p.final_spec)
	build.characterLevel, build.characterLevelAutoMode = p.level, p.auto
	rebuild()
	return { spec = p.final_spec }
end

function API.leveling_info()
	local build = B()
	return { spec = build.treeTab.activeSpec, level = build.characterLevel,
		auto = build.characterLevelAutoMode or false, used = build.spec:CountAllocNodes() }
end

-------------------------------------------------------------------------------
-- Timeless jewels: which seed, in which socket near the tree, is worth the most
-------------------------------------------------------------------------------

local TIMELESS = {
	["glorious vanity"] = { t = 1, who = { "Doryani", "Xibaqua", "Ahuana" } },
	["lethal pride"] = { t = 2, who = { "Kaom", "Rakiata", "Akoya" } },
	["brutal restraint"] = { t = 3, who = { "Asenath", "Nasima", "Balbala" } },
	["militant faith"] = { t = 4, who = { "Avarius", "Dominus", "Maxarius" } },
	["elegant hubris"] = { t = 5, who = { "Cadiro", "Victario", "Caspiro" } },
	["heroic tragedy"] = { t = 6, who = { "Vorana", "Uhtred", "Medved" } },
}

-- PoE2: keyed by the jewel's alternate tree version, as PoB for PoE2's seed tables are
local TIMELESS2 = {
	["heroic tragedy"] = { t = 6, who = { "Vorana", "Medved", "Olroth" } },
	["undying hate"] = { t = 7, who = { "Amanamu", "Kulemak", "Kurgal", "Tecrod", "Ulaman" } },
}

local function timelessTable()
	return gameId() == "poe2" and TIMELESS2 or TIMELESS
end

local function timelessInfo(name, conqueror)
	local info = timelessTable()[tostring(name or ""):lower()]
	if not info then
		error("Unknown timeless jewel: " .. tostring(name) .. (gameId() == "poe2" and " (Heroic Tragedy, Undying Hate)"
			or " (Lethal Pride, Brutal Restraint, Militant Faith, Elegant Hubris, Heroic Tragedy, Glorious Vanity)"), 0)
	end
	local idx
	for i, who in ipairs(info.who) do
		if who:lower() == tostring(conqueror or ""):lower() then idx = i end
	end
	if not idx then
		error(("Unknown conqueror '%s' for %s. Options: %s"):format(tostring(conqueror), name, table.concat(info.who, ", ")), 0)
	end
	return info.t, idx, info.who[idx]
end

-- the jewel's tree radius (all timeless jewels are Large)
local function timelessRadiusIndex(name, conqueror)
	local t = timelessInfo(name, conqueror)
	local mult = (t == 5 and gameId() == "poe1") and 20 or 1
	local item = makeTimeless(name, conqueror, data.timelessJewelSeedMin[t] * mult)
	return item.jewelRadiusIndex or 3
end

-- other Historic (timeless) jewels in the tree: only one counts at a time
local function historicJewels(exceptSocket)
	local build = B()
	local out = {}
	for nodeId, itemId in pairs(build.spec.jewels) do
		local item = build.itemsTab.items[itemId]
		if nodeId ~= exceptSocket and item and item.baseName == "Timeless Jewel" and build.spec.allocNodes[nodeId] then
			out[#out + 1] = { socket = nodeId, item = item }
		end
	end
	return out
end

-- Every seed, in every main-tree socket that is allocated or within p.max_path points: the
-- notables in its radius and what each seed turns them into, valued on the current build by
-- p.grad (per-unit weight of each stat, the optimiser's linear score). Unallocated notables in
-- radius within p.max_pick points are counted when the seed makes them worth their points
-- (`lambda`, the value of a typical allocated point). Returns the best p.per_socket seeds per
-- socket; constant effects (small passives, keystones in radius) are left to the trial.
function API.timeless_scan(p)
	local build = B()
	local spec = build.spec
	local t, conqIdx, conqName = timelessInfo(p.jewel, p.conqueror)
	local poe2 = gameId() == "poe2"
	if t == 1 and not poe2 then
		error("Glorious Vanity is not supported by the finder yet (its passives roll values per seed)", 0)
	end
	local ri = timelessRadiusIndex(p.jewel, p.conqueror)
	local calcFunc, base = build.calcsTab:GetMiscCalculator()
	local grad = {}
	for stat, w in pairs(p.grad or {}) do
		if readStat(base, stat) ~= nil then grad[stat] = w end
	end
	if next(grad) == nil then error("timeless_scan needs grad = { stat = weight }", 0) end
	local calcs = 0
	local function val(override)
		calcs = calcs + 1
		local ok, out = pcall(calcWithRemoval, calcFunc, override, false)
		if not ok then return 0 end
		local v = 0
		for stat, w in pairs(grad) do v = v + w * ((readStat(out, stat) or 0) - (readStat(base, stat) or 0)) end
		return v
	end
	-- a typical point's worth: median of allocated small passives that do something
	local smalls = {}
	for _, node in pairs(spec.allocNodes) do
		if node.type == "Normal" and not node.ascendancyName and node.id < 65536 and #smalls < 60 then
			local v = -val({ removeNodes = { [node] = true } })
			if v > 1e-9 then smalls[#smalls + 1] = v end
		end
	end
	table.sort(smalls)
	local lambda = #smalls > 0 and smalls[math.ceil(#smalls / 2)] or 0
	if p.lambda then lambda = p.lambda end

	local legionNodes, legionAdditions = spec.tree.legion.nodes, spec.tree.legion.additions
	local legionById = spec.tree.legion.nodesById
	local nAdd = data.timelessJewelAdditions
	local fakeId = 990000
	local function fake(sd, kind)
		fakeId = fakeId + 1
		local n = { id = fakeId, type = kind or "Notable", sd = {}, dn = "virtual", name = "virtual", linked = {}, power = {} }
		for i, line in ipairs(sd) do n.sd[i] = line end
		spec.tree:ProcessStats(n)
		return n
	end
	local repVal, repName, addVal, addName = {}, {}, {}, {}
	local function replacement(idx)
		if repVal[idx] == nil then
			local L = legionNodes[idx]
			if not L then repVal[idx] = 0 repName[idx] = "?" return 0 end
			repVal[idx] = val({ addNodes = { [fake(L.sd)] = true } })
			repName[idx] = L.dn
		end
		return repVal[idx]
	end
	-- PoE2 seed tables give the legion notable's id
	local function replacementById(lid)
		if repVal[lid] == nil then
			local L = legionById and legionById[lid]
			if not L then repVal[lid] = 0 repName[lid] = "?" return 0 end
			repVal[lid] = val({ addNodes = { [fake(L.sd)] = true } })
			repName[lid] = L.dn
		end
		return repVal[lid]
	end
	local function addition(idx)
		if addVal[idx] == nil then
			local A = legionAdditions[idx]
			if not A then addVal[idx] = 0 addName[idx] = "?" return 0 end
			addVal[idx] = val({ addNodes = { [fake(A.sd, "Normal")] = true } })
			addName[idx] = A.dn
		end
		return addVal[idx]
	end
	-- what a seed does to notable nid in socket sid: replacement value and name, extra value, addition names
	local function conquest(seed, sid, nid, names)
		if poe2 then
			local lid = data.readLUT(seed, sid, nid, t)
			if not lid then return nil, nil, 0, nil end
			return replacementById(lid), names and repName[lid] or nil, 0, nil
		end
		local newVal, becomes, extra, adds = nil, nil, 0, names and {} or nil
		for _, jd in ipairs(data.readLUT(seed, nid, t)) do
			if jd >= nAdd then
				local idx = jd + 1 - nAdd
				newVal = replacement(idx)
				if names then becomes = repName[idx] end
			else
				extra = extra + addition(jd + 1)
				if names then adds[#adds + 1] = addName[jd + 1] end
			end
		end
		return newVal, becomes, extra, adds
	end

	local wanted
	if p.sockets and #p.sockets > 0 then
		wanted = {}
		for _, id in ipairs(p.sockets) do wanted[tonumber(id)] = true end
	end
	local maxPath, maxPick = p.max_path or 8, p.max_pick or 3
	-- a socket holding another jewel is only a candidate with p.replace_jewels (or when it
	-- holds a timeless jewel, which this one would replace anyway)
	local function socketFree(id)
		if wanted and wanted[id] then return true end
		local slot = build.itemsTab.slots["Jewel " .. id]
		local cur = slot and slot.selItemId and slot.selItemId ~= 0 and build.itemsTab.items[slot.selItemId]
		return not cur or p.replace_jewels or cur.baseName == "Timeless Jewel"
	end
	local perSocket = p.per_socket or 4
	local mult = (t == 5 and not poe2) and 20 or 1
	local seedLo, seedHi = data.timelessJewelSeedMin[t] * mult, data.timelessJewelSeedMax[t] * mult
	-- notables the seed tables cover: PoE1 lists them, PoE2 keys them by socket
	local function covered(sid, nid)
		if poe2 then return data.readLUT(seedLo, sid, nid, t) ~= nil end
		return data.nodeIDList[nid] ~= nil
	end
	local selfVal = {}
	local results = {}
	for id, socket in pairs(spec.nodes) do
		local cost = socket.alloc and 0 or (socket.path and #socket.path or nil)
		if socket.type == "Socket" and id < 65536 and not socket.ascendancyName
			and not (socket.expansionJewel and socket.expansionJewel.parent)
			and socket.nodesInRadius and socket.nodesInRadius[ri]
			and cost and cost <= maxPath and (not wanted or wanted[id]) and socketFree(id) then
			local notables, smallsIn, keystones = {}, 0, {}
			local coveredAny = not poe2   -- PoE2 sockets the seed tables don't cover are skipped
			for nid in pairs(socket.nodesInRadius[ri]) do
				local n = spec.nodes[nid]
				if n and not n.ascendancyName and ((poe2 and n.type ~= "Notable") or covered(id, nid)) then
					if n.type == "Notable" and not n.isJewelSocket then
						coveredAny = true
						local c = n.alloc and 0 or (n.path and #n.path or 99)
						if n.alloc or c <= maxPick + cost then
							if selfVal[nid] == nil then
								selfVal[nid] = n.alloc and -val({ removeNodes = { [n] = true } }) or val({ addNodes = { [n] = true } })
							end
							notables[#notables + 1] = { id = nid, node = n, alloc = n.alloc, cost = n.alloc and 0 or math.max(1, c - cost) }
						end
					elseif n.type == "Normal" and n.alloc then
						smallsIn = smallsIn + 1
					elseif n.type == "Keystone" then
						keystones[#keystones + 1] = { name = n.dn, alloc = n.alloc or nil }
					end
				end
			end
			local top = {}
			local lowest = -math.huge
			local bestScore, ties = -math.huge, 0
			for seed = seedLo, seedHi, mult do
				local score = 0
				for _, nt in ipairs(notables) do
					local newVal, _, extra = conquest(seed, id, nt.id)
					local own = selfVal[nt.id]
					local total = (newVal or own) + extra
					if nt.alloc then
						score = score + total - own
					else
						local g = total - nt.cost * lambda
						if g > 0 then score = score + g end
					end
				end
				if score > bestScore + 1e-9 then
					bestScore, ties = score, 1
				elseif score >= bestScore - 1e-9 then
					ties = ties + 1
				end
				if #top < perSocket or score > lowest then
					top[#top + 1] = { seed = seed, score = score }
					table.sort(top, function(a, b) return a.score > b.score end)
					if #top > perSocket then top[#top] = nil end
					lowest = top[#top].score
				end
			end
			-- what the best seeds do, notable by notable
			for _, cand in ipairs(top) do
				local changes, picks = {}, {}
				for _, nt in ipairs(notables) do
					local newVal, becomes, extra, adds = conquest(cand.seed, id, nt.id, true)
					adds = adds or {}
					local own = selfVal[nt.id]
					local total = (newVal or own) + extra
					local gain = nt.alloc and (total - own) or (total - nt.cost * lambda)
					if nt.alloc or gain > 0 then
						-- the tree's own name: in a socket that already holds a timeless jewel the
						-- spec node carries that jewel's conquered name
						local orig = spec.tree.nodes[nt.id]
						changes[#changes + 1] = { node = orig and orig.dn or nt.node.dn, id = nt.id, allocated = nt.alloc or nil,
							becomes = becomes, adds = #adds > 0 and adds or nil, cost = nt.alloc and nil or nt.cost,
							gain = gain }
						if not nt.alloc then picks[#picks + 1] = nt.id end
					end
				end
				table.sort(changes, function(a, b) return a.gain > b.gain end)
				cand.changes = changes
				cand.picks = picks
			end
			local slot = build.itemsTab.slots["Jewel " .. id]
			local cur = slot and slot.selItemId and slot.selItemId ~= 0 and build.itemsTab.items[slot.selItemId]
			-- a name for the socket: its nearest notable or keystone
			local near, nearD = nil, math.huge
			for nid in pairs(socket.nodesInRadius[1] or socket.nodesInRadius[ri]) do
				local n = spec.nodes[nid]
				if n and (n.type == "Notable" or n.type == "Keystone") then
					local dx, dy = (n.x or 0) - (socket.x or 0), (n.y or 0) - (socket.y or 0)
					local d = dx * dx + dy * dy
					if d < nearD then near, nearD = n.dn, d end
				end
			end
			if coveredAny then results[#results + 1] = { socket = id, near = near, allocated = socket.alloc or nil,
				pathCost = cost, current = cur and cur.name or nil, notablesInRadius = #notables,
				allocatedSmallsInRadius = smallsIn, keystonesInRadius = #keystones > 0 and keystones or nil,
				seeds = top, seedsTiedWithBest = ties } end
		end
	end
	table.sort(results, function(a, b) return (a.seeds[1] and a.seeds[1].score or 0) > (b.seeds[1] and b.seeds[1].score or 0) end)
	-- the Historic jewel the build already has, if any
	local current
	for _, h in ipairs(historicJewels(nil)) do
		local cb = h.item.jewelData and h.item.jewelData.conqueredBy
		local who
		for _, info in pairs(timelessTable()) do
			for _, w in ipairs(info.who) do
				for line in (h.item:BuildRaw() or ""):gmatch("[^\n]+") do
					if line:find(w, 1, true) and line:find("%d") then who = who or w end
				end
			end
		end
		current = { name = h.item.title or h.item.name, socket = h.socket, seed = cb and cb.id or nil, conqueror = who }
	end
	return { jewel = p.jewel, jewelType = t, conqueror = conqName, conquerorIndex = conqIdx, current = current,
		lambda = lambda, calcs = calcs, sockets = results,
		tradeIds = data.timelessJewelTradeIDs[t] and data.timelessJewelTradeIDs[t].keystone or nil }
end

-- Put one timeless jewel in, for real: allocate its socket (and p.picks with their paths),
-- equip it, calculate. Without p.keep everything is put back as it was.
function API.timeless_trial(p)
	local build = B()
	local spec, itemsTab = build.spec, build.itemsTab
	local socketId = tonumber(p.socket)
	local socket = spec.nodes[socketId]
	if not socket or socket.type ~= "Socket" then error("Not a jewel socket: " .. tostring(p.socket), 0) end
	local item = makeTimeless(p.jewel, p.conqueror, p.seed)
	local slot = itemsTab.slots["Jewel " .. socketId]
	if not slot then error("No item slot for socket " .. socketId, 0) end
	local state = spec:CreateUndoState()
	state.secondaryAscendClassId = state.secondaryAscendClassId or spec.curSecondaryAscendClassId
	local prevSel = slot.selItemId or 0
	local mainAtStart = build.skillsTab.socketGroupList[build.mainSocketGroup]
	local used0 = spec:CountAllocNodes()
	-- another Historic jewel would switch this one off
	local others = historicJewels(socketId)
	for _, o in ipairs(others) do itemsTab.slots["Jewel " .. o.socket]:SetSelItemId(0) end
	if not socket.alloc then spec:AllocNode(socket) end
	itemsTab:AddItem(item, true)
	slot:SetSelItemId(item.id)
	spec:BuildAllDependsAndPaths()
	local picked = {}
	for _, id in ipairs(p.picks or {}) do
		local n = spec.nodes[tonumber(id)]
		if n and not n.alloc and n.path and #n.path <= (p.max_pick_cost or 6) then
			spec:AllocNode(n)
			picked[#picked + 1] = n.dn
		end
	end
	-- notables the jewel made worthless: give their points back if nothing hangs off them
	local dropped = {}
	for _, id in ipairs(p.drop or {}) do
		local n = spec.nodes[tonumber(id)]
		if n and n.alloc and #n.depends <= 1 then
			spec:DeallocNode(n)
			dropped[#dropped + 1] = n.dn
		end
	end
	spec:BuildAllDependsAndPaths()
	itemsTab:PopulateSlots()
	local changed = {}
	for nid in pairs(socket.nodesInRadius[item.jewelRadiusIndex or 3] or {}) do
		local n = spec.nodes[nid]
		if n and n.alloc and n.conqueredBy and (n.type == "Notable" or n.type == "Keystone") then
			changed[#changed + 1] = { id = nid, name = n.dn, mods = table.concat(n.sd or {}, " / ") }
		end
	end
	local vals = {}
	if p.keep then
		build.buildFlag = true
		rebuild()
		keepMainGroup(mainAtStart)
		spec:AddUndoState()
		itemsTab:AddUndoState()
		local out = output()
		for _, s in ipairs(p.stats or {}) do vals[s] = num(readStat(out, s)) end
	else
		-- a fresh calculation of the changed build (the cached calculator is the old build's)
		local _, out = build.calcsTab.calcs.getMiscCalculator(build)
		for _, s in ipairs(p.stats or {}) do vals[s] = num(readStat(out, s)) end
	end
	-- a requirement PoB doesn't report is no requirement
	for _, s in ipairs(p.stats or {}) do
		if vals[s] == nil and s:match("^Req") then vals[s] = 0 end
	end
	local used = spec:CountAllocNodes()
	if not p.keep then
		slot:SetSelItemId(prevSel)
		itemsTab:DeleteItem(item, true)
		for _, o in ipairs(others) do itemsTab.slots["Jewel " .. o.socket]:SetSelItemId(o.item.id) end
		spec:RestoreUndoState(state)
		spec:BuildClusterJewelGraphs()
		for _, node in pairs(spec.allocNodes) do keepRunegraft(node) end
		itemsTab:PopulateSlots()
		build.buildFlag = true
	end
	table.sort(changed, function(a, b) return a.name < b.name end)
	return { stats = vals, used = used, extraPoints = used - used0, picked = picked, dropped = dropped,
		notables = changed, replaced = (prevSel ~= 0 and itemsTab.items[prevSel]) and itemsTab.items[prevSel].name or nil,
		otherHistoric = #others > 0 and others[1].item.name or nil, seed = tonumber(p.seed), socket = socketId }
end

-- PoE2 attribute nodes: give the allocated ones their picks. `counts` = { str, dex, int }
-- (how many take each; nodes keep their current pick where the counts allow), `explicit` =
-- { [id] = 1|2|3 }. Without either, a node with no pick gets PoB's default (the last chosen
-- attribute, else Strength), as when allocating in PoB.
function assignAttributes(spec, counts, explicit)
	if not spec.SwitchAttributeNode then return end
	local ATTR = { Strength = 1, Dexterity = 2, Intelligence = 3 }
	local want = counts and { tonumber(counts[1]) or 0, tonumber(counts[2]) or 0, tonumber(counts[3]) or 0 }
	local ids = {}
	for id, node in pairs(spec.allocNodes) do
		if node.isAttribute then ids[#ids + 1] = id end
	end
	table.sort(ids)
	local fixedPick = {}
	for id, i in pairs(explicit or {}) do fixedPick[tonumber(id)] = tonumber(i) end
	local pending, changed = {}, false
	for _, id in ipairs(ids) do
		local o = spec.hashOverrides[id]
		local cur = o and ATTR[o.dn]
		if fixedPick[id] then
			if cur ~= fixedPick[id] then spec:SwitchAttributeNode(id, fixedPick[id]) changed = true end
		elseif want then
			if cur and want[cur] > 0 then want[cur] = want[cur] - 1 else pending[#pending + 1] = id end
		elseif not cur then
			spec:SwitchAttributeNode(id, spec.attributeIndex or 1)
			changed = true
		end
	end
	for _, id in ipairs(pending) do
		local pick
		for i = 1, 3 do if want[i] > 0 then pick = i break end end
		pick = pick or spec.attributeIndex or 1
		if want[pick] > 0 then want[pick] = want[pick] - 1 end
		spec:SwitchAttributeNode(id, pick)
		changed = true
	end
	if changed then spec:BuildAllDependsAndPaths() end
end

-- Set the whole tree at once: p.nodes = node ids (the model's nodes to allocate),
-- p.masteries = { [id] = effect }. Nodes the model doesn't cover (ascendancy, cluster jewel
-- subgraphs) stay as they are.
function API.set_tree(p)
	local build = B()
	local spec = build.spec
	local state = spec:CreateUndoState()
	local keepList, keepMast = {}, {}
	local inList = {}
	for _, id in ipairs(p.nodes or {}) do inList[tonumber(id)] = true end
	local startId = spec.curClass.startNodeId
	for _, id in ipairs(state.hashList) do
		local node = spec.nodes[id]
		if not node or node.ascendancyName or id >= 65536 or node.type == "AscendClassStart" or node.type == "ClassStart"
			or (node.expansionJewel and node.expansionJewel.parent) then
			keepList[#keepList + 1] = id
			if spec.masterySelections[id] then keepMast[id] = spec.masterySelections[id] end
		end
	end
	for id in pairs(inList) do keepList[#keepList + 1] = id end
	for id, e in pairs(p.masteries or {}) do
		id = tonumber(id)
		if inList[id] then keepMast[id] = tonumber(e) end
	end
	-- runegrafts sit on mastery nodes and are only allocated with some mastery selection
	local usedEffects = {}
	for _, e in pairs(keepMast) do usedEffects[e] = true end
	for id in pairs(inList) do
		local node = spec.nodes[id]
		if node and node.type == "Mastery" and node.overrideType == "AlternateMastery" and not keepMast[id] then
			local cur = spec.masterySelections[id]
			if cur and not usedEffects[cur] then keepMast[id] = cur
			else
				for _, eff in ipairs(node.masteryEffects or {}) do
					if not usedEffects[eff.effect] then keepMast[id] = eff.effect break end
				end
			end
			if keepMast[id] then usedEffects[keepMast[id]] = true end
		end
	end
	state.hashList = keepList
	state.masteryEffects = keepMast
	-- PoE2: attribute picks of nodes that are no longer allocated go
	if state.hashOverrides then
		local still = {}
		for _, id in ipairs(keepList) do still[id] = true end
		for id, o in pairs(state.hashOverrides) do
			local node = spec.nodes[id]
			if node and node.isAttribute and not still[id] then state.hashOverrides[id] = nil end
		end
	end
	-- PoB's CreateUndoState reads a field that doesn't exist for the secondary ascendancy
	state.secondaryAscendClassId = state.secondaryAscendClassId or spec.curSecondaryAscendClassId
	local mainAtStart = build.skillsTab.socketGroupList[build.mainSocketGroup]
	spec:RestoreUndoState(state)
	spec:BuildClusterJewelGraphs()
	for _, node in pairs(spec.allocNodes) do keepRunegraft(node) end
	assignAttributes(spec, p.attributes, p.attribute_of)
	build.itemsTab:PopulateSlots()
	build.buildFlag = true
	rebuild()
	keepMainGroup(mainAtStart)
	if not p.no_undo then spec:AddUndoState() end
	local missing = {}
	for id in pairs(inList) do if not spec.allocNodes[id] then missing[#missing + 1] = id end end
	local disconnected = {}
	for id, node in pairs(spec.allocNodes) do
		if node.type ~= "ClassStart" and node.type ~= "AscendClassStart" and not node.connectedToStart
			and not (node.intuitiveLeapLikesAffecting and #node.intuitiveLeapLikesAffecting > 0) then
			disconnected[#disconnected + 1] = id
		end
	end
	local out = output()
	local vals = {}
	for _, s in ipairs(p.stats or {}) do vals[s] = num(readStat(out, s)) end
	return { used = (pointsUsed(spec)), stats = vals, missing = missing,
		disconnected = #disconnected > 0 and disconnected or nil }
end

-------------------------------------------------------------------------------
-- Dispatcher used by Python
-------------------------------------------------------------------------------
function pob_call(method, paramsJson)
	local fn = API[method]
	if not fn then
		return json.encode({ ok = false, error = "unknown method " .. tostring(method) })
	end
	local params = paramsJson and json.decode(paramsJson) or {}
	local ok, res = xpcall(function() return fn(params) end, function(err)
		return { msg = tostring(err), tb = debug.traceback() }
	end)
	if ok then
		return json.encode({ ok = true, result = res })
	end
	return json.encode({ ok = false, error = cleanText(res.msg), traceback = res.tb })
end

return true
