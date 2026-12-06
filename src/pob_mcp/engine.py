"""Embedded Path of Building engine.

Runs PoB's own Lua code inside LuaJIT (via the `lupa` package) so stats come
from PoB's real calculation engine. All Lua work happens on one dedicated
thread because a Lua state is not thread-safe.
"""

from __future__ import annotations

import base64
import concurrent.futures
import json
import logging
import os
import re
import threading
import urllib.parse
import urllib.request
import zlib
from pathlib import Path

log = logging.getLogger("pob_mcp")

BRIDGE = Path(__file__).with_name("bridge.lua")
_ORIG_CWD = Path.cwd()


try:  # surface our messages to the model (MCP SDK 2.x hides other exceptions)
    from mcp.server.mcpserver.exceptions import ToolError as _ToolErrorBase
except ImportError:  # MCP SDK 1.x
    try:
        from mcp.server.fastmcp.exceptions import ToolError as _ToolErrorBase
    except ImportError:
        _ToolErrorBase = RuntimeError


class PobError(_ToolErrorBase):
    pass


# ---------------------------------------------------------------------------
# Build code helpers
# ---------------------------------------------------------------------------

def decode_build_code(code: str) -> str:
    """PoB share code (url-safe base64 of zlib-deflated XML) -> XML text."""
    s = re.sub(r"\s+", "", code)
    s = s.replace("-", "+").replace("_", "/")
    s += "=" * (-len(s) % 4)
    try:
        return zlib.decompress(base64.b64decode(s)).decode("utf-8")
    except Exception as exc:  # noqa: BLE001
        raise PobError(f"Not a valid Path of Building build code: {exc}") from exc


def encode_build_code(xml: str) -> str:
    data = zlib.compress(xml.encode("utf-8"), 9)
    return base64.b64encode(data).decode("ascii").replace("+", "-").replace("/", "_")


_RAW_URLS = [
    (re.compile(r"^https?://(?:www\.)?pobb\.in/(?:u/[^/]+/)?([\w-]+)/?$"), "https://pobb.in/{}/raw"),
    (re.compile(r"^https?://(?:www\.)?pastebin\.com/(?:raw/)?(\w+)/?$"), "https://pastebin.com/raw/{}"),
    (re.compile(r"^https?://(?:www\.)?poe\.ninja/(?:poe1/)?pob/(?:raw/)?(\w+)/?$"), "https://poe.ninja/pob/raw/{}"),
    (re.compile(r"^https?://(?:www\.)?poedb\.tw/pob/(\w+)(?:/raw)?/?$"), "https://poedb.tw/pob/{}/raw"),
]


def fetch_build_url(url: str, timeout: float = 20) -> str:
    raw = None
    for pat, tmpl in _RAW_URLS:
        m = pat.match(url.strip())
        if m:
            raw = tmpl.format(m.group(1))
            break
    if raw is None:
        raw = url.strip()
    req = urllib.request.Request(raw, headers={"User-Agent": "pathofbuilding-mcp/0.5"})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:  # noqa: S310
            return resp.read().decode("utf-8").strip()
    except Exception as exc:  # noqa: BLE001
        raise PobError(f"Could not download build from {raw}: {exc}") from exc


def resolve_build_input(source: str) -> str:
    """Accepts XML text, a share code, a build-site URL, or a local file path."""
    s = source.strip()
    if s.startswith("<"):
        return s
    if re.match(r"^https?://", s):
        s = fetch_build_url(s)
        if s.startswith("<"):
            return s
        return decode_build_code(s)
    p = Path(os.path.expanduser(s))
    if not p.is_absolute():
        p = _ORIG_CWD / p
    if len(s) < 1024 and p.suffix.lower() in {".xml", ".txt"} and p.is_file():
        text = p.read_text(encoding="utf-8").strip()
        return text if text.startswith("<") else decode_build_code(text)
    return decode_build_code(s)


def _round(v):
    if isinstance(v, float):
        return round(v, 2) if abs(v) < 1e15 else v
    if isinstance(v, dict):
        return {k: _round(x) for k, x in v.items()}
    if isinstance(v, list):
        return [_round(x) for x in v]
    return v


# ---------------------------------------------------------------------------
# Engine
# ---------------------------------------------------------------------------

GAMES = ("poe1", "poe2")
REPOS = {"poe1": "https://github.com/PathOfBuildingCommunity/PathOfBuilding",
         "poe2": "https://github.com/PathOfBuildingCommunity/PathOfBuilding-PoE2"}
GAME_NAMES = {"poe1": "Path of Exile", "poe2": "Path of Exile 2"}


def detect_game(src: Path) -> str:
    """Which game a PoB `src` folder is for: PoB for PoE2 says so in its manifest, and its
    live target version is 0_x (PoE1's is 3_x)."""
    manifest = src.parent / "manifest.xml"
    try:
        if manifest.is_file() and "PathOfBuilding-PoE2" in manifest.read_text(encoding="utf-8", errors="replace"):
            return "poe2"
    except OSError:
        pass
    try:
        text = (src / "GameVersions.lua").read_text(encoding="utf-8", errors="replace")
        m = re.search(r'liveTargetVersion\s*=\s*"(\d+)_', text)
        if m and m.group(1) == "0":
            return "poe2"
    except OSError:
        pass
    return "poe1"


def xml_game(xml: str) -> str:
    """Which game an exported build is for (PoB for PoE2 writes <PathOfBuilding2>)."""
    head = xml[:400]
    return "poe2" if "<PathOfBuilding2" in head else "poe1"


def _src_of(c: Path) -> tuple[Path | None, Path | None]:
    """(source checkout src folder, installed copy) found at c, if any."""
    installed = None
    for d in (c / "src", c):
        if (d / "_SimpleGraphic.def.lua").is_file() and (d / "Launch.lua").is_file():
            return d.resolve(), None
        if (d / "Launch.lua").is_file():
            installed = d
    return None, installed


def find_pob_src(explicit: str | None = None, game: str | None = None) -> Path:
    """Locate the `src` folder of a PathOfBuilding git checkout (for `game`, if given)."""
    candidates = []
    if explicit:
        candidates.append(Path(os.path.expanduser(explicit)))
    for env in (("POB2_PATH", "POB_PATH") if game == "poe2" else ("POB_PATH", "POB2_PATH")):
        if os.environ.get(env):
            candidates.append(Path(os.path.expanduser(os.environ[env])))
    home = Path.home()
    defaults = {"poe1": [home / "PathOfBuilding", home / "src" / "PathOfBuilding"],
                "poe2": [home / "PathOfBuilding-PoE2", home / "src" / "PathOfBuilding-PoE2"]}
    for g in ((game,) if game else GAMES):
        candidates += defaults[g]
    installed_copy = None
    for c in candidates:
        src, installed = _src_of(c)
        if src and (game is None or detect_game(src) == game):
            return src
        installed_copy = installed_copy or installed
    hint = ""
    if installed_copy:
        hint = (f" Found {installed_copy}, but that looks like an installed copy of PoB, which lacks the "
                "headless support files.")
    g = game or "poe1"
    env = "POB2_PATH (or --pob2-path)" if g == "poe2" else "POB_PATH (or --pob-path)"
    raise PobError(
        f"Could not find a Path of Building source checkout for {GAME_NAMES[g]}." + hint
        + f" Clone it with `git clone {REPOS[g]}` and set {env} to that folder."
    )


# PoB opens files relative to its src folder while it runs, and a process has one working
# directory: with an engine per game, every Lua call runs in its own folder, one at a time.
_cwd_lock = threading.RLock()


class PobEngine:
    def __init__(self, pob_path: str | None = None, game: str | None = None):
        self._pob_path = pob_path
        self._game = game
        self._pool = concurrent.futures.ThreadPoolExecutor(max_workers=1, thread_name_prefix="pob-lua")
        self._lua = None
        self._call = None
        self._boot_lock = threading.Lock()
        self.loaded = False
        self.src: Path | None = None

    # -- runs on the Lua thread -------------------------------------------------
    def _boot(self):
        from lupa import luajit21 as lupa_jit  # bundled LuaJIT 2.1

        self.src = find_pob_src(self._pob_path, self._game)
        self._game = detect_game(self.src)
        log.info("Booting Path of Building (%s) from %s", GAME_NAMES[self._game], self.src)
        _cwd_lock.acquire()
        try:
            os.chdir(self.src)
            self._boot_lua()
        finally:
            _cwd_lock.release()

    def _boot_lua(self):
        from lupa import luajit21 as lupa_jit  # bundled LuaJIT 2.1
        lua = lupa_jit.LuaRuntime(unpack_returned_tuples=True, encoding=None)

        def inflate(data):
            if isinstance(data, str):
                data = data.encode("latin-1")
            return zlib.decompress(bytes(data), zlib.MAX_WBITS | 32)

        def deflate(data):
            if isinstance(data, str):
                data = data.encode("latin-1")
            return zlib.compress(bytes(data), 9)

        loader = lua.eval("function(src, name) return assert(loadstring(src, name)) end")
        fn = loader(BRIDGE.read_bytes(), b"@bridge.lua")
        fn(inflate, deflate)
        self._call = lua.globals()[b"pob_call"]
        self._lua = lua

    def _invoke(self, method: str, params: dict | None):
        if self._lua is None:
            self._boot()
        with _cwd_lock:
            if Path.cwd() != self.src:
                os.chdir(self.src)
            raw = self._call(method.encode(), json.dumps(params or {}).encode("utf-8"))
        if isinstance(raw, bytes):
            raw = raw.decode("utf-8", errors="replace")
        res = json.loads(raw)
        if not res.get("ok"):
            log.debug("Lua traceback: %s", res.get("traceback"))
            raise PobError(res.get("error") or "unknown error")
        return _round(res.get("result"))

    # -- public, thread-safe ------------------------------------------------------
    @property
    def game(self) -> str:
        """"poe1" or "poe2" (found from the PoB folder; booting is not needed)."""
        if self._game is None or self.src is None:
            src = self.src or find_pob_src(self._pob_path, self._game)
            self._game = detect_game(src)
        return self._game

    def call(self, method: str, params: dict | None = None):
        return self._pool.submit(self._invoke, method, params).result()

    def warm_up(self):
        return self._pool.submit(lambda: self._lua or self._boot())

    def load_build(self, source: str, name: str | None = None) -> dict:
        xml = resolve_build_input(source)
        if xml_game(xml) != self.game:
            raise PobError(f"This is a {GAME_NAMES[xml_game(xml)]} build, but this engine runs "
                           f"Path of Building for {GAME_NAMES[self.game]}.")
        res = self.call("load_xml", {"xml": xml, "name": name or "Imported build"})
        self.loaded = True
        return res

    def require_build(self):
        if not self.loaded:
            raise PobError("No build loaded. Call load_build (or new_build) first.")
