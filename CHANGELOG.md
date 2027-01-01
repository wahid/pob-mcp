# Changelog

## Unreleased

- `find_timeless_jewel` and `equip_timeless` work on Path of Exile 2 builds: Heroic Tragedy
  (Vorana, Medved, Olroth) and Undying Hate (Amanamu, Kulemak, Kurgal, Tecrod, Ulaman), from
  PoB for PoE2's seed tables, with trade links on the PoE2 trade site. Timeless Jewel
  calculations by [FrZRyZe](https://github.com/FrZRyZe/poe2-timeless-jewels); a test checks
  PoB's tables against their worked example.
- The PoE2 test fixture uses Elemental Penetration (PoB for PoE2 renamed Lightning Penetration).

## 0.6.0

Path of Exile 2 support, using [PoB for PoE2](https://github.com/PathOfBuildingCommunity/PathOfBuilding-PoE2).
- Set `POB2_PATH` (or `--pob2-path`, or clone to `~/PathOfBuilding-PoE2`). One server runs
  both games: a loaded build picks its game, and `new_build` takes `game: "poe2"`.
- PoB for PoE2's Lua extensions (`?.`, `continue`, `+=` after `then`, `|a| -> expr`) are
  rewritten so it runs on the LuaJIT that ships with lupa.
- Safe navigation is rewritten for any operand and for method calls (`(a or b)?.:lower()`,
  `a?:m()`), which PoB for PoE1 2.69.1 started using; without this it no longer starts.
- Works with PoB versions where new item and config sets add themselves to the set list
  (no duplicate sets).
- Summary, warnings and the optimiser count PoE2 points (level − 1 + 24 quest points) and
  weapon-set passives once; weapon-set passives are kept fixed by the optimiser.
- Attribute nodes: `set_attribute` edit and an `attribute` field on `allocate_node` /
  `allocate_path`; `optimize_tree` and `plan_leveling` choose Strength, Dexterity or
  Intelligence for each one.
- Gems with the same name in PoE2 (main-hand and off-hand variants) resolve to the main one,
  and a group's other gems no longer block an edit.
- Prices from poe.ninja's PoE2 economy (exalted, divine, chaos); `budget_upgrades` budgets in
  exalted by default and accepts `currency: "exalted"`; trade links use the PoE2 trade site.
- The model picks the game: lookup tools (`search_gems`, `search_uniques`, `list_classes`,
  `list_keystones`, `find_passive_nodes`, `list_item_mods`, `price_check`, ...) take `game`, every
  result includes `game`, and the server instructions explain how to tell PoE1 from PoE2 and to
  ask when unsure. Lookups for the other game don't disturb the loaded build.
- PoE1-only tools (timeless jewels, cluster jewels, character import) say so on a PoE2 build.
- `popular_builds` and `load_ladder_build` work again. poe.ninja's build data is now internal and
  behind bot protection, so they read the official pathofexile.com ladder and public
  profiles instead. `popular_builds` samples up to 25 characters (`sample`, default 10) and
  reports main skills, skill gems, keystones, uniques and anoints. Requests are paced
  under pathofexile.com's per-IP limits, and the tool stops with a message rather than
  going over. Both tools report progress and can be cancelled.
- Imported characters (`import_character`, `load_ladder_build`) get their main skill set to
  the biggest linked group instead of PoB's default first group.

## 0.5.4

- `find_timeless_jewel` no longer fails on builds whose attribute requirements PoB doesn't
  report (for example with Supreme Ostentation from Caspiro's Elegant Hubris): the tool
  stopped with only "Error executing tool".
- Notables in a socket that already holds a timeless jewel are listed by their tree names,
  not by what the current jewel turned them into.
- When many seeds give a socket the same result (common with Militant Faith), the result
  says how many, so the cheapest one can be bought.
- Unexpected errors in optimize_tree, plan_leveling and find_timeless_jewel now say what went
  wrong instead of only "Error executing tool".

## 0.5.3

- `find_timeless_jewel`: the best seed and socket for a timeless jewel and conqueror (Lethal
  Pride, Brutal Restraint, Militant Faith, Elegant Hubris, Heroic Tragedy). Every seed is
  scanned in every free socket near the tree (seconds), the best are checked by PoB, and by
  default the top two get the tree rebuilt around them within the current points and are
  compared with the same rebuild without the jewel. Gives the notables each seed creates, a
  verdict (including "keep your current one"), and trade links with the exact or any conqueror.
- The optimiser's attribute check follows the requirement in force, so a jewel or keystone
  that changes requirements (Supreme Ostentation) is scored correctly.

## 0.5.2

`optimize_tree`
- Measures on several PoB processes (`jobs`, default one per core up to 4; `POB_MCP_JOBS`
  sets it). Same tree, about 30% less time on 2 cores, more with more cores.
- Reports progress after every step and can be cancelled; a cancelled run keeps the best
  tree found so far.
- `keystones` ("auto" or names): each candidate is forced in and the tree re-optimised around
  it; the best result is kept and `keystoneVariants` lists what was tried.
- `anoint=true` picks the amulet anoint that scores best on the finished tree.
- The result explains itself: `changes` lists every added or removed branch and switched
  mastery with what it is worth, and names removed picks that no scored stat measures.
- Capped stats (resistances, block, spell suppression) are modelled as capped + overcap, so
  dropping over-capped nodes is no longer seen as free; capped elemental resistances stay
  capped; a step that just misses a target is solved again with a margin.
- A socket whose jewel is still in its slot (after a tree reset) is valued.

New tools and options
- `plan_leveling(method="nested")`, now the default: the exact optimiser builds each level's
  tree from the final tree's nodes, each stage contains the one before (no respec), and
  masteries are included. `method="greedy"` keeps the old planner.
- `budget_upgrades`: the best gear for a budget in chaos or divine. Uniques are tried in
  PoB and priced with poe.ninja, a plan for the whole budget is checked together, and rares
  get a trade search capped at the budget.

## 0.5.1

New tools
- `optimize_tree`: exact optimiser for the whole passive tree. PoB measures every node and
  mastery effect, an integer program (HiGHS) picks the best connected tree within the
  points, PoB recalculates it, repeat. `mode` dps / balanced / defence (or your own
  `weights`), with `targets`, `require`, `avoid`, `keep`; rebuilds an existing tree as well
  as filling an empty one. `apply=false` previews the plan and leaves the build as it was.
  On the 19-build tree-rebuild benchmark it matches 17 (median 1.18x the original DPS,
  about 4 minutes per build).
- `target_report`: per target stat its value, slack, cap and over-cap, which allocated picks
  hold it up, and its modifier sources; tightest first.
- `compare_trees`: diff only the passive trees of the loaded build and another, with stat
  ratios.

Optimiser (`auto_allocate_passives`)
- `require`: nodes or `{node, effect}` masteries forced in first; they stay through LNS.
- `profile=true` reports how many PoB recalculations a run made and what they cost.
- LNS: can start from the current tree, keep chosen nodes, search from a tree that misses
  its targets, re-pick mastery effects, randomised multi-refill and region moves; ends on the
  best tree seen.

Other
- New dependencies: `highspy` and `numpy`.
- Tool inputs that set run time or problem size are capped on the server.
- CI workflows run with a read-only `GITHUB_TOKEN`.
- Tree-rebuild benchmark: `--jobs N` runs builds in parallel, one PoB per process.

## 0.5.0

Published on PyPI as `pathofbuilding-mcp` (`pip install pathofbuilding-mcp`); the command is
now `pathofbuilding-mcp`.

Optimiser and tree fixes (from the tree-rebuild benchmark, now 17/19 matches)
- `auto_allocate_passives`: `target_mode` "slack" and "repair"; masteries up to 6 points
  away; default `max_path_cost` 10; Impossible Escape / Thread of Hope nodes cost 1 point;
  runegrafts are candidates and are saved; routes that avoid Unnatural Instinct radii; a
  short finishing pass instead of leaving points unspent at the time limit; LNS counts freed
  points correctly and spends leftovers.
- `reset_tree` keeps jewels in cluster-jewel sockets and the route to Split Personality.
- `get_passive_tree`: `distanceJewels`, and `include_nodes` to list every allocated node.
- `rank_passives(mode="remove")` no longer crashes on builds with runegrafts.

## 0.4.0

New tools
- `load_ladder_build`: load a real poe.ninja ladder character (random, top, by rank, or by
  account and character), filtered by ascendancy and/or main skill. Random picks skip
  characters that look ungeared.
- `popular_builds`: what ladder players run (share of ascendancies, main skills,
  keystones, uniques, anoints, masteries, gems).
- `audit_config`: switches off each enabled Configuration condition and shows what it was
  worth for DPS, EHP and max hits.
- `rank_gear_upgrades`: the best single mod change per rare slot, with resist-cap warnings.
- `read_build_guide` tool, `design_build` / `review_build` prompts and `pob-guide://`
  resources serve the build-design guide to any MCP client (`POB_MCP_GUIDE=0` turns it off).
- `list_ascendancy_notables`, `list_keystones`.

Edit operations
- `create_flask`, `set_flask_active`: magic flasks from mod ids; equipped flasks are on.
- `equip_timeless`: timeless jewels by jewel, seed and conqueror.

Optimiser (`auto_allocate_passives`)
- `targets`: minimum stats met first and never broken afterwards.
- Picks mastery effects; values jewel sockets with planned `jewels` and sockets them;
  `anoint` anoints the amulet without breaking mana or reservation.
- About 2x faster by default (`fast`), with the same results in testing.

Fixes and smaller changes
- `explain_stat` on a damage type shows base, added, increased and more per source type,
  conversion and enemy resistance.
- `allocate_node` refuses to overspend ascendancy points; warns past the passive budget.
- Warning for a large share of reserved life.
- Mod group names given as affix ids point to the right tier ids.
- Data lookups (`search_gems`, `search_item_bases`, ...) work before a build is loaded.

Skill
- `skills/pob-build-designer`: build-design method distilled from r/PathOfExileBuilds,
  with evals.
