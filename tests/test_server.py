from __future__ import annotations

import os
import shutil
import stat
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


if __name__ == "__main__":
    unittest.main()
