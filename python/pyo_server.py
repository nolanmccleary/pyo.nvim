#!/usr/bin/env python3
"""Session-bound Jupyter kernel server daemon for pyo.nvim.

Speaks newline-delimited JSON (NDJSON) over stdin/stdout so its lifetime is
bound 1:1 to the parent Neovim process. Manages one Jupyter kernel per .ipynb
file path via jupyter_client.MultiKernelManager, with:
  - automatic repo-root (+ src/) PYTHONPATH injection
  - strictly ephemeral per-session requirements.txt virtualenvs
  - Python AST dependency analysis across cells
"""

from __future__ import annotations

import ast
import atexit
import builtins
import hashlib
import json
import os
import queue
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
import typing as t
import uuid

from jupyter_client import KernelManager, MultiKernelManager
from jupyter_client.kernelspec import KernelSpecManager


_STDOUT_LOCK = threading.Lock()
_SHUTTING_DOWN = threading.Event()
_BUILTIN_NAMES = frozenset(dir(builtins)) | {"__name__", "__doc__", "__package__"}
_MUTATING_METHODS = frozenset(
    {
        "append",
        "extend",
        "insert",
        "pop",
        "remove",
        "clear",
        "sort",
        "reverse",
        "update",
        "setdefault",
        "add",
        "discard",
        "popitem",
    }
)


def emit(payload: dict[str, t.Any]) -> None:
    """Write a single JSON line to stdout thread-safely."""
    line = json.dumps(payload, separators=(",", ":"), default=str)
    with _STDOUT_LOCK:
        sys.stdout.write(line + "\n")
        sys.stdout.flush()


class PyoKernelManager(KernelManager):
    """KernelManager supporting explicit Python executable overrides."""

    pyo_python: str | None = None

    def format_kernel_cmd(
        self, extra_arguments: list[str] | None = None
    ) -> list[str]:
        if self.pyo_python:
            return [
                self.pyo_python,
                "-m",
                "ipykernel_launcher",
                "-f",
                os.path.realpath(self.connection_file),
                *(extra_arguments or []),
            ]
        return super().format_kernel_cmd(extra_arguments=extra_arguments)


def find_repo_root(notebook_path: str) -> str:
    """Find nearest ancestor .git root, falling back to requirements/pyproject root."""
    nb_dir = os.path.dirname(os.path.abspath(notebook_path)) or os.getcwd()
    cur = nb_dir
    pkg_root: str | None = None

    for _ in range(8):
        if os.path.exists(os.path.join(cur, ".git")):
            return cur
        if pkg_root is None and (
            os.path.isfile(os.path.join(cur, "requirements.txt"))
            or os.path.isfile(os.path.join(cur, "pyproject.toml"))
        ):
            pkg_root = cur
        parent = os.path.dirname(cur)
        if parent == cur:
            break
        cur = parent

    return pkg_root or nb_dir


def build_kernel_env(notebook_path: str, repo_root: str) -> dict[str, str]:
    """Build kernel env with repo_root, repo_root/src, and notebook_dir on PYTHONPATH."""
    env = os.environ.copy()
    nb_dir = os.path.dirname(os.path.abspath(notebook_path)) or os.getcwd()

    candidates = [
        os.path.abspath(repo_root),
        os.path.abspath(os.path.join(repo_root, "src")),
        os.path.abspath(nb_dir),
    ]
    extra: list[str] = []
    seen: set[str] = set()
    for p in candidates:
        if p not in seen and os.path.isdir(p):
            seen.add(p)
            extra.append(p)

    existing = env.get("PYTHONPATH", "")
    if existing:
        for p in existing.split(os.pathsep):
            if p and p not in seen:
                seen.add(p)
                extra.append(p)

    if extra:
        env["PYTHONPATH"] = os.pathsep.join(extra)
    return env


def _has_ipykernel(python_bin: str) -> bool:
    """Return True if python_bin exists and can import ipykernel."""
    if not (os.path.isfile(python_bin) and os.access(python_bin, os.X_OK)):
        return False
    try:
        res = subprocess.run(
            [python_bin, "-c", "import ipykernel"],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=5,
            check=False,
        )
        return res.returncode == 0
    except Exception:
        return False


def _venv_python(venv_dir: str) -> str:
    """Return the Python interpreter path inside a virtualenv directory (POSIX or Windows)."""
    if os.name == "nt":
        return os.path.join(venv_dir, "Scripts", "python.exe")
    return os.path.join(venv_dir, "bin", "python")


def _find_uv(uv_override: str | None = None) -> str | None:
    """Locate `uv` binary across PATH and standard user/system install locations."""
    candidates: list[str] = []
    if uv_override:
        candidates.append(uv_override)
    env_uv = os.environ.get("PYO_UV_PATH")
    if env_uv:
        candidates.append(env_uv)
    which_uv = shutil.which("uv")
    if which_uv:
        candidates.append(which_uv)
    exe_name = "uv.exe" if os.name == "nt" else "uv"
    candidates.extend([
        os.path.expanduser(os.path.join("~", ".local", "bin", exe_name)),
        os.path.expanduser(os.path.join("~", ".cargo", "bin", exe_name)),
        os.path.join("/opt/homebrew/bin", exe_name),
        os.path.join("/usr/local/bin", exe_name),
    ])
    for cand in candidates:
        if cand and os.path.isfile(cand) and os.access(cand, os.X_OK):
            return cand
    return None


def resolve_kernel_python(
    notebook_path: str, kernelspec_name: str | None
) -> tuple[str | None, str | None, str]:
    """Resolve fallback kernel Python when no ephemeral requirements.txt venv is used.

    Priority:
      1. Nearest ancestor .venv or venv Python with ipykernel.
      2. Installed Jupyter kernelspec matching kernelspec_name.
      3. Fallback to sys.executable (pyo-venv's Python).
    """
    cur = os.path.dirname(os.path.abspath(notebook_path))
    for _ in range(8):
        for env_name in (".venv", "venv"):
            candidate = _venv_python(os.path.join(cur, env_name))
            if _has_ipykernel(candidate):
                return (None, candidate, candidate)
        if os.path.exists(os.path.join(cur, ".git")):
            break
        parent = os.path.dirname(cur)
        if parent == cur:
            break
        cur = parent

    if kernelspec_name:
        try:
            ksm = KernelSpecManager()
            specs = ksm.find_kernel_specs()
            if kernelspec_name in specs:
                return (kernelspec_name, None, f"kernelspec:{kernelspec_name}")
        except Exception:
            pass

    return (None, sys.executable, sys.executable)


# ── Python AST cell dependency analyzer ──────────────────────────────────────

_MAGIC_LINE_RE = re.compile(r"^([ \t]*)[%!]")


def sanitize_cell_for_ast(code: str) -> str:
    """Replace IPython line magic / shell escape lines with `pass` for ast.parse."""
    out_lines: list[str] = []
    for line in code.splitlines():
        m = _MAGIC_LINE_RE.match(line)
        if m:
            out_lines.append(f"{m.group(1)}pass")
        else:
            out_lines.append(line)
    return "\n".join(out_lines)


def _extract_target_names(node: ast.AST) -> set[str]:
    names: set[str] = set()
    if isinstance(node, ast.Name):
        names.add(node.id)
    elif isinstance(node, (ast.Tuple, ast.List, ast.Starred)):
        for child in ast.iter_child_nodes(node):
            names.update(_extract_target_names(child))
    return names


def _root_name(node: ast.AST) -> str | None:
    cur = node
    while isinstance(cur, (ast.Attribute, ast.Subscript)):
        cur = cur.value
    if isinstance(cur, ast.Name):
        return cur.id
    return None


class _CellAnalyzer(ast.NodeVisitor):
    """Collect module-level defs, mutates, free uses, and star-imports for a cell."""

    def __init__(self) -> None:
        self.defs: set[str] = set()
        self.uses: set[str] = set()
        self.mutates: set[str] = set()
        self.has_star_import: bool = False
        self._scopes: list[set[str]] = [set()]
        self._global_scopes: list[set[str]] = [set()]

    def _is_bound(self, name: str) -> bool:
        if name in _BUILTIN_NAMES:
            return True
        for scope in reversed(self._scopes):
            if name in scope:
                return True
        return False

    def _bind(self, name: str) -> None:
        if len(self._scopes) == 1:
            self.defs.add(name)
            self._scopes[0].add(name)
        elif name in self._global_scopes[-1]:
            self.defs.add(name)
            self._scopes[0].add(name)
        else:
            self._scopes[-1].add(name)

    def _use(self, name: str) -> None:
        if not self._is_bound(name):
            self.uses.add(name)

    def visit_Import(self, node: ast.Import) -> None:
        for alias in node.names:
            bound = alias.asname or alias.name.split(".")[0]
            self._bind(bound)

    def visit_ImportFrom(self, node: ast.ImportFrom) -> None:
        for alias in node.names:
            if alias.name == "*":
                if len(self._scopes) == 1:
                    self.has_star_import = True
            else:
                self._bind(alias.asname or alias.name)

    def visit_Global(self, node: ast.Global) -> None:
        self._global_scopes[-1].update(node.names)

    def visit_FunctionDef(self, node: ast.FunctionDef) -> None:
        self._visit_func(node)

    def visit_AsyncFunctionDef(self, node: ast.AsyncFunctionDef) -> None:
        self._visit_func(node)

    def _visit_func(self, node: ast.FunctionDef | ast.AsyncFunctionDef) -> None:
        for dec in node.decorator_list:
            self.visit(dec)
        for d in node.args.defaults:
            self.visit(d)
        for d in node.args.kw_defaults:
            if d is not None:
                self.visit(d)
        if node.returns is not None:
            self.visit(node.returns)

        self._bind(node.name)

        local: set[str] = set()
        for arg in (
            list(node.args.posonlyargs)
            + list(node.args.args)
            + list(node.args.kwonlyargs)
        ):
            local.add(arg.arg)
            if arg.annotation is not None:
                self.visit(arg.annotation)
        if node.args.vararg is not None:
            local.add(node.args.vararg.arg)
        if node.args.kwarg is not None:
            local.add(node.args.kwarg.arg)

        self._scopes.append(local)
        self._global_scopes.append(set())
        for stmt in node.body:
            self.visit(stmt)
        self._global_scopes.pop()
        self._scopes.pop()

    def visit_ClassDef(self, node: ast.ClassDef) -> None:
        for dec in node.decorator_list:
            self.visit(dec)
        for base in node.bases:
            self.visit(base)
        for kw in node.keywords:
            self.visit(kw.value)

        self._bind(node.name)

        self._scopes.append(set())
        self._global_scopes.append(set())
        for stmt in node.body:
            self.visit(stmt)
        self._global_scopes.pop()
        self._scopes.pop()

    def visit_Lambda(self, node: ast.Lambda) -> None:
        for d in node.args.defaults:
            self.visit(d)
        for d in node.args.kw_defaults:
            if d is not None:
                self.visit(d)
        local: set[str] = {
            a.arg
            for a in (
                list(node.args.posonlyargs)
                + list(node.args.args)
                + list(node.args.kwonlyargs)
            )
        }
        if node.args.vararg is not None:
            local.add(node.args.vararg.arg)
        if node.args.kwarg is not None:
            local.add(node.args.kwarg.arg)
        self._scopes.append(local)
        self._global_scopes.append(set())
        self.visit(node.body)
        self._global_scopes.pop()
        self._scopes.pop()

    def _visit_comprehension(self, elt_nodes: list[ast.AST], generators: list[ast.comprehension]) -> None:
        self._scopes.append(set())
        self._global_scopes.append(set())
        for gen in generators:
            self.visit(gen.iter)
            for name in _extract_target_names(gen.target):
                self._scopes[-1].add(name)
            for cond in gen.ifs:
                self.visit(cond)
        for elt in elt_nodes:
            self.visit(elt)
        self._global_scopes.pop()
        self._scopes.pop()

    def visit_ListComp(self, node: ast.ListComp) -> None:
        self._visit_comprehension([node.elt], node.generators)

    def visit_SetComp(self, node: ast.SetComp) -> None:
        self._visit_comprehension([node.elt], node.generators)

    def visit_GeneratorExp(self, node: ast.GeneratorExp) -> None:
        self._visit_comprehension([node.elt], node.generators)

    def visit_DictComp(self, node: ast.DictComp) -> None:
        self._visit_comprehension([node.key, node.value], node.generators)

    def visit_Assign(self, node: ast.Assign) -> None:
        self.visit(node.value)
        for target in node.targets:
            if isinstance(target, (ast.Attribute, ast.Subscript)):
                self.visit(target)
                if len(self._scopes) == 1:
                    rn = _root_name(target)
                    if rn and not self._is_bound(rn):
                        self.mutates.add(rn)
            else:
                for name in _extract_target_names(target):
                    self._bind(name)

    def visit_AnnAssign(self, node: ast.AnnAssign) -> None:
        if node.value is not None:
            self.visit(node.value)
        if node.annotation is not None:
            self.visit(node.annotation)
        if isinstance(node.target, (ast.Attribute, ast.Subscript)):
            self.visit(node.target)
            if len(self._scopes) == 1:
                rn = _root_name(node.target)
                if rn and not self._is_bound(rn):
                    self.mutates.add(rn)
        elif node.value is not None:
            for name in _extract_target_names(node.target):
                self._bind(name)

    def visit_AugAssign(self, node: ast.AugAssign) -> None:
        self.visit(node.value)
        rn = _root_name(node.target)
        if rn:
            self._use(rn)
            if len(self._scopes) == 1:
                self.mutates.add(rn)
        if isinstance(node.target, (ast.Attribute, ast.Subscript)):
            self.visit(node.target)

    def visit_NamedExpr(self, node: ast.NamedExpr) -> None:
        self.visit(node.value)
        for name in _extract_target_names(node.target):
            self._bind(name)

    def visit_For(self, node: ast.For) -> None:
        self.visit(node.iter)
        for name in _extract_target_names(node.target):
            self._bind(name)
        for stmt in node.body:
            self.visit(stmt)
        for stmt in node.orelse:
            self.visit(stmt)

    def visit_AsyncFor(self, node: ast.AsyncFor) -> None:
        self.visit_For(node)  # type: ignore[arg-type]

    def visit_With(self, node: ast.With) -> None:
        for item in node.items:
            self.visit(item.context_expr)
            if item.optional_vars is not None:
                for name in _extract_target_names(item.optional_vars):
                    self._bind(name)
        for stmt in node.body:
            self.visit(stmt)

    def visit_AsyncWith(self, node: ast.AsyncWith) -> None:
        self.visit_With(node)  # type: ignore[arg-type]

    def visit_ExceptHandler(self, node: ast.ExceptHandler) -> None:
        if node.type is not None:
            self.visit(node.type)
        if node.name:
            self._bind(node.name)
        for stmt in node.body:
            self.visit(stmt)

    def visit_Call(self, node: ast.Call) -> None:
        if (
            len(self._scopes) == 1
            and isinstance(node.func, ast.Attribute)
            and node.func.attr in _MUTATING_METHODS
        ):
            rn = _root_name(node.func.value)
            if rn and not self._is_bound(rn):
                self.mutates.add(rn)
        self.generic_visit(node)

    def visit_Name(self, node: ast.Name) -> None:
        if isinstance(node.ctx, ast.Load):
            self._use(node.id)


def analyze_cell_ast(code: str) -> tuple[set[str], set[str], set[str], bool]:
    """Return (defs, uses, mutates, has_star_import) for a Python cell."""
    sanitized = sanitize_cell_for_ast(code)
    try:
        tree = ast.parse(sanitized)
    except SyntaxError:
        return set(), set(), set(), False
    analyzer = _CellAnalyzer()
    analyzer.visit(tree)
    return analyzer.defs, analyzer.uses, analyzer.mutates, analyzer.has_star_import


def _code_hash(code: str) -> str:
    return hashlib.sha256(code.encode("utf-8")).hexdigest()


def resolve_execution_plan(
    all_cells: dict[int, str],
    targets: list[int],
    executed_hashes: dict[int, str],
) -> tuple[list[int], list[int]]:
    """Compute unexecuted/modified prerequisite cells for targets via AST analysis.

    Returns (deps, plan) where `deps` is sorted ascending and `plan = deps + targets`.
    """
    if not targets or not all_cells:
        return [], list(targets)

    defs_map: dict[int, set[str]] = {}
    uses_map: dict[int, set[str]] = {}
    mutates_map: dict[int, set[str]] = {}
    star_map: dict[int, bool] = {}

    for num, code in all_cells.items():
        d, u, m, star = analyze_cell_ast(code)
        defs_map[num] = d
        uses_map[num] = u
        mutates_map[num] = m
        star_map[num] = star

    target_set = set(targets)
    prereqs: set[int] = set()
    direct_deps: dict[int, set[int]] = {}
    worklist: list[int] = list(targets)
    visited: set[int] = set()

    while worklist:
        cur = worklist.pop()
        if cur in visited:
            continue
        visited.add(cur)
        deps_of_cur = direct_deps.setdefault(cur, set())

        for sym in uses_map.get(cur, ()):
            defining = [j for j in all_cells if j < cur and sym in defs_map.get(j, ())]
            if defining:
                d = max(defining)
                deps_of_cur.add(d)
                if d not in prereqs and d not in target_set:
                    prereqs.add(d)
                    worklist.append(d)
                for m in all_cells:
                    if d < m < cur and sym in mutates_map.get(m, ()):
                        deps_of_cur.add(m)
                        direct_deps.setdefault(m, set()).add(d)
                        if m not in prereqs and m not in target_set:
                            prereqs.add(m)
                            worklist.append(m)
            else:
                for j in all_cells:
                    if j < cur and star_map.get(j, False):
                        deps_of_cur.add(j)
                        if j not in prereqs and j not in target_set:
                            prereqs.add(j)
                            worklist.append(j)

    dirty: set[int] = set()
    for p in sorted(prereqs):
        if executed_hashes.get(p) != _code_hash(all_cells.get(p, "")) or any(
            u in dirty for u in direct_deps.get(p, ())
        ):
            dirty.add(p)

    needed_deps = sorted(dirty)
    return needed_deps, needed_deps + list(targets)


def _normalize_output(msg_type: str, content: dict[str, t.Any]) -> dict[str, t.Any] | None:
    """Convert an IOPub message into a standard nbformat output dict."""
    if msg_type == "stream":
        return {
            "output_type": "stream",
            "name": content.get("name", "stdout"),
            "text": content.get("text", ""),
        }
    if msg_type == "display_data":
        return {
            "output_type": "display_data",
            "data": content.get("data", {}),
            "metadata": content.get("metadata", {}),
        }
    if msg_type == "execute_result":
        return {
            "output_type": "execute_result",
            "execution_count": content.get("execution_count"),
            "data": content.get("data", {}),
            "metadata": content.get("metadata", {}),
        }
    if msg_type == "error":
        return {
            "output_type": "error",
            "ename": content.get("ename", "Error"),
            "evalue": content.get("evalue", ""),
            "traceback": content.get("traceback", []),
        }
    return None


class NotebookKernelSession:
    """Holds one running kernel + IOPub listener thread for a notebook."""

    def __init__(
        self,
        notebook_path: str,
        kernel_id: str,
        km: PyoKernelManager,
        client: t.Any,
    ) -> None:
        self.notebook_path = notebook_path
        self.kernel_id = kernel_id
        self.km = km
        self.client = client
        self.lock = threading.Lock()
        self.stop_event = threading.Event()
        self.interrupt_event = threading.Event()
        self.restarting_event = threading.Event()
        self.msg_to_cell: dict[str, int] = {}
        self.idle_events: dict[str, threading.Event] = {}
        self.output_msg_id_to_comm: dict[str, str] = {}
        self.output_comm_outputs: dict[str, list[dict[str, t.Any]]] = {}
        self.output_comm_pending_clear: dict[str, bool] = {}
        self.executed_hashes: dict[int, str] = {}
        self.exec_lock = threading.Lock()
        self.batch_lock = threading.Lock()
        self.iopub_thread = threading.Thread(
            target=self._iopub_loop,
            name=f"pyo-iopub-{kernel_id[:8]}",
            daemon=True,
        )
        self.iopub_thread.start()

    def _emit_output_comm_update(self, ocid: str) -> None:
        emit(
            {
                "event": "comm_msg",
                "notebook": self.notebook_path,
                "comm_id": ocid,
                "method": "update",
                "state": {"outputs": list(self.output_comm_outputs.get(ocid, []))},
                "content": None,
            }
        )

    def _iopub_loop(self) -> None:
        while not self.stop_event.is_set() and not _SHUTTING_DOWN.is_set():
            try:
                msg = self.client.get_iopub_msg(timeout=0.2)
            except queue.Empty:
                continue
            except Exception:
                if self.stop_event.is_set() or _SHUTTING_DOWN.is_set():
                    break
                time.sleep(0.05)
                continue

            msg_type = msg.get("msg_type", "")
            content = msg.get("content", {}) or {}
            parent_id = (msg.get("parent_header") or {}).get("msg_id")

            with self.lock:
                cell_num = self.msg_to_cell.get(parent_id) if parent_id else None
                idle_ev = self.idle_events.get(parent_id) if parent_id else None
                ocid = self.output_msg_id_to_comm.get(parent_id) if parent_id else None

            if msg_type == "status":
                state = content.get("execution_state")
                if state == "idle" and idle_ev is not None:
                    idle_ev.set()
                continue

            if msg_type == "clear_output":
                wait = bool(content.get("wait", False))
                if ocid is not None:
                    if wait:
                        self.output_comm_pending_clear[ocid] = True
                    else:
                        self.output_comm_outputs[ocid] = []
                        self.output_comm_pending_clear[ocid] = False
                        self._emit_output_comm_update(ocid)
                    continue
                if cell_num is not None:
                    emit(
                        {
                            "event": "cell_clear_output",
                            "notebook": self.notebook_path,
                            "cell_num": cell_num,
                            "wait": wait,
                        }
                    )
                continue

            if msg_type in ("stream", "display_data", "execute_result", "error"):
                out = _normalize_output(msg_type, content)
                if out is not None and ocid is not None:
                    if self.output_comm_pending_clear.pop(ocid, False):
                        self.output_comm_outputs[ocid] = []
                    outs = self.output_comm_outputs.setdefault(ocid, [])
                    if (
                        out.get("output_type") == "stream"
                        and outs
                        and outs[-1].get("output_type") == "stream"
                        and outs[-1].get("name") == out.get("name")
                        and isinstance(outs[-1].get("text"), str)
                        and isinstance(out.get("text"), str)
                    ):
                        outs[-1]["text"] += out["text"]
                    else:
                        outs.append(out)
                    self._emit_output_comm_update(ocid)
                    continue
                if out is not None and cell_num is not None:
                    emit(
                        {
                            "event": "cell_output",
                            "notebook": self.notebook_path,
                            "cell_num": cell_num,
                            "output": out,
                        }
                    )
                continue

            if msg_type == "comm_open":
                data = content.get("data") or {}
                cid = content.get("comm_id", "")
                state = data.get("state") or {}
                if state.get("_model_name") == "OutputModel" and cid:
                    self.output_comm_outputs[cid] = list(state.get("outputs") or [])
                emit(
                    {
                        "event": "comm_open",
                        "notebook": self.notebook_path,
                        "cell_num": cell_num,
                        "comm_id": cid,
                        "target_name": content.get("target_name", ""),
                        "state": state,
                    }
                )
                continue

            if msg_type == "comm_msg":
                data = content.get("data") or {}
                cid = content.get("comm_id", "")
                state = data.get("state")
                if isinstance(state, dict) and cid:
                    if "msg_id" in state:
                        mid = state.get("msg_id")
                        if isinstance(mid, str) and mid != "":
                            with self.lock:
                                self.output_msg_id_to_comm[mid] = cid
                            self.output_comm_outputs.setdefault(cid, [])
                        else:
                            with self.lock:
                                stale = [
                                    k
                                    for k, v in self.output_msg_id_to_comm.items()
                                    if v == cid
                                ]
                                for k in stale:
                                    self.output_msg_id_to_comm.pop(k, None)
                            if self.output_comm_pending_clear.pop(cid, False):
                                self.output_comm_outputs[cid] = []
                            self._emit_output_comm_update(cid)
                    if "outputs" in state:
                        self.output_comm_outputs[cid] = list(state.get("outputs") or [])
                emit(
                    {
                        "event": "comm_msg",
                        "notebook": self.notebook_path,
                        "cell_num": cell_num,
                        "comm_id": cid,
                        "method": data.get("method", "update"),
                        "state": state,
                        "content": data.get("content"),
                    }
                )
                continue

            if msg_type == "comm_close":
                cid = content.get("comm_id", "")
                with self.lock:
                    stale = [
                        k for k, v in self.output_msg_id_to_comm.items() if v == cid
                    ]
                    for k in stale:
                        self.output_msg_id_to_comm.pop(k, None)
                self.output_comm_outputs.pop(cid, None)
                self.output_comm_pending_clear.pop(cid, None)
                emit(
                    {
                        "event": "comm_close",
                        "notebook": self.notebook_path,
                        "comm_id": cid,
                    }
                )

    def execute_cell(self, req_id: t.Any, cell_num: int, code: str) -> str:
        """Execute code synchronously on this kernel and return final status ('ok'|'error')."""
        with self.exec_lock:
            t0 = time.monotonic()
            idle_ev = threading.Event()
            emit(
                {
                    "id": req_id,
                    "event": "cell_status",
                    "notebook": self.notebook_path,
                    "cell_num": cell_num,
                    "status": "running",
                    "execution_count": None,
                    "elapsed_ms": None,
                }
            )

            msg_id = self.client.execute(code, silent=False, store_history=True)
            with self.lock:
                self.msg_to_cell[msg_id] = cell_num
                self.idle_events[msg_id] = idle_ev

            status = "error"
            execution_count: int | None = None
            reply_error: dict[str, t.Any] | None = None

            deadline = time.monotonic() + 3600.0
            while (
                time.monotonic() < deadline
                and not _SHUTTING_DOWN.is_set()
                and not self.restarting_event.is_set()
                and not self.stop_event.is_set()
            ):
                try:
                    reply = self.client.get_shell_msg(timeout=0.2)
                except queue.Empty:
                    continue
                except Exception as exc:
                    reply_error = {
                        "output_type": "error",
                        "ename": "KernelError",
                        "evalue": str(exc),
                        "traceback": [str(exc)],
                    }
                    break

                if (reply.get("parent_header") or {}).get("msg_id") == msg_id:
                    rc = reply.get("content") or {}
                    rstatus = rc.get("status", "error")
                    status = "ok" if rstatus == "ok" else "error"
                    execution_count = rc.get("execution_count")
                    break

            if not self.restarting_event.is_set() and not self.stop_event.is_set():
                idle_ev.wait(timeout=5.0)
            elapsed_ms = int((time.monotonic() - t0) * 1000)

            with self.lock:
                self.idle_events.pop(msg_id, None)

            if status == "ok":
                self.executed_hashes[cell_num] = _code_hash(code)
            else:
                self.executed_hashes.pop(cell_num, None)

            if reply_error is not None:
                emit(
                    {
                        "event": "cell_output",
                        "notebook": self.notebook_path,
                        "cell_num": cell_num,
                        "output": reply_error,
                    }
                )

            emit(
                {
                    "id": req_id,
                    "event": "cell_status",
                    "notebook": self.notebook_path,
                    "cell_num": cell_num,
                    "status": status,
                    "execution_count": execution_count,
                    "elapsed_ms": elapsed_ms,
                }
            )
            return status

    def send_comm_update(self, comm_id: str, state: dict[str, t.Any]) -> None:
        data = {"method": "update", "state": state, "buffer_paths": []}
        msg = self.client.session.msg(
            "comm_msg", content={"comm_id": comm_id, "data": data}
        )
        self.client.shell_channel.send(msg)

    def send_comm_custom(self, comm_id: str, content: dict[str, t.Any]) -> None:
        data = {"method": "custom", "content": content}
        msg = self.client.session.msg(
            "comm_msg", content={"comm_id": comm_id, "data": data}
        )
        self.client.shell_channel.send(msg)

    def interrupt(self) -> None:
        self.interrupt_event.set()
        self.km.interrupt_kernel()

    def restart(self) -> None:
        self.interrupt_event.set()
        self.restarting_event.set()
        with self.lock:
            for ev in self.idle_events.values():
                ev.set()
        with self.exec_lock:
            try:
                with self.lock:
                    self.msg_to_cell.clear()
                    self.idle_events.clear()
                    self.output_msg_id_to_comm.clear()
                    self.output_comm_outputs.clear()
                    self.output_comm_pending_clear.clear()
                self.executed_hashes.clear()
                self.km.restart_kernel(now=True)
                self.client.wait_for_ready(timeout=30)
            finally:
                self.restarting_event.clear()
                self.interrupt_event.clear()

    def close(self) -> None:
        self.stop_event.set()
        try:
            self.client.stop_channels()
        except Exception:
            pass
        if (
            self.iopub_thread.is_alive()
            and threading.current_thread() is not self.iopub_thread
        ):
            self.iopub_thread.join(timeout=1.5)


PYO_TMP_ROOT = os.path.join(tempfile.gettempdir(), "pyo.nvim")


def _is_pid_alive(pid: int) -> bool:
    if pid <= 1:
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


def reap_stale_sessions(tmp_root: str) -> None:
    """Delete session-<pid>-* dirs whose owning pyo_server PID is dead."""
    if not os.path.isdir(tmp_root):
        return
    self_pid = os.getpid()
    try:
        entries = os.listdir(tmp_root)
    except OSError:
        return
    for name in entries:
        if not name.startswith("session-"):
            continue
        parts = name.split("-", 2)
        if len(parts) < 2:
            continue
        try:
            pid = int(parts[1])
        except ValueError:
            continue
        if pid == self_pid:
            continue
        if not _is_pid_alive(pid):
            shutil.rmtree(os.path.join(tmp_root, name), ignore_errors=True)


class PyoServer:
    """Multi-notebook kernel manager controlled via JSON requests."""

    def __init__(self) -> None:
        os.makedirs(PYO_TMP_ROOT, exist_ok=True)
        reap_stale_sessions(PYO_TMP_ROOT)

        self._session_dir = os.path.join(
            PYO_TMP_ROOT, f"session-{os.getpid()}-{uuid.uuid4().hex[:8]}"
        )
        self._conn_dir = os.path.join(self._session_dir, "kernels")
        self._ephemeral_root = os.path.join(self._session_dir, "venvs")
        os.makedirs(self._conn_dir, exist_ok=True)
        os.makedirs(self._ephemeral_root, exist_ok=True)

        self._repo_venvs: dict[str, str] = {}
        self._venv_lock = threading.Lock()
        self._active_procs: set[subprocess.Popen[str]] = set()
        self._proc_lock = threading.Lock()
        self._shutdown_lock = threading.Lock()
        self._did_shutdown = False

        self.mkm = MultiKernelManager(
            kernel_manager_factory=self._make_km,
            connection_dir=self._conn_dir,
        )
        self.sessions: dict[str, NotebookKernelSession] = {}
        self.session_lock = threading.Lock()
        self._pending_python: str | None = None

    def _make_km(self, **kwargs: t.Any) -> PyoKernelManager:
        km = PyoKernelManager(**kwargs)
        km.pyo_python = self._pending_python
        return km

    def _run_tracked(self, cmd: list[str], timeout: int) -> tuple[int, str, str]:
        popen_kwargs: dict[str, t.Any] = {
            "stdout": subprocess.PIPE,
            "stderr": subprocess.PIPE,
            "text": True,
        }
        if os.name != "nt":
            popen_kwargs["start_new_session"] = True
        proc = subprocess.Popen(cmd, **popen_kwargs)
        with self._proc_lock:
            self._active_procs.add(proc)
        try:
            stdout, stderr = proc.communicate(timeout=timeout)
            return proc.returncode, stdout or "", stderr or ""
        except Exception:
            if os.name != "nt" and hasattr(os, "killpg"):
                try:
                    os.killpg(proc.pid, signal.SIGKILL)
                except Exception:
                    proc.kill()
            else:
                proc.kill()
            proc.wait()
            raise
        finally:
            with self._proc_lock:
                self._active_procs.discard(proc)

    def _ensure_ephemeral_venv(
        self, repo_root: str, req_file: str, norm_nb: str
    ) -> str | None:
        with self._venv_lock:
            cached = self._repo_venvs.get(repo_root)
            if cached and os.path.isfile(cached) and os.access(cached, os.X_OK):
                return cached

            if _SHUTTING_DOWN.is_set():
                return None

            venv_dir = tempfile.mkdtemp(prefix="venv-", dir=self._ephemeral_root)
            emit(
                {
                    "event": "status_info",
                    "notebook": norm_nb,
                    "message": (
                        f"pyo: installing {os.path.basename(req_file)} into "
                        "ephemeral session venv..."
                    ),
                }
            )

            uv_bin = _find_uv()
            venv_py = _venv_python(venv_dir)

            try:
                if uv_bin:
                    rc1, out1, err1 = self._run_tracked(
                        [uv_bin, "venv", "--python", sys.executable, venv_dir],
                        timeout=60,
                    )
                    if rc1 != 0:
                        raise RuntimeError(err1.strip() or out1.strip())
                    rc2, out2, err2 = self._run_tracked(
                        [
                            uv_bin,
                            "pip",
                            "install",
                            "--python",
                            venv_py,
                            "ipykernel",
                            "-r",
                            req_file,
                        ],
                        timeout=600,
                    )
                    if rc2 != 0:
                        raise RuntimeError(err2.strip() or out2.strip())
                else:
                    rc1, out1, err1 = self._run_tracked(
                        [sys.executable, "-m", "venv", venv_dir],
                        timeout=60,
                    )
                    if rc1 != 0:
                        raise RuntimeError(err1.strip() or out1.strip())
                    rc2, out2, err2 = self._run_tracked(
                        [venv_py, "-m", "pip", "install", "ipykernel", "-r", req_file],
                        timeout=600,
                    )
                    if rc2 != 0:
                        raise RuntimeError(err2.strip() or out2.strip())

                if _SHUTTING_DOWN.is_set():
                    shutil.rmtree(venv_dir, ignore_errors=True)
                    return None

                self._repo_venvs[repo_root] = venv_py
                emit(
                    {
                        "event": "ephemeral_venv_ready",
                        "notebook": norm_nb,
                        "repo_root": repo_root,
                        "venv_dir": venv_dir,
                        "python": venv_py,
                    }
                )
                return venv_py
            except Exception as exc:
                if not _SHUTTING_DOWN.is_set():
                    lines = [l for l in str(exc).splitlines() if l.strip()]
                    snippet = "; ".join(lines[-3:])[:240]
                    emit(
                        {
                            "event": "server_warn",
                            "notebook": norm_nb,
                            "message": (
                                f"pyo: failed installing requirements.txt ({snippet}); "
                                "falling back to default kernel"
                            ),
                        }
                    )
                shutil.rmtree(venv_dir, ignore_errors=True)
                return None

    def ensure_session(
        self, notebook_path: str, kernelspec: str | None = None
    ) -> NotebookKernelSession:
        norm = os.path.abspath(notebook_path)
        with self.session_lock:
            existing = self.sessions.get(norm)
            if existing is not None and existing.km.is_alive():
                return existing
            if existing is not None:
                existing.close()
                self.sessions.pop(norm, None)

        repo_root = find_repo_root(norm)
        req_file = os.path.join(repo_root, "requirements.txt")
        spec_name: str | None = None
        py_override: str | None = None
        desc: str = ""

        if os.path.isfile(req_file):
            eph_py = self._ensure_ephemeral_venv(repo_root, req_file, norm)
            if eph_py:
                py_override = eph_py
                desc = f"ephemeral:{os.path.basename(repo_root) or 'repo'}"

        if not py_override and not spec_name:
            spec_name, py_override, desc = resolve_kernel_python(norm, kernelspec)

        nb_dir = os.path.dirname(norm) or os.getcwd()
        env = build_kernel_env(norm, repo_root)

        with self.session_lock:
            existing = self.sessions.get(norm)
            if existing is not None and existing.km.is_alive():
                return existing

            self._pending_python = py_override
            try:
                if spec_name:
                    kid = self.mkm.start_kernel(
                        kernel_name=spec_name, cwd=nb_dir, env=env
                    )
                else:
                    kid = self.mkm.start_kernel(cwd=nb_dir, env=env)
            finally:
                self._pending_python = None

            km = self.mkm.get_kernel(kid)
            client = km.client()
            client.start_channels()
            client.wait_for_ready(timeout=30)

            sess = NotebookKernelSession(norm, kid, km, client)
            self.sessions[norm] = sess
            emit(
                {
                    "event": "kernel_started",
                    "notebook": norm,
                    "python": desc,
                    "repo_root": repo_root,
                }
            )
            return sess

    def get_session(self, notebook_path: str) -> NotebookKernelSession | None:
        norm = os.path.abspath(notebook_path)
        with self.session_lock:
            return self.sessions.get(norm)

    def restart_session(
        self, notebook_path: str, kernelspec: str | None = None
    ) -> NotebookKernelSession:
        norm = os.path.abspath(notebook_path)
        sess = self.get_session(norm)
        if sess is not None and sess.km.is_alive():
            sess.interrupt_event.set()
            sess.restarting_event.set()
            with sess.lock:
                for ev in sess.idle_events.values():
                    ev.set()
            with sess.exec_lock:
                sess.close()
                sess.km.restart_kernel(now=True)
                client = sess.km.client()
                client.start_channels()
                client.wait_for_ready(timeout=30)
                new_sess = NotebookKernelSession(norm, sess.kernel_id, sess.km, client)
                with self.session_lock:
                    self.sessions[norm] = new_sess
                return new_sess
        with self.session_lock:
            stale = self.sessions.pop(norm, None)
            if stale is not None:
                stale.close()
        return self.ensure_session(norm, kernelspec)

    def shutdown_all(self) -> None:
        with self._shutdown_lock:
            if self._did_shutdown:
                return
            self._did_shutdown = True
            _SHUTTING_DOWN.set()

            with self._proc_lock:
                procs = list(self._active_procs)
            for proc in procs:
                try:
                    if os.name != "nt" and hasattr(os, "killpg"):
                        os.killpg(proc.pid, signal.SIGTERM)
                    else:
                        proc.terminate()
                except Exception:
                    pass
            if procs:
                deadline = time.monotonic() + 0.3
                for proc in procs:
                    rem = max(0.0, deadline - time.monotonic())
                    try:
                        proc.wait(timeout=rem)
                    except Exception:
                        try:
                            if os.name != "nt" and hasattr(os, "killpg"):
                                os.killpg(proc.pid, signal.SIGKILL)
                            else:
                                proc.kill()
                        except Exception:
                            proc.kill()

            with self.session_lock:
                for sess in list(self.sessions.values()):
                    sess.close()
                self.sessions.clear()
            try:
                self.mkm.shutdown_all(now=True)
            except Exception:
                pass
            self._repo_venvs.clear()
            shutil.rmtree(self._session_dir, ignore_errors=True)


_SERVER: PyoServer | None = None


def _cleanup() -> None:
    if _SERVER is not None:
        _SERVER.shutdown_all()


def main() -> int:
    global _SERVER
    _SERVER = PyoServer()
    atexit.register(_cleanup)

    def _on_sig(_signum: int, _frame: t.Any) -> None:
        _cleanup()
        os._exit(0)

    signal.signal(signal.SIGTERM, _on_sig)
    signal.signal(signal.SIGINT, _on_sig)
    if hasattr(signal, "SIGHUP"):
        signal.signal(signal.SIGHUP, _on_sig)

    initial_ppid = os.getppid()

    def _watch_parent() -> None:
        while not _SHUTTING_DOWN.is_set():
            time.sleep(0.5)
            if _SHUTTING_DOWN.is_set():
                return
            cur_ppid = os.getppid()
            if cur_ppid != initial_ppid or not _is_pid_alive(initial_ppid):
                _cleanup()
                os._exit(0)

    threading.Thread(
        target=_watch_parent, name="pyo-ppid-watchdog", daemon=True
    ).start()

    emit(
        {
            "event": "ready",
            "pid": os.getpid(),
            "session_dir": _SERVER._session_dir,
        }
    )

    while not _SHUTTING_DOWN.is_set():
        line = sys.stdin.readline()
        if not line:
            break
        line = line.strip()
        if not line:
            continue

        try:
            req = json.loads(line)
        except json.JSONDecodeError as exc:
            emit({"event": "server_error", "error": f"Invalid JSON: {exc}"})
            continue

        req_id = req.get("id")
        cmd = req.get("cmd")

        if cmd == "ping":
            emit({"id": req_id, "event": "pong"})
        elif cmd == "shutdown":
            _SERVER.shutdown_all()
            emit({"id": req_id, "event": "shutdown_ok"})
            return 0
        elif cmd == "execute":
            notebook = req.get("notebook", "")
            cell_num = int(req.get("cell_num", 0))
            code = req.get("code", "")
            kernelspec = req.get("kernelspec")

            def _run(
                nb: str = notebook,
                cn: int = cell_num,
                src: str = code,
                ks: str | None = kernelspec,
                rid: t.Any = req_id,
            ) -> None:
                try:
                    sess = _SERVER.ensure_session(nb, ks)
                    sess.execute_cell(rid, cn, src)
                except Exception as exc:
                    norm_nb = os.path.abspath(nb) if nb else ""
                    emit(
                        {
                            "id": rid,
                            "event": "cell_output",
                            "notebook": norm_nb,
                            "cell_num": cn,
                            "output": {
                                "output_type": "error",
                                "ename": type(exc).__name__,
                                "evalue": str(exc),
                                "traceback": [str(exc)],
                            },
                        }
                    )
                    emit(
                        {
                            "id": rid,
                            "event": "cell_status",
                            "notebook": norm_nb,
                            "cell_num": cn,
                            "status": "error",
                            "execution_count": None,
                            "elapsed_ms": 0,
                        }
                    )

            threading.Thread(target=_run, daemon=True).start()
        elif cmd == "execute_batch":
            notebook = req.get("notebook", "")
            targets = [int(x) for x in (req.get("targets") or [])]
            raw_all = req.get("all_cells") or {}
            all_cells = {int(k): str(v) for k, v in raw_all.items()}
            resolve_deps = bool(req.get("resolve_deps", True))
            stop_on_error = bool(req.get("stop_on_error", True))
            kernelspec = req.get("kernelspec")

            def _run_batch(
                nb: str = notebook,
                tgts: list[int] = targets,
                cells_map: dict[int, str] = all_cells,
                do_deps: bool = resolve_deps,
                stop_err: bool = stop_on_error,
                ks: str | None = kernelspec,
                rid: t.Any = req_id,
            ) -> None:
                norm_nb = os.path.abspath(nb) if nb else ""
                plan = list(tgts)
                all_ok = True
                try:
                    sess = _SERVER.ensure_session(nb, ks)
                    with sess.batch_lock:
                        sess.interrupt_event.clear()
                        if do_deps:
                            deps, plan = resolve_execution_plan(
                                cells_map, tgts, sess.executed_hashes
                            )
                            if deps:
                                emit(
                                    {
                                        "id": rid,
                                        "event": "deps_resolved",
                                        "notebook": norm_nb,
                                        "targets": tgts,
                                        "deps": deps,
                                        "plan": plan,
                                    }
                                )
                        for cn in plan:
                            if (
                                sess.interrupt_event.is_set()
                                or sess.restarting_event.is_set()
                            ):
                                all_ok = False
                                break
                            code = cells_map.get(cn, "")
                            st = sess.execute_cell(rid, cn, code)
                            if (
                                sess.interrupt_event.is_set()
                                or sess.restarting_event.is_set()
                            ):
                                all_ok = False
                                break
                            if st != "ok":
                                all_ok = False
                                if stop_err:
                                    break
                except Exception as exc:
                    all_ok = False
                    first_cn = plan[0] if plan else 0
                    emit(
                        {
                            "id": rid,
                            "event": "cell_output",
                            "notebook": norm_nb,
                            "cell_num": first_cn,
                            "output": {
                                "output_type": "error",
                                "ename": type(exc).__name__,
                                "evalue": str(exc),
                                "traceback": [str(exc)],
                            },
                        }
                    )
                    emit(
                        {
                            "id": rid,
                            "event": "cell_status",
                            "notebook": norm_nb,
                            "cell_num": first_cn,
                            "status": "error",
                            "execution_count": None,
                            "elapsed_ms": 0,
                        }
                    )
                emit(
                    {
                        "id": rid,
                        "event": "batch_done",
                        "notebook": norm_nb,
                        "plan": plan,
                        "ok": all_ok,
                    }
                )

            threading.Thread(target=_run_batch, daemon=True).start()
        elif cmd == "interrupt":
            nb = req.get("notebook", "")

            def _do_interrupt(
                notebook_path: str = nb, rid: t.Any = req_id
            ) -> None:
                norm_nb = os.path.abspath(notebook_path) if notebook_path else ""
                sess = _SERVER.get_session(notebook_path)
                if sess is None or not sess.km.is_alive():
                    emit(
                        {
                            "id": rid,
                            "event": "status_info",
                            "notebook": norm_nb,
                            "message": "pyo: no active kernel to interrupt",
                        }
                    )
                    return
                try:
                    sess.interrupt()
                    emit(
                        {
                            "id": rid,
                            "event": "kernel_interrupted",
                            "notebook": norm_nb,
                            "ok": True,
                        }
                    )
                except Exception as exc:
                    emit(
                        {
                            "id": rid,
                            "event": "server_error",
                            "notebook": norm_nb,
                            "error": str(exc),
                        }
                    )

            threading.Thread(target=_do_interrupt, daemon=True).start()
        elif cmd == "restart":
            nb = req.get("notebook", "")
            ks = req.get("kernelspec")

            def _do_restart(
                notebook_path: str = nb,
                kernelspec: str | None = ks,
                rid: t.Any = req_id,
            ) -> None:
                norm_nb = os.path.abspath(notebook_path) if notebook_path else ""
                try:
                    _SERVER.restart_session(notebook_path, kernelspec)
                    emit(
                        {
                            "id": rid,
                            "event": "kernel_restarted",
                            "notebook": norm_nb,
                            "ok": True,
                        }
                    )
                except Exception as exc:
                    emit(
                        {
                            "id": rid,
                            "event": "server_error",
                            "notebook": norm_nb,
                            "error": str(exc),
                        }
                    )

            threading.Thread(target=_do_restart, daemon=True).start()
        elif cmd == "comm_update":
            sess = _SERVER.get_session(req.get("notebook", ""))
            if sess is not None:
                try:
                    sess.send_comm_update(
                        req.get("comm_id", ""), req.get("state") or {}
                    )
                except Exception as exc:
                    emit({"event": "server_error", "error": str(exc)})
        elif cmd == "comm_custom":
            sess = _SERVER.get_session(req.get("notebook", ""))
            if sess is not None:
                try:
                    sess.send_comm_custom(
                        req.get("comm_id", ""), req.get("content") or {}
                    )
                except Exception as exc:
                    emit({"event": "server_error", "error": str(exc)})
        else:
            emit(
                {
                    "id": req_id,
                    "event": "server_error",
                    "error": f"Unknown command: {cmd}",
                }
            )

    _SERVER.shutdown_all()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
