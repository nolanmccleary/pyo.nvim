from __future__ import annotations

import importlib.util
import json
import os
import stat
import subprocess
import sys
import tempfile
import unittest

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PY_DIR = os.path.join(REPO_ROOT, "python")
if PY_DIR not in sys.path:
    sys.path.insert(0, PY_DIR)

import pyo_server as srv  # noqa: E402


class ServerUnitTests(unittest.TestCase):
    def test_ast_dependency_resolution(self) -> None:
        cells = {
            1: "x = 10\ny = 20\n",
            2: "z = 99\n",
            3: "x = x + 5\n",
            4: "print(x + y)\n",
        }
        deps, plan = srv.resolve_execution_plan(cells, [4], {})
        self.assertEqual(deps, [1, 3])
        self.assertEqual(plan, [1, 3, 4])

        executed = {1: srv._code_hash(cells[1]), 3: srv._code_hash(cells[3])}
        deps2, plan2 = srv.resolve_execution_plan(cells, [4], executed)
        self.assertEqual(deps2, [])
        self.assertEqual(plan2, [4])

        # Modified cell 1 invalidates hash and transitively invalidates cell 3 (x = x + 5)
        cells_mod = dict(cells)
        cells_mod[1] = "x = 42\ny = 20\n"
        deps3, _ = srv.resolve_execution_plan(cells_mod, [4], executed)
        self.assertEqual(deps3, [1, 3])

    def test_transitive_dependency_invalidation(self) -> None:
        cells = {
            1: "a = 1\n",
            2: "b = a * 2\n",
            3: "print(b)\n",
        }
        deps, plan = srv.resolve_execution_plan(cells, [3], {})
        self.assertEqual(deps, [1, 2])
        self.assertEqual(plan, [1, 2, 3])

        executed = {1: srv._code_hash(cells[1]), 2: srv._code_hash(cells[2])}
        deps_clean, plan_clean = srv.resolve_execution_plan(cells, [3], executed)
        self.assertEqual(deps_clean, [])
        self.assertEqual(plan_clean, [3])

        # Modifying root cell 1 must transitively invalidate cell 2 too
        cells_mod = dict(cells)
        cells_mod[1] = "a = 10\n"
        deps_dirty, plan_dirty = srv.resolve_execution_plan(cells_mod, [3], executed)
        self.assertEqual(deps_dirty, [1, 2])
        self.assertEqual(plan_dirty, [1, 2, 3])

    def test_repo_root_and_pythonpath_env(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            os.makedirs(os.path.join(tmp, ".git"))
            os.makedirs(os.path.join(tmp, "src"))
            nb_dir = os.path.join(tmp, "chapters")
            os.makedirs(nb_dir)
            nb_path = os.path.join(nb_dir, "ch1.ipynb")

            root = srv.find_repo_root(nb_path)
            self.assertEqual(root, os.path.abspath(tmp))

            env = srv.build_kernel_env(nb_path, root)
            pp = env["PYTHONPATH"].split(os.pathsep)
            self.assertIn(root, pp)
            self.assertIn(os.path.join(root, "src"), pp)
            self.assertIn(os.path.abspath(nb_dir), pp)

    def test_venv_python_and_find_uv(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            fake_uv = os.path.join(tmp, "uv")
            with open(fake_uv, "w", encoding="utf-8") as fh:
                fh.write("#!/bin/sh\nexit 0\n")
            os.chmod(fake_uv, os.stat(fake_uv).st_mode | stat.S_IXUSR)
            self.assertEqual(srv._find_uv(fake_uv), fake_uv)

            vp = srv._venv_python(tmp)
            if os.name == "nt":
                self.assertTrue(vp.endswith(os.path.join("Scripts", "python.exe")))
            else:
                self.assertTrue(vp.endswith(os.path.join("bin", "python")))

    def test_server_session_dir_and_stale_reaper(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            stale = os.path.join(tmp, "session-999999-deadbeef")
            live = os.path.join(tmp, f"session-{os.getpid()}-alive")
            os.makedirs(stale)
            os.makedirs(live)
            srv.reap_stale_sessions(tmp)
            self.assertFalse(os.path.exists(stale))
            self.assertTrue(os.path.exists(live))

        server = srv.PyoServer()
        sdir = server._session_dir
        self.assertTrue(os.path.isdir(sdir))
        self.assertTrue(os.path.isdir(server._ephemeral_root))
        server.shutdown_all()
        self.assertFalse(os.path.exists(sdir), "shutdown_all must remove ephemeral session dir")

    def test_kernel_interrupt_and_restart(self) -> None:
        import importlib.util
        import threading

        if (
            importlib.util.find_spec("jupyter_client") is None
            or importlib.util.find_spec("ipykernel") is None
        ):
            self.skipTest("jupyter_client/ipykernel not installed")

        with tempfile.TemporaryDirectory() as tmp:
            nb_path = os.path.join(tmp, "test.ipynb")
            with open(nb_path, "w", encoding="utf-8") as fh:
                fh.write('{"cells":[],"metadata":{},"nbformat":4,"nbformat_minor":5}\n')

            server = srv.PyoServer()
            try:
                sess = server.ensure_session(nb_path)
                st_ok = sess.execute_cell(1, 1, "x_persist = 987\n")
                self.assertEqual(st_ok, "ok")
                self.assertIn(1, sess.executed_hashes)

                # Interrupt a sleeping cell
                res_holder: list[str] = []

                def _run_long() -> None:
                    res_holder.append(sess.execute_cell(2, 2, "import time\ntime.sleep(5)\n"))

                th = threading.Thread(target=_run_long, daemon=True)
                th.start()
                import time
                time.sleep(0.4)
                sess.interrupt()
                th.join(timeout=5.0)
                self.assertFalse(th.is_alive())
                self.assertEqual(res_holder, ["error"])

                # Restart kernel clears user namespace and executed_hashes
                sess_after = server.restart_session(nb_path)
                self.assertEqual(sess_after.executed_hashes, {})
                st_after = sess_after.execute_cell(3, 3, "x_persist\n")
                self.assertEqual(st_after, "error")
            finally:
                server.shutdown_all()

    def test_ast_edge_cases(self) -> None:
        # 1. del statement mutation + uses
        d_cells = {1: "d = {'a': 1}\n", 2: "del d['a']\n", 3: "print(d)\n"}
        deps, plan = srv.resolve_execution_plan(d_cells, [3], {1: srv._code_hash(d_cells[1]), 2: srv._code_hash(d_cells[2])})
        self.assertEqual((deps, plan), ([], [3]))
        deps_unrun, plan_unrun = srv.resolve_execution_plan(d_cells, [3], {1: srv._code_hash(d_cells[1])})
        self.assertEqual((deps_unrun, plan_unrun), ([1, 2], [1, 2, 3]))

        # 2. Mixed tuple unpacking with Subscript mutation
        u_cells = {1: "d = {}\n", 2: "a, d['k'] = 1, 2\n", 3: "print(d)\n"}
        deps_u, _ = srv.resolve_execution_plan(u_cells, [3], {})
        self.assertEqual(deps_u, [1, 2])

        # 3. Walrus inside comprehension binds to module defs (PEP 572)
        w_cells = {1: "vals = [y := x * 2 for x in [1, 2]]\n", 2: "print(y)\n"}
        deps_w, _ = srv.resolve_execution_plan(w_cells, [2], {})
        self.assertEqual(deps_w, [1])

        # 4. Forward reference inside function body does not create false dependency on earlier cell
        fwd_cells = {
            1: "def helper(): return 0\n",
            2: "def f(): return helper()\ndef helper(): return 1\nprint(f())\n",
        }
        deps_fwd, _ = srv.resolve_execution_plan(fwd_cells, [2], {})
        self.assertEqual(deps_fwd, [])

        # 5. Editing a mutator cell invalidates its defining cell so containers reset cleanly
        m_cells = {1: "xs = []\n", 2: "xs.append(2)\n", 3: "print(xs)\n"}
        m_exec = {1: srv._code_hash("xs = []\n"), 2: srv._code_hash("xs.append(1)\n")}
        deps_m, plan_m = srv.resolve_execution_plan(m_cells, [3], m_exec)
        self.assertEqual(deps_m, [1, 2])
        self.assertEqual(plan_m, [1, 2, 3])

        # 6. Non-contiguous ascending targets preserve topological dependency order
        nc_cells = {1: "a = 1\n", 2: "b = a + 1\n", 3: "c = b + 1\n", 4: "print(c)\n"}
        nc_deps, nc_plan = srv.resolve_execution_plan(nc_cells, [2, 4], {})
        self.assertEqual(nc_deps, [1, 3])
        self.assertEqual(nc_plan, [1, 2, 3, 4])

        # 7. Triple-quoted multiline string with '%' line parses without SyntaxError
        raw_ml = 's = """hello\n%not_a_magic\n"""\nx = 1\n'
        defs, _, _, _ = srv.analyze_cell_ast(raw_ml)
        self.assertEqual(defs, {"s", "x"})

    def test_server_daemon_ndjson_protocol(self) -> None:
        server_py = os.path.join(PY_DIR, "pyo_server.py")
        proc = subprocess.Popen(
            [sys.executable, server_py],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        session_dir = None
        try:
            assert proc.stdin and proc.stdout
            ready = json.loads(proc.stdout.readline())
            self.assertEqual(ready["event"], "ready")
            session_dir = ready["session_dir"]
            self.assertTrue(os.path.isdir(session_dir))

            def send_recv(payload: str | dict[str, object]) -> dict[str, object]:
                assert proc.stdin and proc.stdout
                line = payload if isinstance(payload, str) else json.dumps(payload)
                proc.stdin.write(line + "\n")
                proc.stdin.flush()
                return json.loads(proc.stdout.readline())

            pong = send_recv({"id": 1, "cmd": "ping"})
            self.assertEqual(pong, {"id": 1, "event": "pong"})

            bad_json = send_recv("{not valid json")
            self.assertEqual(bad_json["event"], "server_error")

            bad_obj = send_recv("[1, 2]")
            self.assertEqual(bad_obj["event"], "server_error")

            unknown = send_recv({"id": 2, "cmd": "no_such_cmd"})
            self.assertEqual(unknown["event"], "server_error")
            self.assertEqual(unknown["id"], 2)

            no_kernel = send_recv({"id": 3, "cmd": "interrupt", "notebook": "/tmp/missing.ipynb"})
            self.assertEqual(no_kernel["event"], "status_info")
            self.assertEqual(no_kernel["id"], 3)

            bye = send_recv({"id": 4, "cmd": "shutdown"})
            self.assertEqual(bye, {"id": 4, "event": "shutdown_ok"})
            rc = proc.wait(timeout=5)
            self.assertEqual(rc, 0)
            self.assertFalse(os.path.exists(session_dir), "shutdown must remove session_dir")
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait()
            if session_dir and os.path.exists(session_dir):
                import shutil
                shutil.rmtree(session_dir, ignore_errors=True)
            for pipe in (proc.stdin, proc.stdout, proc.stderr):
                if pipe is not None:
                    pipe.close()

    def test_stale_seq_mutators_ast_globals_and_json_nan(self) -> None:
        # 1. Re-running edited upstream cell 1 invalidates downstream cell 2 when target=3 runs
        cells = {1: "x = 100\n", 2: "y = x + 1\n", 3: "print(y)\n"}
        hashes = {k: srv._code_hash(v) for k, v in cells.items()}
        seqs = {1: 4, 2: 2, 3: 3}
        deps, plan = srv.resolve_execution_plan(cells, [3], hashes, cell_exec_seq=seqs)
        self.assertEqual(deps, [2])
        self.assertEqual(plan, [2, 3])

        # 2. Dirty target cell 1 in targets=[1, 3] invalidates intermediate cell 2
        cells_dirty_tgt = {1: "x = 99\n", 2: "y = x + 1\n", 3: "print(y)\n"}
        hashes_dirty_tgt = {
            1: srv._code_hash("x = 1\n"),
            2: srv._code_hash("y = x + 1\n"),
            3: srv._code_hash("print(y)\n"),
        }
        deps_dt, plan_dt = srv.resolve_execution_plan(cells_dirty_tgt, [1, 3], hashes_dirty_tgt)
        self.assertEqual(deps_dt, [2])
        self.assertEqual(plan_dt, [1, 2, 3])

        # 3. Edited mutator IS the target -> defining cell resets first
        mut_tgt = {1: "arr = [1]\n", 2: "arr.append(3)\n"}
        mut_hashes = {1: srv._code_hash("arr = [1]\n"), 2: srv._code_hash("arr.append(2)\n")}
        deps_mt, plan_mt = srv.resolve_execution_plan(mut_tgt, [2], mut_hashes)
        self.assertEqual(deps_mt, [1])
        self.assertEqual(plan_mt, [1, 2])

        # 4. Transitively dirty mutator (1 edited -> 3 depends on 1 & mutates 2) -> defining cell 2 resets
        trans_mut = {1: "a = 99\n", 2: "arr = [10]\n", 3: "arr.append(a)\n", 4: "print(arr)\n"}
        tm_hashes = {
            1: srv._code_hash("a = 1\n"),
            2: srv._code_hash("arr = [10]\n"),
            3: srv._code_hash("arr.append(a)\n"),
        }
        deps_tm, plan_tm = srv.resolve_execution_plan(trans_mut, [4], tm_hashes)
        self.assertEqual(deps_tm, [1, 2, 3])
        self.assertEqual(plan_tm, [1, 2, 3, 4])

        # 5. AST: global inside uncalled func does not shadow cell 1; except as e not added to defs
        g_cells = {1: "x = 10\n", 2: "def reset():\n global x\n x = 0\n", 3: "print(x)\n"}
        deps_g, _ = srv.resolve_execution_plan(g_cells, [3], {})
        self.assertIn(1, deps_g)

        defs_exc, _, _, _ = srv.analyze_cell_ast("try:\n pass\nexcept Exception as err_var:\n pass\n")
        self.assertNotIn("err_var", defs_exc)

        # 6. Strict JSON sanitization for NaN / Infinity / cycles / sets / bytes
        cyc_list: list = []
        cyc_list.append(cyc_list)
        sanitized = srv._json_sanitize({
            "v": float("nan"),
            "nested": [float("inf"), 1.5],
            "cyc": cyc_list,
            "s": {"a"},
            "b": b"\xffhi",
            "obj": object(),
        })
        self.assertIsNone(sanitized["v"])
        self.assertIsNone(sanitized["nested"][0])
        self.assertEqual(sanitized["nested"][1], 1.5)
        self.assertEqual(sanitized["cyc"], ["[Circular]"])
        self.assertEqual(sanitized["s"], ["a"])
        self.assertEqual(sanitized["b"], "\ufffdhi")
        dumped = json.dumps(sanitized, allow_nan=False)
        self.assertNotIn("NaN", dumped)

        # 7. Deep nesting and NUL bytes in AST analyzer must not raise RecursionError/ValueError
        deep = "x = " + ("(" * 220) + "1" + (")" * 220)
        self.assertEqual(srv.analyze_cell_ast(deep), (set(), set(), set(), False))
        self.assertEqual(srv.analyze_cell_ast("x = '\x00'"), (set(), set(), set(), False))

    def test_hermetic_session_venv_and_install_packages(self) -> None:
        import zipfile

        # 1. Default & env-configured requirements_file
        old_req_env = os.environ.get("PYO_REQUIREMENTS_FILE")
        try:
            os.environ.pop("PYO_REQUIREMENTS_FILE", None)
            s_def = srv.PyoServer()
            self.assertEqual(s_def._requirements_file, "pyoreqs.txt")
            s_def.shutdown_all()

            os.environ["PYO_REQUIREMENTS_FILE"] = "requirements.txt"
            s_cust = srv.PyoServer()
            self.assertEqual(s_cust._requirements_file, "requirements.txt")
            s_cust.shutdown_all()

            os.environ["PYO_REQUIREMENTS_FILE"] = ""
            s_off = srv.PyoServer()
            self.assertEqual(s_off._requirements_file, "")
            s_off.shutdown_all()
        finally:
            if old_req_env is None:
                os.environ.pop("PYO_REQUIREMENTS_FILE", None)
            else:
                os.environ["PYO_REQUIREMENTS_FILE"] = old_req_env

        if (
            importlib.util.find_spec("jupyter_client") is None
            or importlib.util.find_spec("ipykernel") is None
        ):
            self.skipTest("jupyter_client/ipykernel not installed")

        def make_wheel(out_dir: str, pkg_name: str, value: int) -> str:
            whl_path = os.path.join(out_dir, f"{pkg_name}-0.1.0-py3-none-any.whl")
            dist_info = f"{pkg_name}-0.1.0.dist-info"
            with zipfile.ZipFile(whl_path, "w") as zf:
                zf.writestr(f"{pkg_name}/__init__.py", f"VALUE = {value}\n")
                zf.writestr(f"{dist_info}/METADATA", f"Metadata-Version: 2.1\nName: {pkg_name}\nVersion: 0.1.0\n")
                zf.writestr(
                    f"{dist_info}/WHEEL",
                    "Wheel-Version: 1.0\nGenerator: pyo-test\nRoot-Is-Purelib: true\nTag: py3-none-any\n",
                )
                zf.writestr(f"{dist_info}/RECORD", "")
            return whl_path

        with tempfile.TemporaryDirectory() as tmp:
            repo = os.path.join(tmp, "repo")
            os.makedirs(os.path.join(repo, ".git"), exist_ok=True)
            # Broken folder .venv AND a requirements.txt (not pyoreqs.txt) must BOTH be ignored
            os.makedirs(os.path.join(repo, ".venv", "bin"), exist_ok=True)
            os.symlink("/nonexistent/python3.99", os.path.join(repo, ".venv", "bin", "python"))
            with open(os.path.join(repo, "requirements.txt"), "w", encoding="utf-8") as f:
                f.write("nonexistent_pkg_should_not_install==99.0.0\n")

            nb_path = os.path.join(repo, "test.ipynb")
            with open(nb_path, "w", encoding="utf-8") as f:
                f.write('{"cells":[],"metadata":{},"nbformat":4,"nbformat_minor":5}\n')

            wheels_dir = os.path.join(tmp, "wheels")
            os.makedirs(wheels_dir, exist_ok=True)
            whl1 = make_wheel(wheels_dir, "pyo_demo_pkg", 42)
            whl2 = make_wheel(wheels_dir, "pyo_demo_pkg2", 84)
            whl3 = make_wheel(wheels_dir, "pyo_demo_pyoreq", 123)
            with open(os.path.join(repo, "pyoreqs.txt"), "w", encoding="utf-8") as f:
                f.write(whl3 + "\n")

            server = srv.PyoServer(requirements_file="pyoreqs.txt")
            sdir = server._session_dir
            try:
                # 2. Invalid install requests fail cleanly
                ok_empty, _ = server.install_packages(nb_path, [], [])
                self.assertFalse(ok_empty)
                ok_miss, err_miss = server.install_packages(nb_path, [], [os.path.join(tmp, "missing.txt")])
                self.assertFalse(ok_miss)
                self.assertIn("not found", err_miss)

                # 3. Kernel starts inside hermetic ephemeral venv with pyoreqs.txt pre-installed
                sess = server.ensure_session(nb_path)
                self.assertEqual(
                    sess.execute_cell(
                        1, 1,
                        "import os, sys, pyo_demo_pyoreq; assert pyo_demo_pyoreq.VALUE == 123\n"
                        f"assert os.path.realpath(sys.prefix).startswith({os.path.realpath(server._ephemeral_root)!r})\n",
                    ),
                    "ok",
                )

                # 4. Live :Jinstall <pkg> + -<req_file> immediately available in running kernel
                ok_p1, msg_p1 = server.install_packages(nb_path, [whl1], [])
                self.assertTrue(ok_p1, msg_p1)

                req_extra = os.path.join(tmp, "extra.txt")
                with open(req_extra, "w", encoding="utf-8") as f:
                    f.write(whl2 + "\n")
                ok_p2, msg_p2 = server.install_packages(nb_path, [], [req_extra])
                self.assertTrue(ok_p2, msg_p2)

                self.assertEqual(
                    sess.execute_cell(
                        2, 2,
                        "import pyo_demo_pkg, pyo_demo_pkg2\n"
                        "assert pyo_demo_pkg.VALUE == 42 and pyo_demo_pkg2.VALUE == 84\n",
                    ),
                    "ok",
                )
            finally:
                server.shutdown_all()
            self.assertFalse(os.path.exists(sdir), "shutdown_all must wipe hermetic session venv")

    def test_persistent_cache_lifecycle_and_auto_install(self) -> None:
        import zipfile

        # 1. Missing module extraction & PyPI alias resolution
        self.assertEqual(srv._extract_missing_module("ModuleNotFoundError", "No module named 'PIL'"), "PIL")
        self.assertEqual(srv._extract_missing_module("ImportError", "No module named 'sklearn.linear_model'"), "sklearn")
        self.assertIsNone(srv._extract_missing_module("NameError", "No module named 'PIL'"))
        self.assertIsNone(srv._extract_missing_module("ModuleNotFoundError", "No module named '../bad;rm'"))
        self.assertEqual(srv._resolve_pypi_package("PIL"), "Pillow")
        self.assertEqual(srv._resolve_pypi_package("cv2"), "opencv-python")
        self.assertEqual(srv._resolve_pypi_package("scipy"), "scipy")

        if (
            importlib.util.find_spec("jupyter_client") is None
            or importlib.util.find_spec("ipykernel") is None
        ):
            self.skipTest("jupyter_client/ipykernel not installed")

        def make_wheel(out_dir: str, pkg_name: str, value: int) -> str:
            whl_path = os.path.join(out_dir, f"{pkg_name}-0.1.0-py3-none-any.whl")
            dist_info = f"{pkg_name}-0.1.0.dist-info"
            with zipfile.ZipFile(whl_path, "w") as zf:
                zf.writestr(f"{pkg_name}/__init__.py", f"VALUE = {value}\n")
                zf.writestr(f"{dist_info}/METADATA", f"Metadata-Version: 2.1\nName: {pkg_name}\nVersion: 0.1.0\n")
                zf.writestr(
                    f"{dist_info}/WHEEL",
                    "Wheel-Version: 1.0\nGenerator: pyo-test\nRoot-Is-Purelib: true\nTag: py3-none-any\n",
                )
                zf.writestr(f"{dist_info}/RECORD", "")
            return whl_path

        with tempfile.TemporaryDirectory() as tmp:
            cache_dir = os.path.join(tmp, "cache")
            repo = os.path.join(tmp, "repo_cached")
            os.makedirs(os.path.join(repo, ".git"), exist_ok=True)
            nb_path = os.path.join(repo, "nb.ipynb")
            with open(nb_path, "w", encoding="utf-8") as f:
                f.write('{"cells":[],"metadata":{},"nbformat":4,"nbformat_minor":5}\n')

            wheels_dir = os.path.join(tmp, "wheels")
            os.makedirs(wheels_dir, exist_ok=True)
            whl_auto = make_wheel(wheels_dir, "pyo_auto_pkg", 777)

            # Session 1 creates persistent cached venv and installs local wheel via runtime -auto loop
            srv1 = srv.PyoServer(cache_enabled=True, cache_dir=cache_dir)
            try:
                sess1 = srv1.ensure_session(nb_path)
                cmap1 = srv1._read_cache_map()
                canon_repo = os.path.realpath(repo)
                self.assertIn(canon_repo, cmap1)
                cached_venv_dir = cmap1[canon_repo]["venv_dir"]
                cached_py = cmap1[canon_repo]["python"]
                self.assertTrue(os.path.isdir(cached_venv_dir))
                self.assertTrue(srv._is_valid_venv(cached_venv_dir, cached_py))

                # Simulate runtime -auto retry when cell raises ModuleNotFoundError
                orig_map = dict(srv._IMPORT_TO_PYPI)
                srv._IMPORT_TO_PYPI["pyo_auto_pkg"] = whl_auto
                try:
                    st1 = sess1.execute_cell(1, 1, "import pyo_auto_pkg\nassert pyo_auto_pkg.VALUE == 777\n")
                    self.assertEqual(st1, "error")
                    self.assertIsNotNone(sess1.last_cell_error)
                    mod = srv._extract_missing_module(*sess1.last_cell_error)
                    self.assertEqual(mod, "pyo_auto_pkg")
                    pkg = srv._resolve_pypi_package(mod)
                    ok_inst, msg_inst = srv1.install_packages(nb_path, [pkg], [])
                    self.assertTrue(ok_inst, msg_inst)
                    st2 = sess1.execute_cell(1, 1, "import pyo_auto_pkg\nassert pyo_auto_pkg.VALUE == 777\n")
                    self.assertEqual(st2, "ok")
                finally:
                    srv._IMPORT_TO_PYPI.clear()
                    srv._IMPORT_TO_PYPI.update(orig_map)
            finally:
                srv1.shutdown_all()

            # Cached venv MUST persist after shutdown_all()
            self.assertTrue(os.path.isdir(cached_venv_dir))

            # Session 2 reuses the exact cached venv (pyo_auto_pkg is still installed!)
            srv2 = srv.PyoServer(cache_enabled=True, cache_dir=cache_dir)
            try:
                sess2 = srv2.ensure_session(nb_path)
                self.assertEqual(
                    sess2.execute_cell(2, 1, "import pyo_auto_pkg; assert pyo_auto_pkg.VALUE == 777\n"),
                    "ok",
                )
            finally:
                srv2.shutdown_all()

            # Corrupt cached python symlink -> Session 3 detects invalid cache, rebuilds, updates map
            os.unlink(cached_py)
            os.symlink("/nonexistent/broken_python", cached_py)
            self.assertFalse(srv._is_valid_venv(cached_venv_dir, cached_py))
            srv3 = srv.PyoServer(cache_enabled=True, cache_dir=cache_dir)
            try:
                sess3 = srv3.ensure_session(nb_path)
                cmap3 = srv3._read_cache_map()
                self.assertTrue(srv._is_valid_venv(cmap3[canon_repo]["venv_dir"], cmap3[canon_repo]["python"]))
                self.assertEqual(sess3.execute_cell(3, 1, "import sys\nassert sys.prefix\n"), "ok")
            finally:
                srv3.shutdown_all()

    def test_comm_update_coalescing_and_output_model_batching(self) -> None:
        class FakeChannel:
            def __init__(self) -> None:
                self.sent: list[dict[str, object]] = []

            def send(self, msg: dict[str, object]) -> None:
                self.sent.append(msg)

        class FakeSession:
            def __init__(self) -> None:
                self._seq = 0

            def msg(self, msg_type: str, content: dict[str, object]) -> dict[str, object]:
                self._seq += 1
                return {
                    "header": {"msg_id": f"m{self._seq}", "msg_type": msg_type},
                    "content": content,
                }

        class FakeClient:
            def __init__(self) -> None:
                self.session = FakeSession()
                self.shell_channel = FakeChannel()

            def get_iopub_msg(self, timeout: float = 0.2) -> dict[str, object]:
                raise srv.queue.Empty

            def stop_channels(self) -> None:
                pass

        class FakeKM:
            def is_alive(self) -> bool:
                return True

        client = FakeClient()
        sess = srv.NotebookKernelSession("/tmp/fake.ipynb", "k1", FakeKM(), client)  # type: ignore[arg-type]
        try:
            # 1) Rapid slider comm_updates coalesce in-flight until idle arrives
            for v in (1, 2, 3, 4, 5):
                sess.send_comm_update("slider1", {"value": v})
            self.assertEqual(len(client.shell_channel.sent), 1)
            first_msg = client.shell_channel.sent[0]
            self.assertEqual(first_msg["content"]["data"]["state"], {"value": 1})
            first_id = first_msg["header"]["msg_id"]

            # Unrelated status idle does NOT release comm busy slot
            sess._handle_iopub_msg({"msg_type": "status", "parent_header": {"msg_id": "other"}, "content": {"execution_state": "idle"}})
            self.assertEqual(len(client.shell_channel.sent), 1)

            # Matching idle releases and immediately sends only the coalesced latest value (5)
            sess._handle_iopub_msg({"msg_type": "status", "parent_header": {"msg_id": first_id}, "content": {"execution_state": "idle"}})
            self.assertEqual(len(client.shell_channel.sent), 2)
            second_msg = client.shell_channel.sent[1]
            self.assertEqual(second_msg["content"]["data"]["state"], {"value": 5})
            second_id = second_msg["header"]["msg_id"]
            sess._handle_iopub_msg({"msg_type": "status", "parent_header": {"msg_id": second_id}, "content": {"execution_state": "idle"}})
            self.assertFalse(sess._comm_busy)

            # 2) OutputModel capturing emits ONCE on msg_id=="" and suppresses raw msg_id comm_msgs
            emitted: list[dict[str, object]] = []
            orig_emit = srv.emit
            srv.emit = lambda ev: emitted.append(ev)
            try:
                sess._handle_iopub_msg({
                    "msg_type": "comm_open",
                    "parent_header": {},
                    "content": {"comm_id": "out1", "target_name": "jupyter.widget", "data": {"state": {"_model_name": "OutputModel", "outputs": []}}},
                })
                emitted.clear()
                sess._handle_iopub_msg({
                    "msg_type": "comm_msg",
                    "parent_header": {},
                    "content": {"comm_id": "out1", "data": {"method": "update", "state": {"msg_id": "p1"}}},
                })
                sess._handle_iopub_msg({
                    "msg_type": "clear_output",
                    "parent_header": {"msg_id": "p1"},
                    "content": {"wait": True},
                })
                sess._handle_iopub_msg({
                    "msg_type": "stream",
                    "parent_header": {"msg_id": "p1"},
                    "content": {"name": "stdout", "text": "hello\n"},
                })
                sess._handle_iopub_msg({
                    "msg_type": "display_data",
                    "parent_header": {"msg_id": "p1"},
                    "content": {"data": {"image/png": "AAAA"}, "metadata": {}},
                })
                # Nothing emitted mid-capture!
                self.assertEqual(emitted, [])

                sess._handle_iopub_msg({
                    "msg_type": "comm_msg",
                    "parent_header": {},
                    "content": {"comm_id": "out1", "data": {"method": "update", "state": {"msg_id": ""}}},
                })
                # Exactly ONE batched comm_msg containing both outputs
                self.assertEqual(len(emitted), 1, emitted)
                self.assertEqual(emitted[0]["event"], "comm_msg")
                self.assertEqual(emitted[0]["comm_id"], "out1")
                self.assertEqual(len(emitted[0]["state"]["outputs"]), 2)
            finally:
                srv.emit = orig_emit
        finally:
            sess.close()

    def test_ast_type_alias_augassign_except_and_locking_regressions(self) -> None:
        import threading

        # 1. AST: visit_TypeAlias (3.12+), visit_AugAssign with global, visit_ExceptHandler unbinding
        if sys.version_info >= (3, 12):
            ta = srv.analyze_cell_ast("type Alias[T] = list[T]\n")
            self.assertIn("Alias", ta.defs)
            self.assertNotIn("T", ta.uses)

        ga = srv.analyze_cell_ast("def fn():\n    global g\n    g += 1\n")
        self.assertIn("g", ga.uses)
        self.assertIn("g", ga.mutates)

        ex = srv.analyze_cell_ast("try:\n    pass\nexcept Exception as err_var:\n    _ = err_var\n_ = err_var\n")
        self.assertNotIn("err_var", ex.defs)
        self.assertIn("err_var", ex.uses)

        # 2. Fake session helpers for close() waking idle_events & non-deadlocking install_packages()
        class FakeChan:
            def send(self, _msg: dict[str, object]) -> None:
                pass

        class FakeClient:
            def __init__(self) -> None:
                self.shell_channel = FakeChan()

            def execute(self, *_a: object, **_kw: object) -> str:
                return "e1"

            def get_iopub_msg(self, timeout: float = 0.25) -> dict[str, object]:
                raise srv.Empty

            def stop_channels(self) -> None:
                pass

        class FakeKM:
            def is_alive(self) -> bool:
                return True

        with tempfile.TemporaryDirectory() as tmp:
            nb_path = os.path.join(tmp, "lock_test.ipynb")
            with open(nb_path, "w", encoding="utf-8") as f:
                f.write('{"cells":[],"metadata":{},"nbformat":4,"nbformat_minor":5}\n')

            sess = srv.NotebookKernelSession(nb_path, "k_close", FakeKM(), FakeClient(), repo_root=tmp)  # type: ignore[arg-type]
            wait_ev = threading.Event()
            with sess.lock:
                sess.idle_events["req-wait"] = wait_ev
            sess.close()
            self.assertTrue(wait_ev.is_set(), "close() must wake waiting idle_events")

            # 3. install_packages must not deadlock when an active session holds batch_lock
            server = srv.PyoServer()
            sess2 = srv.NotebookKernelSession(nb_path, "k_lock", FakeKM(), FakeClient(), repo_root=os.path.realpath(tmp))  # type: ignore[arg-type]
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
                self.assertFalse(t.is_alive(), "install_packages deadlocked against held batch_lock")
                self.assertEqual(len(result), 1)
                self.assertTrue(result[0][0], result[0])
                self.assertTrue(sess2._needs_cache_invalidation.is_set())
            finally:
                sess2.batch_lock.release()
                sess2.close()
                server.shutdown_all()

            # 4. _cmd_execute rejects empty notebook cleanly
            emitted: list[dict[str, object]] = []
            orig_emit = srv.emit
            srv.emit = lambda ev: emitted.append(ev)
            try:
                s_cmd = srv.PyoServer()
                try:
                    srv._cmd_execute(s_cmd, 99, {})
                finally:
                    s_cmd.shutdown_all()
            finally:
                srv.emit = orig_emit
            self.assertEqual(len(emitted), 1)
            self.assertEqual(emitted[0].get("event"), "server_error")
            self.assertEqual(emitted[0].get("id"), 99)


if __name__ == "__main__":
    unittest.main()
