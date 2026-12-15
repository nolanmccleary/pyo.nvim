"""Deterministic core-to-test, cross-boundary IPC, doc, and fuzz parity interlocks."""

from __future__ import annotations

import ast
import base64
import os
import re
import sys
import tempfile
import threading
import unittest

TESTS_DIR = os.path.dirname(os.path.abspath(__file__))
REPO_ROOT = os.path.dirname(TESTS_DIR)
PYTHON_DIR = os.path.join(REPO_ROOT, "python")
LUA_DIR = os.path.join(REPO_ROOT, "lua", "pyo")

for _p in (TESTS_DIR, PYTHON_DIR):
    if _p not in sys.path:
        sys.path.insert(0, _p)

import _test_helpers as H  # noqa: E402
import pyo_driver  # noqa: E402
import pyo_server  # noqa: E402
import test_fuzz  # noqa: E402


def _read(rel_path: str) -> str:
    with open(os.path.join(REPO_ROOT, rel_path), "r", encoding="utf-8") as fh:
        return fh.read()


class _FakeSession:
    def __init__(self, nb_path: str = "/tmp/a.ipynb") -> None:
        self.notebook_path = nb_path
        self.repo_root = os.path.dirname(os.path.abspath(nb_path))
        self.batch_lock = threading.Lock()
        self.interrupt_event = threading.Event()
        self.restarting_event = threading.Event()
        self.executed_hashes: dict[int, str] = {}
        self.cell_exec_seq: dict[int, int] = {}
        self.last_all_cells: dict[int, str] = {}
        self.last_cell_error: tuple[str, str] | None = None
        self.inputs: list[tuple[str, str]] = []
        self.updates: list[tuple[str, dict]] = []
        self.customs: list[tuple[str, dict]] = []
        self.executed: list[tuple[int, str]] = []

    def execute_cell(self, _req_id: object, cell_num: int, code: str) -> str:
        self.executed.append((cell_num, code))
        return "ok"

    def provide_input(self, input_id: str, value: str) -> None:
        self.inputs.append((input_id, value))

    def send_comm_update(self, cid: str, state: dict) -> None:
        self.updates.append((cid, state))

    def send_comm_custom(self, cid: str, content: dict) -> None:
        self.customs.append((cid, content))


class _FakeServer:
    def __init__(self, sess: _FakeSession | None = None) -> None:
        self._sess = sess or _FakeSession()
        self._cache_enabled = False

    def get_session(self, _nb: str) -> _FakeSession | None:
        return self._sess

    def ensure_session(self, _nb: str) -> _FakeSession:
        return self._sess

    def _resolve_target_root(self, nb: str) -> tuple[str, str]:
        return os.path.abspath(nb), os.path.dirname(os.path.abspath(nb))

    def _ensure_session_venv(self, _canon_root: str, _target: str) -> str:
        return sys.executable

    def restart_session(self, _nb: str) -> None:
        return None

    def install_packages(self, _nb: str, pkgs: list[str], rfiles: list[str]) -> tuple[bool, str]:
        return True, f"installed {len(pkgs)} pkgs, {len(rfiles)} files"

    def _is_shutting_down(self) -> bool:
        return False

    def shutdown_all(self) -> None:
        return None


def _probe_srv_ping(handler) -> None:
    with H.capture_emit(pyo_server) as evs:
        stop = handler(_FakeServer(), 1, {"cmd": "ping"})
    assert stop is False and evs[-1]["event"] == "pong"


def _probe_srv_shutdown(handler) -> None:
    try:
        with H.capture_emit(pyo_server) as evs:
            stop = handler(_FakeServer(), 2, {"cmd": "shutdown"})
        assert stop is True and evs[-1]["event"] == "shutdown_ok"
    finally:
        pyo_server._SHUTTING_DOWN.clear()


def _probe_srv_execute(handler) -> None:
    sess = _FakeSession()
    orig_spawn = pyo_server._spawn
    pyo_server._spawn = lambda fn: fn()
    try:
        stop = handler(_FakeServer(sess), 3, {"cmd": "execute", "notebook": "/tmp/a.ipynb", "cell_num": 1, "code": "x = 1"})
        assert stop is False and sess.executed == [(1, "x = 1")]
    finally:
        pyo_server._spawn = orig_spawn


def _probe_srv_execute_batch(handler) -> None:
    sess = _FakeSession()
    orig_spawn = pyo_server._spawn
    pyo_server._spawn = lambda fn: fn()
    try:
        with H.capture_emit(pyo_server) as evs:
            stop = handler(
                _FakeServer(sess),
                4,
                {"cmd": "execute_batch", "notebook": "/tmp/a.ipynb", "targets": [1], "all_cells": {"1": "y = 2"}},
            )
        assert stop is False and sess.executed == [(1, "y = 2")] and evs[-1]["event"] == "batch_done" and evs[-1]["ok"] is True
    finally:
        pyo_server._spawn = orig_spawn


def _probe_srv_sync_spawn(cmd: str, payload: dict, expected_event: str):
    def _runner(handler) -> None:
        orig_spawn = pyo_server._spawn
        pyo_server._spawn = lambda fn: fn()
        try:
            with H.capture_emit(pyo_server) as evs:
                stop = handler(_FakeServer(), 5, {"cmd": cmd, **payload})
            assert stop is False and any(e.get("event") == expected_event for e in evs), evs
        finally:
            pyo_server._spawn = orig_spawn
    return _runner


def _probe_srv_interrupt(handler) -> None:
    orig_spawn = pyo_server._spawn
    pyo_server._spawn = lambda fn: fn()
    try:
        srv = _FakeServer()
        srv.get_session = lambda _nb: None  # type: ignore[assignment]
        with H.capture_emit(pyo_server) as evs:
            stop = handler(srv, 6, {"cmd": "interrupt", "notebook": "/tmp/a.ipynb"})
        assert stop is False and evs[-1]["event"] == "status_info"
    finally:
        pyo_server._spawn = orig_spawn


def _probe_srv_install(handler) -> None:
    orig_spawn = pyo_server._spawn
    pyo_server._spawn = lambda fn: fn()
    try:
        with H.capture_emit(pyo_server) as evs:
            stop = handler(_FakeServer(), 7, {"cmd": "install_packages", "notebook": "/tmp/a.ipynb", "packages": ["demo"], "req_files": []})
        assert stop is False and evs[-1]["event"] == "install_done" and evs[-1]["ok"] is True
    finally:
        pyo_server._spawn = orig_spawn


def _probe_srv_input_reply(handler) -> None:
    sess = _FakeSession()
    srv = _FakeServer(sess)
    stop = handler(srv, 8, {"cmd": "input_reply", "notebook": "/tmp/a.ipynb", "input_id": "i1", "value": "v1"})
    assert stop is False and sess.inputs == [("i1", "v1")]


def _probe_srv_comm_update(handler) -> None:
    sess = _FakeSession()
    srv = _FakeServer(sess)
    stop = handler(srv, 9, {"cmd": "comm_update", "notebook": "/tmp/a.ipynb", "comm_id": "c1", "state": {"value": 3}})
    assert stop is False and sess.updates == [("c1", {"value": 3})]


def _probe_srv_comm_custom(handler) -> None:
    sess = _FakeSession()
    srv = _FakeServer(sess)
    stop = handler(srv, 10, {"cmd": "comm_custom", "notebook": "/tmp/a.ipynb", "comm_id": "c1", "content": {"click": True}})
    assert stop is False and sess.customs == [("c1", {"click": True})]


SERVER_CMD_PROBES = {
    "ping": _probe_srv_ping,
    "shutdown": _probe_srv_shutdown,
    "execute": _probe_srv_execute,
    "execute_batch": _probe_srv_execute_batch,
    "prepare_root": _probe_srv_sync_spawn("prepare_root", {"notebook": "/tmp/a.ipynb"}, "root_prepared"),
    "interrupt": _probe_srv_interrupt,
    "restart": _probe_srv_sync_spawn("restart", {"notebook": "/tmp/a.ipynb"}, "kernel_restarted"),
    "install_packages": _probe_srv_install,
    "input_reply": _probe_srv_input_reply,
    "comm_update": _probe_srv_comm_update,
    "comm_custom": _probe_srv_comm_custom,
}


def _probe_drv_ping(handler) -> None:
    with H.capture_emit(pyo_driver) as evs:
        stop = handler({"cmd": "ping"})
    assert stop is False and evs[-1]["event"] == "pong"


def _probe_drv_shutdown(handler) -> None:
    try:
        with H.capture_emit(pyo_driver) as evs:
            stop = handler({"id": 1, "cmd": "shutdown"})
        assert stop is True and evs[-1]["event"] == "shutdown_ok"
    finally:
        pyo_driver._SHUTTING_DOWN.clear()


def _probe_drv_clear_cache(handler) -> None:
    with H.capture_emit(pyo_driver) as evs:
        stop = handler({"cmd": "clear_cache"})
    assert stop is False and evs[-1]["event"] == "cache_cleared"


def _probe_drv_list_fonts(handler) -> None:
    with H.capture_emit(pyo_driver) as evs:
        stop = handler({"cmd": "list_fonts"})
    assert stop is False and evs[-1]["event"] == "fonts_list" and isinstance(evs[-1]["fonts"], list)


def _probe_drv_warmup(handler) -> None:
    with H.capture_emit(pyo_driver) as evs:
        stop = handler({"id": 2, "cmd": "warmup"})
    assert stop is False and evs[-1]["event"] == "warmup_ok"
    wt = pyo_driver._WARMUP_THREAD
    if wt is not None and wt.is_alive():
        wt.join(timeout=5.0)


def _probe_drv_render_blocks(handler) -> None:
    with H.capture_emit(pyo_driver) as evs:
        stop = handler({"id": 3, "cmd": "render_blocks", "blocks": [], "cell_w": 10, "cell_h": 20})
    assert stop is False and evs[-1]["event"] == "rendered_blocks"


DRIVER_CMD_PROBES = {
    "ping": _probe_drv_ping,
    "shutdown": _probe_drv_shutdown,
    "clear_cache": _probe_drv_clear_cache,
    "list_fonts": _probe_drv_list_fonts,
    "warmup": _probe_drv_warmup,
    "render_blocks": _probe_drv_render_blocks,
}


def _probe_render_image(fn) -> None:
    png_bytes = base64.b64decode(
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
    )
    with tempfile.NamedTemporaryFile(suffix=".png", delete=False) as tf:
        tf.write(png_bytes)
        path = tf.name
    try:
        res = fn({"kind": "image", "key": "img-probe", "path": path, "max_cols": 20, "max_rows": 10}, 10.0, 20.0)
        H.assert_png_ok(unittest.TestCase(), res)
    finally:
        try:
            os.unlink(path)
        except OSError:
            pass


DRIVER_RENDERER_PROBES = {
    "heading": lambda fn: H.assert_png_ok(
        unittest.TestCase(), fn({"kind": "heading", "key": "h-probe", "level": 1, "text": "Hi"}, 10.0, 20.0)
    ),
    "math": lambda fn: H.assert_png_ok(
        unittest.TestCase(), fn({"kind": "math", "key": "m-probe", "tex": "x^2"}, 10.0, 20.0)
    ),
    "inline_math": lambda fn: H.assert_png_ok(
        unittest.TestCase(), fn({"kind": "inline_math", "key": "im-probe", "tex": "a+b"}, 10.0, 20.0)
    ),
    "math_prose": lambda fn: H.assert_png_ok(
        unittest.TestCase(),
        fn(
            {
                "kind": "math_prose",
                "key": "mp-probe",
                "runs": [{"t": "text", "s": "Let "}, {"t": "math", "s": r"\alpha + \beta"}, {"t": "text", "s": " hold."}],
            },
            10.0,
            20.0,
        ),
    ),
    "image": _probe_render_image,
}


class ContractParityTests(unittest.TestCase):
    def test_executable_server_driver_and_renderer_probes(self) -> None:
        self.assertEqual(
            set(SERVER_CMD_PROBES),
            set(pyo_server._COMMANDS),
            "Update SERVER_CMD_PROBES in tests/test_contract.py when adding/removing entries in pyo_server._COMMANDS",
        )
        for name, probe in SERVER_CMD_PROBES.items():
            with self.subTest(server_cmd=name):
                probe(pyo_server._COMMANDS[name])

        self.assertEqual(
            set(DRIVER_CMD_PROBES),
            set(pyo_driver._COMMANDS),
            "Update DRIVER_CMD_PROBES in tests/test_contract.py when adding/removing entries in pyo_driver._COMMANDS",
        )
        for name, probe in DRIVER_CMD_PROBES.items():
            with self.subTest(driver_cmd=name):
                probe(pyo_driver._COMMANDS[name])

        self.assertEqual(
            set(DRIVER_RENDERER_PROBES),
            set(pyo_driver._RENDERERS),
            "Update DRIVER_RENDERER_PROBES in tests/test_contract.py when updating pyo_driver._RENDERERS",
        )
        for kind, probe in DRIVER_RENDERER_PROBES.items():
            with self.subTest(renderer=kind):
                probe(pyo_driver._RENDERERS[kind])

        for fontset in pyo_driver._VALID_MATH_FONTSETS:
            with self.subTest(mathtext_fontset=fontset):
                res = pyo_driver._render_math(
                    {"kind": "math", "key": "fs-" + fontset, "tex": r"\alpha + 1", "mathtext_fontset": fontset},
                    10.0,
                    20.0,
                )
                H.assert_png_ok(self, res)

    def test_cross_boundary_python_lua_ipc_parity(self) -> None:
        # 1. Lua server.lua sent cmds <-> pyo_server._COMMANDS
        srv_lua = _read("lua/pyo/server.lua")
        lua_srv_cmds = set(re.findall(r'\bcmd\s*=\s*"([a-z0-9_]+)"', srv_lua))
        lua_srv_cmds.update(re.findall(r'send_comm\([^,]+,\s*"([a-z0-9_]+)"', srv_lua))
        py_srv_cmds = set(pyo_server._COMMANDS)
        self.assertEqual(
            lua_srv_cmds - py_srv_cmds,
            set(),
            "lua/pyo/server.lua sends unknown cmd(s) not present in python/pyo_server.py _COMMANDS",
        )
        allowed_py_only_srv = {"ping", "execute"}
        self.assertEqual(
            py_srv_cmds - lua_srv_cmds,
            allowed_py_only_srv,
            "pyo_server._COMMANDS changed relative to lua/pyo/server.lua; wire Lua sender or update allowlist in tests/test_contract.py",
        )

        # 2. Lua driver.lua sent cmds <-> pyo_driver._COMMANDS
        drv_lua = _read("lua/pyo/driver.lua")
        lua_drv_cmds = set(re.findall(r'\bcmd\s*=\s*"([a-z0-9_]+)"', drv_lua))
        py_drv_cmds = set(pyo_driver._COMMANDS)
        self.assertEqual(
            lua_drv_cmds - py_drv_cmds,
            set(),
            "lua/pyo/driver.lua sends unknown cmd(s) not present in python/pyo_driver.py _COMMANDS",
        )
        self.assertEqual(
            py_drv_cmds - lua_drv_cmds,
            {"ping"},
            "pyo_driver._COMMANDS changed relative to lua/pyo/driver.lua; wire Lua sender or update allowlist in tests/test_contract.py",
        )

        # 3. pyo_server.py emitted events <-> Lua server.lua + buffer.lua event handlers
        srv_py_src = _read("python/pyo_server.py")
        py_events = set(re.findall(r'"event":\s*"([a-z0-9_]+)"', srv_py_src))
        buf_lua = _read("lua/pyo/buffer.lua")
        # Scope buffer.lua scan to the server-event functions so state.kind == "ipynb"/"markdown" aren't matched
        m_ev_fn = re.search(r"local function handle_cell_event\(.*", buf_lua, re.DOTALL)
        self.assertIsNotNone(m_ev_fn)
        lua_events = set(re.findall(r'ev\.event\s*==\s*"([a-z0-9_]+)"', srv_lua))
        lua_events.update(re.findall(r'kind\s*==\s*"([a-z0-9_]+)"', m_ev_fn.group(0)))
        allowed_py_only_events = {"ready", "pong"}
        allowed_lua_only_events = {"server_exited", "server_stopped"}
        self.assertEqual(
            py_events - lua_events,
            allowed_py_only_events,
            "pyo_server.py emitted event mismatch vs Lua handlers in lua/pyo/server.lua & lua/pyo/buffer.lua",
        )
        self.assertEqual(
            lua_events - py_events,
            allowed_lua_only_events,
            "Lua handles unknown server event not emitted in python/pyo_server.py",
        )

        # 4. pyo_driver.py emitted events <-> lua/pyo/driver.lua event handlers
        drv_py_src = _read("python/pyo_driver.py")
        py_drv_events = set(re.findall(r'"event":\s*"([a-z0-9_]+)"', drv_py_src))
        lua_drv_events = set(re.findall(r'ev\.event\s*==\s*"([a-z0-9_]+)"', drv_lua))
        self.assertEqual(
            py_drv_events - lua_drv_events,
            {"pong", "cache_cleared", "warmup_ok"},
            "pyo_driver.py emitted event mismatch vs lua/pyo/driver.lua handle_line",
        )
        self.assertEqual(
            lua_drv_events - py_drv_events,
            set(),
            "lua/pyo/driver.lua handles unknown event not emitted by python/pyo_driver.py",
        )

    def test_docs_commands_config_and_requirements_parity(self) -> None:
        cmds_src = _read("lua/pyo/commands.lua")
        header_line = cmds_src.splitlines()[0]
        live_cmds = set(re.findall(r'cmd\("(J[a-z]+)"', cmds_src))
        self.assertTrue(live_cmds, "Failed to parse commands from lua/pyo/commands.lua")

        readme = _read("README.md")
        helpdoc = _read("doc/pyo.txt")
        header_cmds = set(re.findall(r":(J[a-z]+)\b", header_line))
        self.assertEqual(
            header_cmds,
            live_cmds,
            "lua/pyo/commands.lua header comment :J* list drifted from live user commands",
        )
        for c in sorted(live_cmds):
            cmd_pat = re.compile(r"(?<!\w):" + re.escape(c) + r"\b")
            self.assertRegex(readme, cmd_pat, f"Command :{c} missing from README.md")
            self.assertRegex(helpdoc, cmd_pat, f"Command :{c} missing from doc/pyo.txt")

        init_src = _read("lua/pyo/init.lua")
        m = re.search(r"local defaults = \{(.*?)\n\}", init_src, re.DOTALL)
        self.assertIsNotNone(m)
        leaf_keys: set[str] = set()
        for raw_ln in m.group(1).splitlines():
            clean_ln = re.sub(r"--.*$", "", raw_ln).strip()
            if not clean_ln or clean_ln in ("{", "}", "},") or clean_ln.endswith("{"):
                continue
            km = re.match(r"^([A-Za-z_][A-Za-z0-9_]*)\s*=", clean_ln)
            if km:
                leaf_keys.add(km.group(1))
        self.assertTrue(leaf_keys, "Failed to parse config leaf keys from lua/pyo/init.lua defaults")
        for k in sorted(leaf_keys):
            k_pat = re.compile(r"\b" + re.escape(k) + r"\b")
            self.assertRegex(readme, k_pat, f"Config option '{k}' missing from README.md")
            self.assertRegex(helpdoc, k_pat, f"Config option '{k}' missing from doc/pyo.txt")

        reqs_txt = _read("python/requirements.txt")
        req_pkgs = {
            re.split(r"[<>=!~\s]", line.strip())[0].lower()
            for line in reqs_txt.splitlines()
            if line.strip() and not line.strip().startswith("#")
        }
        health_lua = _read("lua/pyo/health.lua")
        m_mods = re.search(r'mods\s*=\s*\(([^)]+)\)', health_lua)
        self.assertIsNotNone(m_mods)
        health_mods = {s.lower() for s in re.findall(r'"([^"]+)"', m_mods.group(1))}
        normalized_reqs = {("pil" if p == "pillow" else p) for p in req_pkgs}
        self.assertEqual(
            normalized_reqs,
            health_mods,
            "python/requirements.txt and lua/pyo/health.lua Python probe list drifted out of sync",
        )

    def test_fuzz_surface_parity(self) -> None:
        self.assertEqual(
            set(test_fuzz.SERVER_DAEMON_FUZZ_CMDS) | {"shutdown"},
            set(pyo_server._COMMANDS),
            "Update test_fuzz.SERVER_DAEMON_FUZZ_CMDS to cover every command in pyo_server._COMMANDS",
        )
        self.assertEqual(
            set(test_fuzz.DRIVER_DAEMON_FUZZ_CMDS) | {"shutdown"},
            set(pyo_driver._COMMANDS),
            "Update test_fuzz.DRIVER_DAEMON_FUZZ_CMDS to cover every command in pyo_driver._COMMANDS",
        )

        fuzz_lua = _read("tests/fuzz_lua.lua")
        widgets_lua = _read("lua/pyo/widgets.lua")
        render_lua = _read("lua/pyo/render.lua")
        self.assertIn("widgets._SUPPORTED_MODELS", fuzz_lua)
        self.assertIn("widgets._ACTIONS", fuzz_lua)
        m_mimes = re.search(r"M\._OUTPUT_MIMES\s*=\s*\{(.*?)\}", render_lua, re.DOTALL)
        self.assertIsNotNone(m_mimes)
        for mime in re.findall(r'"([^"]+)"', m_mimes.group(1)):
            self.assertIn(
                mime,
                fuzz_lua,
                f"Output MIME '{mime}' from render._OUTPUT_MIMES is not covered in tests/fuzz_lua.lua",
            )
        self.assertIn("M._SUPPORTED_MODELS", widgets_lua)


if __name__ == "__main__":
    unittest.main()
