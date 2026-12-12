#!/usr/bin/env python3
"""Python unit, fuzz, and contract runner with scoped warning enforcement and --audit scorecard."""

from __future__ import annotations

import argparse
import ast
import glob
import os
import re
import sys
import trace
import unittest
import warnings

TESTS_CI_DIR = os.path.dirname(os.path.abspath(__file__))
TESTS_DIR = os.path.dirname(TESTS_CI_DIR)
REPO_ROOT = os.path.dirname(TESTS_DIR)
PYTHON_DIR = os.path.join(REPO_ROOT, "python")

for _p in (TESTS_DIR, PYTHON_DIR):
    if _p not in sys.path:
        sys.path.insert(0, _p)


def _configure_warnings() -> None:
    warnings.simplefilter("default")
    warnings.filterwarnings("error", category=SyntaxWarning)
    mod_pat = r"^(?:pyo_server|pyo_driver|_pyo_ipc|test_|_test_helpers)"
    warnings.filterwarnings("error", category=DeprecationWarning, module=mod_pat)
    warnings.filterwarnings("error", category=ResourceWarning, module=mod_pat)


def _run_suite() -> unittest.TestResult:
    loader = unittest.TestLoader()
    suite = loader.discover(start_dir=TESTS_DIR, pattern="test_*.py")
    runner = unittest.TextTestRunner(verbosity=2)
    return runner.run(suite)


def _count_executable_lines(path: str) -> set[int]:
    with open(path, "r", encoding="utf-8") as fh:
        tree = ast.parse(fh.read(), filename=path)
    lines: set[int] = set()
    for node in ast.walk(tree):
        if isinstance(node, ast.stmt) and hasattr(node, "lineno"):
            if isinstance(node, ast.Expr) and isinstance(node.value, ast.Constant) and isinstance(node.value.value, str):
                continue
            lines.add(node.lineno)
    return lines


def _print_audit_scorecard(py_counts: dict[tuple[str, int], int] | None) -> None:
    import pyo_driver  # noqa: E402
    import pyo_server  # noqa: E402
    import test_fuzz  # noqa: E402

    def _read(rel: str) -> str:
        with open(os.path.join(REPO_ROOT, rel), "r", encoding="utf-8") as fh:
            return fh.read()

    cmds_src = _read("lua/pyo/commands.lua")
    srv_lua = _read("lua/pyo/server.lua")
    buf_lua = _read("lua/pyo/buffer.lua")
    wid_lua = _read("lua/pyo/widgets.lua")
    ren_lua = _read("lua/pyo/render.lua")
    init_lua = _read("lua/pyo/init.lua")
    srv_py = _read("python/pyo_server.py")

    live_cmds = set(re.findall(r'cmd\("(J[a-z]+)"', cmds_src))
    m_ev_fn = re.search(r"local function handle_cell_event\(.*", buf_lua, re.DOTALL)
    lua_events = set(re.findall(r'ev\.event\s*==\s*"([a-z0-9_]+)"', srv_lua))
    if m_ev_fn:
        lua_events.update(re.findall(r'kind\s*==\s*"([a-z0-9_]+)"', m_ev_fn.group(0)))
    py_events = set(re.findall(r'"event":\s*"([a-z0-9_]+)"', srv_py))
    m_models = re.search(r"M\._SUPPORTED_MODELS\s*=\s*\{(.*?)\}", wid_lua, re.DOTALL)
    m_acts = re.search(r"M\._ACTIONS\s*=\s*\{(.*?)\}", wid_lua, re.DOTALL)
    m_mimes = re.search(r"M\._OUTPUT_MIMES\s*=\s*\{(.*?)\}", ren_lua, re.DOTALL)
    models = re.findall(r'"([^"]+)"', m_models.group(1)) if m_models else []
    acts = re.findall(r'"([^"]+)"', m_acts.group(1)) if m_acts else []
    mimes = re.findall(r'"([^"]+)"', m_mimes.group(1)) if m_mimes else []
    lua_suites = sorted(glob.glob(os.path.join(TESTS_DIR, "nvim", "test_*.lua")))
    init_block = re.search(r"local defaults = \{(.*?)\n\}", init_lua, re.DOTALL)
    leaf_count = len([ln for ln in init_block.group(1).splitlines() if "=" in ln and not ln.strip().endswith("{")]) if init_block else 0

    lua_srv_cmds = set(re.findall(r'\bcmd\s*=\s*"([a-z0-9_]+)"', srv_lua))
    lua_srv_cmds.update(re.findall(r'send_comm\([^,]+,\s*"([a-z0-9_]+)"', srv_lua))

    print("\n== Surface Scorecard (--audit) ==")
    print(f"  User Commands (:J*)       : {len(live_cmds)} (interlocked across commands.lua, README, doc/pyo.txt, fuzz/contract)")
    print(f"  Config Leaf Keys          : {leaf_count} (interlocked across init.lua defaults, README, doc/pyo.txt)")
    print(f"  Server Daemon Cmds        : {len(pyo_server._COMMANDS)} (fuzz={len(test_fuzz.SERVER_DAEMON_FUZZ_CMDS)}+shutdown, Lua={len(lua_srv_cmds)})")
    print(f"  Driver Daemon Cmds        : {len(pyo_driver._COMMANDS)} (fuzz={len(test_fuzz.DRIVER_DAEMON_FUZZ_CMDS)}+shutdown)")
    print(f"  Server<->Lua IPC Events   : py={len(py_events)} lua={len(lua_events)}")
    print(f"  Driver Renderers          : {len(pyo_driver._RENDERERS)} + {len(pyo_driver._VALID_MATH_FONTSETS)} math fontsets")
    print(f"  Widget Models / Actions   : {len(models)} models / {len(acts)} actions")
    print(f"  Output MIMEs              : {len(mimes)}")
    print(f"  Lua Test Modules          : {len(lua_suites)} domain files")

    if py_counts is not None:
        print("\n== Python Line Coverage (--audit) ==")
        tot_hit, tot_exec = 0, 0
        for fp in sorted(glob.glob(os.path.join(PYTHON_DIR, "*.py"))):
            norm = os.path.abspath(fp)
            exec_lines = _count_executable_lines(norm)
            hit_lines = {ln for (f, ln), cnt in py_counts.items() if cnt > 0 and os.path.abspath(f) == norm and ln in exec_lines}
            nh, ne = len(hit_lines), len(exec_lines)
            tot_hit += nh
            tot_exec += ne
            pct = (nh * 100.0 / ne) if ne else 100.0
            print(f"  {os.path.basename(fp):<24s} {nh:4d} / {ne:4d} ({pct:5.1f}%)")
        tot_pct = (tot_hit * 100.0 / tot_exec) if tot_exec else 100.0
        print(f"  TOTAL                    {tot_hit:4d} / {tot_exec:4d} ({tot_pct:5.1f}%)")


def main() -> int:
    parser = argparse.ArgumentParser(description="Run Python tests for pyo.nvim")
    parser.add_argument("--audit", action="store_true", help="Print surface scorecard and Python trace line coverage")
    args = parser.parse_args()

    _configure_warnings()
    os.chdir(REPO_ROOT)

    py_counts: dict[tuple[str, int], int] | None = None
    if args.audit:
        tracer = trace.Trace(count=True, trace=False, ignoredirs=[sys.prefix, sys.exec_prefix])
        result = tracer.runfunc(_run_suite)
        py_counts = tracer.results().counts
    else:
        result = _run_suite()

    if len(result.skipped) > 0:
        print(f"ERROR: {len(result.skipped)} Python test(s) were skipped; zero skips allowed.", file=sys.stderr)
        return 1
    if not result.wasSuccessful():
        return 1

    if args.audit:
        _print_audit_scorecard(py_counts)
    print("PYTHON_SUITE_OK")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
