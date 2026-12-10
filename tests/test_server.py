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

        # Modified cell 1 invalidates hash and must re-run
        cells_mod = dict(cells)
        cells_mod[1] = "x = 42\ny = 20\n"
        deps3, _ = srv.resolve_execution_plan(cells_mod, [4], executed)
        self.assertEqual(deps3, [1])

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


if __name__ == "__main__":
    unittest.main()
