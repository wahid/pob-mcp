"""Online helpers: poe.ninja prices, trade-site search links, character import.

These are the only parts of pob-mcp that talk to the internet. Requests are
cached and identify the app with a User-Agent, as poe.ninja asks.
"""

from __future__ import annotations

import base64
import gzip
import json
import re
import threading
import time
import urllib.error
import urllib.parse
import urllib.request

from .engine import PobError

USER_AGENT = "pathofbuilding-mcp/0.6.0 (Path of Building MCP server; personal use)"
NINJA = "https://poe.ninja/poe1/api/economy"
NINJA2 = "https://poe.ninja/poe2/api/economy"
POE = "https://www.pathofexile.com"
UNIQUE_TYPES = ["UniqueWeapon", "UniqueArmour", "UniqueAccessory", "UniqueFlask", "UniqueJewel"]
UNIQUE_TYPES2 = ["UniqueWeapons", "UniqueArmours", "UniqueAccessories", "UniqueFlasks", "UniqueJewels", "UniqueCharms"]
# what prices are counted in: PoE1 trades in chaos, PoE2 in exalted orbs (both also divines)
PRICE_UNIT = {"poe1": "chaos", "poe2": "exalted"}


def _ninja(game: str) -> str:
    return NINJA2 if game == "poe2" else NINJA
CACHE_SECONDS = 15 * 60  # poe.ninja refreshes PoE1 data about every 15 minutes

_cache: dict[str, tuple[float, object]] = {}
_lock = threading.Lock()


def _get_json(url: str, timeout: float = 20, cache: bool = True):
    with _lock:
        hit = _cache.get(url)
        if cache and hit and time.time() - hit[0] < CACHE_SECONDS:
            return hit[1]
    req = urllib.request.Request(url, headers={"User-Agent": USER_AGENT, "Accept": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:  # noqa: S310
            data = json.loads(resp.read().decode("utf-8"))
    except urllib.error.HTTPError as exc:
        raise PobError(f"{url.split('?')[0]} returned HTTP {exc.code}") from exc
    except Exception as exc:  # noqa: BLE001
        raise PobError(f"Could not reach {url.split('?')[0]}: {exc}") from exc
    if cache:
        with _lock:
            _cache[url] = (time.time(), data)
    return data


# ---------------------------------------------------------------------------
# Leagues and prices (poe.ninja)
# ---------------------------------------------------------------------------

def current_league(game: str = "poe1") -> str:
    """The current temporary challenge league, according to poe.ninja."""
    leagues = _get_json(f"{_ninja(game)}/leagues")
    if isinstance(leagues, list) and leagues:
        first = leagues[0]
        return first.get("name") or first.get("id")
    raise PobError("poe.ninja returned no leagues")


def _league_id(league: str, game: str = "poe1") -> str:
    """poe.ninja wants its own league id; map a display name to it when possible."""
    try:
        for lg in _get_json(f"{_ninja(game)}/leagues"):
            if league.lower() in (str(lg.get("name", "")).lower(), str(lg.get("id", "")).lower()):
                return lg.get("id") or league
    except PobError:
        pass
    return league


def _unique_lines(league: str, game: str):
    """poe.ninja's unique price lines, as (name, entry) with chaos/divine (and exalted for PoE2)."""
    lid = _league_id(league, game)
    for t in (UNIQUE_TYPES2 if game == "poe2" else UNIQUE_TYPES):
        data = _get_json(f"{_ninja(game)}/stash/current/item/overview?league={urllib.parse.quote(lid)}&type={t}")
        if game == "poe2":
            # PoE2 lines carry one value in the league's primary currency, with rates to the others
            core = data.get("core") or {}
            primary, rates = core.get("primary") or "divine", core.get("rates") or {}

            def conv(v, to):
                if v is None:
                    return None
                if to == primary:
                    return v
                if primary == "divine":
                    return v * rates[to] if to in rates else None
                r_from = rates.get(primary)
                return (v / r_from) if to == "divine" and r_from else (v / r_from * rates[to] if r_from and to in rates else None)
        for line in data.get("lines", []):
            if game == "poe2":
                v = line.get("primaryValue")
                entry = {"name": line.get("name"), "base": line.get("baseType"),
                         "divine": _r(conv(v, "divine")), "exalted": _r(conv(v, "exalted")), "chaos": _r(conv(v, "chaos")),
                         "listings": line.get("listingCount"), "variant": line.get("variant"), "links": None}
            else:
                entry = {"name": line.get("name"), "base": line.get("baseType"),
                         "chaos": line.get("chaosValue"), "divine": line.get("divineValue"),
                         "listings": line.get("listingCount"), "variant": line.get("variant"),
                         "links": line.get("links")}
            yield str(line.get("name", "")).lower(), entry


def _r(v):
    return round(v, 2) if isinstance(v, float) else v


def unique_prices(names: list[str], league: str | None = None, game: str = "poe1") -> dict:
    league = league or current_league(game)
    unit = PRICE_UNIT[game]
    wanted = {n.lower(): n for n in names}
    found: dict[str, dict] = {}
    for key, entry in _unique_lines(league, game):
        if key in wanted:
            prev = found.get(key)
            # Prefer the unlinked/base variant: the cheapest common listing
            if prev is None or (entry.get("links") or 0) < (prev.get("links") or 0):
                found[key] = entry
    missing = [wanted[k] for k in wanted if k not in found]
    return {"league": league, "prices": list(found.values()), "notFound": missing, "unit": unit,
            "source": "poe.ninja (prices update about every 15 minutes)"}


def unique_price_table(league: str | None = None, game: str = "poe1") -> dict:
    """Every unique poe.ninja prices in a league: {lower-case name: cheapest listing entry},
    with "price" in the game's trading unit (chaos for PoE1, exalted for PoE2). Linked (5/6-link)
    PoE1 listings are skipped, so body armours and two-handers are priced unlinked."""
    league = league or current_league(game)
    unit = PRICE_UNIT[game]
    table: dict[str, dict] = {}
    for key, e in _unique_lines(league, game):
        if (e.get("links") or 0) >= 5 or e.get(unit) is None:
            continue
        prev = table.get(key)
        if prev is None or e[unit] < prev["price"]:
            table[key] = {"price": e[unit], "chaos": e.get("chaos"), "divine": e.get("divine"),
                          "exalted": e.get("exalted"), "listings": e.get("listings"), "variant": e.get("variant")}
    return {"league": league, "prices": table, "unit": unit}


def pick_within_budget(candidates: list[dict], budget: float, price: str = "chaos") -> list[dict]:
    """One upgrade per slot within the budget (an item is used once). Two greedy orders are
    tried, most score first and most score per price first, and the set with more total score
    wins: the first is right when money is plentiful, the second when it is tight.
    Candidates need slot, name, score and the `price` field."""
    def greedy(key):
        chosen, slots, names, spent = [], set(), set(), 0.0
        for c in sorted(candidates, key=key, reverse=True):
            if c["slot"] in slots or c["name"] in names or spent + c[price] > budget:
                continue
            chosen.append(c)
            slots.add(c["slot"])
            names.add(c["name"])
            spent += c[price]
        return chosen

    plans = [greedy(lambda c: c["score"]), greedy(lambda c: c["score"] / max(c[price], 1.0))]
    return max(plans, key=lambda p: sum(c["score"] for c in p))


# ---------------------------------------------------------------------------
# Trade-site search links
# ---------------------------------------------------------------------------

def trade_url(league: str, query: dict, realm: str = "pc", game: str = "poe1") -> dict:
    """Two forms of the same search: PoB's compressed form and the plain ?q= form.
    PoE2 searches go to the PoE2 trade site (trade2, realm poe2)."""
    payload = json.dumps(query, separators=(",", ":"))
    encoded = base64.b64encode(gzip.compress(payload.encode("utf-8"))).decode("ascii")
    encoded = encoded.replace("+", "-").replace("/", "_")
    lg = urllib.parse.quote(league, safe="")
    if game == "poe2":
        root = f"{POE}/trade2/search/poe2"
    else:
        root = f"{POE}/trade/search" + ("" if realm == "pc" else f"/{realm}")
    return {
        "url": f"{root}/{lg}/{encoded}",
        "url_plain": f"{root}/{lg}?q={urllib.parse.quote(payload, safe='')}",
    }


def build_trade_query(weights: dict, min_sum: float | None = None, online: bool = True,
                      required: list[dict] | None = None, max_price: float | None = None,
                      currency: str = "chaos") -> dict:
    filters = [{"id": s["tradeId"], "value": {"weight": s["weight"]}} for s in weights["stats"]]
    weight_group: dict = {"type": "weight", "filters": filters}
    if min_sum:
        weight_group["value"] = {"min": round(min_sum, 1)}
    stats = [weight_group]
    if required:
        stats.append({"type": "and", "filters": required})
    query = {
        "query": {
            "status": {"option": "online" if online else "any"},
            "stats": stats,
            "filters": {
                "type_filters": {"filters": {
                    "category": {"option": weights["category"]},
                    "rarity": {"option": "nonunique"},
                }},
            },
        },
        "sort": {"statgroup.0": "desc"},
    }
    if max_price:
        query["query"]["filters"]["trade_filters"] = {"filters": {
            "price": {"max": round(max_price, 1), "option": currency}}}
    return query


# ---------------------------------------------------------------------------
# Character import (pathofexile.com, public profiles)
# ---------------------------------------------------------------------------

def fetch_character(account: str, character: str, realm: str = "pc") -> dict:
    """Downloads a character from a public profile, in the shape PoB's importer expects."""
    try:
        items = _items_of(account, character, realm, cache=False)
        passives = _passives_of(account, character, realm, cache=False)
    except PobError as exc:
        if "403" in str(exc):
            raise PobError("pathofexile.com refused access. The profile's Characters tab must be public "
                           "(Privacy settings on pathofexile.com), and the account name must include its "
                           "#1234 suffix.") from exc
        if "404" in str(exc):
            raise PobError(f"Character '{character}' not found on account '{account}'.") from exc
        raise
    if not isinstance(items, dict) or "character" not in items:
        raise PobError("Unexpected response from pathofexile.com (is the profile public?)")
    char = dict(items["character"])
    char["equipment"] = items.get("items", [])
    char["passives"] = passives
    char["jewels"] = passives.get("items", []) if isinstance(passives, dict) else []
    return char


# ---------------------------------------------------------------------------
# What players run: the official ladder (pathofexile.com) plus public characters
#
# poe.ninja's build data is internal and not for other apps, so the ladder comes from
# GGG's public ladder API and characters from public profiles, the same pages PoB's Import
# tab reads. pathofexile.com rate-limits these per IP and locks out clients that go over, so
# every request goes through _poe_get, which stays under the published limits.
# ---------------------------------------------------------------------------

# (requests, seconds) we allow ourselves; GGG's are 15/60, 90/1800, 180/7200 for characters
# and 5/5, 10/10 for the ladder. Ours are lower so other tools on the same IP have room.
_LIMITS = {"character": [(12, 60), (80, 1800), (160, 7200)], "ladder": [(4, 5), (8, 10)]}
_calls: dict[str, list[float]] = {"character": [], "ladder": []}
_rate_lock = threading.Lock()
LADDER_PAGE = 200


def _wait_turn(kind: str, max_wait: float = 65.0) -> None:
    """Sleep until one more `kind` request fits every window, or raise if that's too long."""
    with _rate_lock:
        while True:
            now = time.time()
            calls = _calls[kind] = [t for t in _calls[kind] if now - t < 7200]
            wait = 0.0
            for n, secs in _LIMITS[kind]:
                recent = [t for t in calls if now - t < secs]
                if len(recent) >= n:
                    wait = max(wait, recent[-n] + secs - now + 0.05)
            if wait <= 0:
                calls.append(now)
                return
            if wait > max_wait:
                raise PobError(f"pathofexile.com allows only so many {kind} requests per IP; try again in "
                               f"about {int(wait // 60) + 1} minutes")
            time.sleep(wait)


def _poe_get(url: str, kind: str, cache: bool = True):
    with _lock:
        hit = _cache.get(url)
        if cache and hit and time.time() - hit[0] < CACHE_SECONDS:
            return hit[1]
    _wait_turn(kind)
    req = urllib.request.Request(url, headers={"User-Agent": USER_AGENT, "Accept": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=20) as resp:  # noqa: S310
            data = json.loads(resp.read().decode("utf-8"))
    except urllib.error.HTTPError as exc:
        if exc.code == 429:
            retry = exc.headers.get("Retry-After") or "60"
            # count the window as full so nothing else is sent before it clears
            with _rate_lock:
                _calls[kind] += [time.time()] * 200
            raise PobError(f"pathofexile.com is rate-limiting requests from this IP; wait {retry} seconds") from exc
        raise PobError(f"{url.split('?')[0]} returned HTTP {exc.code}") from exc
    except Exception as exc:  # noqa: BLE001
        raise PobError(f"Could not reach {url.split('?')[0]}: {exc}") from exc
    if cache:
        with _lock:
            _cache[url] = (time.time(), data)
    return data


def _canonical(value: str, names: list[str], what: str) -> str:
    import difflib
    by_lower = {n.lower(): n for n in names}
    v = value.strip().lower()
    if v in by_lower:
        return by_lower[v]
    close = difflib.get_close_matches(v, list(by_lower), n=5, cutoff=0.6)
    hint = (" Did you mean: " + ", ".join(by_lower[c] for c in close) + "?") if close else ""
    raise PobError(f"No {what} named '{value}'.{hint}")


def ladder_characters(league: str | None = None, ascendancy: str | None = None, scan: int = 1000,
                      classes: list[str] | None = None) -> dict:
    """Public, living characters from the top `scan` of the official ladder (by experience),
    optionally only one class or ascendancy. `classes` (valid names) turns a typo into a hint."""
    league = league or current_league("poe1")
    if ascendancy and classes:
        ascendancy = _canonical(ascendancy, classes, "class or ascendancy")
    scan = max(LADDER_PAGE, min(int(scan), 15000))
    rows, total = [], None
    for offset in range(0, scan, LADDER_PAGE):
        if total is not None and offset >= total:
            break
        q = urllib.parse.urlencode({"limit": LADDER_PAGE, "offset": offset})
        try:
            data = _poe_get(f"{POE}/api/ladders/{urllib.parse.quote(league, safe='')}?{q}", "ladder")
        except PobError as exc:
            if "404" in str(exc):
                raise PobError(f"No ladder for league '{league}' on pathofexile.com") from exc
            raise
        total = data.get("total") or 0
        for e in data.get("entries") or []:
            ch, acc = e.get("character") or {}, e.get("account") or {}
            if not e.get("public") or e.get("dead") or e.get("retired"):
                continue
            if ascendancy and str(ch.get("class", "")).lower() != ascendancy.lower():
                continue
            rows.append({"rank": e.get("rank"), "character": ch.get("name"), "account": acc.get("name"),
                         "level": ch.get("level"), "class": ch.get("class")})
    return {"league": league, "scanned": min(scan, total or scan), "ladderSize": total,
            "filters": {"ascendancy": ascendancy} if ascendancy else {}, "characters": rows}


def _items_of(account: str, character: str, realm: str = "pc", cache: bool = True) -> dict:
    q = (f"accountName={urllib.parse.quote(account, safe='')}"
         f"&character={urllib.parse.quote(character, safe='')}&realm={realm}")
    return _poe_get(f"{POE}/character-window/get-items?{q}", "character", cache)


def _passives_of(account: str, character: str, realm: str = "pc", cache: bool = True) -> dict:
    q = (f"accountName={urllib.parse.quote(account, safe='')}"
         f"&character={urllib.parse.quote(character, safe='')}&realm={realm}")
    return _poe_get(f"{POE}/character-window/get-passive-skills?{q}", "character", cache)


def gear_summary(items: dict) -> dict:
    """What a character runs, read from its items JSON: main skill (the active gem in the
    biggest linked group), other active gems, uniques and the anoint."""
    groups = []
    uniques, anoint = [], None
    for it in items.get("items") or []:
        if it.get("inventoryId") in ("MainInventory", "ExpandedMainInventory", "Weapon2", "Offhand2"):
            continue
        if it.get("frameType") == 3 and it.get("name"):
            uniques.append(it["name"])
        for m in it.get("enchantMods") or []:
            if it.get("inventoryId") == "Amulet" and m.startswith("Allocates "):
                anoint = re.sub(r"\[(?:[^|\]]*\|)?([^\]]*)\]", r"\1", m[len("Allocates "):])
        sockets = it.get("sockets") or []
        by_group: dict[int, list[dict]] = {}
        for g in it.get("socketedItems") or []:
            if g.get("frameType") != 4:   # gems only
                continue
            i = g.get("socket")
            grp = sockets[i].get("group", i) if isinstance(i, int) and i < len(sockets) else i
            by_group.setdefault(grp, []).append(g)
        for gems in by_group.values():
            active = [g["typeLine"] for g in gems if not g.get("support") and g.get("typeLine")]
            if active:
                groups.append((len(gems), it.get("inventoryId") in ("BodyArmour", "Weapon"), active))
    groups.sort(key=lambda g: (g[0], g[1]), reverse=True)
    main = groups[0][2][0] if groups else None
    actives = list(dict.fromkeys(a for g in groups for a in g[2]))
    char = items.get("character") or {}
    return {"class": char.get("class"), "level": char.get("level"), "mainSkill": main,
            "activeGems": actives, "uniques": list(dict.fromkeys(uniques)), "anoint": anoint}


def _skill_matches(summary: dict, skill: str) -> bool:
    s = skill.strip().lower()
    main = (summary.get("mainSkill") or "").lower()
    return bool(main) and (main == s or main.startswith(s + " of ") or main == "vaal " + s)


def ladder_sample(league: str | None = None, ascendancy: str | None = None, skill: str | None = None,
                  sample: int = 10, max_checked: int | None = None, classes: list[str] | None = None,
                  want_passives: bool = True, progress=None) -> dict:
    """Up to `sample` ladder characters (with their items and passives) matching the filters.
    Characters are read in ladder order; with a `skill` filter each one's items are read first
    and its passives only if the main skill matches."""
    lad = ladder_characters(league, ascendancy, scan=3000 if ascendancy else 1000, classes=classes)
    max_checked = max_checked or (sample * 3 if skill else sample)
    picked, checked, errors = [], 0, 0
    for row in lad["characters"]:
        if len(picked) >= sample or checked >= max_checked:
            break
        checked += 1
        if progress:
            progress(len(picked), sample, f"reading {row['character']} (rank {row['rank']})")
        try:
            items = _items_of(row["account"], row["character"])
        except PobError as exc:
            if "rate" in str(exc) or "allows only" in str(exc):
                if picked:
                    break   # keep what we have
                raise
            errors += 1
            continue
        summ = gear_summary(items)
        if not summ["mainSkill"]:
            errors += 1     # gear hidden or empty: nothing to learn from it
            continue
        if skill and not _skill_matches(summ, skill):
            continue
        passives = None
        if want_passives:
            try:
                passives = _passives_of(row["account"], row["character"])
            except PobError as exc:
                if not ("rate" in str(exc) or "allows only" in str(exc)):
                    errors += 1
                    continue
                if picked:
                    break
                raise
        picked.append({"row": row, "items": items, "passives": passives, "summary": summ})
    return {"league": lad["league"], "ladderSize": lad["ladderSize"], "scanned": lad["scanned"],
            "matchingOnLadder": len(lad["characters"]), "checked": checked, "unreadable": errors,
            "filters": {**lad["filters"], **({"skill": skill} if skill else {})}, "picked": picked}


def character_json(entry: dict) -> dict:
    """A sampled character in the shape PoB's importer expects (like fetch_character)."""
    char = dict(entry["items"]["character"])
    char["equipment"] = entry["items"].get("items", [])
    char["passives"] = entry["passives"] or {}
    char["jewels"] = (entry["passives"] or {}).get("items", [])
    return char


def share_table(values: list[list[str]], n: int, top: int) -> list[dict]:
    """[{name, count, pct}] for how many of `n` characters have each value."""
    from collections import Counter
    c = Counter(v for vs in values for v in dict.fromkeys(x for x in vs if x))
    return [{"name": k, "count": v, "pct": round(100 * v / n, 1)} for k, v in c.most_common(top)]
