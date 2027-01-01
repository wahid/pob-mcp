"""Path of Exile 2: PoB-PoE2 driven through the same API, plus the game-aware helpers.

The engine tests need a PathOfBuilding-PoE2 checkout in POB2_PATH and are skipped without it.
"""

from __future__ import annotations

import asyncio
import json
import sys

import pytest

from pob_mcp import online
from pob_mcp.engine import PobError, xml_game

from .conftest import POB2_ROOT, POB_ROOT, edit, requires_pob, requires_pob2


# ---------------------------------------------------------------------------
# No PoB needed
# ---------------------------------------------------------------------------

def test_xml_game():
    assert xml_game('<?xml version="1.0"?><PathOfBuilding2><Build/></PathOfBuilding2>') == "poe2"
    assert xml_game('<?xml version="1.0"?><PathOfBuilding><Build/></PathOfBuilding>') == "poe1"


def test_trade_url_poe2():
    q = {"query": {"status": {"option": "online"}}}
    two = online.trade_url("Some League", q, game="poe2")
    assert two["url"].startswith("https://www.pathofexile.com/trade2/search/poe2/Some%20League/")
    assert two["url_plain"].startswith("https://www.pathofexile.com/trade2/search/poe2/Some%20League?q=")
    one = online.trade_url("Some League", q)
    assert one["url"].startswith("https://www.pathofexile.com/trade/search/Some%20League/")


def test_pick_within_budget_price_key():
    cands = [
        {"slot": "Boots", "name": "A", "score": 11, "exalted": 40},
        {"slot": "Boots", "name": "B", "score": 8, "exalted": 10},
        {"slot": "Belt", "name": "C", "score": 5, "exalted": 5},
    ]
    plan = online.pick_within_budget(cands, 20, price="exalted")
    assert {c["name"] for c in plan} == {"B", "C"}


def test_poe2_price_lines(monkeypatch):
    """PoE2 lines carry one value in divines; exalted and chaos come from the league's rates."""
    data = {"core": {"rates": {"exalted": 400.0, "chaos": 12.0}, "primary": "divine", "secondary": "chaos"},
            "lines": [{"name": "Astramentis", "baseType": "Stellar Amulet", "primaryValue": 0.5,
                       "listingCount": 9}]}

    def fake(url, cache=True):
        if url.endswith("/leagues"):
            return [{"id": "Test League", "name": "Test League"}]
        return data if "UniqueAccessories" in url else {"core": data["core"], "lines": []}

    monkeypatch.setattr(online, "_get_json", fake)
    res = online.unique_prices(["astramentis", "Nope"], league="Test League", game="poe2")
    assert res["unit"] == "exalted" and res["notFound"] == ["Nope"]
    p = res["prices"][0]
    assert (p["divine"], p["exalted"], p["chaos"]) == (0.5, 200.0, 6.0)
    table = online.unique_price_table("Test League", game="poe2")
    assert table["prices"]["astramentis"]["price"] == 200.0


# ---------------------------------------------------------------------------
# PoB-PoE2
# ---------------------------------------------------------------------------

@requires_pob2
def test_boots_and_builds(stormweaver):
    """PoB-PoE2's Lua (with its ?. / continue / += / lambda extensions) runs under stock LuaJIT."""
    assert stormweaver.game == "poe2"
    s = stormweaver.call("summary")
    assert s["game"] == "poe2"
    assert (s["className"], s["ascendancy"], s["mainSkill"]) == ("Sorceress", "Stormweaver", "Spark")
    assert s["stats"]["CombinedDPS"] > 0
    assert "bandit" not in s
    xml = stormweaver.call("export_xml")["xml"]
    assert xml_game(xml) == "poe2"
    stormweaver.load_build(xml)
    assert stormweaver.call("summary")["mainSkill"] == "Spark"


@requires_pob2
def test_point_budget(stormweaver):
    """PoE2 gives level-1 points plus 24 from quests; weapon-set passives don't count twice."""
    s = stormweaver.call("summary")
    assert s["passivePointsAvailable"] == 89 + 24
    assert "weaponSetPassives" in s


@requires_pob2
def test_rejects_other_game(engine2, sample_xml):
    with pytest.raises(PobError):
        engine2.load_build(sample_xml)


@requires_pob2
def test_poe1_only_edits(stormweaver):
    with pytest.raises(PobError, match="Path of Exile 2"):
        edit(stormweaver, {"op": "create_cluster_jewel", "slot": "Jewel 1", "size": "Large"})


def _attrs(e):
    return e.call("tree_model", {"stats": ["@dps"], "lenient": True, "radius": 0})["attributes"]["current"]


@requires_pob2
def test_attribute_nodes(stormweaver):
    e = stormweaver
    edit(e, {"op": "allocate_node", "node": "Raw Power", "attribute": "Intelligence"})
    a = _attrs(e)
    assert a[0] == 0 and a[1] == 0 and a[2] > 0
    n = sum(a)
    edit(e, {"op": "set_attribute", "node": "all", "attribute": "Dexterity", "count": 2})
    assert _attrs(e) == [0, 2, n - 2]
    edit(e, {"op": "set_attribute", "node": "all", "attribute": "Strength"})
    assert _attrs(e) == [n, 0, 0]
    e.load_build(e.call("export_xml")["xml"])  # the picks are saved with the build
    assert _attrs(e) == [n, 0, 0]


@requires_pob2
def test_optimizer_picks_attributes(stormweaver):
    from pob_mcp.optimizer import TreeOptimizer
    e = stormweaver
    used = e.call("summary")["passivePointsUsed"]
    res = TreeOptimizer(e, mode="dps", points=10, max_iters=2, mip_seconds=10,
                        swap_radius=3, fill_step=10).run()
    assert res["points"]["used"] == used + 10
    assert res["utility"]["final"] >= res["utility"]["start"]
    assert "attributeNodes" in res
    assert e.call("summary")["passivePointsUsed"] == used + 10


@requires_pob
@requires_pob2
def test_server_switches_games(sample_xml):
    """One server: loading a PoE2 build switches to PoB-PoE2, a PoE1 build switches back."""
    from mcp import ClientSession, StdioServerParameters
    from mcp.client.stdio import stdio_client

    def err(res):
        return getattr(res, "is_error", getattr(res, "isError", False))

    async def go():
        params = StdioServerParameters(
            command=sys.executable,
            args=["-m", "pob_mcp", "--pob-path", str(POB_ROOT), "--pob2-path", str(POB2_ROOT),
                  "--log-level", "WARNING"],
        )
        async with stdio_client(params) as (r, w):
            async with ClientSession(r, w) as s:
                await s.initialize()
                res = await s.call_tool("new_build", {"game": "poe2", "ascendancy": "Stormweaver", "level": 80})
                assert not err(res), res.content[0].text
                summary = json.loads((await s.call_tool("get_build_summary", {})).content[0].text)
                assert summary["game"] == "poe2"
                xml2 = json.loads((await s.call_tool("export_build", {"format": "xml"})).content[0].text)
                res = await s.call_tool("find_timeless_jewel", {"jewel": "Elegant Hubris", "conqueror": "Cadiro"})
                # PoE1 jewels aren't offered on a PoE2 build; the error names the PoE2 ones
                assert err(res) and "Undying Hate" in res.content[0].text

                res = await s.call_tool("load_build", {"source": sample_xml})
                assert not err(res), res.content[0].text
                summary = json.loads((await s.call_tool("get_build_summary", {})).content[0].text)
                assert summary["game"] == "poe1" and summary["mainSkill"] == "Vortex"

                xml = xml2.get("xml") or xml2.get("code")
                res = await s.call_tool("load_build", {"source": xml})
                assert not err(res), res.content[0].text
                summary = json.loads((await s.call_tool("get_build_summary", {})).content[0].text)
                assert summary["game"] == "poe2" and summary["ascendancy"] == "Stormweaver"

    asyncio.run(go())


@pytest.mark.online
def test_poe2_prices_online():
    res = online.unique_prices(["Astramentis"], game="poe2")
    assert res["prices"] and res["prices"][0]["exalted"] is not None


@requires_pob
@requires_pob2
def test_lookups_take_a_game(sample_xml):
    """Lookup tools answer for the game asked for, say which game in the result, and leave the
    loaded build (and its game) alone."""
    from mcp import ClientSession, StdioServerParameters
    from mcp.client.stdio import stdio_client

    async def go():
        params = StdioServerParameters(
            command=sys.executable,
            args=["-m", "pob_mcp", "--pob-path", str(POB_ROOT), "--pob2-path", str(POB2_ROOT),
                  "--log-level", "WARNING"],
        )
        async with stdio_client(params) as (r, w):
            async with ClientSession(r, w) as s:
                init = await s.initialize()
                assert "poe2" in (init.instructions or "")
                tools = {t.name: t for t in (await s.list_tools()).tools}
                assert "game" in (getattr(tools["search_gems"], "input_schema", None) or tools["search_gems"].inputSchema)["properties"]

                async def call(name, **a):
                    res = await s.call_tool(name, a)
                    assert not getattr(res, "is_error", False), res.content[0].text
                    return json.loads(res.content[0].text)

                await call("load_build", source=sample_xml)
                assert (await call("search_gems", query="Spark"))["game"] == "poe1"
                two = await call("search_gems", query="Spark", game="poe2")
                assert two["game"] == "poe2" and two["gems"]
                classes = await call("list_classes", game="poe2")
                names = {c["name"] for c in classes["classes"]}
                assert "Sorceress" in names and "Witch" in names and "Templar" not in names
                summary = await call("get_build_summary")
                assert summary["game"] == "poe1" and summary["mainSkill"] == "Vortex"

    asyncio.run(go())


@requires_pob2
def test_timeless_conquest_matches_worked_example(stormweaver):
    """FrZRyZe's worked example (https://github.com/FrZRyZe/poe2-timeless-jewels): Heroic Tragedy
    seed 6790 in socket 21984 turns its six notables into these."""
    e = stormweaver
    notables = [4810, 7782, 26563, 33229, 35564, 55568]
    edit(e, *[{"op": "allocate_node", "node": n} for n in [21984, *notables]],
         {"op": "equip_timeless", "name": "Heroic Tragedy", "conqueror": "Olroth", "seed": 6790, "node": 21984})
    got = set(e.call("tree")["notables"])
    assert {"Survival Plan", "Sensible Precautions", "Steel Bastion", "Spider's Lesson",
            "Born of Middengard", "Firedancer"} <= got
    assert not {"Crypt Keeper", "Touch of the Grave", "Bone Spike"} & got


@requires_pob2
@pytest.mark.parametrize("jewel,conqueror", [("Heroic Tragedy", "Vorana"), ("Undying Hate", "Kulemak")])
def test_timeless_finder_poe2(stormweaver, jewel, conqueror):
    from pob_mcp import timeless
    e = stormweaver
    e.call("auto_allocate", {})
    used = e.call("summary")["passivePointsUsed"]
    res = timeless.find(e, jewel, conqueror, rebuild=0, apply=False, max_seconds=120, league="Standard")
    assert res["jewel"] == jewel and res["socketsScanned"] > 0
    assert res["seedsPerSocket"] == {"Heroic Tragedy": 7901, "Undying Hate": 30899}[jewel]
    assert res["best"]["trade"].startswith("https://www.pathofexile.com/trade2/search/poe2/Standard/")
    assert e.call("summary")["passivePointsUsed"] == used   # apply=False leaves the build alone
    with pytest.raises(ValueError, match="Undying Hate"):
        timeless.resolve("Elegant Hubris", "Cadiro", "poe2")
