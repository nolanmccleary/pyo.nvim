#!/usr/bin/env python3
"""Session-bound Jupyter kernel server daemon for pyo.nvim.

Speaks newline-delimited JSON (NDJSON) over stdin/stdout so its lifetime is
bound 1:1 to the parent Neovim process. Manages one Jupyter kernel per .ipynb
file path via jupyter_client.MultiKernelManager, with:
  - automatic repo-root (+ src/) PYTHONPATH injection
  - hermetically sealed ephemeral per-session virtualenvs
  - configurable repo requirements file (default: pyoreqs.txt) & live :Jinstall
  - Python AST dependency analysis across cells
"""

from __future__ import annotations

import ast
import atexit
import builtins
from collections import OrderedDict
from collections.abc import Callable, Iterator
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
import warnings

from jupyter_client import KernelManager, MultiKernelManager

_PYO_PY_DIR = os.path.dirname(os.path.abspath(__file__))
if _PYO_PY_DIR not in sys.path:
    sys.path.insert(0, _PYO_PY_DIR)

from _pyo_ipc import (  # noqa: E402, F401
    _json_sanitize,
    emit,
    install_exit_signals,
    is_pid_alive as _is_pid_alive,
    iter_ndjson_stdin,
    start_ppid_watchdog,
)


_SHUTTING_DOWN = threading.Event()
_BUILTIN_NAMES = frozenset(dir(builtins)) | {"__name__", "__doc__", "__package__"}
_MUTATING_METHODS = frozenset({
    "append", "extend", "insert", "pop", "remove", "clear", "sort",
    "reverse", "update", "setdefault", "add", "discard", "popitem",
})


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
    abs_p = os.path.abspath(notebook_path)
    nb_dir = abs_p if os.path.isdir(abs_p) else (os.path.dirname(abs_p) or os.getcwd())
    cur = nb_dir
    pkg_root: str | None = None

    for _ in range(64):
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
    ])
    if os.name != "nt":
        candidates.extend([
            os.path.join("/opt/homebrew/bin", exe_name),
            os.path.join("/usr/local/bin", exe_name),
        ])
    for cand in candidates:
        if cand and os.path.isfile(cand) and os.access(cand, os.X_OK):
            return cand
    return None


_IMPORT_TO_PYPI: dict[str, str] = {
    "PIL": "Pillow",
    "cv2": "opencv-python",
    "sklearn": "scikit-learn",
    "skimage": "scikit-image",
    "yaml": "PyYAML",
    "bs4": "beautifulsoup4",
    "Crypto": "pycryptodome",
    "dateutil": "python-dateutil",
    "dotenv": "python-dotenv",
    "wx": "wxPython",
    "fitz": "PyMuPDF",
    "serial": "pyserial",
    "usb": "pyusb",
    "gi": "PyGObject",
    "Bio": "biopython",
    "magic": "python-magic",
    "docx": "python-docx",
    "pptx": "python-pptx",
    "attr": "attrs",
    "pkg_resources": "setuptools",
    "IPython": "ipython",
    "grpc": "grpcio",
    "jwt": "PyJWT",
    "OpenSSL": "pyOpenSSL",
    "nacl": "PyNaCl",
    "mpl_toolkits": "matplotlib",
}
_MISSING_MOD_RE = re.compile(r"No module named ['\"]([^'\"]+)['\"]")
_VALID_PKG_NAME_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_-]*$")


def _extract_missing_module(ename: str, evalue: str) -> str | None:
    """Extract top-level missing module name from ModuleNotFoundError / ImportError."""
    if ename != "ModuleNotFoundError" and not (
        ename == "ImportError" and "No module named" in (evalue or "")
    ):
        return None
    m = _MISSING_MOD_RE.search(evalue or "")
    if not m:
        return None
    top = m.group(1).split(".", 1)[0].strip()
    if not _VALID_PKG_NAME_RE.match(top):
        return None
    return top


def _resolve_pypi_package(top_mod: str) -> str:
    """Map an importable Python top-level module name to its PyPI distribution name."""
    return _IMPORT_TO_PYPI.get(top_mod, top_mod)


def _is_valid_venv(venv_dir: str, venv_py: str) -> bool:
    """Return True if venv_dir and venv_py exist and can import ipykernel."""
    if not venv_dir or not venv_py:
        return False
    if not (os.path.isdir(venv_dir) and os.path.isfile(venv_py) and os.access(venv_py, os.X_OK)):
        return False
    try:
        res = subprocess.run(
            [venv_py, "-c", "import ipykernel"],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=5,
            check=False,
        )
        return res.returncode == 0
    except (OSError, subprocess.SubprocessError):
        return False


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
        self._func_uses: set[str] = set()
        self.mutates: set[str] = set()
        self.has_star_import: bool = False
        # Each entry is (scope_kind, bound_names) where scope_kind is "module"|"func"|"class"|"comp"
        self._scopes: list[tuple[str, set[str]]] = [("module", set())]
        self._global_scopes: list[set[str]] = [set()]

    def _push_scope(self, kind: str, names: set[str] | None = None) -> None:
        self._scopes.append((kind, set() if names is None else names))
        self._global_scopes.append(set())

    def _pop_scope(self) -> None:
        self._global_scopes.pop()
        self._scopes.pop()

    def _is_bound(self, name: str) -> bool:
        if name in _BUILTIN_NAMES:
            return True
        for idx in range(len(self._scopes) - 1, -1, -1):
            skind, scope = self._scopes[idx]
            # Methods/comprehensions nested inside a class do not close over class body bindings (LEGB)
            if skind == "class" and idx != len(self._scopes) - 1:
                continue
            if name in scope:
                return True
        return False

    def _bind(self, name: str) -> None:
        if len(self._scopes) == 1:
            self.defs.add(name)
        elif name in self._global_scopes[-1]:
            self.mutates.add(name)
        self._scopes[-1][1].add(name)

    def _bind_non_comp(self, name: str) -> None:
        first_non_comp: tuple[int, set[str]] | None = None
        for idx in range(len(self._scopes) - 1, -1, -1):
            skind, scope = self._scopes[idx]
            if skind == "comp":
                continue
            if first_non_comp is None:
                first_non_comp = (idx, scope)
            if name in self._global_scopes[idx]:
                (self.defs if idx == 0 else self.mutates).add(name)
                scope.add(name)
                return
        idx, scope = first_non_comp or (0, self._scopes[0][1])
        if idx == 0:
            self.defs.add(name)
        scope.add(name)

    def _use(self, name: str) -> None:
        if not self._is_bound(name):
            (self._func_uses if any(sk == "func" for sk, _ in self._scopes) else self.uses).add(name)

    def _visit_member_mutation(self, target: ast.AST) -> None:
        self.visit(target)
        if len(self._scopes) == 1:
            rn = _root_name(target)
            if rn and not self._is_bound(rn):
                self.mutates.add(rn)

    def _visit_target(self, target: ast.AST) -> None:
        if isinstance(target, (ast.Attribute, ast.Subscript)):
            self._visit_member_mutation(target)
        elif isinstance(target, ast.Starred):
            self._visit_target(target.value)
        elif isinstance(target, (ast.Tuple, ast.List)):
            for child in target.elts:
                self._visit_target(child)
        elif isinstance(target, ast.Name):
            self._bind(target.id)

    def _visit_del_target(self, target: ast.AST) -> None:
        if isinstance(target, (ast.Attribute, ast.Subscript)):
            self._visit_member_mutation(target)
        elif isinstance(target, (ast.Tuple, ast.List, ast.Starred)):
            for child in ast.iter_child_nodes(target):
                self._visit_del_target(child)
        elif isinstance(target, ast.Name):
            self._use(target.id)
            if len(self._scopes) == 1 and target.id not in self.defs:
                self.mutates.add(target.id)

    def visit_Import(self, node: ast.Import) -> None:
        for alias in node.names:
            self._bind(alias.asname or alias.name.split(".")[0])

    def visit_ImportFrom(self, node: ast.ImportFrom) -> None:
        for alias in node.names:
            if alias.name == "*":
                if len(self._scopes) == 1:
                    self.has_star_import = True
            else:
                self._bind(alias.asname or alias.name)

    def visit_Global(self, node: ast.Global) -> None:
        self._global_scopes[-1].update(node.names)

    def _visit_defaults(self, args: ast.arguments) -> None:
        for d in args.defaults:
            self.visit(d)
        for d in args.kw_defaults:
            if d is not None:
                self.visit(d)

    def _visit_type_params(self, node: ast.AST) -> set[str]:
        tp_names: set[str] = set()
        for tp in getattr(node, "type_params", ()):
            if hasattr(tp, "name"):
                tp_names.add(tp.name)
            for bound_attr in ("bound", "default_value"):
                bval = getattr(tp, bound_attr, None)
                if bval is not None:
                    self._push_scope("comp", tp_names)
                    self.visit(bval)
                    self._pop_scope()
        return tp_names

    def _collect_arg_names(self, args: ast.arguments, *, visit_annotations: bool = False) -> set[str]:
        local: set[str] = set()
        all_args = [*args.posonlyargs, *args.args, *args.kwonlyargs]
        if args.vararg is not None:
            all_args.append(args.vararg)
        if args.kwarg is not None:
            all_args.append(args.kwarg)
        for arg in all_args:
            local.add(arg.arg)
            if visit_annotations and arg.annotation is not None:
                self.visit(arg.annotation)
        return local

    def visit_FunctionDef(self, node: ast.FunctionDef) -> None:
        for dec in node.decorator_list:
            self.visit(dec)
        self._visit_defaults(node.args)
        tp_names = self._visit_type_params(node)
        if tp_names:
            self._push_scope("comp", tp_names)
        if node.returns is not None:
            self.visit(node.returns)
        local = self._collect_arg_names(node.args, visit_annotations=True)
        if tp_names:
            self._pop_scope()
            local |= tp_names
        self._bind(node.name)
        self._push_scope("func", local)
        for stmt in node.body:
            self.visit(stmt)
        self._pop_scope()

    visit_AsyncFunctionDef = visit_FunctionDef

    def visit_ClassDef(self, node: ast.ClassDef) -> None:
        for dec in node.decorator_list:
            self.visit(dec)
        tp_names = self._visit_type_params(node)
        if tp_names:
            self._push_scope("comp", tp_names)
        for base in node.bases:
            self.visit(base)
        for kw in node.keywords:
            self.visit(kw.value)
        if tp_names:
            self._pop_scope()
        self._bind(node.name)
        self._push_scope("class", set(tp_names))
        for stmt in node.body:
            self.visit(stmt)
        self._pop_scope()

    def visit_Lambda(self, node: ast.Lambda) -> None:
        self._visit_defaults(node.args)
        local = self._collect_arg_names(node.args)
        self._push_scope("func", local)
        self.visit(node.body)
        self._pop_scope()

    def _visit_comprehension(self, elt_nodes: list[ast.AST], generators: list[ast.comprehension]) -> None:
        if generators:
            self.visit(generators[0].iter)
        self._push_scope("comp")
        for idx, gen in enumerate(generators):
            if idx > 0:
                self.visit(gen.iter)
            self._visit_target(gen.target)
            for cond in gen.ifs:
                self.visit(cond)
        for elt in elt_nodes:
            self.visit(elt)
        self._pop_scope()

    def visit_ListComp(self, node: ast.ListComp) -> None:
        self._visit_comprehension([node.elt], node.generators)

    visit_SetComp = visit_GeneratorExp = visit_ListComp

    def visit_DictComp(self, node: ast.DictComp) -> None:
        self._visit_comprehension([node.key, node.value], node.generators)

    def visit_Assign(self, node: ast.Assign) -> None:
        self.visit(node.value)
        for target in node.targets:
            self._visit_target(target)

    def visit_AnnAssign(self, node: ast.AnnAssign) -> None:
        if node.value is not None:
            self.visit(node.value)
        if node.annotation is not None:
            self.visit(node.annotation)
        if node.value is not None:
            self._visit_target(node.target)
        elif isinstance(node.target, (ast.Attribute, ast.Subscript)):
            self.visit(node.target)

    def visit_AugAssign(self, node: ast.AugAssign) -> None:
        self.visit(node.value)
        rn = _root_name(node.target)
        if rn:
            self._use(rn)
            if (len(self._scopes) == 1 and not self._is_bound(rn)) or (
                len(self._scopes) > 1 and rn in self._global_scopes[-1]
            ):
                self.mutates.add(rn)
        if isinstance(node.target, (ast.Attribute, ast.Subscript)):
            self.visit(node.target)

    def visit_Delete(self, node: ast.Delete) -> None:
        for target in node.targets:
            self._visit_del_target(target)

    def visit_NamedExpr(self, node: ast.NamedExpr) -> None:
        self.visit(node.value)
        if isinstance(node.target, ast.Name):
            self._bind_non_comp(node.target.id)

    def visit_MatchAs(self, node: ast.MatchAs) -> None:
        self.generic_visit(node)
        if node.name:
            self._bind(node.name)

    def visit_MatchStar(self, node: ast.MatchStar) -> None:
        if node.name:
            self._bind(node.name)

    def visit_MatchMapping(self, node: ast.MatchMapping) -> None:
        self.generic_visit(node)
        if node.rest:
            self._bind(node.rest)

    def visit_TypeAlias(self, node: t.Any) -> None:
        if isinstance(getattr(node, "name", None), ast.Name):
            self._bind(node.name.id)
        tp_names = self._visit_type_params(node)
        if tp_names:
            self._push_scope("comp", tp_names)
        self.visit(node.value)
        if tp_names:
            self._pop_scope()

    def visit_For(self, node: ast.For) -> None:
        self.visit(node.iter)
        self._visit_target(node.target)
        for stmt in (*node.body, *node.orelse):
            self.visit(stmt)

    visit_AsyncFor = visit_For

    def visit_With(self, node: ast.With) -> None:
        for item in node.items:
            self.visit(item.context_expr)
            if item.optional_vars is not None:
                self._visit_target(item.optional_vars)
        for stmt in node.body:
            self.visit(stmt)

    visit_AsyncWith = visit_With

    def visit_ExceptHandler(self, node: ast.ExceptHandler) -> None:
        if node.type is not None:
            self.visit(node.type)
        # In Python 3, `except E as e:` deletes `e` on exit, so unbind after the body
        name = node.name
        bound_scope = self._scopes[-1][1]
        added = bool(name and name not in bound_scope)
        if added and name:
            bound_scope.add(name)
        try:
            for stmt in node.body:
                self.visit(stmt)
        finally:
            if added and name:
                bound_scope.discard(name)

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


class _CellInfo(t.NamedTuple):
    defs: set[str]
    uses: set[str]
    mutates: set[str]
    has_star_import: bool


def analyze_cell_ast(code: str) -> _CellInfo:
    """Return (defs, uses, mutates, has_star_import) for a Python cell."""
    try:
        with warnings.catch_warnings():
            warnings.simplefilter("ignore", SyntaxWarning)
            try:
                tree = ast.parse(code)
            except (SyntaxError, ValueError, RecursionError):
                tree = ast.parse(sanitize_cell_for_ast(code))
        analyzer = _CellAnalyzer()
        analyzer.visit(tree)
    except (SyntaxError, ValueError, RecursionError):
        return _CellInfo(set(), set(), set(), False)
    return _CellInfo(
        analyzer.defs,
        analyzer.uses | (analyzer._func_uses - analyzer.defs),
        analyzer.mutates,
        analyzer.has_star_import,
    )


def _code_hash(code: str) -> str:
    return hashlib.sha256(code.encode("utf-8", errors="replace")).hexdigest()


def resolve_execution_plan(
    all_cells: dict[int, str],
    targets: list[int],
    executed_hashes: dict[int, str],
    cell_exec_seq: dict[int, int] | None = None,
) -> tuple[list[int], list[int]]:
    """Compute unexecuted/modified prerequisite cells for targets via AST analysis.

    Returns (deps, plan) where `deps` is sorted ascending and `plan = deps + targets`.
    """
    if not targets or not all_cells:
        return [], list(targets)

    max_target = max(targets)
    ast_info: dict[int, _CellInfo] = {
        num: analyze_cell_ast(code)
        for num, code in all_cells.items()
        if num <= max_target
    }
    def_cells: dict[str, list[int]] = {}
    mut_cells: dict[str, list[int]] = {}
    star_cells: list[int] = []
    for num in sorted(ast_info):
        info = ast_info[num]
        for sym in info.defs:
            def_cells.setdefault(sym, []).append(num)
        for sym in info.mutates:
            mut_cells.setdefault(sym, []).append(num)
        if info.has_star_import:
            star_cells.append(num)

    target_set = set(targets)
    prereqs: set[int] = set()
    direct_deps: dict[int, set[int]] = {}
    mutator_owners: dict[int, set[int]] = {}
    worklist: list[int] = list(targets)
    visited: set[int] = set()

    def _add_prereq(deps_of_cur: set[int], dep: int) -> None:
        deps_of_cur.add(dep)
        if dep not in prereqs and dep not in target_set:
            prereqs.add(dep)
            worklist.append(dep)

    def _record_mutators(deps_of_cur: set[int], cur: int, owner: int, sym_name: str) -> None:
        for m in mut_cells.get(sym_name, ()):
            if owner < m <= cur:
                if m < cur:
                    _add_prereq(deps_of_cur, m)
                    direct_deps.setdefault(m, set()).add(owner)
                mutator_owners.setdefault(m, set()).add(owner)

    while worklist:
        cur = worklist.pop()
        if cur in visited:
            continue
        visited.add(cur)
        deps_of_cur = direct_deps.setdefault(cur, set())
        info_cur = ast_info.get(cur)
        for sym in info_cur.uses if info_cur is not None else ():
            d = max((j for j in def_cells.get(sym, ()) if j < cur), default=None)
            if d is not None:
                _add_prereq(deps_of_cur, d)
                _record_mutators(deps_of_cur, cur, d, sym)
                for j in star_cells:
                    if d < j < cur:
                        _add_prereq(deps_of_cur, j)
            else:
                for j in star_cells:
                    if j < cur:
                        _add_prereq(deps_of_cur, j)
                        _record_mutators(deps_of_cur, cur, j, sym)

    dirty: set[int] = {
        p
        for p in (prereqs | target_set)
        if executed_hashes.get(p) != _code_hash(all_cells.get(p, ""))
    }

    changed = True
    while changed:
        changed = False
        for m in list(dirty):
            for d in mutator_owners.get(m, ()):
                if d in prereqs and d not in dirty:
                    dirty.add(d)
                    changed = True
        for p in prereqs:
            if p in dirty:
                continue
            deps = direct_deps.get(p, ())
            if any(u in dirty for u in deps) or (
                cell_exec_seq is not None
                and any(cell_exec_seq.get(u, 0) > cell_exec_seq.get(p, 0) for u in deps)
            ):
                dirty.add(p)
                changed = True

    needed_deps = sorted(dirty - target_set)
    is_ascending = len(target_set) == len(targets) and all(
        targets[i] <= targets[i + 1] for i in range(len(targets) - 1)
    )
    plan = sorted(set(needed_deps) | target_set) if is_ascending else needed_deps + list(targets)
    return needed_deps, plan


def _normalize_output(msg_type: str, content: dict[str, t.Any]) -> dict[str, t.Any] | None:
    """Convert an IOPub message into a standard nbformat output dict."""
    if msg_type == "stream":
        return {"output_type": "stream", "name": content.get("name", "stdout"), "text": content.get("text", "")}
    if msg_type == "display_data":
        return {"output_type": "display_data", "data": content.get("data", {}), "metadata": content.get("metadata", {})}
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
        repo_root: str = "",
        shutdown_event: threading.Event | None = None,
    ) -> None:
        self.notebook_path = notebook_path
        self.repo_root = repo_root
        self.kernel_id = kernel_id
        self.km = km
        self.client = client
        self._shutdown_event = shutdown_event
        self.lock = threading.Lock()
        self.shell_lock = threading.Lock()
        self.stop_event = threading.Event()
        self.interrupt_event = threading.Event()
        self.restarting_event = threading.Event()
        self._needs_cache_invalidation = threading.Event()
        self.msg_to_cell: dict[str, int] = {}
        self.idle_events: dict[str, threading.Event] = {}
        self._pending_stdin: dict[str, tuple[threading.Event, list[str]]] = {}
        self.msg_last_error: dict[str, tuple[str, str]] = {}
        self.last_cell_error: tuple[str, str] | None = None
        self.output_msg_id_to_comm: dict[str, str] = {}
        self.output_comm_outputs: dict[str, list[dict[str, t.Any]]] = {}
        self.output_comm_pending_clear: dict[str, bool] = {}
        self.output_comm_capturing: set[str] = set()
        self.output_comm_dirty: dict[str, bool] = {}
        self._comm_busy: bool = False
        self._active_comm_msg_id: str | None = None
        self._active_comm_ts: float = 0.0
        self._pending_comm_updates: OrderedDict[str, dict[str, t.Any]] = OrderedDict()
        self.executed_hashes: dict[int, str] = {}
        self.exec_seq_counter: int = 0
        self.cell_exec_seq: dict[int, int] = {}
        self.last_all_cells: dict[int, str] = {}
        self.exec_lock = threading.Lock()
        self.batch_lock = threading.RLock()
        self.iopub_thread = threading.Thread(
            target=self._iopub_loop,
            name=f"pyo-iopub-{kernel_id[:8]}",
            daemon=True,
        )
        self.iopub_thread.start()

    def _inactive(self, *, check_global: bool = False) -> bool:
        shut = check_global and (
            _SHUTTING_DOWN.is_set()
            or (self._shutdown_event is not None and self._shutdown_event.is_set())
        )
        return self.stop_event.is_set() or self.restarting_event.is_set() or shut

    def provide_input(self, input_id: str, value: str) -> bool:
        """Supply user input to an awaiting kernel input_request."""
        with self.lock:
            entry = self._pending_stdin.get(input_id)
            if entry is None and not input_id and len(self._pending_stdin) == 1:
                entry = next(iter(self._pending_stdin.values()))
            if entry is None:
                return False
            ev, vals = entry
            vals.append(value)
            ev.set()
            return True

    def _wake_pending_stdin(self) -> None:
        with self.lock:
            for ev, _ in self._pending_stdin.values():
                ev.set()

    def _handle_stdin_request(
        self,
        stdin_msg: dict[str, t.Any],
        cell_num: int,
        expected_parent_id: str | None = None,
    ) -> None:
        mtype = stdin_msg.get("msg_type") or (stdin_msg.get("header") or {}).get("msg_type") or ""
        if mtype != "input_request":
            return
        parent_id = (stdin_msg.get("parent_header") or {}).get("msg_id")
        if expected_parent_id is not None and parent_id != expected_parent_id:
            return
        content = stdin_msg.get("content") or {}
        req_key = str((stdin_msg.get("header") or {}).get("msg_id") or uuid.uuid4().hex)
        ev = threading.Event()
        vals: list[str] = []
        with self.lock:
            self._pending_stdin[req_key] = (ev, vals)
        try:
            emit(
                {
                    "event": "input_request",
                    "notebook": self.notebook_path,
                    "cell_num": cell_num,
                    "input_id": req_key,
                    "prompt": str(content.get("prompt") or ""),
                    "password": bool(content.get("password", False)),
                }
            )
            while (
                not self._inactive(check_global=True)
                and not self.interrupt_event.is_set()
                and self.km.is_alive()
            ):
                if ev.wait(timeout=0.1):
                    break
            if vals and not self._inactive(check_global=True) and not self.interrupt_event.is_set():
                with self.shell_lock:
                    if not self._inactive() and not self.interrupt_event.is_set():
                        try:
                            self.client.input(vals[0])
                        except Exception:
                            pass
        finally:
            with self.lock:
                self._pending_stdin.pop(req_key, None)

    def _wait_shell_reply(
        self,
        msg_id: str,
        deadline: float,
        *,
        report_errors: bool = False,
        cell_num: int | None = None,
    ) -> tuple[dict[str, t.Any] | None, dict[str, t.Any] | None]:
        while time.monotonic() < deadline and not self._inactive(check_global=True):
            stdin_msg: dict[str, t.Any] | None = None
            with self.shell_lock:
                if self._inactive():
                    break
                try:
                    reply = self.client.get_shell_msg(timeout=0.05)
                except queue.Empty:
                    reply = None
                except Exception as exc:
                    if report_errors:
                        return None, {
                            "output_type": "error",
                            "ename": "KernelError",
                            "evalue": str(exc),
                            "traceback": [str(exc)],
                        }
                    return None, None
                if reply is None and cell_num is not None:
                    try:
                        stdin_msg = self.client.get_stdin_msg(timeout=0)
                    except (queue.Empty, AttributeError):
                        stdin_msg = None
            if stdin_msg is not None and cell_num is not None:
                self._handle_stdin_request(stdin_msg, cell_num, msg_id)
                continue
            if reply is None:
                if not self.km.is_alive():
                    if report_errors:
                        return None, {
                            "output_type": "error",
                            "ename": "KernelDied",
                            "evalue": "Jupyter kernel process terminated unexpectedly",
                            "traceback": ["Jupyter kernel process terminated unexpectedly"],
                        }
                    return None, None
                time.sleep(0.01)
                continue
            if (reply.get("parent_header") or {}).get("msg_id") == msg_id:
                return reply, None
        return None, None

    def _invalidate_import_caches_unlocked(self) -> None:
        self._needs_cache_invalidation.clear()
        with self.exec_lock:
            if self._inactive(check_global=True) or not self.km.is_alive():
                return
            with self.shell_lock:
                if self._inactive():
                    return
                try:
                    msg_id = self.client.execute(
                        "import importlib; importlib.invalidate_caches()",
                        silent=True,
                        store_history=False,
                        allow_stdin=False,
                    )
                except Exception:
                    return
            self._wait_shell_reply(msg_id, time.monotonic() + 3.0)

    def invalidate_import_caches(self) -> None:
        """Refresh Python's import caches in the live kernel after installing packages."""
        with self.batch_lock:
            self._invalidate_import_caches_unlocked()

    def request_cache_invalidation(self) -> None:
        """Invalidate import caches now if idle, or defer until next execution if busy."""
        if self.batch_lock.acquire(blocking=False):
            try:
                self._invalidate_import_caches_unlocked()
            finally:
                self.batch_lock.release()
        else:
            self._needs_cache_invalidation.set()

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

    def _clear_output_comm_msgs(self, cid: str) -> None:
        with self.lock:
            for k in [k for k, v in self.output_msg_id_to_comm.items() if v == cid]:
                self.output_msg_id_to_comm.pop(k, None)

    def _append_output_comm(self, ocid: str, out: dict[str, t.Any]) -> None:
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
        if ocid in self.output_comm_capturing:
            self.output_comm_dirty[ocid] = True
        else:
            self._emit_output_comm_update(ocid)

    def _iopub_loop(self) -> None:
        while not self._inactive(check_global=True):
            try:
                msg = self.client.get_iopub_msg(timeout=0.2)
            except queue.Empty:
                continue
            except Exception:
                if self._inactive(check_global=True):
                    break
                time.sleep(0.05)
                continue

            if isinstance(msg, dict):
                try:
                    self._handle_iopub_msg(msg)
                except Exception as exc:
                    print(f"pyo_server iopub error: {exc}", file=sys.stderr, flush=True)

    def _on_status(
        self,
        content: dict[str, t.Any],
        parent_id: str | None,
        _cell_num: int | None,
        idle_ev: threading.Event | None,
        _ocid: str | None,
    ) -> None:
        if content.get("execution_state") != "idle":
            return
        if idle_ev is not None:
            idle_ev.set()
        next_comm_update: tuple[str, dict[str, t.Any]] | None = None
        with self.lock:
            if self._comm_busy and parent_id is not None and (
                parent_id == self._active_comm_msg_id or self._active_comm_msg_id is None
            ):
                self._comm_busy = False
                self._active_comm_msg_id = None
                if self._pending_comm_updates:
                    next_comm_update = self._pending_comm_updates.popitem(last=False)
        if next_comm_update is not None:
            self._dispatch_comm_update(*next_comm_update)

    def _on_clear_output(
        self,
        content: dict[str, t.Any],
        _parent_id: str | None,
        cell_num: int | None,
        _idle_ev: threading.Event | None,
        ocid: str | None,
    ) -> None:
        wait = bool(content.get("wait", False))
        if ocid is not None:
            if wait:
                self.output_comm_pending_clear[ocid] = True
            else:
                self.output_comm_outputs[ocid] = []
                self.output_comm_pending_clear[ocid] = False
                if ocid in self.output_comm_capturing:
                    self.output_comm_dirty[ocid] = True
                else:
                    self._emit_output_comm_update(ocid)
        elif cell_num is not None:
            emit(
                {
                    "event": "cell_clear_output",
                    "notebook": self.notebook_path,
                    "cell_num": cell_num,
                    "wait": wait,
                }
            )

    def _on_output(
        self,
        msg_type: str,
        content: dict[str, t.Any],
        parent_id: str | None,
        cell_num: int | None,
        ocid: str | None,
    ) -> None:
        if msg_type == "error" and parent_id and cell_num is not None:
            with self.lock:
                self.msg_last_error[parent_id] = (
                    str(content.get("ename") or ""),
                    str(content.get("evalue") or ""),
                )
        out = _normalize_output(msg_type, content)
        if out is None:
            return
        if ocid is not None:
            self._append_output_comm(ocid, out)
        elif cell_num is not None:
            emit({"event": "cell_output", "notebook": self.notebook_path, "cell_num": cell_num, "output": out})

    def _on_comm_open(
        self,
        content: dict[str, t.Any],
        _parent_id: str | None,
        cell_num: int | None,
        _idle_ev: threading.Event | None,
        _ocid: str | None,
    ) -> None:
        data = content.get("data") if isinstance(content.get("data"), dict) else {}
        cid = content.get("comm_id", "")
        state = data.get("state") if isinstance(data.get("state"), dict) else {}
        if state.get("_model_name") == "OutputModel" and cid:
            outs_raw = state.get("outputs")
            self.output_comm_outputs[cid] = list(outs_raw) if isinstance(outs_raw, list) else []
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

    def _on_comm_msg(
        self,
        content: dict[str, t.Any],
        _parent_id: str | None,
        cell_num: int | None,
        _idle_ev: threading.Event | None,
        _ocid: str | None,
    ) -> None:
        data = content.get("data") if isinstance(content.get("data"), dict) else {}
        cid = content.get("comm_id", "")
        state = data.get("state")
        if isinstance(state, dict) and cid:
            if "outputs" in state:
                outs_raw = state.get("outputs")
                self.output_comm_outputs[cid] = list(outs_raw) if isinstance(outs_raw, list) else []
            if "msg_id" in state:
                mid = state.get("msg_id")
                if isinstance(mid, str) and mid != "":
                    with self.lock:
                        self.output_msg_id_to_comm[mid] = cid
                    self.output_comm_capturing.add(cid)
                    self.output_comm_outputs.setdefault(cid, [])
                else:
                    self.output_comm_capturing.discard(cid)
                    self._clear_output_comm_msgs(cid)
                    if self.output_comm_pending_clear.pop(cid, False):
                        self.output_comm_outputs[cid] = []
                        self.output_comm_dirty[cid] = True
                    if self.output_comm_dirty.pop(cid, False):
                        self._emit_output_comm_update(cid)
                if set(state.keys()) <= {"msg_id"}:
                    return
        emit(
            {
                "event": "comm_msg",
                "notebook": self.notebook_path,
                "cell_num": cell_num,
                "comm_id": cid,
                "method": data.get("method", "update"),
                "state": state if isinstance(state, dict) else {},
                "content": data.get("content"),
            }
        )

    def _on_comm_close(
        self,
        content: dict[str, t.Any],
        _parent_id: str | None,
        _cell_num: int | None,
        _idle_ev: threading.Event | None,
        _ocid: str | None,
    ) -> None:
        cid = content.get("comm_id", "")
        self._clear_output_comm_msgs(cid)
        self.output_comm_outputs.pop(cid, None)
        self.output_comm_pending_clear.pop(cid, None)
        self.output_comm_capturing.discard(cid)
        self.output_comm_dirty.pop(cid, None)
        emit({"event": "comm_close", "notebook": self.notebook_path, "comm_id": cid})

    _IOPUB_DISPATCH = {
        "status": _on_status,
        "clear_output": _on_clear_output,
        "comm_open": _on_comm_open,
        "comm_msg": _on_comm_msg,
        "comm_close": _on_comm_close,
    }

    def _handle_iopub_msg(self, msg: dict[str, t.Any]) -> None:
        msg_type = msg.get("msg_type", "")
        content = msg.get("content")
        if not isinstance(content, dict):
            content = {}
        parent_id = (msg.get("parent_header") or {}).get("msg_id")

        with self.lock:
            cell_num = self.msg_to_cell.get(parent_id) if parent_id else None
            idle_ev = self.idle_events.get(parent_id) if parent_id else None
            ocid = self.output_msg_id_to_comm.get(parent_id) if parent_id else None

        handler = self._IOPUB_DISPATCH.get(msg_type)
        if handler is not None:
            handler(self, content, parent_id, cell_num, idle_ev, ocid)
        elif msg_type in ("stream", "display_data", "execute_result", "error"):
            self._on_output(msg_type, content, parent_id, cell_num, ocid)

    def execute_cell(self, req_id: t.Any, cell_num: int, code: str) -> str:
        """Execute code synchronously on this kernel and return final status ('ok'|'error')."""
        if self._needs_cache_invalidation.is_set():
            with self.batch_lock:
                if self._needs_cache_invalidation.is_set():
                    self._invalidate_import_caches_unlocked()
        with self.exec_lock:
            if self._inactive(check_global=True):
                return "error"

            t0 = time.monotonic()
            idle_ev = threading.Event()
            self.last_cell_error = None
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

            with self.shell_lock:
                if self._inactive():
                    return "error"
                with self.lock:
                    msg_id = self.client.execute(
                        code, silent=False, store_history=True, allow_stdin=True
                    )
                    self.msg_to_cell[msg_id] = cell_num
                    self.idle_events[msg_id] = idle_ev

            reply, reply_error = self._wait_shell_reply(
                msg_id,
                time.monotonic() + 3600.0,
                report_errors=True,
                cell_num=cell_num,
            )
            status = "error"
            execution_count: int | None = None
            if reply is not None:
                rc = reply.get("content") or {}
                status = "ok" if rc.get("status", "error") == "ok" else "error"
                execution_count = rc.get("execution_count")

            if not self._inactive() and self.km.is_alive():
                idle_ev.wait(timeout=5.0)
            elapsed_ms = int((time.monotonic() - t0) * 1000)

            with self.lock:
                self.idle_events.pop(msg_id, None)
                self.msg_to_cell.pop(msg_id, None)
                self.last_cell_error = self.msg_last_error.pop(msg_id, None)

            if status == "ok":
                self.executed_hashes[cell_num] = _code_hash(code)
                self.exec_seq_counter += 1
                self.cell_exec_seq[cell_num] = self.exec_seq_counter
            else:
                self.executed_hashes.pop(cell_num, None)
                self.cell_exec_seq.pop(cell_num, None)

            if reply_error is not None:
                emit({"event": "cell_output", "notebook": self.notebook_path, "cell_num": cell_num, "output": reply_error})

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

    def _maybe_queue_comm(self, comm_id: str, state: dict[str, t.Any]) -> bool:
        """Coalesce state update if a prior comm update is in flight (caller holds self.lock)."""
        if self._comm_busy and (time.monotonic() - self._active_comm_ts) < 5.0:
            cur = self._pending_comm_updates.get(comm_id)
            if cur is None:
                self._pending_comm_updates[comm_id] = dict(state)
            else:
                cur.update(state)
                self._pending_comm_updates.move_to_end(comm_id)
            return True
        return False

    def _dispatch_comm_update(self, comm_id: str, state: dict[str, t.Any]) -> None:
        with self.shell_lock:
            if self._inactive():
                return
            with self.lock:
                if self._maybe_queue_comm(comm_id, state):
                    return
                data = {"method": "update", "state": state, "buffer_paths": []}
                msg = self.client.session.msg(
                    "comm_msg", content={"comm_id": comm_id, "data": data}
                )
                self._comm_busy = True
                self._active_comm_msg_id = (
                    (msg.get("header") or {}).get("msg_id") if isinstance(msg, dict) else None
                )
                self._active_comm_ts = time.monotonic()
            try:
                self.client.shell_channel.send(msg)
            except Exception:
                with self.lock:
                    self._comm_busy = False
                    self._active_comm_msg_id = None
                raise

    def send_comm_update(self, comm_id: str, state: dict[str, t.Any]) -> None:
        if self._inactive():
            return
        with self.lock:
            if self._maybe_queue_comm(comm_id, state):
                return
        self._dispatch_comm_update(comm_id, state)

    def send_comm_custom(self, comm_id: str, content: dict[str, t.Any]) -> None:
        if self._inactive():
            return
        data = {"method": "custom", "content": content}
        with self.shell_lock:
            if self._inactive():
                return
            msg = self.client.session.msg(
                "comm_msg", content={"comm_id": comm_id, "data": data}
            )
            self.client.shell_channel.send(msg)

    def _reset_comm_state(self) -> None:
        with self.lock:
            self._pending_comm_updates.clear()
            self._comm_busy = False
            self._active_comm_msg_id = None

    def interrupt(self) -> None:
        self.interrupt_event.set()
        self._wake_pending_stdin()
        self._reset_comm_state()
        self.km.interrupt_kernel()

    def close(self) -> None:
        self.stop_event.set()
        with self.lock:
            for ev in self.idle_events.values():
                ev.set()
        self._wake_pending_stdin()
        self._reset_comm_state()
        try:
            self.client.stop_channels()
        except Exception:
            pass
        if self.iopub_thread.is_alive() and threading.current_thread() is not self.iopub_thread:
            self.iopub_thread.join(timeout=1.5)


_TMP_TAG = f"pyo.nvim-{os.getuid()}" if hasattr(os, "getuid") else "pyo.nvim"
PYO_TMP_ROOT = os.path.join(tempfile.gettempdir(), _TMP_TAG)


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


def _mkdir_private(path: str) -> None:
    os.makedirs(path, mode=0o700, exist_ok=True)
    if os.name != "nt":
        try:
            os.chmod(path, 0o700)
        except OSError:
            pass


def _canon_nb(path: str) -> str:
    return os.path.normcase(os.path.realpath(os.path.abspath(path))) if path else ""


class _NullCtx:
    def __enter__(self) -> None:
        return None

    def __exit__(self, *_exc: object) -> None:
        return None


def _acquire_file_lock(lock_path: str) -> t.Any:
    if os.name == "nt":
        return _NullCtx()
    import contextlib
    import fcntl

    @contextlib.contextmanager
    def _mgr() -> Iterator[None]:
        fd = os.open(lock_path, os.O_CREAT | os.O_RDWR, 0o600)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX)
            yield
        finally:
            try:
                fcntl.flock(fd, fcntl.LOCK_UN)
            except OSError:
                pass
            os.close(fd)

    return _mgr()


class PyoServer:
    """Multi-notebook kernel manager controlled via JSON requests."""

    def __init__(
        self,
        requirements_file: str | None = None,
        cache_enabled: bool | None = None,
        cache_dir: str | None = None,
    ) -> None:
        self._shutting_down = threading.Event()
        _mkdir_private(PYO_TMP_ROOT)
        reap_stale_sessions(PYO_TMP_ROOT)

        if requirements_file is None:
            env_req = os.environ.get("PYO_REQUIREMENTS_FILE")
            self._requirements_file = "pyoreqs.txt" if env_req is None else env_req.strip()
        else:
            self._requirements_file = str(requirements_file).strip()

        if cache_enabled is None:
            env_cache = (os.environ.get("PYO_CACHE_ENABLED") or "").strip().lower()
            self._cache_enabled = env_cache in ("1", "true", "yes", "on")
        else:
            self._cache_enabled = bool(cache_enabled)

        raw_cdir = cache_dir if cache_dir is not None else os.environ.get("PYO_CACHE_DIR")
        cdir_str = str(raw_cdir).strip() if raw_cdir else ""
        self._cache_dir = os.path.abspath(os.path.expanduser(cdir_str or "~/.cache/nvim/pyo"))
        self._cache_venvs_dir = os.path.join(self._cache_dir, "venvs")
        self._cache_map_path = os.path.join(self._cache_dir, "venv_cache.json")
        self._cache_file_lock = threading.Lock()

        self._session_dir = os.path.join(
            PYO_TMP_ROOT, f"session-{os.getpid()}-{uuid.uuid4().hex[:8]}"
        )
        self._conn_dir = os.path.join(self._session_dir, "kernels")
        self._ephemeral_root = os.path.join(self._session_dir, "venvs")
        _mkdir_private(self._session_dir)
        _mkdir_private(self._conn_dir)
        _mkdir_private(self._ephemeral_root)

        self._repo_venvs: dict[str, str] = {}
        self._repo_locks: dict[str, threading.Lock] = {}
        self._venv_lock = threading.Lock()
        self._nb_locks: dict[str, threading.Lock] = {}
        self._active_procs: set[subprocess.Popen[str]] = set()
        self._proc_lock = threading.Lock()
        self._shutdown_lock = threading.Lock()
        self._make_km_lock = threading.Lock()
        self._did_shutdown = False
        self._in_shutdown = False

        self.mkm = MultiKernelManager(
            kernel_manager_factory=self._make_km,
            connection_dir=self._conn_dir,
        )
        self.sessions: dict[str, NotebookKernelSession] = {}
        self.session_lock = threading.Lock()
        self._pending_python: str | None = None

    def _is_shutting_down(self) -> bool:
        return _SHUTTING_DOWN.is_set() or self._shutting_down.is_set() or self._in_shutdown

    @staticmethod
    def _signal_proc(proc: subprocess.Popen[str], *, force: bool) -> None:
        try:
            if os.name != "nt" and hasattr(os, "killpg"):
                os.killpg(proc.pid, signal.SIGKILL if force else signal.SIGTERM)
            elif force:
                proc.kill()
            else:
                proc.terminate()
        except OSError:
            if force:
                try:
                    proc.kill()
                except OSError:
                    pass

    @staticmethod
    def _get_lock(
        guard: threading.Lock, mapping: dict[str, threading.Lock], key: str
    ) -> threading.Lock:
        with guard:
            lk = mapping.get(key)
            if lk is None:
                lk = mapping[key] = threading.Lock()
            return lk

    @staticmethod
    def _resolve_target_root(target_path: str) -> tuple[str, str]:
        norm = os.path.abspath(target_path) if target_path else os.getcwd()
        root_raw = find_repo_root(norm)
        return norm, os.path.realpath(root_raw)

    def _cache_venv_dir_for(self, canon_root: str) -> str:
        digest = hashlib.sha256(canon_root.encode("utf-8", errors="replace")).hexdigest()[:16]
        slug = re.sub(r"[^A-Za-z0-9_.-]+", "_", os.path.basename(canon_root) or "root")[:24]
        return os.path.join(self._cache_venvs_dir, f"{slug}-{digest}")

    def _read_cache_map_unlocked(self) -> dict[str, t.Any]:
        if not os.path.isfile(self._cache_map_path):
            return {}
        try:
            with open(self._cache_map_path, "r", encoding="utf-8") as fh:
                data = json.load(fh)
            return data if isinstance(data, dict) else {}
        except (OSError, json.JSONDecodeError):
            return {}

    def _write_cache_map_unlocked(self, data: dict[str, t.Any]) -> None:
        os.makedirs(self._cache_dir, exist_ok=True)
        fd, tmp_path = tempfile.mkstemp(prefix=".venv_cache-", suffix=".tmp", dir=self._cache_dir)
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as fh:
                json.dump(data, fh, indent=2, sort_keys=True)
                fh.write("\n")
            os.replace(tmp_path, self._cache_map_path)
        except Exception:
            try:
                os.unlink(tmp_path)
            except OSError:
                pass
            raise

    def _read_cache_map(self) -> dict[str, t.Any]:
        with self._cache_file_lock:
            os.makedirs(self._cache_dir, exist_ok=True)
            with _acquire_file_lock(self._cache_map_path + ".lock"):
                return self._read_cache_map_unlocked()

    def _write_cache_map(self, data: dict[str, t.Any]) -> None:
        with self._cache_file_lock:
            os.makedirs(self._cache_dir, exist_ok=True)
            with _acquire_file_lock(self._cache_map_path + ".lock"):
                self._write_cache_map_unlocked(data)

    def _update_cache_map(self, canon_root: str, entry: dict[str, t.Any]) -> None:
        with self._cache_file_lock:
            os.makedirs(self._cache_dir, exist_ok=True)
            with _acquire_file_lock(self._cache_map_path + ".lock"):
                data = self._read_cache_map_unlocked()
                data[canon_root] = entry
                self._write_cache_map_unlocked(data)

    def _get_nb_lock(self, canon_nb: str) -> threading.Lock:
        return self._get_lock(self.session_lock, self._nb_locks, canon_nb)

    def _get_repo_lock(self, repo_root: str) -> threading.Lock:
        return self._get_lock(self._venv_lock, self._repo_locks, repo_root)

    def _safe_shutdown_kernel(self, kernel_id: str) -> None:
        try:
            self.mkm.shutdown_kernel(kernel_id, now=True)
        except Exception:
            pass

    def _teardown_kernel(
        self,
        kernel_id: str,
        client: t.Any = None,
        sess: NotebookKernelSession | None = None,
    ) -> None:
        if sess is not None:
            sess.close()
        elif client is not None:
            try:
                client.stop_channels()
            except Exception:
                pass
        self._safe_shutdown_kernel(kernel_id)

    def _make_km(self, **kwargs: t.Any) -> PyoKernelManager:
        km = PyoKernelManager(**kwargs)
        km.pyo_python = self._pending_python
        return km

    def _run_tracked(
        self, cmd: list[str], timeout: int, cwd: str | None = None
    ) -> tuple[int, str, str]:
        popen_kwargs: dict[str, t.Any] = {
            "stdout": subprocess.PIPE,
            "stderr": subprocess.PIPE,
            "text": True,
        }
        if cwd and os.path.isdir(cwd):
            popen_kwargs["cwd"] = cwd
        if os.name != "nt":
            popen_kwargs["start_new_session"] = True
        proc = subprocess.Popen(cmd, **popen_kwargs)
        with self._proc_lock:
            shutting_down = self._is_shutting_down()
            if not shutting_down:
                self._active_procs.add(proc)
        try:
            if shutting_down:
                self._signal_proc(proc, force=True)
                try:
                    proc.wait(timeout=2)
                except subprocess.TimeoutExpired:
                    pass
                raise RuntimeError("pyo server is shutting down")
            try:
                stdout, stderr = proc.communicate(timeout=timeout)
                return proc.returncode, stdout or "", stderr or ""
            except Exception:
                self._signal_proc(proc, force=True)
                try:
                    proc.wait(timeout=2)
                except subprocess.TimeoutExpired:
                    pass
                raise
        finally:
            for stream in (proc.stdout, proc.stderr):
                if stream is not None:
                    try:
                        stream.close()
                    except OSError:
                        pass
            with self._proc_lock:
                self._active_procs.discard(proc)

    def _pip_install_with_fallback(
        self,
        venv_py: str,
        args: list[str],
        repo_root: str,
        uv_bin: str | None,
        *,
        timeout: int = 600,
    ) -> str | None:
        """Install via uv with pip fallback; returns error message on failure else None."""
        if uv_bin:
            rc_u, out_u, err_u = self._run_tracked(
                [uv_bin, "pip", "install", "--python", venv_py, *args],
                timeout=timeout,
                cwd=repo_root,
            )
            if rc_u == 0:
                return None
            rc_pip_chk, _, _ = self._run_tracked(
                [venv_py, "-m", "pip", "--version"], timeout=15, cwd=repo_root
            )
            if rc_pip_chk != 0:
                lines = [l for l in (err_u or out_u).splitlines() if l.strip()]
                return lines[-1] if lines else "uv pip install failed"
        rc_p, out_p, err_p = self._run_tracked(
            [venv_py, "-m", "pip", "install", *args], timeout=timeout, cwd=repo_root
        )
        if rc_p == 0:
            return None
        lines = [l for l in (err_p or out_p).splitlines() if l.strip()]
        return lines[-1] if lines else "pip install failed"

    def _install_venv_deps(
        self,
        venv_dir: str,
        venv_py: str,
        req_file: str | None,
        repo_root: str,
        uv_bin: str | None,
    ) -> None:
        venv_cmd = (
            [uv_bin, "venv", "--seed", "--python", sys.executable, venv_dir]
            if uv_bin
            else [sys.executable, "-m", "venv", venv_dir]
        )
        rc, out, err = self._run_tracked(venv_cmd, timeout=60, cwd=repo_root)
        if rc != 0:
            raise RuntimeError(err.strip() or out.strip())
        if req_file:
            # Install -r req_file alone first so --require-hashes files work cleanly.
            err_msg = self._pip_install_with_fallback(venv_py, ["-r", req_file], repo_root, uv_bin)
            if err_msg is not None:
                raise RuntimeError(err_msg)
        rc_chk, _, _ = self._run_tracked([venv_py, "-c", "import ipykernel"], timeout=30, cwd=repo_root)
        if rc_chk != 0:
            err_msg = self._pip_install_with_fallback(venv_py, ["ipykernel"], repo_root, uv_bin, timeout=300)
            if err_msg is not None:
                raise RuntimeError(err_msg)

    @staticmethod
    def _emit_venv_ready(
        norm_nb: str, canon_root: str, venv_dir: str, venv_py: str, cached: bool
    ) -> None:
        emit(
            {
                "event": "ephemeral_venv_ready",
                "notebook": norm_nb,
                "repo_root": canon_root,
                "venv_dir": venv_dir,
                "python": venv_py,
                "cached": cached,
            }
        )

    def _lookup_cached_venv(self, canon_root: str, norm_nb: str) -> str | None:
        entry = self._read_cache_map().get(canon_root)
        if not isinstance(entry, dict):
            return None
        c_dir = str(entry.get("venv_dir") or "")
        c_py = str(entry.get("python") or "")
        if _is_valid_venv(c_dir, c_py):
            with self._venv_lock:
                self._repo_venvs[canon_root] = c_py
            emit(
                {
                    "event": "status_info",
                    "notebook": norm_nb,
                    "message": f"pyo: using cached session venv ({os.path.basename(canon_root) or 'root'})",
                }
            )
            self._emit_venv_ready(norm_nb, canon_root, c_dir, c_py, cached=True)
            return c_py
        real_cache_venvs = os.path.realpath(self._cache_venvs_dir)
        if c_dir and os.path.realpath(c_dir).startswith(real_cache_venvs + os.sep):
            shutil.rmtree(c_dir, ignore_errors=True)
        return None

    def _provision_new_venv(
        self,
        canon_root: str,
        norm_nb: str,
        venv_dir: str,
        req_file: str,
        has_req: bool,
    ) -> str | None:
        if has_req:
            kind = "cached" if self._cache_enabled else "ephemeral"
            emit(
                {
                    "event": "status_info",
                    "notebook": norm_nb,
                    "message": f"pyo: installing {os.path.basename(req_file)} into {kind} session venv...",
                }
            )
        req_arg = req_file if has_req else None
        uv_bin = _find_uv()
        venv_py = _venv_python(venv_dir)
        try:
            if uv_bin:
                try:
                    self._install_venv_deps(venv_dir, venv_py, req_arg, canon_root, uv_bin)
                except (RuntimeError, OSError, subprocess.SubprocessError):
                    if self._is_shutting_down():
                        raise
                    shutil.rmtree(venv_dir, ignore_errors=True)
                    os.makedirs(venv_dir, exist_ok=True)
                    self._install_venv_deps(venv_dir, venv_py, req_arg, canon_root, None)
            else:
                self._install_venv_deps(venv_dir, venv_py, req_arg, canon_root, None)

            if self._is_shutting_down():
                if not self._cache_enabled:
                    shutil.rmtree(venv_dir, ignore_errors=True)
                return None

            with self._venv_lock:
                self._repo_venvs[canon_root] = venv_py
            if self._cache_enabled:
                self._update_cache_map(
                    canon_root,
                    {"venv_dir": venv_dir, "python": venv_py, "created_at": int(time.time())},
                )
            self._emit_venv_ready(norm_nb, canon_root, venv_dir, venv_py, cached=self._cache_enabled)
            return venv_py
        except Exception as exc:
            if not self._is_shutting_down():
                lines = [l for l in str(exc).splitlines() if l.strip()]
                snippet = "; ".join(lines[-3:])[:240]
                label = f"installing {os.path.basename(req_file)}" if has_req else "creating session venv"
                emit(
                    {
                        "event": "server_warn",
                        "notebook": norm_nb,
                        "message": f"pyo: failed {label} ({snippet}); falling back to pyo runtime kernel",
                    }
                )
            shutil.rmtree(venv_dir, ignore_errors=True)
            return None

    def _ensure_session_venv(self, repo_root: str, norm_nb: str) -> str | None:
        canon_root = os.path.realpath(repo_root)
        req_file = os.path.join(canon_root, self._requirements_file) if self._requirements_file else ""
        has_req = bool(req_file and os.path.isfile(req_file))

        with self._get_repo_lock(canon_root):
            with self._venv_lock:
                cached = self._repo_venvs.get(canon_root)
            if cached and os.path.isfile(cached) and os.access(cached, os.X_OK):
                if not self._cache_enabled or _is_valid_venv(os.path.dirname(os.path.dirname(cached)), cached):
                    return cached
                with self._venv_lock:
                    self._repo_venvs.pop(canon_root, None)

            if self._is_shutting_down():
                return None

            if self._cache_enabled:
                os.makedirs(self._cache_venvs_dir, exist_ok=True)
                venv_dir = self._cache_venv_dir_for(canon_root)
                with _acquire_file_lock(venv_dir + ".lock"):
                    hit = self._lookup_cached_venv(canon_root, norm_nb)
                    if hit is not None:
                        return hit
                    shutil.rmtree(venv_dir, ignore_errors=True)
                    os.makedirs(venv_dir, exist_ok=True)
                    return self._provision_new_venv(canon_root, norm_nb, venv_dir, req_file, has_req)

            venv_dir = tempfile.mkdtemp(prefix="venv-", dir=self._ephemeral_root)
            return self._provision_new_venv(canon_root, norm_nb, venv_dir, req_file, has_req)

    def install_packages(
        self,
        target_path: str,
        packages: list[str],
        req_files: list[str],
    ) -> tuple[bool, str]:
        """Install pip packages and/or -r files into the active ephemeral session venv."""
        clean_pkgs = [p.strip() for p in packages if isinstance(p, str) and p.strip()]
        clean_reqs = [os.path.abspath(r.strip()) for r in req_files if isinstance(r, str) and r.strip()]
        if not clean_pkgs and not clean_reqs:
            return False, "pyo: no packages or requirements files specified for :Jinstall"

        for rf in clean_reqs:
            if not os.path.isfile(rf):
                return False, f"pyo: requirements file not found: {rf}"

        norm, repo_root = self._resolve_target_root(target_path)
        venv_py = self._ensure_session_venv(repo_root, norm)
        if not venv_py:
            return False, "pyo: failed to create hermetic ephemeral session venv"

        desc_parts = [f"-r {os.path.basename(rf)}" for rf in clean_reqs] + clean_pkgs
        emit(
            {
                "event": "status_info",
                "notebook": norm,
                "message": "pyo: installing " + " ".join(desc_parts) + " into session venv...",
            }
        )

        uv_bin = _find_uv()
        cmds = [["-r", rf] for rf in clean_reqs] + ([list(clean_pkgs)] if clean_pkgs else [])
        file_lock_ctx: t.Any = _NullCtx()
        if self._cache_enabled:
            os.makedirs(self._cache_venvs_dir, exist_ok=True)
            file_lock_ctx = _acquire_file_lock(self._cache_venv_dir_for(repo_root) + ".lock")
        with self._get_repo_lock(repo_root), file_lock_ctx:
            for args in cmds:
                if self._is_shutting_down():
                    return False, "pyo: server is shutting down"
                err_msg = self._pip_install_with_fallback(venv_py, args, repo_root, uv_bin)
                if err_msg is not None:
                    return False, f"pyo: :Jinstall failed ({err_msg})"

        with self.session_lock:
            live_sessions = [s for s in self.sessions.values() if s.repo_root == repo_root and s.km.is_alive()]
        for s in live_sessions:
            s.request_cache_invalidation()

        return True, "pyo: installed " + " ".join(desc_parts) + " into ephemeral session venv"

    def ensure_session(self, notebook_path: str) -> NotebookKernelSession:
        norm = os.path.abspath(notebook_path)
        canon_nb = _canon_nb(notebook_path)
        with self._get_nb_lock(canon_nb):
            stale: NotebookKernelSession | None = None
            with self.session_lock:
                if self._is_shutting_down():
                    raise RuntimeError("pyo server is shutting down")
                existing = self.sessions.get(canon_nb)
                if existing is not None and existing.km.is_alive():
                    return existing
                if existing is not None:
                    stale = self.sessions.pop(canon_nb, None)
            if stale is not None:
                self._teardown_kernel(stale.kernel_id, sess=stale)

            repo_root = os.path.realpath(find_repo_root(norm))
            eph_py = self._ensure_session_venv(repo_root, norm)
            py_override = eph_py or sys.executable
            desc = f"ephemeral:{os.path.basename(repo_root) or 'session'}" if eph_py else sys.executable

            nb_dir = os.path.dirname(norm) or os.getcwd()
            env = build_kernel_env(norm, repo_root)
            if self._is_shutting_down():
                raise RuntimeError("pyo server is shutting down")

            with self._make_km_lock:
                self._pending_python = py_override
                try:
                    kid = self.mkm.start_kernel(cwd=nb_dir, env=env)
                finally:
                    self._pending_python = None

            km = self.mkm.get_kernel(kid)
            client = km.client()
            try:
                client.start_channels()
                client.wait_for_ready(timeout=30)
            except Exception:
                self._teardown_kernel(kid, client=client)
                raise

            if self._is_shutting_down():
                self._teardown_kernel(kid, client=client)
                raise RuntimeError("pyo server is shutting down")

            sess = NotebookKernelSession(
                norm, kid, km, client, repo_root=repo_root, shutdown_event=self._shutting_down
            )
            aborted = False
            with self.session_lock:
                if self._is_shutting_down():
                    aborted = True
                else:
                    self.sessions[canon_nb] = sess
            if aborted:
                self._teardown_kernel(kid, sess=sess)
                raise RuntimeError("pyo server is shutting down")

            emit({"event": "kernel_started", "notebook": norm, "python": desc, "repo_root": repo_root})
            return sess

    def get_session(self, notebook_path: str) -> NotebookKernelSession | None:
        canon_nb = _canon_nb(notebook_path)
        with self.session_lock:
            return self.sessions.get(canon_nb)

    def restart_session(self, notebook_path: str) -> NotebookKernelSession:
        norm = os.path.abspath(notebook_path)
        canon_nb = _canon_nb(notebook_path)
        with self._get_nb_lock(canon_nb):
            with self.session_lock:
                if self._is_shutting_down():
                    raise RuntimeError("pyo server is shutting down")
                sess = self.sessions.get(canon_nb)

            if sess is not None and sess.km.is_alive():
                sess.interrupt_event.set()
                sess.restarting_event.set()
                sess._wake_pending_stdin()
                with sess.exec_lock:
                    sess.close()
                    client = None
                    new_sess: NotebookKernelSession | None = None
                    try:
                        sess.km.restart_kernel(now=True)
                        client = sess.km.client()
                        client.start_channels()
                        client.wait_for_ready(timeout=30)
                        if self._is_shutting_down():
                            raise RuntimeError("pyo server is shutting down")
                        new_sess = NotebookKernelSession(
                            norm,
                            sess.kernel_id,
                            sess.km,
                            client,
                            repo_root=sess.repo_root,
                            shutdown_event=self._shutting_down,
                        )
                        aborted = False
                        with self.session_lock:
                            if self._is_shutting_down():
                                aborted = True
                            else:
                                self.sessions[canon_nb] = new_sess
                        if aborted:
                            raise RuntimeError("pyo server is shutting down")
                        return new_sess
                    except Exception:
                        with self.session_lock:
                            if self.sessions.get(canon_nb) is sess:
                                self.sessions.pop(canon_nb, None)
                        self._teardown_kernel(sess.kernel_id, client=client, sess=new_sess)
                        raise

            with self.session_lock:
                stale = self.sessions.pop(canon_nb, None)
            if stale is not None:
                self._teardown_kernel(stale.kernel_id, sess=stale)

        return self.ensure_session(norm)

    def shutdown_all(self) -> None:
        self._in_shutdown = True
        with self._shutdown_lock:
            if self._did_shutdown:
                return
            self._did_shutdown = True
            self._shutting_down.set()

            with self._proc_lock:
                procs = list(self._active_procs)
            for proc in procs:
                self._signal_proc(proc, force=False)
            if procs:
                deadline = time.monotonic() + 0.3
                for proc in procs:
                    try:
                        proc.wait(timeout=max(0.0, deadline - time.monotonic()))
                    except subprocess.TimeoutExpired:
                        self._signal_proc(proc, force=True)

            with self.session_lock:
                live = list(self.sessions.values())
                self.sessions.clear()
            for sess in live:
                sess.close()
            try:
                self.mkm.shutdown_all(now=True)
            except Exception:
                pass
            with self._venv_lock:
                self._repo_venvs.clear()
            shutil.rmtree(self._session_dir, ignore_errors=True)


_SERVER: PyoServer | None = None


class _ShutdownSignal(BaseException):
    """Raised in main thread from OS signals so locks unwind before cleanup."""


def _cleanup() -> None:
    if _SERVER is not None:
        _SERVER.shutdown_all()


def _emit_cell_error(rid: t.Any, norm_nb: str, cell_num: int, exc: Exception) -> None:
    emit(
        {
            "id": rid,
            "event": "cell_output",
            "notebook": norm_nb,
            "cell_num": cell_num,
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
            "cell_num": cell_num,
            "status": "error",
            "execution_count": None,
            "elapsed_ms": 0,
        }
    )


def _invalidate_removed_cells(sess: NotebookKernelSession, cells_map: dict[int, str]) -> None:
    if not sess.last_all_cells:
        return
    removed_or_changed = [
        k for k, prev_src in sess.last_all_cells.items()
        if k not in cells_map or cells_map.get(k) != prev_src
    ]
    if not (removed_or_changed and any(k not in cells_map for k in sess.last_all_cells)):
        return
    min_k = min(removed_or_changed)
    vanished_syms: set[str] = set()
    for k in removed_or_changed:
        info = analyze_cell_ast(sess.last_all_cells[k])
        vanished_syms |= info.defs | info.mutates
    for k in list(sess.executed_hashes):
        drop = k >= min_k or k not in cells_map
        if not drop and vanished_syms:
            drop = bool(analyze_cell_ast(cells_map.get(k, "")).defs & vanished_syms)
        if drop:
            sess.executed_hashes.pop(k, None)
            sess.cell_exec_seq.pop(k, None)


def _execute_cell_with_auto_install(
    server: PyoServer,
    sess: NotebookKernelSession,
    rid: t.Any,
    cn: int,
    code: str,
    nb: str,
    norm_nb: str,
    do_auto: bool,
) -> str:
    attempted_pkgs: set[str] = set()
    retries = 0
    while True:
        st = sess.execute_cell(rid, cn, code)
        if (
            sess.interrupt_event.is_set()
            or sess.restarting_event.is_set()
            or server._is_shutting_down()
            or st == "ok"
            or not do_auto
            or retries >= 10
            or not sess.last_cell_error
        ):
            return st
        missing_mod = _extract_missing_module(*sess.last_cell_error)
        if not missing_mod:
            return st
        pkg = _resolve_pypi_package(missing_mod)
        if pkg in attempted_pkgs:
            return st
        attempted_pkgs.add(pkg)
        retries += 1
        emit({"event": "status_info", "notebook": norm_nb, "message": f"pyo: auto-installing {pkg} for cell {cn}..."})
        ok_i, msg_i = server.install_packages(nb, [pkg], [])
        if not ok_i:
            emit({"event": "server_warn", "notebook": norm_nb, "message": msg_i})
            return st


def _spawn(fn: Callable[..., None], *args: t.Any) -> None:
    threading.Thread(target=fn, args=args, daemon=True).start()


def _cmd_execute(server: PyoServer, req_id: t.Any, req: dict[str, t.Any]) -> bool:
    notebook = str(req.get("notebook") or "")
    if not notebook:
        emit({"id": req_id, "event": "server_error", "error": "Invalid execute payload: missing 'notebook'"})
        return False
    try:
        cell_num = int(req.get("cell_num", 0))
    except (TypeError, ValueError):
        emit({"id": req_id, "event": "server_error", "error": "Invalid cell_num"})
        return False
    code = str(req.get("code") or "")
    norm_nb = os.path.abspath(notebook)

    def _run() -> None:
        try:
            sess = server.ensure_session(notebook)
            with sess.batch_lock:
                sess.execute_cell(req_id, cell_num, code)
        except Exception as exc:
            _emit_cell_error(req_id, norm_nb, cell_num, exc)

    _spawn(_run)
    return False


def _cmd_execute_batch(server: PyoServer, req_id: t.Any, req: dict[str, t.Any]) -> bool:
    notebook = str(req.get("notebook") or "")
    if not notebook:
        emit({"id": req_id, "event": "server_error", "error": "Invalid batch payload: missing 'notebook'"})
        return False
    raw_targets = [] if req.get("targets") is None else req.get("targets")
    raw_all = {} if req.get("all_cells") is None else req.get("all_cells")
    if not isinstance(raw_targets, list):
        emit({"id": req_id, "event": "server_error", "error": "Invalid batch payload: 'targets' must be a list"})
        return False
    if not isinstance(raw_all, dict):
        emit({"id": req_id, "event": "server_error", "error": "Invalid batch payload: 'all_cells' must be an object"})
        return False
    try:
        targets = [int(x) for x in raw_targets]
        all_cells = {int(k): str(v) for k, v in raw_all.items()}
    except (TypeError, ValueError) as exc:
        emit({"id": req_id, "event": "server_error", "error": f"Invalid batch payload: {exc}"})
        return False
    do_deps = bool(req.get("resolve_deps", True))
    stop_err = bool(req.get("stop_on_error", True))
    do_auto = bool(req.get("auto_install", False))
    norm_nb = os.path.abspath(notebook)

    def _run_batch() -> None:
        plan = list(targets)
        all_ok = True
        current_cn = plan[0] if plan else 0
        try:
            sess = server.ensure_session(notebook)
            with sess.batch_lock:
                sess.interrupt_event.clear()
                _invalidate_removed_cells(sess, all_cells)
                sess.last_all_cells = dict(all_cells)
                if do_deps:
                    deps, plan = resolve_execution_plan(
                        all_cells, targets, sess.executed_hashes, sess.cell_exec_seq
                    )
                    if deps:
                        emit(
                            {
                                "id": req_id,
                                "event": "deps_resolved",
                                "notebook": norm_nb,
                                "targets": targets,
                                "deps": deps,
                                "plan": plan,
                            }
                        )
                for cn in plan:
                    current_cn = cn
                    if sess.interrupt_event.is_set() or sess.restarting_event.is_set():
                        all_ok = False
                        break
                    st = _execute_cell_with_auto_install(
                        server, sess, req_id, cn, all_cells.get(cn, ""), notebook, norm_nb, do_auto
                    )
                    if sess.interrupt_event.is_set() or sess.restarting_event.is_set():
                        all_ok = False
                        break
                    if st != "ok":
                        all_ok = False
                        if stop_err:
                            break
        except Exception as exc:
            all_ok = False
            _emit_cell_error(req_id, norm_nb, current_cn, exc)
        emit({"id": req_id, "event": "batch_done", "notebook": norm_nb, "plan": plan, "ok": all_ok})

    _spawn(_run_batch)
    return False


def _cmd_prepare_root(server: PyoServer, req_id: t.Any, req: dict[str, t.Any]) -> bool:
    nb = str(req.get("notebook") or "")

    def _do_prepare() -> None:
        norm_target, canon_root = server._resolve_target_root(nb)
        if not server._cache_enabled:
            emit({"id": req_id, "event": "root_prepared", "notebook": norm_target, "repo_root": canon_root, "ok": True})
            return
        try:
            venv_py = server._ensure_session_venv(canon_root, norm_target)
            emit({"id": req_id, "event": "root_prepared", "notebook": norm_target, "repo_root": canon_root, "ok": venv_py is not None})
        except Exception as exc:
            emit({"id": req_id, "event": "root_prepared", "notebook": norm_target, "repo_root": canon_root, "ok": False, "error": str(exc)})

    _spawn(_do_prepare)
    return False


def _cmd_interrupt(server: PyoServer, req_id: t.Any, req: dict[str, t.Any]) -> bool:
    nb = str(req.get("notebook") or "")
    norm_nb = os.path.abspath(nb) if nb else ""

    def _do_interrupt() -> None:
        sess = server.get_session(nb)
        if sess is None or not sess.km.is_alive():
            emit({"id": req_id, "event": "status_info", "notebook": norm_nb, "message": "pyo: no active kernel to interrupt"})
            return
        try:
            sess.interrupt()
            emit({"id": req_id, "event": "kernel_interrupted", "notebook": norm_nb, "ok": True})
        except Exception as exc:
            emit({"id": req_id, "event": "server_error", "notebook": norm_nb, "error": str(exc)})

    _spawn(_do_interrupt)
    return False


def _cmd_restart(server: PyoServer, req_id: t.Any, req: dict[str, t.Any]) -> bool:
    nb = str(req.get("notebook") or "")
    norm_nb = os.path.abspath(nb) if nb else ""

    def _do_restart() -> None:
        try:
            server.restart_session(nb)
            emit({"id": req_id, "event": "kernel_restarted", "notebook": norm_nb, "ok": True})
        except Exception as exc:
            emit({"id": req_id, "event": "server_error", "notebook": norm_nb, "error": str(exc)})

    _spawn(_do_restart)
    return False


def _cmd_install_packages(server: PyoServer, req_id: t.Any, req: dict[str, t.Any]) -> bool:
    nb = str(req.get("notebook") or "")
    norm_nb = os.path.abspath(nb) if nb else ""
    raw_pkgs = [] if req.get("packages") is None else req.get("packages")
    raw_reqs = [] if req.get("req_files") is None else req.get("req_files")
    err_msg: str | None = None
    if not isinstance(raw_pkgs, list) or not isinstance(raw_reqs, list):
        err_msg = "Invalid install payload: 'packages' and 'req_files' must be lists"
    elif any(not isinstance(p, str) for p in raw_pkgs) or any(not isinstance(r, str) for r in raw_reqs):
        err_msg = "Invalid install payload: package entries must be strings"
    if err_msg is not None:
        emit({"id": req_id, "event": "install_done", "notebook": norm_nb, "ok": False, "error": err_msg})
        return False

    pkgs = list(raw_pkgs)
    rfiles = list(raw_reqs)

    def _do_install() -> None:
        norm_target = os.path.abspath(nb) if nb else os.getcwd()
        try:
            ok, msg = server.install_packages(nb, pkgs, rfiles)
            payload: dict[str, t.Any] = {
                "id": req_id,
                "event": "install_done",
                "notebook": norm_target,
                "ok": ok,
                "message": msg,
            }
            if not ok:
                payload["error"] = msg
            emit(payload)
        except Exception as exc:
            emit({"id": req_id, "event": "install_done", "notebook": norm_target, "ok": False, "error": str(exc)})

    _spawn(_do_install)
    return False


def _send_comm(server: PyoServer, req: dict[str, t.Any], custom: bool) -> bool:
    sess = server.get_session(str(req.get("notebook") or ""))
    if sess is not None:
        cid = str(req.get("comm_id") or "")
        try:
            if custom:
                sess.send_comm_custom(cid, req.get("content") or {})
            else:
                sess.send_comm_update(cid, req.get("state") or {})
        except Exception as exc:
            emit({"event": "server_error", "error": str(exc)})
    return False


def _cmd_ping(_server: PyoServer, req_id: t.Any, _req: dict[str, t.Any]) -> bool:
    emit({"id": req_id, "event": "pong"})
    return False


def _cmd_shutdown(server: PyoServer, req_id: t.Any, _req: dict[str, t.Any]) -> bool:
    _SHUTTING_DOWN.set()
    server.shutdown_all()
    emit({"id": req_id, "event": "shutdown_ok"})
    return True


def _cmd_input_reply(server: PyoServer, _req_id: t.Any, req: dict[str, t.Any]) -> bool:
    sess = server.get_session(str(req.get("notebook") or ""))
    if sess is not None:
        sess.provide_input(str(req.get("input_id") or ""), str(req.get("value") or ""))
    return False


_COMMANDS: dict[str, Callable[[PyoServer, t.Any, dict[str, t.Any]], bool]] = {
    "ping": _cmd_ping,
    "shutdown": _cmd_shutdown,
    "execute": _cmd_execute,
    "execute_batch": _cmd_execute_batch,
    "prepare_root": _cmd_prepare_root,
    "interrupt": _cmd_interrupt,
    "restart": _cmd_restart,
    "install_packages": _cmd_install_packages,
    "input_reply": _cmd_input_reply,
    "comm_update": lambda srv, _rid, req: _send_comm(srv, req, custom=False),
    "comm_custom": lambda srv, _rid, req: _send_comm(srv, req, custom=True),
}


def main() -> int:
    global _SERVER
    server = PyoServer()
    _SERVER = server
    atexit.register(_cleanup)

    def _on_sig(_signum: int, _frame: t.Any) -> None:
        if server._in_shutdown:
            return
        _SHUTTING_DOWN.set()
        raise _ShutdownSignal()

    install_exit_signals(_on_sig)
    start_ppid_watchdog(os.getppid(), _SHUTTING_DOWN, on_orphan=_cleanup)
    emit({"event": "ready", "pid": os.getpid(), "session_dir": server._session_dir})

    try:
        for req in iter_ndjson_stdin(
            _SHUTTING_DOWN,
            lambda msg: emit({"event": "server_error", "error": msg}),
            "Request must be a JSON object",
            "Invalid JSON",
        ):
            req_id = req.get("id")
            cmd = req.get("cmd")
            handler = _COMMANDS.get(cmd) if isinstance(cmd, str) else None
            if handler is None:
                emit({"id": req_id, "event": "server_error", "error": f"Unknown command: {cmd}"})
            elif handler(server, req_id, req):
                return 0
    except (_ShutdownSignal, KeyboardInterrupt):
        pass
    finally:
        _SHUTTING_DOWN.set()
        server.shutdown_all()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
