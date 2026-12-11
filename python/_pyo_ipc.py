"""Shared strict-JSON NDJSON IPC, PID liveness, and orphan watchdog for pyo.nvim."""

from __future__ import annotations

from collections.abc import Callable, Iterator
import json
import math
import os
import signal
import sys
import threading
import typing as t

_STDOUT_LOCK = threading.Lock()


def _json_sanitize(obj: t.Any, _seen: set[int] | None = None) -> t.Any:
    if obj is None or isinstance(obj, (bool, int, str)):
        return obj
    if isinstance(obj, float):
        return obj if math.isfinite(obj) else None
    if isinstance(obj, (bytes, bytearray, memoryview)):
        return bytes(obj).decode("utf-8", errors="replace")
    if isinstance(obj, (dict, list, tuple, set, frozenset)):
        seen = _seen if _seen is not None else set()
        oid = id(obj)
        if oid in seen:
            return "[Circular]"
        seen.add(oid)
        try:
            if isinstance(obj, dict):
                return {str(k): _json_sanitize(v, seen) for k, v in obj.items()}
            return [_json_sanitize(v, seen) for v in obj]
        finally:
            seen.discard(oid)
    try:
        return str(obj)
    except Exception:
        return "<unserializable>"


def emit(payload: dict[str, t.Any]) -> None:
    """Write a single strict RFC 8259 JSON line to stdout thread-safely."""
    line = json.dumps(_json_sanitize(payload), separators=(",", ":"), allow_nan=False)
    with _STDOUT_LOCK:
        try:
            sys.stdout.write(line + "\n")
            sys.stdout.flush()
        except (BrokenPipeError, OSError):
            pass


def is_pid_alive(pid: int) -> bool:
    if pid <= 1:
        return False
    if os.name == "nt":
        try:
            import ctypes
            from ctypes import wintypes

            k32 = ctypes.windll.kernel32  # type: ignore[attr-defined]
            k32.OpenProcess.argtypes = [wintypes.DWORD, wintypes.BOOL, wintypes.DWORD]
            k32.OpenProcess.restype = wintypes.HANDLE
            k32.GetExitCodeProcess.argtypes = [wintypes.HANDLE, ctypes.POINTER(wintypes.DWORD)]
            k32.GetExitCodeProcess.restype = wintypes.BOOL
            k32.CloseHandle.argtypes = [wintypes.HANDLE]
            k32.CloseHandle.restype = wintypes.BOOL

            handle = k32.OpenProcess(0x1000, False, int(pid))
            if not handle:
                return False
            try:
                code = wintypes.DWORD()
                if k32.GetExitCodeProcess(handle, ctypes.byref(code)):
                    return code.value == 259
                return False
            finally:
                k32.CloseHandle(handle)
        except OSError:
            return False
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    except OSError:
        return False


def start_ppid_watchdog(
    orig_ppid: int,
    stop_event: threading.Event,
    on_orphan: Callable[[], None] | None = None,
) -> None:
    """Exit daemon promptly if parent Neovim dies without closing stdin."""
    def _watch() -> None:
        while not stop_event.is_set():
            if orig_ppid > 1 and (os.getppid() != orig_ppid or not is_pid_alive(orig_ppid)):
                if on_orphan is not None:
                    try:
                        on_orphan()
                    except Exception:
                        pass
                os._exit(0)
            stop_event.wait(0.5)

    threading.Thread(target=_watch, daemon=True).start()


def install_exit_signals(on_signal: Callable[[int, t.Any], None]) -> None:
    for sig_name in ("SIGHUP", "SIGTERM", "SIGINT"):
        sig = getattr(signal, sig_name, None)
        if sig is not None:
            try:
                signal.signal(sig, on_signal)
            except (OSError, ValueError):
                pass


def iter_ndjson_stdin(
    stop_event: threading.Event,
    on_error: Callable[[str], None],
    non_dict_msg: str,
    invalid_json_prefix: str,
) -> Iterator[dict[str, t.Any]]:
    stdin_buf = getattr(sys.stdin, "buffer", None)
    while not stop_event.is_set():
        raw_line = stdin_buf.readline() if stdin_buf is not None else sys.stdin.readline()
        if not raw_line:
            break
        raw = raw_line.decode("utf-8", errors="replace") if isinstance(raw_line, bytes) else raw_line
        line = raw.strip()
        if not line:
            continue
        try:
            req = json.loads(line)
        except json.JSONDecodeError as exc:
            on_error(f"{invalid_json_prefix}: {exc}")
            continue
        if not isinstance(req, dict):
            on_error(non_dict_msg)
            continue
        yield req
