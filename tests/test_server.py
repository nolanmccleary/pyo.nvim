"""Focused unit, command, daemon, and kernel-integration tests for python/pyo_server.py."""

from __future__ import annotations

import importlib.util
import os
import queue
import signal
import stat
import sys
import tempfile
import threading
import unittest
from unittest import mock

import _test_helpers as H  # noqa: E402

_HAS_JUPYTER = (
    importlib.util.find_spec("jupyter_client") is not None
    and importlib.util.find_spec("ipykernel") is not None
)

if _HAS_JUPYTER:
    import pyo_server as srv  # noqa: E402
else:  # pragma: no cover
    srv = None  # type: ignore[assignment]


def tearDownModule() -> None:
    H.close_jupyter_event_loop()


@unittest.skipUnless(_HAS_JUPYTER, "jupyter_client/ipykernel not installed")
class ServerAstAndPlanTests(unittest.TestCase):
    def test_dependency_resolution_and_transitive_invalidation(self) -> None:
        cells = {
            1: "x = 10\ny = 20\n",
            2: "z = 99\n",
            3: "x = x + 5\n",
            4: "print(x + y)\n",
        }
        self.assertEqual(srv.resolve_execution_plan(cells, [4], {}), ([1, 3], [1, 3, 4]))

        executed = {1: srv._code_hash(cells[1]), 3: srv._code_hash(cells[3])}
        self.assertEqual(srv.resolve_execution_plan(cells, [4], executed), ([], [4]))

        # Modifying root cell transitively invalidates dependent mutating cell
        cells_mod = dict(cells)
        cells_mod[1] = "x = 42\ny = 20\n"
        self.assertEqual(srv.resolve_execution_plan(cells_mod, [4], executed)[0], [1, 3])

    def test_ast_constructs_and_error_bounds(self) -> None:
        # del + tuple unpack subscript + walrus + forward ref
        d_cells = {1: "d = {'a': 1}\n", 2: "del d['a']\n", 3: "print(d)\n"}
        self.assertEqual(srv.resolve_execution_plan(d_cells, [3], {1: srv._code_hash(d_cells[1])}), ([1, 2], [1, 2, 3]))

        u_cells = {1: "d = {}\n", 2: "a, d['k'] = 1, 2\n", 3: "print(d)\n"}
        self.assertEqual(srv.resolve_execution_plan(u_cells, [3], {})[0], [1, 2])

        w_cells = {1: "vals = [y := x * 2 for x in [1, 2]]\n", 2: "print(y)\n"}
        self.assertEqual(srv.resolve_execution_plan(w_cells, [2], {})[0], [1])

        fwd_cells = {1: "def helper(): return 0\n", 2: "def f(): return helper()\ndef helper(): return 1\nprint(f())\n"}
        self.assertEqual(srv.resolve_execution_plan(fwd_cells, [2], {})[0], [])

        # Non-contiguous ascending targets preserve topological order
        nc = {1: "a = 1\n", 2: "b = a + 1\n", 3: "c = b + 1\n", 4: "print(c)\n"}
        self.assertEqual(srv.resolve_execution_plan(nc, [2, 4], {}), ([1, 3], [1, 2, 3, 4]))

        # Multiline % line, global + AugAssign, except binding, star import, match/case, class LEGB
        ml = srv.analyze_cell_ast('s = """hello\n%not_a_magic\n"""\nx = 1\n')
        self.assertEqual(ml.defs, {"s", "x"})

        ga = srv.analyze_cell_ast("def fn():\n    global g\n    g += 1\n")
        self.assertIn("g", ga.uses)
        self.assertIn("g", ga.mutates)

        ex = srv.analyze_cell_ast("try:\n    pass\nexcept Exception as err_var:\n    _ = err_var\n_ = err_var\n")
        self.assertNotIn("err_var", ex.defs)
        self.assertIn("err_var", ex.uses)

        star = srv.analyze_cell_ast("from math import *\nx = sin(1)\n")
        self.assertTrue(star.has_star_import)
        m_res = srv.analyze_cell_ast("match pt:\n    case [x_m, *rest_m]:\n        pass\n")
        self.assertEqual(m_res.defs, {"x_m", "rest_m"})
        self.assertEqual(srv.analyze_cell_ast("class Box:\n    fld = 1\n").defs, {"Box"})
        self.assertEqual(srv.analyze_cell_ast("x: int = 1\ny: str\n").defs, {"x"})

        if sys.version_info >= (3, 12):
            ta = srv.analyze_cell_ast("type Alias[T] = list[T]\n")
            self.assertIn("Alias", ta.defs)
            self.assertNotIn("T", ta.uses)

        # Deep nesting and NUL bytes must degrade without throwing
        self.assertEqual(srv.analyze_cell_ast("x = " + ("(" * 220) + "1" + (")" * 220)), (set(), set(), set(), False))
        self.assertEqual(srv.analyze_cell_ast("x = '\x00'"), (set(), set(), set(), False))

    def test_seq_invalidation_mutators_and_removed_cells(self) -> None:
        # Stale downstream execution sequence invalidation
        cells = {1: "x = 100\n", 2: "y = x + 1\n", 3: "print(y)\n"}
        hashes = {k: srv._code_hash(v) for k, v in cells.items()}
        self.assertEqual(srv.resolve_execution_plan(cells, [3], hashes, cell_exec_seq={1: 4, 2: 2, 3: 3}), ([2], [2, 3]))

        # Transitively dirty mutator resets defining cell
        trans = {1: "a = 99\n", 2: "arr = [10]\n", 3: "arr.append(a)\n", 4: "print(arr)\n"}
        thashes = {1: srv._code_hash("a = 1\n"), 2: srv._code_hash("arr = [10]\n"), 3: srv._code_hash("arr.append(a)\n")}
        self.assertEqual(srv.resolve_execution_plan(trans, [4], thashes), ([1, 2, 3], [1, 2, 3, 4]))

        # Removing a cell invalidates cells at/after removal and defs of vanished symbols
        sess = srv.NotebookKernelSession("/tmp/rem.ipynb", "kr", H.FakeKernelManager(), H.FakeKernelClient())  # type: ignore[arg-type]
        try:
            sess.last_all_cells = {1: "a = 1\n", 2: "b = 2\n", 3: "c = 3\n"}
            sess.executed_hashes = {1: "h1", 2: "h2", 3: "h3"}
            sess.cell_exec_seq = {1: 1, 2: 2, 3: 3}
            srv._invalidate_removed_cells(sess, {1: "a = 1\n", 2: "c = 3\n"})
            self.assertEqual(set(sess.executed_hashes), {1})
        finally:
            sess.close()


@unittest.skipUnless(_HAS_JUPYTER, "jupyter_client/ipykernel not installed")
class ServerConfigAndFallbackTests(unittest.TestCase):
    def test_repo_root_and_pythonpath_env_fallbacks(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            os.makedirs(os.path.join(tmp, ".git"))
            os.makedirs(os.path.join(tmp, "src"))
            nb_dir = os.path.join(tmp, "chapters")
            os.makedirs(nb_dir)
            nb_path = os.path.join(nb_dir, "ch1.ipynb")
            root = srv.find_repo_root(nb_path)
            self.assertEqual(root, os.path.abspath(tmp))

            with mock.patch.dict(os.environ, {"PYTHONPATH": root + os.pathsep + "/extra/mod"}):
                pp = srv.build_kernel_env(nb_path, root)["PYTHONPATH"].split(os.pathsep)
            self.assertIn(root, pp)
            self.assertEqual(pp.count(root), 1)
            self.assertIn(os.path.join(root, "src"), pp)
            self.assertIn(os.path.abspath(nb_dir), pp)
            self.assertIn("/extra/mod", pp)

        with tempfile.TemporaryDirectory() as tmp2:
            sub = os.path.join(tmp2, "a", "b")
            os.makedirs(sub)
            with open(os.path.join(tmp2, "pyproject.toml"), "w", encoding="utf-8") as fh:
                fh.write("[project]\nname='x'\n")
            self.assertEqual(srv.find_repo_root(os.path.join(sub, "n.ipynb")), os.path.abspath(tmp2))

    def test_env_config_reaper_and_missing_module_mapping(self) -> None:
        for val, exp in ((None, "pyoreqs.txt"), ("requirements.txt", "requirements.txt"), ("", "")):
            patch_map = {} if val is None else {"PYO_REQUIREMENTS_FILE": val}
            with mock.patch.dict(os.environ, patch_map, clear=(val is None)):
                s = H.managed_server(self, srv)
                self.assertEqual(s._requirements_file, exp)

        with mock.patch.dict(os.environ, {"PYO_CACHE_ENABLED": "1"}):
            with tempfile.TemporaryDirectory() as td:
                with mock.patch.dict(os.environ, {"PYO_CACHE_DIR": td}):
                    s_c = H.managed_server(self, srv)
                    self.assertTrue(s_c._cache_enabled)
                    self.assertEqual(s_c._cache_dir, os.path.abspath(td))

        with tempfile.TemporaryDirectory() as tmp:
            fake_uv = os.path.join(tmp, "uv")
            with open(fake_uv, "w", encoding="utf-8") as fh:
                fh.write("#!/bin/sh\nexit 0\n")
            os.chmod(fake_uv, os.stat(fake_uv).st_mode | stat.S_IXUSR)
            self.assertEqual(srv._find_uv(fake_uv), fake_uv)

            stale = os.path.join(tmp, "session-55555-deadbeef")
            live = os.path.join(tmp, f"session-{os.getpid()}-alive")
            os.makedirs(stale)
            os.makedirs(live)
            with mock.patch.object(srv, "_is_pid_alive", side_effect=lambda p: p == os.getpid()):
                srv.reap_stale_sessions(tmp)
            self.assertFalse(os.path.exists(stale))
            self.assertTrue(os.path.exists(live))

        self.assertEqual(srv._extract_missing_module("ModuleNotFoundError", "No module named 'PIL'"), "PIL")
        self.assertEqual(srv._extract_missing_module("ImportError", "No module named 'sklearn.linear_model'"), "sklearn")
        self.assertIsNone(srv._extract_missing_module("NameError", "No module named 'PIL'"))
        self.assertIsNone(srv._extract_missing_module("ModuleNotFoundError", "No module named '../bad;rm'"))
        self.assertEqual(srv._resolve_pypi_package("PIL"), "Pillow")
        self.assertEqual(srv._resolve_pypi_package("cv2"), "opencv-python")

    def test_pip_and_provision_fallback_error_paths(self) -> None:
        server = H.managed_server(self, srv)
        # uv fails -> python -m pip succeeds
        calls: list[list[str]] = []

        def _fake_run(cmd: list[str], **_kw: object) -> tuple[int, str, str]:
            calls.append(cmd)
            if os.path.basename(cmd[0]) == "uv":
                return 1, "", "uv err"
            return 0, "ok", ""

        with mock.patch.object(server, "_run_tracked", side_effect=_fake_run):
            self.assertIsNone(server._pip_install_with_fallback("/v/bin/python", ["pkg"], "/repo", "/bin/uv"))
        self.assertEqual(len(calls), 3)  # uv fail -> pip --version ok -> pip install ok

        # Total failure in _provision_new_venv emits server_warn and cleans dir
        with tempfile.TemporaryDirectory() as td:
            vdir = os.path.join(td, "venv")
            os.makedirs(vdir)
            with H.capture_emit(srv) as emitted:
                with mock.patch.object(srv, "_find_uv", return_value=None):
                    with mock.patch.object(server, "_install_venv_deps", side_effect=RuntimeError("boom")):
                        self.assertIsNone(server._provision_new_venv(td, "/nb.ipynb", vdir, "", False))
            self.assertFalse(os.path.exists(vdir))
            self.assertTrue(any(e.get("event") == "server_warn" for e in emitted))


@unittest.skipUnless(_HAS_JUPYTER, "jupyter_client/ipykernel not installed")
class ServerSessionAndCommandTests(unittest.TestCase):
    def test_comm_coalescing_custom_and_output_model_batching(self) -> None:
        client = H.FakeKernelClient()
        sess = srv.NotebookKernelSession("/tmp/fake.ipynb", "k1", H.FakeKernelManager(), client)  # type: ignore[arg-type]
        try:
            for v in (1, 2, 3, 4, 5):
                sess.send_comm_update("slider1", {"value": v})
            self.assertEqual(len(client.shell_channel.sent), 1)
            first_id = client.shell_channel.sent[0]["header"]["msg_id"]
            sess._handle_iopub_msg({"msg_type": "status", "parent_header": {"msg_id": "other"}, "content": {"execution_state": "idle"}})
            self.assertEqual(len(client.shell_channel.sent), 1)

            sess._handle_iopub_msg({"msg_type": "status", "parent_header": {"msg_id": first_id}, "content": {"execution_state": "idle"}})
            self.assertEqual(client.shell_channel.sent[1]["content"]["data"]["state"], {"value": 5})
            second_id = client.shell_channel.sent[1]["header"]["msg_id"]
            sess._handle_iopub_msg({"msg_type": "status", "parent_header": {"msg_id": second_id}, "content": {"execution_state": "idle"}})
            self.assertFalse(sess._comm_busy)

            sess.send_comm_custom("btn1", {"event": "click"})
            self.assertEqual(client.shell_channel.sent[-1]["content"]["data"], {"method": "custom", "content": {"event": "click"}})

            # OutputModel capture + stream merge + comm_close
            with H.capture_emit(srv) as emitted:
                sess._handle_iopub_msg({
                    "msg_type": "comm_open",
                    "parent_header": {},
                    "content": {"comm_id": "out1", "target_name": "jupyter.widget", "data": {"state": {"_model_name": "OutputModel", "outputs": []}}},
                })
                emitted.clear()
                sess._handle_iopub_msg({"msg_type": "comm_msg", "parent_header": {}, "content": {"comm_id": "out1", "data": {"method": "update", "state": {"msg_id": "p1"}}}})
                sess._handle_iopub_msg({"msg_type": "stream", "parent_header": {"msg_id": "p1"}, "content": {"name": "stdout", "text": "a"}})
                sess._handle_iopub_msg({"msg_type": "stream", "parent_header": {"msg_id": "p1"}, "content": {"name": "stdout", "text": "b\n"}})
                sess._handle_iopub_msg({"msg_type": "display_data", "parent_header": {"msg_id": "p1"}, "content": {"data": {"image/png": "AAAA"}, "metadata": {}}})
                self.assertEqual(emitted, [])

                sess._handle_iopub_msg({"msg_type": "comm_msg", "parent_header": {}, "content": {"comm_id": "out1", "data": {"method": "update", "state": {"msg_id": ""}}}})
                self.assertEqual(len(emitted), 1)
                self.assertEqual(emitted[0]["state"]["outputs"][0]["text"], "ab\n")

                sess._handle_iopub_msg({"msg_type": "comm_close", "parent_header": {}, "content": {"comm_id": "out1"}})
                self.assertEqual(emitted[-1]["event"], "comm_close")
        finally:
            sess.close()

    def test_close_wakes_idle_and_install_does_not_deadlock_batch_lock(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            nb_path = H.write_empty_notebook(os.path.join(tmp, "lock_test.ipynb"))
            km = H.FakeKernelManager()
            sess = srv.NotebookKernelSession(nb_path, "k_close", km, H.FakeKernelClient(), repo_root=tmp)  # type: ignore[arg-type]
            wait_ev = threading.Event()
            with sess.lock:
                sess.idle_events["req-wait"] = wait_ev
            sess.close()
            self.assertTrue(wait_ev.is_set())

            server = H.managed_server(self, srv)
            sess2 = srv.NotebookKernelSession(nb_path, "k_lock", km, H.FakeKernelClient(), repo_root=os.path.realpath(tmp))  # type: ignore[arg-type]
            with server.session_lock:
                server.sessions[srv._canon_nb(nb_path)] = sess2
            server._ensure_session_venv = lambda _rr, _nb: sys.executable  # type: ignore[method-assign]
            server._pip_install_with_fallback = lambda *_a, **_kw: None  # type: ignore[method-assign]

            result: list[tuple[bool, str]] = []
            sess2.batch_lock.acquire()
            try:
                t = threading.Thread(target=lambda: result.append(server.install_packages(nb_path, ["demo"], [])))
                t.start()
                t.join(timeout=3.0)
                self.assertFalse(t.is_alive())
                self.assertTrue(result[0][0], result[0])
                self.assertTrue(sess2._needs_cache_invalidation.is_set())
            finally:
                sess2.batch_lock.release()
                sess2.close()

    def test_wait_shell_reply_errors_and_all_cmd_handlers(self) -> None:
        km = H.FakeKernelManager(alive=False)
        sess = srv.NotebookKernelSession("/tmp/dead.ipynb", "kd", km, H.FakeKernelClient())  # type: ignore[arg-type]
        try:
            import time

            _, err = sess._wait_shell_reply("m1", time.monotonic() + 1.0, report_errors=True)
            self.assertEqual((err or {}).get("ename"), "KernelDied")
            ev = threading.Event()
            vals: list[str] = []
            with sess.lock:
                sess._pending_stdin["only"] = (ev, vals)
            self.assertTrue(sess.provide_input("", "fallback"))
            self.assertTrue(ev.is_set())
            self.assertEqual(vals, ["fallback"])
            with sess.lock:
                sess._pending_stdin.clear()
        finally:
            sess.close()

        # _execute_cell_with_auto_install retry & cap
        server = H.managed_server(self, srv)
        fake_sess = srv.NotebookKernelSession("/tmp/auto.ipynb", "ka", H.FakeKernelManager(alive=True), H.FakeKernelClient())  # type: ignore[arg-type]
        try:
            call_n = {"n": 0}

            def _exec_auto(_rid: object, _cn: int, _code: str) -> str:
                call_n["n"] += 1
                if call_n["n"] == 1:
                    fake_sess.last_cell_error = ("ModuleNotFoundError", "No module named 'demo_auto'")
                    return "error"
                fake_sess.last_cell_error = None
                return "ok"

            fake_sess.execute_cell = _exec_auto  # type: ignore[method-assign]
            with H.capture_emit(srv):
                with mock.patch.object(server, "install_packages", return_value=(True, "installed")) as m_inst:
                    st = srv._execute_cell_with_auto_install(server, fake_sess, 1, 1, "import demo_auto", "/tmp/auto.ipynb", "/tmp/auto.ipynb", True)
            self.assertEqual(st, "ok")
            m_inst.assert_called_once()
        finally:
            fake_sess.close()

        # Synchronous _cmd_* handler dispatch checks (via mocked _spawn + ensure_session)
        with tempfile.TemporaryDirectory() as tmp:
            nb = H.write_empty_notebook(os.path.join(tmp, "cmd.ipynb"))
            km2 = H.FakeKernelManager(alive=True)
            sess_c = srv.NotebookKernelSession(nb, "kc", km2, H.FakeKernelClient(), repo_root=tmp)  # type: ignore[arg-type]
            sess_c.execute_cell = lambda *_a, **_kw: "ok"  # type: ignore[method-assign]
            try:
                with server.session_lock:
                    server.sessions[srv._canon_nb(nb)] = sess_c
                with mock.patch.object(srv, "_spawn", side_effect=lambda fn, *a: fn(*a)):
                    with mock.patch.object(server, "ensure_session", return_value=sess_c):
                        with mock.patch.object(server, "restart_session", return_value=sess_c):
                            with mock.patch.object(server, "install_packages", return_value=(True, "ok")):
                                with H.capture_emit(srv) as evs:
                                    srv._cmd_execute(server, 99, {})
                                    srv._cmd_execute(server, 100, {"notebook": nb, "cell_num": 1, "code": "x=1"})
                                    srv._cmd_execute_batch(server, 101, {"notebook": nb, "targets": [1], "all_cells": {"1": "x=1"}})
                                    srv._cmd_prepare_root(server, 102, {"notebook": nb})
                                    srv._cmd_interrupt(server, 103, {"notebook": nb})
                                    srv._cmd_restart(server, 104, {"notebook": nb})
                                    srv._cmd_install_packages(server, 105, {"notebook": nb, "packages": ["x"], "req_files": []})
                                    srv._send_comm(server, {"notebook": nb, "comm_id": "c1", "state": {"v": 1}}, custom=False)
                                    srv._send_comm(server, {"notebook": nb, "comm_id": "c1", "content": {"e": 1}}, custom=True)
                events = {e.get("event") for e in evs}
                self.assertIn("server_error", events)
                self.assertIn("batch_done", events)
                self.assertIn("root_prepared", events)
                self.assertIn("kernel_interrupted", events)
                self.assertIn("kernel_restarted", events)
                self.assertIn("install_done", events)
            finally:
                with server.session_lock:
                    server.sessions.clear()
                sess_c.close()

        # Exception paths across _cmd_* handlers + _resolve_target_root directory parity + cache lock
        with tempfile.TemporaryDirectory() as tmp:
            pyproj = os.path.join(tmp, "pyproj")
            sub_dir = os.path.join(pyproj, "notebooks")
            os.makedirs(sub_dir, exist_ok=True)
            with open(os.path.join(pyproj, "pyproject.toml"), "w", encoding="utf-8") as fh:
                fh.write("[project]\nname='demo'\n")
            _, resolved_root = server._resolve_target_root(sub_dir)
            self.assertEqual(resolved_root, os.path.realpath(pyproj))

            server._update_cache_map(resolved_root, {"venv_dir": "/tmp/v", "python": "/tmp/p"})
            self.assertTrue(os.path.isfile(server._cache_map_path + ".lock"))
            self.assertIn(resolved_root, server._read_cache_map())

            nb_err = os.path.join(sub_dir, "err.ipynb")
            with mock.patch.object(srv, "_spawn", side_effect=lambda fn, *a: fn(*a)):
                with mock.patch.object(server, "ensure_session", side_effect=RuntimeError("boom-sess")):
                    with mock.patch.object(server, "_ensure_session_venv", side_effect=RuntimeError("boom-venv")):
                        with mock.patch.object(server, "restart_session", side_effect=RuntimeError("boom-restart")):
                            with mock.patch.object(server, "install_packages", side_effect=RuntimeError("boom-inst")):
                                with H.capture_emit(srv) as evs_err:
                                    srv._cmd_execute(server, 201, {"notebook": nb_err, "cell_num": 1, "code": "x"})
                                    srv._cmd_execute_batch(server, 202, {"notebook": nb_err, "targets": [1], "all_cells": {"1": "x"}})
                                    srv._cmd_prepare_root(server, 203, {"notebook": nb_err})
                                    srv._cmd_restart(server, 204, {"notebook": nb_err})
                                    srv._cmd_install_packages(server, 205, {"notebook": nb_err, "packages": ["x"], "req_files": []})
                                    with server.session_lock:
                                        km_dead = H.FakeKernelManager(alive=True)
                                        km_dead.interrupt_kernel = mock.MagicMock(side_effect=RuntimeError("boom-int"))  # type: ignore[method-assign]
                                        s_int = srv.NotebookKernelSession(nb_err, "ki", km_dead, H.FakeKernelClient())  # type: ignore[arg-type]
                                        server.sessions[srv._canon_nb(nb_err)] = s_int
                                    try:
                                        srv._cmd_interrupt(server, 206, {"notebook": nb_err})
                                    finally:
                                        with server.session_lock:
                                            server.sessions.clear()
                                        s_int.close()
            err_pairs = {(e.get("event"), e.get("id")) for e in evs_err}
            self.assertIn(("cell_output", 201), err_pairs)
            self.assertIn(("batch_done", 202), err_pairs)
            self.assertIn(("root_prepared", 203), err_pairs)
            self.assertIn(("server_error", 204), err_pairs)
            self.assertIn(("install_done", 205), err_pairs)
            self.assertIn(("server_error", 206), err_pairs)


@unittest.skipUnless(_HAS_JUPYTER, "jupyter_client/ipykernel not installed")
class ServerDaemonTests(unittest.TestCase):
    def test_daemon_ndjson_protocol_and_shutdown_cleans_session_dir(self) -> None:
        session_dir: str | None = None
        with H.DaemonClient("pyo_server.py") as cli:
            ready = cli.recv()
            assert ready is not None
            self.assertEqual(ready["event"], "ready")
            session_dir = str(ready["session_dir"])
            self.assertTrue(os.path.isdir(session_dir))

            self.assertEqual(cli.send_recv({"id": 1, "cmd": "ping"}), {"id": 1, "event": "pong"})
            cli.send_raw(b"{bad json\n")
            self.assertEqual(cli.recv()["event"], "server_error")
            cli.send_raw(b"[1, 2]\n")
            self.assertEqual(cli.recv()["event"], "server_error")
            unk = cli.send_recv({"id": 2, "cmd": "no_such_cmd"})
            self.assertEqual((unk["event"], unk["id"]), ("server_error", 2))

            no_k = cli.send_recv({"id": 3, "cmd": "interrupt", "notebook": "/tmp/missing.ipynb"})
            self.assertEqual((no_k["event"], no_k["id"]), ("status_info", 3))

            bye = cli.send_recv({"id": 4, "cmd": "shutdown"})
            self.assertEqual(bye, {"id": 4, "event": "shutdown_ok"})
            self.assertEqual(cli.wait(timeout=5.0), 0)
        assert session_dir is not None
        self.assertFalse(os.path.exists(session_dir))

    @unittest.skipUnless(H.signal_exit_supported(), "SIGHUP not supported")
    def test_daemon_sighup_cleans_session_dir(self) -> None:
        session_dir: str | None = None
        with H.DaemonClient("pyo_server.py") as cli:
            ready = cli.recv()
            assert ready is not None
            session_dir = str(ready["session_dir"])
            cli.send_signal(signal.SIGHUP)
            cli.wait(timeout=5.0)
        assert session_dir is not None
        self.assertFalse(os.path.exists(session_dir))


@unittest.skipUnless(_HAS_JUPYTER, "jupyter_client/ipykernel not installed")
class ServerKernelIntegrationTests(unittest.TestCase):
    def test_kernel_interrupt_restart_and_stdin_with_sys_executable(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            nb_path = H.write_empty_notebook(os.path.join(tmp, "test.ipynb"))
            server = H.managed_server(self, srv)
            # Bypass redundant venv creation here (venv lifecycle is tested separately below)
            server._ensure_session_venv = lambda _rr, _nb: sys.executable  # type: ignore[method-assign]

            prompt_q: queue.Queue[dict[str, object]] = queue.Queue()

            def _on_ev(ev: dict[str, object]) -> None:
                if ev.get("event") == "input_request":
                    prompt_q.put(ev)

            with H.capture_emit(srv, on_event=_on_ev) as emitted:
                sess = server.ensure_session(nb_path)
                self.assertEqual(sess.execute_cell(1, 1, "x_persist = 987\n"), "ok")

                # Live input() + getpass.getpass()
                def _responder() -> None:
                    for _ in range(2):
                        ev = prompt_q.get(timeout=8.0)
                        val = "s3cr3t" if ev.get("password") else "Nolan"
                        srv._cmd_input_reply(server, None, {"notebook": nb_path, "input_id": str(ev.get("input_id") or ""), "value": val})

                th_in = threading.Thread(target=_responder, daemon=True)
                th_in.start()
                st_in = sess.execute_cell(
                    2, 2,
                    "import getpass\n"
                    "name = input('Name? ')\n"
                    "pw = getpass.getpass('Secret: ')\n"
                    "print('hi ' + name + ':' + str(len(pw)))\n",
                )
                th_in.join(timeout=3.0)
                self.assertEqual(st_in, "ok")
                stdout_text = "".join(
                    str((e.get("output") or {}).get("text") or "")
                    for e in emitted
                    if e.get("event") == "cell_output"
                    and isinstance(e.get("output"), dict)
                    and e["output"].get("output_type") == "stream"
                )
                self.assertIn("hi Nolan:6", stdout_text)

                # Interrupting while waiting on input() wakes cleanly
                res_int: list[str] = []
                t_int = threading.Thread(target=lambda: res_int.append(sess.execute_cell(3, 3, "input('Wait: ')\n")), daemon=True)
                t_int.start()
                prompt_q.get(timeout=5.0)
                sess.interrupt()
                t_int.join(timeout=5.0)
                self.assertFalse(t_int.is_alive())
                self.assertEqual(res_int, ["error"])

                # Restart kernel clears user namespace & executed_hashes
                sess_after = server.restart_session(nb_path)
                self.assertEqual(sess_after.executed_hashes, {})
                self.assertEqual(sess_after.execute_cell(4, 4, "x_persist\n"), "error")

    def test_hermetic_session_venv_and_install_packages(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            repo = os.path.join(tmp, "repo")
            os.makedirs(os.path.join(repo, ".git"), exist_ok=True)
            os.makedirs(os.path.join(repo, ".venv", "bin"), exist_ok=True)
            os.symlink("/nonexistent/python3.99", os.path.join(repo, ".venv", "bin", "python"))
            with open(os.path.join(repo, "requirements.txt"), "w", encoding="utf-8") as f:
                f.write("nonexistent_pkg_should_not_install==99.0.0\n")

            nb_path = H.write_empty_notebook(os.path.join(repo, "test.ipynb"))
            wheels_dir = os.path.join(tmp, "wheels")
            os.makedirs(wheels_dir, exist_ok=True)
            whl1 = H.make_wheel(wheels_dir, "pyo_demo_pkg", "VALUE = 42\n")
            whl2 = H.make_wheel(wheels_dir, "pyo_demo_pkg2", "VALUE = 84\n")
            whl3 = H.make_wheel(wheels_dir, "pyo_demo_pyoreq", "VALUE = 123\n")
            with open(os.path.join(repo, "pyoreqs.txt"), "w", encoding="utf-8") as f:
                f.write(whl3 + "\n")

            server = srv.PyoServer(requirements_file="pyoreqs.txt")
            sdir = server._session_dir
            try:
                self.assertFalse(server.install_packages(nb_path, [], [])[0])
                ok_miss, err_miss = server.install_packages(nb_path, [], [os.path.join(tmp, "missing.txt")])
                self.assertFalse(ok_miss)
                self.assertIn("not found", err_miss)

                sess = server.ensure_session(nb_path)
                self.assertEqual(
                    sess.execute_cell(
                        1, 1,
                        "import os, sys, pyo_demo_pyoreq; assert pyo_demo_pyoreq.VALUE == 123\n"
                        f"assert os.path.realpath(sys.prefix).startswith({os.path.realpath(server._ephemeral_root)!r})\n",
                    ),
                    "ok",
                )
                self.assertTrue(server.install_packages(nb_path, [whl1], [])[0])
                req_extra = os.path.join(tmp, "extra.txt")
                with open(req_extra, "w", encoding="utf-8") as f:
                    f.write(whl2 + "\n")
                self.assertTrue(server.install_packages(nb_path, [], [req_extra])[0])
                self.assertEqual(
                    sess.execute_cell(2, 2, "import pyo_demo_pkg, pyo_demo_pkg2\nassert pyo_demo_pkg.VALUE == 42 and pyo_demo_pkg2.VALUE == 84\n"),
                    "ok",
                )
            finally:
                server.shutdown_all()
            self.assertFalse(os.path.exists(sdir))

    def test_persistent_cache_lifecycle_and_auto_install(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            cache_dir = os.path.join(tmp, "cache")
            repo = os.path.join(tmp, "repo_cached")
            os.makedirs(os.path.join(repo, ".git"), exist_ok=True)
            nb_path = H.write_empty_notebook(os.path.join(repo, "nb.ipynb"))
            wheels_dir = os.path.join(tmp, "wheels")
            os.makedirs(wheels_dir, exist_ok=True)
            whl_auto = H.make_wheel(wheels_dir, "pyo_auto_pkg", "VALUE = 777\n")

            srv1 = srv.PyoServer(cache_enabled=True, cache_dir=cache_dir)
            try:
                sess1 = srv1.ensure_session(nb_path)
                cmap1 = srv1._read_cache_map()
                canon_repo = os.path.realpath(repo)
                cached_venv_dir = cmap1[canon_repo]["venv_dir"]
                cached_py = cmap1[canon_repo]["python"]
                self.assertTrue(srv._is_valid_venv(cached_venv_dir, cached_py))

                orig_map = dict(srv._IMPORT_TO_PYPI)
                srv._IMPORT_TO_PYPI["pyo_auto_pkg"] = whl_auto
                try:
                    self.assertEqual(
                        srv._execute_cell_with_auto_install(srv1, sess1, 1, 1, "import pyo_auto_pkg\nassert pyo_auto_pkg.VALUE == 777\n", nb_path, nb_path, True),
                        "ok",
                    )
                finally:
                    srv._IMPORT_TO_PYPI.clear()
                    srv._IMPORT_TO_PYPI.update(orig_map)
            finally:
                srv1.shutdown_all()

            self.assertTrue(os.path.isdir(cached_venv_dir))
            srv2 = H.managed_server(self, srv, cache_enabled=True, cache_dir=cache_dir)
            sess2 = srv2.ensure_session(nb_path)
            self.assertEqual(sess2.execute_cell(2, 1, "import pyo_auto_pkg; assert pyo_auto_pkg.VALUE == 777\n"), "ok")
            srv2.shutdown_all()

            os.unlink(cached_py)
            os.symlink("/nonexistent/broken_python", cached_py)
            self.assertFalse(srv._is_valid_venv(cached_venv_dir, cached_py))
            srv3 = H.managed_server(self, srv, cache_enabled=True, cache_dir=cache_dir)
            sess3 = srv3.ensure_session(nb_path)
            cmap3 = srv3._read_cache_map()
            self.assertTrue(srv._is_valid_venv(cmap3[canon_repo]["venv_dir"], cmap3[canon_repo]["python"]))
            self.assertEqual(sess3.execute_cell(3, 1, "import sys\nassert sys.prefix\n"), "ok")


if __name__ == "__main__":
    unittest.main()
