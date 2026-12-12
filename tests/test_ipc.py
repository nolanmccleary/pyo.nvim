"""Pure-stdlib unit tests for python/_pyo_ipc.py."""

from __future__ import annotations

import io
import json
import os
import subprocess
import sys
import threading
import time
import unittest
from unittest import mock

import _test_helpers as H  # noqa: E402
import _pyo_ipc as ipc  # noqa: E402


class _BadStr:
    def __str__(self) -> str:
        raise RuntimeError("boom")


class IpcUnitTests(unittest.TestCase):
    def test_json_sanitize_types_cycles_and_shared_dag(self) -> None:
        shared = {"k": 1}
        cyc_list: list[object] = []
        cyc_list.append(cyc_list)
        cyc_dict: dict[str, object] = {}
        cyc_dict["self"] = cyc_dict

        payload = {
            "none": None,
            "bool": True,
            "int": 7,
            "str": "ok",
            "finite": 1.25,
            "nan": float("nan"),
            "inf": float("inf"),
            "ninf": float("-inf"),
            "bytes": b"hi\xff",
            "bytearray": bytearray(b"ba"),
            "mem": memoryview(b"mv"),
            "tuple": (1, 2),
            "set": {3},
            "fset": frozenset([4]),
            "dag": [shared, shared],
            "cyc_l": cyc_list,
            "cyc_d": cyc_dict,
            "bad": _BadStr(),
        }
        san = ipc._json_sanitize(payload)
        encoded = json.dumps(san, allow_nan=False)
        decoded = json.loads(encoded)

        self.assertIsNone(decoded["nan"])
        self.assertIsNone(decoded["inf"])
        self.assertIsNone(decoded["ninf"])
        self.assertEqual(decoded["bytes"], "hi\ufffd")
        self.assertEqual(decoded["bytearray"], "ba")
        self.assertEqual(decoded["mem"], "mv")
        self.assertEqual(decoded["dag"], [{"k": 1}, {"k": 1}])
        self.assertEqual(decoded["cyc_l"], ["[Circular]"])
        self.assertEqual(decoded["cyc_d"], {"self": "[Circular]"})
        self.assertEqual(decoded["bad"], "<unserializable>")

    def test_emit_thread_safe_and_broken_pipe_safe(self) -> None:
        buf = io.StringIO()
        with mock.patch.object(sys, "stdout", buf):
            ipc.emit({"event": "ok", "v": float("nan")})
        line = buf.getvalue()
        self.assertTrue(line.endswith("\n"))
        self.assertEqual(json.loads(line), {"event": "ok", "v": None})

        class _BrokenOut:
            def write(self, _s: str) -> int:
                raise BrokenPipeError("broken")

            def flush(self) -> None:
                pass

        with mock.patch.object(sys, "stdout", _BrokenOut()):
            ipc.emit({"event": "ignored"})  # must not raise

    def test_is_pid_alive_real_and_mocked(self) -> None:
        self.assertFalse(ipc.is_pid_alive(0))
        self.assertFalse(ipc.is_pid_alive(-5))
        self.assertFalse(ipc.is_pid_alive(1))
        self.assertTrue(ipc.is_pid_alive(os.getpid()))

        proc = subprocess.Popen([sys.executable, "-c", "pass"])
        dead_pid = proc.pid
        proc.wait(timeout=5)
        self.assertFalse(ipc.is_pid_alive(dead_pid))

        with mock.patch("os.kill", side_effect=PermissionError()):
            self.assertTrue(ipc.is_pid_alive(4242))
        with mock.patch("os.kill", side_effect=OSError()):
            self.assertFalse(ipc.is_pid_alive(4242))

    def test_iter_ndjson_stdin_buffer_and_stringio_paths(self) -> None:
        stop = threading.Event()
        errors: list[str] = []

        # StringIO (no .buffer) path + blank lines + invalid JSON + non-dict JSON
        fake_in = io.StringIO('\n   \n{bad\n[]\n"s"\n{"cmd":"ping"}\n')
        with mock.patch.object(sys, "stdin", fake_in):
            reqs = list(ipc.iter_ndjson_stdin(stop, errors.append, "must be dict", "bad json"))
        self.assertEqual(reqs, [{"cmd": "ping"}])
        self.assertEqual(len(errors), 3)
        self.assertTrue(errors[0].startswith("bad json:"))
        self.assertEqual(errors[1:], ["must be dict", "must be dict"])

        # .buffer bytes path with invalid UTF-8 replacement
        class _BytesIn:
            def __init__(self, data: bytes) -> None:
                self.buffer = io.BytesIO(data)

        errors2: list[str] = []
        with mock.patch.object(sys, "stdin", _BytesIn(b'{"cmd":"\xff"}\n')):
            reqs2 = list(ipc.iter_ndjson_stdin(stop, errors2.append, "must be dict", "bad json"))
        self.assertEqual(reqs2, [{"cmd": "\ufffd"}])
        self.assertEqual(errors2, [])

        # stop_event suppresses reading
        stop.set()
        with mock.patch.object(sys, "stdin", _BytesIn(b'{"cmd":"ping"}\n')):
            self.assertEqual(list(ipc.iter_ndjson_stdin(stop, errors2.append, "must be dict", "bad json")), [])

    def test_start_ppid_watchdog_orphan_and_clean_stop(self) -> None:
        # Clean stop exits watchdog loop without triggering on_orphan
        stop_ok = threading.Event()
        called_ok = threading.Event()
        stop_ok.set()
        with mock.patch.object(os, "_exit") as m_exit:
            ipc.start_ppid_watchdog(os.getppid(), stop_ok, on_orphan=called_ok.set)
            time.sleep(0.05)
            self.assertFalse(called_ok.is_set())
            m_exit.assert_not_called()

        # Dead parent triggers on_orphan (even if it raises) then os._exit(0)
        stop_dead = threading.Event()
        orphan_ran = threading.Event()
        exited = threading.Event()

        def _on_orphan() -> None:
            orphan_ran.set()
            raise RuntimeError("cleanup error")

        def _fake_exit(_code: int) -> None:
            stop_dead.set()
            exited.set()

        with mock.patch.object(ipc, "is_pid_alive", return_value=False):
            with mock.patch.object(os, "_exit", side_effect=_fake_exit):
                ipc.start_ppid_watchdog(999999, stop_dead, on_orphan=_on_orphan)
                self.assertTrue(orphan_ran.wait(timeout=2.0))
                self.assertTrue(exited.wait(timeout=2.0))


if __name__ == "__main__":
    unittest.main()
