# pob-mcp — Path of Building MCP server

An MCP server that runs **Path of Building Community** headlessly, for **Path of Exile 1** and
**Path of Exile 2**, so Claude (or any MCP client) can read builds, get real PoB numbers, test
changes and export the result.

```
pip install pathofbuilding-mcp
```

It also needs a checkout of the Path of Building source (PoB for PoE1, PoB for PoE2, or both);
see [Setup](#setup).

It doesn't re-implement any game math: it boots PoB's own Lua code inside an embedded LuaJIT
(via [`lupa`](https://pypi.org/project/lupa/)), so every number matches what the PoB app shows
for the same build and config.

## Tools

**Reading and evaluating**

| Tool | What it does |
|---|---|
| `load_build` | Load a share code, pobb.in / pastebin / poe.ninja / poedb link, raw XML, or a `.xml` file |
| `get_build_summary` | Class, ascendancy, level, point budget, main skill + headline stats |
| `get_stats` | Any stat from PoB's output table, by exact name or substring filter |
| `get_skills` | Socket groups and gems (indexes used by edits) |
| `get_items` | Equipped gear, flasks and tree jewels, with full item text |
| `get_passive_tree` | Keystones, notables, masteries, ascendancy nodes, tree URL |
| `get_config` / `list_config_options` | Current Configuration tab values / all options and choices |
| `get_warnings` | PoB's own warnings plus uncapped resists, unmet requirements, over-reservation, point overspend, gem errors |
| `explain_stat` | Where a stat comes from: PoB's breakdown plus every modifier source (tree node, item, gem) with its value. Pass a damage type ("Lightning") for base, added, increased and more per source type, conversion and enemy resistance |
| `evaluate_scenarios` | The build against mapping, pinnacle-boss and uber-boss setups (or your own config sets) in one call |
| `compare_builds` | Diff the loaded build against another (stats, keystones, notables, gems, gear) |
| `compare_trees` | Diff only the passive trees of the loaded build and another (keystones, notables, masteries, ascendancy, small-passive count) with stat ratios |
| `render_tree` | A picture of the passive tree with allocated nodes and an optional route highlighted |
| `list_item_sets` / `list_config_sets` | The build's gear sets (e.g. budget vs endgame) and config sets (e.g. mapping vs bossing) |

**Changing and optimising**

| Tool | What it does |
|---|---|
| `compare_changes` | **What-if**: apply edits, report stat deltas, then restore the build |
| `apply_changes` | Apply edits and keep them |
| `undo_last_change` | Roll back the last `apply_changes` or `auto_allocate_passives` |
| `rank_passives` | Rank reachable notables/keystones by gain per point (or allocated ones by least value, for respecs) for any stat |
| `rank_support_gems` | Rank every compatible support gem for a link, as an extra gem or as a replacement, plus what each current support contributes |
| `fix_gaps` | Close resist and attribute gaps with valid suffixes in free slots on rare gear, then the cheapest tree nodes; preview or apply |
| `trade_search` | A pathofexile.com trade search for upgrades in a slot: every mod that can roll there is weighted by its PoB-calculated value |
| `price_check` | poe.ninja prices for uniques, or for everything unique the build wears |
| `popular_builds` | What ladder players run (official ladder + public profiles): share of a sample of characters using each ascendancy, main skill, skill gem, keystone, unique and anoint, filtered by ascendancy and/or main skill |
| `load_ladder_build` | Load a real ladder character from its public profile (random, top, by rank, or by account/character; filter by ascendancy/main skill) |
| `audit_config` | Switch off each enabled Configuration condition in turn and show what it was worth for DPS, EHP and max hits |
| `rank_gear_upgrades` | The best single mod change per rare slot (new mod in a free affix or replacing the weakest), with resist-cap warnings |
| `budget_upgrades` | The best gear you can buy for a budget in chaos or divine: every unique that fits each slot is tried in PoB and priced with poe.ninja, a plan for the whole budget is checked together, and rares get a trade search capped at the budget |
| `rank_anoints` | Every anointable notable ranked by its value on this build, with the oils needed |
| `list_ascendancy_notables` | Every ascendancy's notables (or one) with exact stats, read live from PoB |
| `list_keystones` | All keystones with their stats, allocation and path cost |
| `export_build` | Share code or XML, optionally saved to a file |
| `save_to_pob` | Save into PoB's Builds folder so it shows up in the PoB app |

**Creating builds**

| Tool | What it does |
|---|---|
| `new_build` | Empty build, optionally with ascendancy (sets the class too), class and level |
| `list_classes` | Classes, ascendancies and starting attributes |
| `search_gems` | Skill and support gems by name or tags, with descriptions |
| `search_uniques` | PoB's unique database by name, base, type or mod text |
| `search_item_bases` | Item bases for crafting rares, with implicits and base stats |
| `list_item_mods` | The mods that can actually roll on a base, with tiers and mod ids for `create_rare` |
| `list_cluster_jewel_options` | Cluster jewel enchants per size, and the notables each can roll (prefix/suffix, stats) |
| `find_passive_nodes` | Notables, keystones, jewel sockets and ascendancy nodes by name or stat text, with path cost |
| `get_tree_map` | The passive tree as a condensed graph (notables, keystones, sockets and branch points, joined by chains of small passives with their stats); whole tree or a region |
| `find_routes` | 2–3 distinct cheapest routes to a node, with `via` / `avoid`, what each route picks up, and PoB-calculated stat changes |
| `list_mastery_effects` | Mastery options, for one mastery or every one you can allocate now |
| `list_item_slots` | Gear slots plus allocated tree jewel sockets |
| `auto_allocate_passives` | Greedy optimiser: spends points on the notables with the best weighted gain per point, e.g. `{"FullDPS": 1, "TotalEHP": 0.5}`. Optional `targets` (e.g. `{"PhysicalMaximumHitTaken": 10000}`) are met first and never broken afterwards; also picks mastery effects, sockets planned `jewels`, and can `anoint`. `require` forces nodes (or `{node, effect}` masteries) in first, and they stay through LNS |
| `target_report` | For each target stat: value, slack, cap and over-cap, which allocated picks hold it up, and its modifier sources; tightest first |
| `optimize_tree` | Exact optimiser for the whole tree: `mode` dps / balanced / defence. PoB measures every node and mastery effect (on several PoB processes, `jobs`), an integer program (HiGHS) picks the best connected tree within the points, PoB recalculates it, repeat. Rebuilds an existing tree as well as filling an empty one; `targets`, `require`, `avoid`, `keep`. `keystones` tries keystones the tree doesn't have and re-optimises around each; `anoint=true` picks the amulet anoint. Reports progress, can be cancelled, and explains the result: each added or removed branch with what it is worth. `apply=false` previews without changing the build |
| `find_timeless_jewel` | The best seed and socket for a timeless jewel (`jewel="Elegant Hubris"`, `conqueror="Cadiro"`): every seed in every free socket within `max_path` points is valued on the build, the best are checked by PoB, and the top ones get the whole tree rebuilt around them within your points, compared with the same rebuild without the jewel. Returns the notables each seed gives, a verdict and trade links (exact conqueror, or any conqueror for the same seed). PoE1: Lethal Pride, Brutal Restraint, Militant Faith, Elegant Hubris, Heroic Tragedy. PoE2: Heroic Tragedy, Undying Hate |
| `plan_leveling` | Leveling trees (e.g. levels 30/50/70/90) built from the final tree. Default `method="nested"`: the exact optimiser picks the best tree for each level's points, each stage contains the one before (no respec), masteries included. `method="greedy"` is the older quick planner |
| `list_tree_specs` | The build's passive tree specs (final tree, leveling trees) |
| `import_character` | Import a character from a public pathofexile.com profile, or a saved character JSON |

**Working with PoB's Builds folder**

| Tool | What it does |
|---|---|
| `list_saved_builds` | Builds in PoB's Builds folder with class, ascendancy, level and last-modified time |
| `load_saved_build` | Load one by name; `save_to_pob` without a name then saves back to it |
| `watch_builds_folder` | Watch the folder for builds created, saved or deleted in the PoB app |
| `get_build_folder_changes` | What changed since the last check; optionally reload the loaded build from its file and show the stat changes |

Together these let you and the agent work on the same build: edit in PoB, save, and the agent
picks the change up; or let the agent save and press F5 in PoB.

### Edit operations

Used by `compare_changes` and `apply_changes`. Several edits can go in one call.

| Area | Operations |
|---|---|
| Character | `set_class`, `set_ascendancy`, `set_level` |
| Passive tree | `allocate_node` (shortest path; works for ascendancy nodes and jewel sockets), `allocate_path` (exactly the listed nodes, e.g. a route from `find_routes`), `deallocate_node`, `set_mastery`, `set_attribute` (PoE2: Strength, Dexterity or Intelligence on attribute nodes; `allocate_node`/`allocate_path` also take `attribute`) |
| Tree specs | `add_tree_spec`, `switch_tree_spec`, `rename_tree_spec`, `delete_tree_spec` |
| Cluster jewels | `create_cluster_jewel` (PoE1; socket, enchant, passive count, notables; validated against what can roll, then allocated) |
| Anoints | `anoint` (any anointable notable on the amulet) |
| Item sets | `add_item_set`, `switch_item_set`, `rename_item_set`, `delete_item_set` |
| Config sets | `add_config_set` (with values), `switch_config_set`, `rename_config_set`, `delete_config_set` |
| Skills | `create_socket_group`, `delete_socket_group`, `add_gem`, `remove_gem`, `replace_gem`, `set_gem`, `set_main_skill`, `set_group_enabled` |
| Items | `equip_unique`, `create_rare` (exact `affixes` by mod id, always valid; or free-text `mods`, checked against the base's mod pool), `create_flask` (magic flask from mod ids, switched on), `set_flask_active`, `equip_timeless` (timeless jewel by seed and conqueror), `equip_item` (pasted item text), `unequip_slot` |
| Config | `set_config`, `add_custom_mod` |

Gem names work with or without the "Support" suffix.

## Setup

1. **Get the PoB source** (the installed app lacks the headless support files):

   ```
   git clone https://github.com/PathOfBuildingCommunity/PathOfBuilding
   ```

   `git pull` it whenever PoB updates for a new league.

2. **Install this package** (Python 3.10+) from PyPI:

   ```
   pip install pathofbuilding-mcp
   ```

   `pip install -U pathofbuilding-mcp` updates it. For development, clone this repo and use
   `pip install -e .` so code changes take effect without reinstalling.

   This pulls in `mcp`, `lupa` and `pillow` (for tree pictures). `lupa` ships its own
   LuaJIT, so there's nothing else to install — no system Lua, no luarocks.

3. **Add it to Claude Desktop** (`claude_desktop_config.json`):

   ```json
   {
     "mcpServers": {
       "path-of-building": {
         "command": "pathofbuilding-mcp",
         "env": { "POB_PATH": "C:\\Users\\you\\PathOfBuilding" }
       }
     }
   }
   ```

   If `pathofbuilding-mcp` isn't on PATH, use `"command": "python", "args": ["-m", "pob_mcp"]`.
   For Claude Code: `claude mcp add pob -e POB_PATH=/path/to/PathOfBuilding -- pathofbuilding-mcp`.

`POB_PATH` can point at the checkout or its `src` folder; `--pob-path` works too. If unset, the
server looks in `~/PathOfBuilding`.

### Path of Exile 2

Clone PoB for PoE2 as well and point `POB2_PATH` (or `--pob2-path`) at it; if unset, the server
looks in `~/PathOfBuilding-PoE2`:

```
git clone https://github.com/PathOfBuildingCommunity/PathOfBuilding-PoE2
```

```json
"env": { "POB_PATH": "C:\\Users\\you\\PathOfBuilding",
         "POB2_PATH": "C:\\Users\\you\\PathOfBuilding-PoE2" }
```

One server handles both games. Loading a build picks the game from the build itself (PoE2
exports are `<PathOfBuilding2>`), and `new_build` takes `game: "poe2"`. Lookup tools that need no
build (`search_gems`, `search_uniques`, `search_item_bases`, `list_classes`, `list_keystones`,
`find_passive_nodes`, `list_item_mods`, `price_check`, ...) take `game` too and answer for that game
without touching the loaded build. Every result carries a `game` field, and the server's
instructions tell the model how to tell the games apart (classes, currencies, mechanics) and to
ask when it can't. Either checkout can be
left out if you only play one game. The same tools work on PoE2 builds, with these differences:

- Points are level − 1 plus 24 from quests. Weapon-set passives are reported per set
  (`weaponSetPassives`) and count once.
- Attribute nodes (+5 to one of Strength, Dexterity or Intelligence) are picked with
  `set_attribute` or the `attribute` field of `allocate_node`; `optimize_tree` and
  `plan_leveling` choose the picks themselves, and weapon-set passives are left alone.
- Prices are in exalted orbs (with divine and chaos), `budget_upgrades` budgets in exalted by
  default, and trade links open the PoE2 trade site.
- `find_timeless_jewel` and `equip_timeless` cover PoE2's Heroic Tragedy (Vorana, Medved,
  Olroth) and Undying Hate (Amanamu, Kulemak, Kurgal, Tecrod, Ulaman), using PoB for PoE2's seed
  tables. Timeless Jewel calculations by [FrZRyZe](https://github.com/FrZRyZe/poe2-timeless-jewels):
  their write-up of how the game rolls the conquered notables is what these tables follow, and
  the tests check PoB's tables against their worked example.
- Not available for PoE2: `list_cluster_jewel_options` (PoB for PoE2 has no cluster jewels), and
  `import_character` and the ladder tools (PoE2 characters can only be read with a
  pathofexile.com login, and there is no public PoE2 ladder).

## Example prompts

- "Load https://pobb.in/xxxx and tell me my weakest defensive layer."
- "What are the best 5 notables for my next points, by DPS per point? And for EHP?"
- "Which support in my main 6-link is weakest, and what should replace it?"
- "I need 10 points for a respec. Which notables cost me the least damage?"
- "Is anything wrong with this build?"
- "Which of these three notables gives the most DPS per point: …?"
- "Compare my current ring with this one: (pasted item text)."
- "Swap Controlled Destruction for Elemental Focus in my main link and show the difference against a Pinnacle boss."
- "Apply those changes and give me the new share code."
- "Create a level 95 Elementalist Arc build with a Tabula Rasa, cap my resists, and give me the share code."
- "Make a Deadeye Lightning Arrow build that balances damage and EHP, then tell me what gear to look for."

## How it works

```
MCP client ⇄ stdio ⇄ server.py (FastMCP/MCPServer)
                         │  one worker thread
                         ▼
                  engine.py ── lupa (embedded LuaJIT 2.1)
                         │
                  bridge.lua ── boots PoB (Launch.lua, Modules, Classes, Data)
                                and exposes a small JSON API
```

- The first call takes ~5 seconds while PoB loads its data (the server starts this in the
  background as soon as it launches). After that, calls are fast; a what-if comparison
  takes well under a second.
- `rank_passives` and `rank_support_gems` use PoB's internal "misc calculator", the same
  fast path behind its node power heatmap and its gem-list DPS sort. Ranking every notable
  within 8 points takes a few seconds; ranking supports takes under a second.
- `compare_changes` snapshots the build as XML, applies the edits, recalculates, diffs the
  stats and reloads the snapshot, so the loaded build is never changed.
- Stats depend on the build's Configuration tab (enemy type, conditions, charges…). Use
  `get_config` to see assumptions and `set_config` edits to change them.

### Compatibility shims (bridge.lua)

- PoB's bundled LuaJIT accepts compound assignment (`x += 1`, `s ..= t`). Stock LuaJIT
  doesn't, so those lines are rewritten on load. Only files that fail to parse are touched.
- PoB for PoE2 also uses safe navigation (`a?.b`), `continue` in loops and short lambdas
  (`|a| -> expr`); these are rewritten the same way (`(a or {}).b`, `goto`, `function`).
- PoB's C `lua-utf8` module is replaced with stdlib string functions (only used for
  thousands separators and text-box caret movement).
- `Inflate`/`Deflate` use Python's zlib.
- Nothing is written to stdout except MCP traffic; PoB's console output goes to stderr.

### Passive tree routing

`get_tree_map` gives the agent the tree in a form it can reason about. Of the tree's ~2,900
nodes, the map keeps notables, keystones, jewel sockets, the class start and the small
passives where paths branch (~970 points); every unbranched run of small passives becomes one
edge with its length and stats:

```
50338 N Ballistics +5 | 20% increased Projectile Speed; 20% increased Projectile Damage; +20 to Dexterity
465 J Projectile Damage and Attack Speed +2 | 4% increased Attack Speed; 10% increased Projectile Damage
465-50338 3 | 3x 4% increased Attack Speed
```

The whole main tree is ~13k tokens with names only; a 10-point region around the current
tree with full stats is ~7k. `find_routes` and `allocate_path` use the same pathing rules as
PoB: no passing through class starts, no continuing out of a mastery, no crossing between the
main tree and an ascendancy.

New builds without a level use PoB's auto-level mode, so the level (and level-based stats)
follows the points allocated. Pass a level to `new_build` to plan at a fixed level.

### How an agent creates a build

1. `new_build` with an ascendancy and level.
2. `search_gems`, then a `create_socket_group` edit with `set_main` for the main skill, plus
   groups for auras, movement and so on.
3. Gear: `search_uniques` + `equip_unique`, or `search_item_bases` + `list_item_mods` +
   `create_rare` with exact `affixes`, which guarantees an item that can exist (right mod pool,
   item level, 3 prefixes / 3 suffixes, one mod per group).
4. Ascendancy notables, keystones and must-have notables. For control over the route, look
   at the area with `get_tree_map`, compare options with `find_routes`, and allocate the
   chosen one with an `allocate_path` edit; `allocate_node` takes the shortest path.
5. `auto_allocate_passives` for the remaining points, then `set_mastery` (each costs a point).
6. `get_warnings`, then `fix_gaps` for resists and attributes.
7. Optionally `plan_leveling`, `trade_search` per slot and `price_check` for the uniques.
8. `export_build` for the share code, or `save_to_pob`.

`auto_allocate_passives` is greedy: it picks the best notable per point one step at a time,
which is fast and usually good, but it doesn't plan long paths toward distant clusters. Guide
it by allocating a few target notables first, or using `avoid`. A full tree takes 15–40
seconds; if it reaches its time limit, the progress is kept and calling it again continues.

### Online features

`trade_search`, `price_check`, `budget_upgrades`, the trade links of `find_timeless_jewel`, `popular_builds`, `load_ladder_build` and `import_character` use the internet; everything else runs
offline.

- **Prices** come from [poe.ninja](https://poe.ninja/docs/api). Responses are cached for 15
  minutes, matching how often poe.ninja updates, and requests identify the app. poe.ninja asks
  that published apps route requests through their own backend; for personal use on your own
  machine this is that backend. Leave these tools unused if you'd rather not call poe.ninja.
- **Trade searches** are returned as links to open in your browser. pob-mcp doesn't query the
  trade site itself.
- **Character import** uses the same public profile pages as PoB's Import tab, so the
  profile's Characters tab must be public. Account names need their `#1234` suffix.
- **Ladder tools** read GGG's public ladder (`/api/ladders`) and then public profiles.
  pathofexile.com allows about 15 character requests a minute (and 90 per half hour) per IP,
  and clients that go over are locked out for a while, so pob-mcp paces itself below those
  limits: `popular_builds` with 10 characters takes about a minute, and it stops with a
  message instead of going over. poe.ninja's build pages aren't used: its build data is
  internal and not offered to other apps.

## Build-designer skill

`skills/pob-build-designer/` is a Claude skill that teaches build making: picking a concept
with enough power, scaling damage through the right buckets, layering defenses against
community benchmarks, realistic gear, and spotting inflated PoB numbers. It drives the
tools above step by step and reads game data live (`list_ascendancy_notables`,
`list_keystones`, `list_item_mods`, ...) instead of hard-coding it. The knowledge is
paraphrased from r/PathOfExileBuilds and r/pathofexile threads listed in
`references/sources.md`.

The server also serves the guide itself, so any MCP client can use it: the
`read_build_guide` tool returns `SKILL.md` or one reference section, the `design_build` and
`review_build` prompts start a session with the method loaded, and each section is a
`pob-guide://<section>` resource. Set `POB_MCP_GUIDE=0` to switch this off.

Install it in Claude Code by copying the folder to `~/.claude/skills/` (or a project's
`.claude/skills/`), or upload the packaged `pob-build-designer.skill` in the Claude app
under Settings → Capabilities → Skills. `evals/` holds two test briefs.

## Benchmark: rebuilding real ladder trees

`bench/tree_rebuild.py` measures how well the optimiser rebuilds real characters. For each
PoB build it records the original's main DPS and max hit per damage type, wipes the tree with
`reset_tree` (keeping ascendancy, keystones, socketed jewels and the route to distance-scaling
jewels such as Split Personality; gear, gems and config stay), and lets
`auto_allocate_passives` spend the same points: maximise the DPS while reaching 98% of every
original max hit, the original's spell suppression and block chances, and keeping mana, life
and attribute requirements valid. Each strategy (`targets-first`, `blend`, `slack`, `repair`)
is tried and the best feasible tree kept. Results are measured after a save and reload. A
rebuild *matches* at ≥ 90% of the DPS with every max hit ≥ 95%.

```
python bench/tree_rebuild.py --pob-path ~/PathOfBuilding builds/*.xml --out results.json \
    --strategies slack,repair,targets-first --lns-rounds 20 --save-dir rebuilt/
```

Use `load_ladder_build` (or poe.ninja directly) to collect builds. On 19 random geared
ladder characters (one per ascendancy, November 2026) the optimiser matches 18 and beats the
original on 15. The one left, Gladiator (82% of the DPS at every max-hit target), is a tree
where spell block from Versatile Combatant competes with damage for the same few points.
`--jobs N` runs builds in parallel, one PoB per process.
`bench/results/README.md` has the per-build numbers.

## Testing

```
pip install -e ".[test]"
POB_PATH=/path/to/PathOfBuilding pytest            # offline tests (~1 min)
POB_PATH=/path/to/PathOfBuilding pytest -m online  # poe.ninja check
```

Add `POB2_PATH=/path/to/PathOfBuilding-PoE2` to run the PoE2 tests too (skipped without it).

The suite drives PoB through every tool area using test builds that ship with PoB, plus one
test that starts the real server over stdio. `.github/workflows/test.yml` runs it on every push
and weekly against the latest PoB, so a league update that breaks something shows up quickly.

## Limitations

- `popular_builds` works from a small sample of public characters (up to 25), not the whole
  ladder, and finds the main skill from the biggest linked group of gems, which can pick a
  utility skill in an unusual setup. Characters with hidden gear are skipped.
- PoE2 support covers what PoB for PoE2 models; see [Path of Exile 2](#path-of-exile-2) for
  the tools that are PoE1 only.
- No character import from the PoE website (load a build code or XML instead).
- Undying Hate's desecrated "becomes" mods, which are specific to a real jewel, aren't part of
  `find_timeless_jewel`'s search.
- Glorious Vanity isn't supported by `find_timeless_jewel` yet (its passives roll values per seed); `equip_timeless` can still equip one by seed
  with `equip_item`.
- `create_rare` with free-text `mods` only warns about mods that can't roll (or errors with
  `strict`); use `affixes` for guaranteed-valid items. Influence, veiled, fractured and essence
  mods aren't in the pool; one bench craft can be added with `crafted`.
- `fix_gaps` fills free suffixes on rare gear and cheap tree nodes; it doesn't replace
  existing mods or swap uniques.
- Weapon swap slots are hidden from `list_item_slots`.
