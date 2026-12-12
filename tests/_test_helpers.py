"""Shared Python test helpers, daemon harnesses, fakes, and ResourceWarning cleanup."""

from __future__ import annotations

import asyncio
from contextlib import contextmanager
import json
import os
import queue
import signal
import subprocess
import sys
import threading
import time
import typing as t
import unittest
from unittest import mock
import zipfile

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PY_DIR = os.path.join(REPO_ROOT, "python")
if PY_DIR not in sys.path:
    sys.path.insert(0, PY_DIR)


def close_jupyter_event_loop() -> None:
    """Close any lingering per-thread event loop created by jupyter_core.run_sync."""
    jc_utils = sys.modules.get("jupyter_core.utils")
    if jc_utils is not None:
        loop_var = getattr(jc_utils, "_loop", None)
        if loop_var is not None:
            try:
                loop = loop_var.get()
            except LookupError:
                loop = None
            if loop is not None:
                if not loop.is_closed():
                    loop.close()
                loop_var.set(None)
    try:
        asyncio.set_event_loop(None)
    except Exception:
        pass


class DaemonClient:
    """Thread-safe NDJSON subprocess harness with bounded reads and stderr capture."""

    def __init__(self, script_name: str, extra_env: dict[str, str] | None = None) -> None:
        self.script_path = os.path.join(PY_DIR, script_name)
        env = os.environ.copy()
        if extra_env:
            env.update(extra_env)
        self.proc = subprocess.Popen(
            [sys.executable, self.script_path],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=env,
        )
        self._out_q: queue.Queue[bytes | None] = queue.Queue()
        self._stderr_chunks: list[bytes] = []
        self._t_out = threading.Thread(target=self._read_stdout, daemon=True)
        self._t_err = threading.Thread(target=self._read_stderr, daemon=True)
        self._t_out.start()
        self._t_err.start()

    def _read_stdout(self) -> None:
        assert self.proc.stdout is not None
        try:
            for line in iter(self.proc.stdout.readline, b""):
                self._out_q.put(line)
        finally:
            self._out_q.put(None)

    def _read_stderr(self) -> None:
        assert self.proc.stderr is not None
        self._stderr_chunks.append(self.proc.stderr.read())

    def send_raw(self, raw: bytes) -> None:
        assert self.proc.stdin is not None
        self.proc.stdin.write(raw)
        self.proc.stdin.flush()

    def send(self, payload: dict[str, t.Any]) -> None:
        self.send_raw((json.dumps(payload) + "\n").encode("utf-8"))

    def recv(self, timeout: float = 10.0) -> dict[str, t.Any] | None:
        try:
            line = self._out_q.get(timeout=timeout)
        except queue.Empty as exc:
            raise TimeoutError(f"daemon stdout timed out after {timeout}s; stderr={self.stderr_text()}") from exc
        if line is None:
            return None
        return json.loads(line.decode("utf-8"))

    def send_recv(self, payload: dict[str, t.Any], timeout: float = 10.0) -> dict[str, t.Any]:
        self.send(payload)
        resp = self.recv(timeout=timeout)
        if resp is None:
            raise EOFError(f"daemon closed stdout unexpectedly; stderr={self.stderr_text()}")
        return resp

    def send_signal(self, sig: int) -> None:
        self.proc.send_signal(sig)

    def wait(self, timeout: float = 10.0) -> int:
        rc = self.proc.wait(timeout=timeout)
        self._t_out.join(timeout=2.0)
        self._t_err.join(timeout=2.0)
        return rc

    def stderr_text(self) -> str:
        return b"".join(self._stderr_chunks).decode("utf-8", errors="replace")

    def close_stdin(self) -> None:
        if self.proc.stdin is not None:
            try:
                self.proc.stdin.close()
            except OSError:
                pass

    def __enter__(self) -> DaemonClient:
        return self

    def __exit__(self, *_exc: object) -> None:
        self.close_stdin()
        if self.proc.poll() is None:
            try:
                self.proc.wait(timeout=3.0)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                self.proc.wait(timeout=3.0)
        self._t_out.join(timeout=1.0)
        self._t_err.join(timeout=1.0)
        for pipe in (self.proc.stdin, self.proc.stdout, self.proc.stderr):
            if pipe is not None:
                try:
                    pipe.close()
                except OSError:
                    pass


def pump_daemon_fuzz(
    script_name: str,
    payloads: list[bytes],
    sentinel: dict[str, t.Any],
    failures: list[str],
    surface: str,
) -> int:
    """Concurrently pump stdin payloads and read bounded stdout responses without pipe deadlock."""
    with DaemonClient(script_name) as cli:
        write_errs: list[BaseException] = []

        def _writer() -> None:
            try:
                for p in payloads:
                    cli.send_raw(p)
                cli.send(sentinel)
                cli.close_stdin()
            except BaseException as exc:  # pragma: no cover - captured for test failure
                write_errs.append(exc)

        wt = threading.Thread(target=_writer, daemon=True)
        wt.start()

        ok_count = 0
        saw_sentinel = False
        sentinel_id = sentinel.get("id")
        deadline = time.monotonic() + 15.0
        while time.monotonic() < deadline:
            remaining = max(0.1, deadline - time.monotonic())
            try:
                resp = cli.recv(timeout=remaining)
            except (TimeoutError, json.JSONDecodeError) as exc:
                failures.append(f"[{surface}.stdout #0] {exc}")
                break
            if resp is None:
                break
            ok_count += 1
            if resp.get("id") == sentinel_id:
                saw_sentinel = True

        wt.join(timeout=5.0)
        if write_errs:
            failures.append(f"[{surface}.stdin #0] {write_errs[0]}")
        rc = cli.wait(timeout=5.0)
        if not saw_sentinel:
            failures.append(f"[{surface}.alive #0] missing sentinel (rc={rc}): {cli.stderr_text()[:300]}")
        return ok_count


class FakeChannel:
    """Minimal shell channel recording outgoing comm messages."""

    def __init__(self) -> None:
        self.sent: list[dict[str, t.Any]] = []
        self.raise_on_send: Exception | None = None

    def send(self, msg: dict[str, t.Any], *_args: object) -> None:
        if self.raise_on_send is not None:
            raise self.raise_on_send
        self.sent.append(msg)


class FakeSession:
    def __init__(self) -> None:
        self._seq = 0

    def msg(self, msg_type: str, content: dict[str, t.Any]) -> dict[str, t.Any]:
        self._seq += 1
        return {"header": {"msg_id": f"m{self._seq}", "msg_type": msg_type}, "content": content}


class FakeKernelClient:
    """Thread-safe stub BlockingKernelClient raising queue.Empty (never AttributeError)."""

    def __init__(self, *, shell_replies: dict[str, dict[str, t.Any]] | None = None) -> None:
        self.session = FakeSession()
        self.shell_channel = FakeChannel()
        self.shell_replies = shell_replies or {}
        self.iopub_msgs: queue.Queue[dict[str, t.Any]] = queue.Queue()
        self.stdin_msgs: queue.Queue[dict[str, t.Any]] = queue.Queue()
        self.executed: list[tuple[str, dict[str, t.Any]]] = []
        self.input_values: list[str] = []
        self._last_msg_id: str | None = None
        self._seq = 0

    def get_iopub_msg(self, timeout: float = 0.2) -> dict[str, t.Any]:
        return self.iopub_msgs.get(timeout=timeout)

    def get_shell_msg(self, timeout: float = 0.05) -> dict[str, t.Any]:
        del timeout
        if self._last_msg_id and self._last_msg_id in self.shell_replies:
            mid = self._last_msg_id
            self._last_msg_id = None
            return self.shell_replies[mid]
        raise queue.Empty()

    def get_stdin_msg(self, timeout: float = 0) -> dict[str, t.Any]:
        return self.stdin_msgs.get(timeout=timeout)

    def execute(self, code: str, **kwargs: t.Any) -> str:
        self._seq += 1
        mid = f"fake-exec-{self._seq}"
        self.executed.append((code, dict(kwargs)))
        self._last_msg_id = mid
        return mid

    def input(self, value: str) -> None:
        self.input_values.append(value)

    def start_channels(self) -> None:
        pass

    def wait_for_ready(self, timeout: float = 30.0) -> None:
        del timeout

    def stop_channels(self) -> None:
        pass


class FakeKernelManager:
    def __init__(self, *, alive: bool = True) -> None:
        self._alive = alive
        self.interrupted = 0
        self.restarted = 0
        self.client_obj = FakeKernelClient()

    def is_alive(self) -> bool:
        return self._alive

    def interrupt_kernel(self) -> None:
        self.interrupted += 1

    def restart_kernel(self, now: bool = True) -> None:
        del now
        self.restarted += 1

    def client(self) -> FakeKernelClient:
        return self.client_obj


@contextmanager
def capture_emit(
    mod: t.Any,
    on_event: t.Callable[[dict[str, t.Any]], None] | None = None,
) -> t.Iterator[list[dict[str, t.Any]]]:
    """Thread-safely capture module emit() calls via mock.patch (always restores)."""
    events: list[dict[str, t.Any]] = []
    lock = threading.Lock()

    def _rec(ev: dict[str, t.Any]) -> None:
        with lock:
            events.append(ev)
        if on_event is not None:
            on_event(ev)

    with mock.patch.object(mod, "emit", side_effect=_rec):
        yield events


def managed_server(tc: unittest.TestCase, srv_mod: t.Any, **kwargs: t.Any) -> t.Any:
    server = srv_mod.PyoServer(**kwargs)
    tc.addCleanup(server.shutdown_all)
    return server


def make_wheel(dest_dir: str, pkg_name: str, body: str) -> str:
    whl_path = os.path.join(dest_dir, f"{pkg_name}-0.1.0-py3-none-any.whl")
    dist_info = f"{pkg_name}-0.1.0.dist-info"
    with zipfile.ZipFile(whl_path, "w") as zf:
        zf.writestr(f"{pkg_name}/__init__.py", body)
        zf.writestr(f"{dist_info}/METADATA", f"Metadata-Version: 2.1\nName: {pkg_name}\nVersion: 0.1.0\n")
        zf.writestr(f"{dist_info}/WHEEL", "Wheel-Version: 1.0\nGenerator: test\nRoot-Is-Purelib: true\nTag: py3-none-any\n")
        zf.writestr(f"{dist_info}/RECORD", "")
    return whl_path


def write_empty_notebook(path: str) -> str:
    os.makedirs(os.path.dirname(os.path.abspath(path)), exist_ok=True)
    with open(path, "w", encoding="utf-8") as fh:
        fh.write('{"cells":[],"metadata":{},"nbformat":4,"nbformat_minor":5}\n')
    return path


def math_block(
    key: str,
    tex: str,
    *,
    kind: str = "math",
    max_cols: int = 80,
    scale: float = 1.0,
    base_factor: float | None = None,
    fg: str = "#e6e6e6",
    fontset: str = "cm",
) -> dict[str, t.Any]:
    blk: dict[str, t.Any] = {
        "key": key,
        "kind": kind,
        "tex": tex,
        "max_cols": max_cols,
        "scale": scale,
        "mathtext_fontset": fontset,
        "fg": fg,
    }
    if base_factor is not None:
        blk["base_factor"] = base_factor
    return blk


def assert_png_ok(tc: unittest.TestCase, item: dict[str, t.Any]) -> bytes:
    import base64

    tc.assertTrue(item.get("ok"), item)
    raw = base64.b64decode(item["png_b64"])
    tc.assertTrue(raw.startswith(b"\x89PNG\r\n\x1a\n"))
    return raw


def signal_exit_supported() -> bool:
    return hasattr(signal, "SIGHUP")
