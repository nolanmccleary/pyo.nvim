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
import hashlib
import json
import math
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
    line = json.dumps(
        _json_sanitize(payload),
        separators=(",", ":"),
        allow_nan=False,
    )
    with _STDOUT_LOCK:
        try:
            sys.stdout.write(line + "\n")
            sys.stdout.flush()
        except (BrokenPipeError, OSError):
            pass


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
    except Exception:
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
        self._func_uses: set[str] = set()
        self.mutates: set[str] = set()
        self.has_star_import: bool = False
        # Each entry is (scope_kind, bound_names) where scope_kind is "module"|"func"|"class"|"comp"
        self._scopes: list[tuple[str, set[str]]] = [("module", set())]
        self._global_scopes: list[set[str]] = [set()]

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

    def _has_outer_global(self, name: str) -> bool:
        return any(name in gs for gs in self._global_scopes)

    def _bind(self, name: str) -> None:
        if len(self._scopes) == 1:
            self.defs.add(name)
            self._scopes[0][1].add(name)
        elif name in self._global_scopes[-1]:
            self.mutates.add(name)
            self._scopes[-1][1].add(name)
        else:
            self._scopes[-1][1].add(name)

    def _bind_non_comp(self, name: str) -> None:
        if self._has_outer_global(name):
            for idx in range(len(self._scopes) - 1, -1, -1):
                skind, scope = self._scopes[idx]
                if skind != "comp" and name in self._global_scopes[idx]:
                    if idx == 0:
                        self.defs.add(name)
                    else:
                        self.mutates.add(name)
                    scope.add(name)
                    return
        for idx in range(len(self._scopes) - 1, -1, -1):
            skind, scope = self._scopes[idx]
            if skind != "comp":
                if idx == 0:
                    self.defs.add(name)
                scope.add(name)
                return
        self.defs.add(name)
        self._scopes[0][1].add(name)

    def _use(self, name: str) -> None:
        if not self._is_bound(name):
            if any(sk == "func" for sk, _ in self._scopes):
                self._func_uses.add(name)
            else:
                self.uses.add(name)

    def _visit_target(self, target: ast.AST) -> None:
        if isinstance(target, (ast.Attribute, ast.Subscript)):
            self.visit(target)
            if len(self._scopes) == 1:
                rn = _root_name(target)
                if rn and not self._is_bound(rn):
                    self.mutates.add(rn)
        elif isinstance(target, ast.Starred):
            self._visit_target(target.value)
        elif isinstance(target, (ast.Tuple, ast.List)):
            for child in target.elts:
                self._visit_target(child)
        elif isinstance(target, ast.Name):
            self._bind(target.id)

    def _visit_del_target(self, target: ast.AST) -> None:
        if isinstance(target, (ast.Attribute, ast.Subscript)):
            self.visit(target)
            if len(self._scopes) == 1:
                rn = _root_name(target)
                if rn and not self._is_bound(rn):
                    self.mutates.add(rn)
        elif isinstance(target, (ast.Tuple, ast.List, ast.Starred)):
            for child in ast.iter_child_nodes(target):
                self._visit_del_target(child)
        elif isinstance(target, ast.Name):
            self._use(target.id)
            if len(self._scopes) == 1 and target.id not in self.defs:
                self.mutates.add(target.id)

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

        tp_names: set[str] = set()
        for tp in getattr(node, "type_params", ()):
            if hasattr(tp, "name"):
                tp_names.add(tp.name)
            for bound_attr in ("bound", "default_value"):
                bval = getattr(tp, bound_attr, None)
                if bval is not None:
                    self._scopes.append(("comp", tp_names))
                    self._global_scopes.append(set())
                    self.visit(bval)
                    self._global_scopes.pop()
                    self._scopes.pop()

        if tp_names:
            self._scopes.append(("comp", tp_names))
            self._global_scopes.append(set())

        if node.returns is not None:
            self.visit(node.returns)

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
            if node.args.vararg.annotation is not None:
                self.visit(node.args.vararg.annotation)
        if node.args.kwarg is not None:
            local.add(node.args.kwarg.arg)
            if node.args.kwarg.annotation is not None:
                self.visit(node.args.kwarg.annotation)

        if tp_names:
            self._global_scopes.pop()
            self._scopes.pop()
            local |= tp_names

        self._bind(node.name)

        self._scopes.append(("func", local))
        self._global_scopes.append(set())
        for stmt in node.body:
            self.visit(stmt)
        self._global_scopes.pop()
        self._scopes.pop()

    def visit_ClassDef(self, node: ast.ClassDef) -> None:
        for dec in node.decorator_list:
            self.visit(dec)
        tp_names: set[str] = set()
        for tp in getattr(node, "type_params", ()):
            if hasattr(tp, "name"):
                tp_names.add(tp.name)
            for bound_attr in ("bound", "default_value"):
                bval = getattr(tp, bound_attr, None)
                if bval is not None:
                    self._scopes.append(("comp", tp_names))
                    self._global_scopes.append(set())
                    self.visit(bval)
                    self._global_scopes.pop()
                    self._scopes.pop()
        if tp_names:
            self._scopes.append(("comp", tp_names))
            self._global_scopes.append(set())
        for base in node.bases:
            self.visit(base)
        for kw in node.keywords:
            self.visit(kw.value)
        if tp_names:
            self._global_scopes.pop()
            self._scopes.pop()

        self._bind(node.name)

        self._scopes.append(("class", set(tp_names)))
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
        self._scopes.append(("func", local))
        self._global_scopes.append(set())
        self.visit(node.body)
        self._global_scopes.pop()
        self._scopes.pop()

    def _visit_comprehension(self, elt_nodes: list[ast.AST], generators: list[ast.comprehension]) -> None:
        if generators:
            self.visit(generators[0].iter)
        self._scopes.append(("comp", set()))
        self._global_scopes.append(set())
        for idx, gen in enumerate(generators):
            if idx > 0:
                self.visit(gen.iter)
            self._visit_target(gen.target)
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
            if len(self._scopes) == 1 and not self._is_bound(rn):
                self.mutates.add(rn)
        if isinstance(node.target, (ast.Attribute, ast.Subscript)):
            self.visit(node.target)

    def visit_Delete(self, node: ast.Delete) -> None:
        for target in node.targets:
            self._visit_del_target(target)

    def visit_NamedExpr(self, node: ast.NamedExpr) -> None:
        self.visit(node.value)
        for name in _extract_target_names(node.target):
            self._bind_non_comp(name)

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
        self.visit(node.value)

    def visit_For(self, node: ast.For) -> None:
        self.visit(node.iter)
        self._visit_target(node.target)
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
                self._visit_target(item.optional_vars)
        for stmt in node.body:
            self.visit(stmt)

    def visit_AsyncWith(self, node: ast.AsyncWith) -> None:
        self.visit_With(node)  # type: ignore[arg-type]

    def visit_ExceptHandler(self, node: ast.ExceptHandler) -> None:
        if node.type is not None:
            self.visit(node.type)
        # In Python 3, `except E as e:` deletes `e` on exit, so never add to module defs
        if node.name:
            self._scopes[-1][1].add(node.name)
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
        return set(), set(), set(), False
    final_uses = analyzer.uses | (analyzer._func_uses - analyzer.defs)
    return analyzer.defs, final_uses, analyzer.mutates, analyzer.has_star_import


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
    mutator_owners: dict[int, set[int]] = {}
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
                    if d < m <= cur and sym in mutates_map.get(m, ()):
                        if m < cur:
                            deps_of_cur.add(m)
                            direct_deps.setdefault(m, set()).add(d)
                        mutator_owners.setdefault(m, set()).add(d)
                        if m < cur and m not in prereqs and m not in target_set:
                            prereqs.add(m)
                            worklist.append(m)
                for j in all_cells:
                    if d < j < cur and star_map.get(j, False):
                        deps_of_cur.add(j)
                        if j not in prereqs and j not in target_set:
                            prereqs.add(j)
                            worklist.append(j)
            else:
                for j in all_cells:
                    if j < cur and star_map.get(j, False):
                        deps_of_cur.add(j)
                        if j not in prereqs and j not in target_set:
                            prereqs.add(j)
                            worklist.append(j)
                        for m in all_cells:
                            if j < m <= cur and sym in mutates_map.get(m, ()):
                                if m < cur:
                                    deps_of_cur.add(m)
                                    direct_deps.setdefault(m, set()).add(j)
                                mutator_owners.setdefault(m, set()).add(j)
                                if m < cur and m not in prereqs and m not in target_set:
                                    prereqs.add(m)
                                    worklist.append(m)

    directly_dirty = {
        p
        for p in (prereqs | target_set)
        if executed_hashes.get(p) != _code_hash(all_cells.get(p, ""))
    }
    dirty: set[int] = set(directly_dirty)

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
            if any(u in dirty for u in deps):
                dirty.add(p)
                changed = True
            elif cell_exec_seq is not None and any(
                cell_exec_seq.get(u, 0) > cell_exec_seq.get(p, 0)
                for u in deps
            ):
                dirty.add(p)
                changed = True

    needed_deps = sorted(dirty - target_set)
    is_ascending = len(set(targets)) == len(targets) and list(targets) == sorted(targets)
    if is_ascending:
        plan = sorted(set(needed_deps) | target_set)
    else:
        plan = needed_deps + list(targets)
    return needed_deps, plan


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
        repo_root: str = "",
    ) -> None:
        self.notebook_path = notebook_path
        self.repo_root = repo_root
        self.kernel_id = kernel_id
        self.km = km
        self.client = client
        self.lock = threading.Lock()
        self.shell_lock = threading.Lock()
        self.stop_event = threading.Event()
        self.interrupt_event = threading.Event()
        self.restarting_event = threading.Event()
        self.msg_to_cell: dict[str, int] = {}
        self.idle_events: dict[str, threading.Event] = {}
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

    def invalidate_import_caches(self) -> None:
        """Refresh Python's import caches in the live kernel after installing packages."""
        with self.batch_lock:
            with self.exec_lock:
                if (
                    self.stop_event.is_set()
                    or self.restarting_event.is_set()
                    or _SHUTTING_DOWN.is_set()
                    or not self.km.is_alive()
                ):
                    return
                with self.shell_lock:
                    if self.stop_event.is_set() or self.restarting_event.is_set():
                        return
                    try:
                        msg_id = self.client.execute(
                            "import importlib; importlib.invalidate_caches()",
                            silent=True,
                            store_history=False,
                        )
                    except Exception:
                        return
                deadline = time.monotonic() + 3.0
                while (
                    time.monotonic() < deadline
                    and not _SHUTTING_DOWN.is_set()
                    and not self.restarting_event.is_set()
                    and not self.stop_event.is_set()
                ):
                    with self.shell_lock:
                        try:
                            reply = self.client.get_shell_msg(timeout=0.05)
                        except queue.Empty:
                            reply = None
                        except Exception:
                            break
                    if reply is None:
                        if not self.km.is_alive():
                            break
                        continue
                    if (reply.get("parent_header") or {}).get("msg_id") == msg_id:
                        break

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

            if not isinstance(msg, dict):
                continue
            try:
                self._handle_iopub_msg(msg)
            except Exception:
                pass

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

        next_comm_update: tuple[str, dict[str, t.Any]] | None = None
        if msg_type == "status":
            state = content.get("execution_state")
            if state == "idle":
                if idle_ev is not None:
                    idle_ev.set()
                with self.lock:
                    if self._comm_busy and (
                        (parent_id is not None and parent_id == self._active_comm_msg_id)
                        or (self._active_comm_msg_id is None and parent_id is not None)
                    ):
                        self._comm_busy = False
                        self._active_comm_msg_id = None
                        if self._pending_comm_updates:
                            next_comm_update = self._pending_comm_updates.popitem(last=False)
            if next_comm_update is not None:
                self._dispatch_comm_update(next_comm_update[0], next_comm_update[1])
            return

        if msg_type == "clear_output":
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
                return
            if cell_num is not None:
                emit(
                    {
                        "event": "cell_clear_output",
                        "notebook": self.notebook_path,
                        "cell_num": cell_num,
                        "wait": wait,
                    }
                )
            return

        if msg_type in ("stream", "display_data", "execute_result", "error"):
            if msg_type == "error" and parent_id:
                with self.lock:
                    self.msg_last_error[parent_id] = (
                        str(content.get("ename") or ""),
                        str(content.get("evalue") or ""),
                    )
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
                if ocid in self.output_comm_capturing:
                    self.output_comm_dirty[ocid] = True
                else:
                    self._emit_output_comm_update(ocid)
                return
            if out is not None and cell_num is not None:
                emit(
                    {
                        "event": "cell_output",
                        "notebook": self.notebook_path,
                        "cell_num": cell_num,
                        "output": out,
                    }
                )
            return

        if msg_type == "comm_open":
            data = content.get("data")
            if not isinstance(data, dict):
                data = {}
            cid = content.get("comm_id", "")
            state = data.get("state")
            if not isinstance(state, dict):
                state = {}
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
            return

        if msg_type == "comm_msg":
            data = content.get("data")
            if not isinstance(data, dict):
                data = {}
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
            return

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
            self.output_comm_capturing.discard(cid)
            self.output_comm_dirty.pop(cid, None)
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
            if (
                _SHUTTING_DOWN.is_set()
                or self.stop_event.is_set()
                or self.restarting_event.is_set()
            ):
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
                if self.stop_event.is_set() or self.restarting_event.is_set():
                    return "error"
                with self.lock:
                    msg_id = self.client.execute(code, silent=False, store_history=True)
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
                reply = None
                with self.shell_lock:
                    if self.stop_event.is_set() or self.restarting_event.is_set():
                        break
                    try:
                        reply = self.client.get_shell_msg(timeout=0.05)
                    except queue.Empty:
                        reply = None
                    except Exception as exc:
                        reply_error = {
                            "output_type": "error",
                            "ename": "KernelError",
                            "evalue": str(exc),
                            "traceback": [str(exc)],
                        }
                        break

                if reply is None:
                    if not self.km.is_alive():
                        reply_error = {
                            "output_type": "error",
                            "ename": "KernelDied",
                            "evalue": "Jupyter kernel process terminated unexpectedly",
                            "traceback": ["Jupyter kernel process terminated unexpectedly"],
                        }
                        break
                    time.sleep(0.01)
                    continue

                if (reply.get("parent_header") or {}).get("msg_id") == msg_id:
                    rc = reply.get("content") or {}
                    rstatus = rc.get("status", "error")
                    status = "ok" if rstatus == "ok" else "error"
                    execution_count = rc.get("execution_count")
                    break

            if (
                not self.restarting_event.is_set()
                and not self.stop_event.is_set()
                and self.km.is_alive()
            ):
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

    def _dispatch_comm_update(self, comm_id: str, state: dict[str, t.Any]) -> None:
        with self.shell_lock:
            if self.stop_event.is_set() or self.restarting_event.is_set():
                return
            with self.lock:
                now = time.monotonic()
                if self._comm_busy and (now - self._active_comm_ts) < 5.0:
                    cur = self._pending_comm_updates.get(comm_id)
                    if cur is None:
                        self._pending_comm_updates[comm_id] = dict(state)
                    else:
                        cur.update(state)
                        self._pending_comm_updates.move_to_end(comm_id)
                    return
                data = {"method": "update", "state": state, "buffer_paths": []}
                msg = self.client.session.msg(
                    "comm_msg", content={"comm_id": comm_id, "data": data}
                )
                msg_id = (
                    (msg.get("header") or {}).get("msg_id")
                    if isinstance(msg, dict)
                    else None
                )
                self._comm_busy = True
                self._active_comm_msg_id = msg_id
                self._active_comm_ts = now
            self.client.shell_channel.send(msg)

    def send_comm_update(self, comm_id: str, state: dict[str, t.Any]) -> None:
        if self.stop_event.is_set() or self.restarting_event.is_set():
            return
        with self.lock:
            now = time.monotonic()
            if self._comm_busy and (now - self._active_comm_ts) < 5.0:
                cur = self._pending_comm_updates.get(comm_id)
                if cur is None:
                    self._pending_comm_updates[comm_id] = dict(state)
                else:
                    cur.update(state)
                    self._pending_comm_updates.move_to_end(comm_id)
                return
        self._dispatch_comm_update(comm_id, state)

    def send_comm_custom(self, comm_id: str, content: dict[str, t.Any]) -> None:
        if self.stop_event.is_set() or self.restarting_event.is_set():
            return
        data = {"method": "custom", "content": content}
        with self.shell_lock:
            if self.stop_event.is_set() or self.restarting_event.is_set():
                return
            msg = self.client.session.msg(
                "comm_msg", content={"comm_id": comm_id, "data": data}
            )
            self.client.shell_channel.send(msg)

    def interrupt(self) -> None:
        self.interrupt_event.set()
        with self.lock:
            self._pending_comm_updates.clear()
            self._comm_busy = False
            self._active_comm_msg_id = None
        self.km.interrupt_kernel()

    def close(self) -> None:
        self.stop_event.set()
        with self.lock:
            self._pending_comm_updates.clear()
            self._comm_busy = False
            self._active_comm_msg_id = None
        try:
            self.client.stop_channels()
        except Exception:
            pass
        if (
            self.iopub_thread.is_alive()
            and threading.current_thread() is not self.iopub_thread
        ):
            self.iopub_thread.join(timeout=1.5)


_TMP_TAG = f"pyo.nvim-{os.getuid()}" if hasattr(os, "getuid") else "pyo.nvim"
PYO_TMP_ROOT = os.path.join(tempfile.gettempdir(), _TMP_TAG)


def _is_pid_alive(pid: int) -> bool:
    if pid <= 1:
        return False
    if os.name == "nt":
        try:
            import ctypes

            process_query_limited = 0x1000
            still_active = 259
            handle = ctypes.windll.kernel32.OpenProcess(  # type: ignore[attr-defined]
                process_query_limited, False, int(pid)
            )
            if not handle:
                return False
            try:
                code = ctypes.c_ulong()
                if ctypes.windll.kernel32.GetExitCodeProcess(  # type: ignore[attr-defined]
                    handle, ctypes.byref(code)
                ):
                    return code.value == still_active
                return True
            finally:
                ctypes.windll.kernel32.CloseHandle(handle)  # type: ignore[attr-defined]
        except Exception:
            return True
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

    def __init__(
        self,
        requirements_file: str | None = None,
        cache_enabled: bool | None = None,
        cache_dir: str | None = None,
    ) -> None:
        _SHUTTING_DOWN.clear()
        os.makedirs(PYO_TMP_ROOT, exist_ok=True)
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
        if raw_cdir and str(raw_cdir).strip():
            self._cache_dir = os.path.abspath(os.path.expanduser(str(raw_cdir).strip()))
        else:
            self._cache_dir = os.path.abspath(os.path.expanduser("~/.cache/nvim/pyo"))
        self._cache_venvs_dir = os.path.join(self._cache_dir, "venvs")
        self._cache_map_path = os.path.join(self._cache_dir, "venv_cache.json")
        self._cache_file_lock = threading.Lock()

        self._session_dir = os.path.join(
            PYO_TMP_ROOT, f"session-{os.getpid()}-{uuid.uuid4().hex[:8]}"
        )
        self._conn_dir = os.path.join(self._session_dir, "kernels")
        self._ephemeral_root = os.path.join(self._session_dir, "venvs")
        os.makedirs(self._conn_dir, exist_ok=True)
        os.makedirs(self._ephemeral_root, exist_ok=True)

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

    def _cache_venv_dir_for(self, canon_root: str) -> str:
        digest = hashlib.sha256(canon_root.encode("utf-8", errors="replace")).hexdigest()[:16]
        slug = re.sub(r"[^A-Za-z0-9_.-]+", "_", os.path.basename(canon_root) or "root")[:24]
        return os.path.join(self._cache_venvs_dir, f"{slug}-{digest}")

    def _read_cache_map(self) -> dict[str, t.Any]:
        with self._cache_file_lock:
            if not os.path.isfile(self._cache_map_path):
                return {}
            try:
                with open(self._cache_map_path, "r", encoding="utf-8") as fh:
                    data = json.load(fh)
                return data if isinstance(data, dict) else {}
            except Exception:
                return {}

    def _write_cache_map(self, data: dict[str, t.Any]) -> None:
        with self._cache_file_lock:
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

    def _get_nb_lock(self, norm: str) -> threading.Lock:
        with self.session_lock:
            lk = self._nb_locks.get(norm)
            if lk is None:
                lk = threading.Lock()
                self._nb_locks[norm] = lk
            return lk

    def _get_repo_lock(self, repo_root: str) -> threading.Lock:
        with self._venv_lock:
            lk = self._repo_locks.get(repo_root)
            if lk is None:
                lk = threading.Lock()
                self._repo_locks[repo_root] = lk
            return lk

    def _safe_shutdown_kernel(self, kernel_id: str) -> None:
        try:
            self.mkm.shutdown_kernel(kernel_id, now=True)
        except Exception:
            pass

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
            if _SHUTTING_DOWN.is_set() or self._in_shutdown:
                shutting_down = True
            else:
                shutting_down = False
                self._active_procs.add(proc)
        if shutting_down:
            try:
                if os.name != "nt" and hasattr(os, "killpg"):
                    os.killpg(proc.pid, signal.SIGKILL)
                else:
                    proc.kill()
            except Exception:
                proc.kill()
            proc.wait()
            raise RuntimeError("pyo server is shutting down")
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

    def _install_venv_deps(
        self,
        venv_dir: str,
        venv_py: str,
        req_file: str | None,
        repo_root: str,
        uv_bin: str | None,
    ) -> None:
        if uv_bin:
            rc1, out1, err1 = self._run_tracked(
                [uv_bin, "venv", "--seed", "--python", sys.executable, venv_dir],
                timeout=60,
                cwd=repo_root,
            )
            if rc1 != 0:
                raise RuntimeError(err1.strip() or out1.strip())
            if req_file:
                # Install -r req_file alone first so --require-hashes files work cleanly.
                rc2, out2, err2 = self._run_tracked(
                    [uv_bin, "pip", "install", "--python", venv_py, "-r", req_file],
                    timeout=600,
                    cwd=repo_root,
                )
                if rc2 != 0:
                    raise RuntimeError(err2.strip() or out2.strip())
            rc_chk, _, _ = self._run_tracked(
                [venv_py, "-c", "import ipykernel"],
                timeout=30,
                cwd=repo_root,
            )
            if rc_chk != 0:
                rc3, out3, err3 = self._run_tracked(
                    [uv_bin, "pip", "install", "--python", venv_py, "ipykernel"],
                    timeout=300,
                    cwd=repo_root,
                )
                if rc3 != 0:
                    raise RuntimeError(err3.strip() or out3.strip())
            return

        rc1, out1, err1 = self._run_tracked(
            [sys.executable, "-m", "venv", venv_dir],
            timeout=60,
            cwd=repo_root,
        )
        if rc1 != 0:
            raise RuntimeError(err1.strip() or out1.strip())
        if req_file:
            rc2, out2, err2 = self._run_tracked(
                [venv_py, "-m", "pip", "install", "-r", req_file],
                timeout=600,
                cwd=repo_root,
            )
            if rc2 != 0:
                raise RuntimeError(err2.strip() or out2.strip())
        rc_chk, _, _ = self._run_tracked(
            [venv_py, "-c", "import ipykernel"],
            timeout=30,
            cwd=repo_root,
        )
        if rc_chk != 0:
            rc3, out3, err3 = self._run_tracked(
                [venv_py, "-m", "pip", "install", "ipykernel"],
                timeout=300,
                cwd=repo_root,
            )
            if rc3 != 0:
                raise RuntimeError(err3.strip() or out3.strip())

    def _ensure_session_venv(self, repo_root: str, norm_nb: str) -> str | None:
        canon_root = os.path.realpath(repo_root)
        req_file = (
            os.path.join(canon_root, self._requirements_file)
            if self._requirements_file
            else ""
        )
        has_req = bool(req_file and os.path.isfile(req_file))
        req_arg = req_file if has_req else None

        with self._get_repo_lock(canon_root):
            with self._venv_lock:
                cached = self._repo_venvs.get(canon_root)
            if cached and os.path.isfile(cached) and os.access(cached, os.X_OK):
                if not self._cache_enabled or _is_valid_venv(os.path.dirname(os.path.dirname(cached)), cached):
                    return cached
                with self._venv_lock:
                    self._repo_venvs.pop(canon_root, None)

            if _SHUTTING_DOWN.is_set():
                return None

            if self._cache_enabled:
                cmap = self._read_cache_map()
                entry = cmap.get(canon_root)
                if isinstance(entry, dict):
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
                        emit(
                            {
                                "event": "ephemeral_venv_ready",
                                "notebook": norm_nb,
                                "repo_root": canon_root,
                                "venv_dir": c_dir,
                                "python": c_py,
                                "cached": True,
                            }
                        )
                        return c_py
                    # Broken/stale cache dir inside cache_venvs_dir -> clean before rebuilding
                    real_cache_venvs = os.path.realpath(self._cache_venvs_dir)
                    if c_dir and os.path.realpath(c_dir).startswith(real_cache_venvs + os.sep):
                        shutil.rmtree(c_dir, ignore_errors=True)

                os.makedirs(self._cache_venvs_dir, exist_ok=True)
                venv_dir = self._cache_venv_dir_for(canon_root)
                if os.path.exists(venv_dir):
                    shutil.rmtree(venv_dir, ignore_errors=True)
                os.makedirs(venv_dir, exist_ok=True)
            else:
                venv_dir = tempfile.mkdtemp(prefix="venv-", dir=self._ephemeral_root)

            if has_req:
                emit(
                    {
                        "event": "status_info",
                        "notebook": norm_nb,
                        "message": (
                            f"pyo: installing {os.path.basename(req_file)} into "
                            + ("cached session venv..." if self._cache_enabled else "ephemeral session venv...")
                        ),
                    }
                )

            uv_bin = _find_uv()
            venv_py = _venv_python(venv_dir)

            try:
                if uv_bin:
                    try:
                        self._install_venv_deps(venv_dir, venv_py, req_arg, canon_root, uv_bin)
                    except Exception:
                        if _SHUTTING_DOWN.is_set() or self._in_shutdown:
                            raise
                        shutil.rmtree(venv_dir, ignore_errors=True)
                        os.makedirs(venv_dir, exist_ok=True)
                        self._install_venv_deps(venv_dir, venv_py, req_arg, canon_root, None)
                else:
                    self._install_venv_deps(venv_dir, venv_py, req_arg, canon_root, None)

                if _SHUTTING_DOWN.is_set():
                    if not self._cache_enabled:
                        shutil.rmtree(venv_dir, ignore_errors=True)
                    return None

                with self._venv_lock:
                    self._repo_venvs[canon_root] = venv_py
                if self._cache_enabled:
                    cmap = self._read_cache_map()
                    cmap[canon_root] = {
                        "venv_dir": venv_dir,
                        "python": venv_py,
                        "created_at": int(time.time()),
                    }
                    self._write_cache_map(cmap)
                emit(
                    {
                        "event": "ephemeral_venv_ready",
                        "notebook": norm_nb,
                        "repo_root": canon_root,
                        "venv_dir": venv_dir,
                        "python": venv_py,
                        "cached": self._cache_enabled,
                    }
                )
                return venv_py
            except Exception as exc:
                if not _SHUTTING_DOWN.is_set():
                    lines = [l for l in str(exc).splitlines() if l.strip()]
                    snippet = "; ".join(lines[-3:])[:240]
                    label = (
                        f"installing {os.path.basename(req_file)}"
                        if has_req
                        else "creating session venv"
                    )
                    emit(
                        {
                            "event": "server_warn",
                            "notebook": norm_nb,
                            "message": (
                                f"pyo: failed {label} ({snippet}); "
                                "falling back to pyo runtime kernel"
                            ),
                        }
                    )
                shutil.rmtree(venv_dir, ignore_errors=True)
                return None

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

        norm = os.path.abspath(target_path) if target_path else os.getcwd()
        if os.path.isdir(norm):
            repo_root = os.path.realpath(norm)
        else:
            repo_root = os.path.realpath(find_repo_root(norm))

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
        with self._get_repo_lock(repo_root):
            cmds: list[list[str]] = []
            for rf in clean_reqs:
                cmds.append(["-r", rf])
            if clean_pkgs:
                cmds.append(list(clean_pkgs))

            for args in cmds:
                if _SHUTTING_DOWN.is_set() or self._in_shutdown:
                    return False, "pyo: server is shutting down"
                ok_uv = False
                if uv_bin:
                    rc_u, _o_u, err_u = self._run_tracked(
                        [uv_bin, "pip", "install", "--python", venv_py, *args],
                        timeout=600,
                        cwd=repo_root,
                    )
                    if rc_u == 0:
                        ok_uv = True
                    else:
                        # Fall back to pip only if pip exists in venv, otherwise report uv error
                        rc_pip_chk, _, _ = self._run_tracked(
                            [venv_py, "-m", "pip", "--version"],
                            timeout=15,
                            cwd=repo_root,
                        )
                        if rc_pip_chk != 0:
                            tail = (err_u.strip().splitlines() or ["uv pip install failed"])[-1]
                            return False, f"pyo: :Jinstall failed ({tail})"
                if not ok_uv:
                    rc_p, out_p, err_p = self._run_tracked(
                        [venv_py, "-m", "pip", "install", *args],
                        timeout=600,
                        cwd=repo_root,
                    )
                    if rc_p != 0:
                        lines = [l for l in (err_p or out_p).splitlines() if l.strip()]
                        tail = lines[-1] if lines else "pip install failed"
                        return False, f"pyo: :Jinstall failed ({tail})"

        with self.session_lock:
            live_sessions = [
                s for s in self.sessions.values()
                if s.repo_root == repo_root and s.km.is_alive()
            ]
        for s in live_sessions:
            s.invalidate_import_caches()

        return True, "pyo: installed " + " ".join(desc_parts) + " into ephemeral session venv"

    def ensure_session(
        self, notebook_path: str, kernelspec: str | None = None
    ) -> NotebookKernelSession:
        norm = os.path.abspath(notebook_path)
        with self._get_nb_lock(norm):
            with self.session_lock:
                if _SHUTTING_DOWN.is_set():
                    raise RuntimeError("pyo server is shutting down")
                existing = self.sessions.get(norm)
                if existing is not None and existing.km.is_alive():
                    return existing
                if existing is not None:
                    self.sessions.pop(norm, None)
                    existing.close()
                    self._safe_shutdown_kernel(existing.kernel_id)

            repo_root = os.path.realpath(find_repo_root(norm))
            eph_py = self._ensure_session_venv(repo_root, norm)
            if eph_py:
                py_override = eph_py
                desc = f"ephemeral:{os.path.basename(repo_root) or 'session'}"
            else:
                py_override = sys.executable
                desc = sys.executable

            nb_dir = os.path.dirname(norm) or os.getcwd()
            env = build_kernel_env(norm, repo_root)

            if _SHUTTING_DOWN.is_set():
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
                try:
                    client.stop_channels()
                except Exception:
                    pass
                self._safe_shutdown_kernel(kid)
                raise

            if _SHUTTING_DOWN.is_set():
                try:
                    client.stop_channels()
                except Exception:
                    pass
                self._safe_shutdown_kernel(kid)
                raise RuntimeError("pyo server is shutting down")

            sess = NotebookKernelSession(norm, kid, km, client, repo_root=repo_root)
            with self.session_lock:
                if _SHUTTING_DOWN.is_set():
                    self.session_lock.release()
                    try:
                        sess.close()
                        self._safe_shutdown_kernel(kid)
                    finally:
                        self.session_lock.acquire()
                    raise RuntimeError("pyo server is shutting down")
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
        with self._get_nb_lock(norm):
            with self.session_lock:
                if _SHUTTING_DOWN.is_set():
                    raise RuntimeError("pyo server is shutting down")
                sess = self.sessions.get(norm)

            if sess is not None and sess.km.is_alive():
                sess.interrupt_event.set()
                sess.restarting_event.set()
                with sess.lock:
                    for ev in sess.idle_events.values():
                        ev.set()
                with sess.exec_lock:
                    sess.close()
                    client = None
                    try:
                        sess.km.restart_kernel(now=True)
                        client = sess.km.client()
                        client.start_channels()
                        client.wait_for_ready(timeout=30)
                        if _SHUTTING_DOWN.is_set():
                            raise RuntimeError("pyo server is shutting down")
                        new_sess = NotebookKernelSession(
                            norm, sess.kernel_id, sess.km, client, repo_root=sess.repo_root
                        )
                        with self.session_lock:
                            if _SHUTTING_DOWN.is_set():
                                raise RuntimeError("pyo server is shutting down")
                            self.sessions[norm] = new_sess
                        return new_sess
                    except Exception:
                        if client is not None:
                            try:
                                client.stop_channels()
                            except Exception:
                                pass
                        with self.session_lock:
                            if self.sessions.get(norm) is sess:
                                self.sessions.pop(norm, None)
                        self._safe_shutdown_kernel(sess.kernel_id)
                        raise

            with self.session_lock:
                stale = self.sessions.pop(norm, None)
            if stale is not None:
                stale.close()
                self._safe_shutdown_kernel(stale.kernel_id)

        return self.ensure_session(norm, kernelspec)

    def shutdown_all(self) -> None:
        self._in_shutdown = True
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
                            try:
                                proc.kill()
                            except Exception:
                                pass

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


class _ShutdownSignal(BaseException):
    """Raised in main thread from OS signals so locks unwind before cleanup."""


def _cleanup() -> None:
    if _SERVER is not None:
        _SERVER.shutdown_all()


def main() -> int:
    global _SERVER
    _SERVER = PyoServer()
    atexit.register(_cleanup)

    def _on_sig(_signum: int, _frame: t.Any) -> None:
        if _SERVER is not None and _SERVER._in_shutdown:
            return
        raise _ShutdownSignal()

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
            if cur_ppid != initial_ppid or (initial_ppid > 1 and not _is_pid_alive(initial_ppid)):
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

    try:
        while not _SHUTTING_DOWN.is_set():
            stdin_buf = getattr(sys.stdin, "buffer", None)
            if stdin_buf is not None:
                raw_bytes = stdin_buf.readline()
                if not raw_bytes:
                    break
                line = raw_bytes.decode("utf-8", errors="replace")
            else:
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

            if not isinstance(req, dict):
                emit({"event": "server_error", "error": "Request must be a JSON object"})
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
                notebook = str(req.get("notebook") or "")
                try:
                    cell_num = int(req.get("cell_num", 0))
                except (TypeError, ValueError):
                    emit({"id": req_id, "event": "server_error", "error": "Invalid cell_num"})
                    continue
                code = str(req.get("code") or "")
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
                        with sess.batch_lock:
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
                notebook = str(req.get("notebook") or "")
                if not notebook:
                    emit({"id": req_id, "event": "server_error", "error": "Invalid batch payload: missing 'notebook'"})
                    continue
                raw_targets = req.get("targets")
                if raw_targets is None:
                    raw_targets = []
                if not isinstance(raw_targets, list):
                    emit({"id": req_id, "event": "server_error", "error": "Invalid batch payload: 'targets' must be a list"})
                    continue
                raw_all = req.get("all_cells")
                if raw_all is None:
                    raw_all = {}
                if not isinstance(raw_all, dict):
                    emit({"id": req_id, "event": "server_error", "error": "Invalid batch payload: 'all_cells' must be an object"})
                    continue
                try:
                    targets = [int(x) for x in raw_targets]
                    all_cells = {int(k): str(v) for k, v in raw_all.items()}
                except (TypeError, ValueError) as exc:
                    emit({"id": req_id, "event": "server_error", "error": f"Invalid batch payload: {exc}"})
                    continue
                resolve_deps = bool(req.get("resolve_deps", True))
                stop_on_error = bool(req.get("stop_on_error", True))
                auto_install = bool(req.get("auto_install", False))
                kernelspec = req.get("kernelspec")

                def _run_batch(
                    nb: str = notebook,
                    tgts: list[int] = targets,
                    cells_map: dict[int, str] = all_cells,
                    do_deps: bool = resolve_deps,
                    stop_err: bool = stop_on_error,
                    do_auto: bool = auto_install,
                    ks: str | None = kernelspec,
                    rid: t.Any = req_id,
                ) -> None:
                    norm_nb = os.path.abspath(nb) if nb else ""
                    plan = list(tgts)
                    all_ok = True
                    current_cn = plan[0] if plan else 0
                    try:
                        sess = _SERVER.ensure_session(nb, ks)
                        with sess.batch_lock:
                            sess.interrupt_event.clear()
                            if sess.last_all_cells:
                                removed_or_changed = [
                                    k for k, prev_src in sess.last_all_cells.items()
                                    if k not in cells_map or cells_map.get(k) != prev_src
                                ]
                                if removed_or_changed and any(k not in cells_map for k in sess.last_all_cells):
                                    min_k = min(removed_or_changed)
                                    vanished_syms: set[str] = set()
                                    for k in removed_or_changed:
                                        d_v, _, m_v, _ = analyze_cell_ast(sess.last_all_cells[k])
                                        vanished_syms |= d_v | m_v
                                    for k in list(sess.executed_hashes):
                                        if k >= min_k or k not in cells_map:
                                            sess.executed_hashes.pop(k, None)
                                            sess.cell_exec_seq.pop(k, None)
                                        elif vanished_syms:
                                            d_e, _, _, _ = analyze_cell_ast(cells_map.get(k, ""))
                                            if d_e & vanished_syms:
                                                sess.executed_hashes.pop(k, None)
                                                sess.cell_exec_seq.pop(k, None)
                            sess.last_all_cells = dict(cells_map)

                            if do_deps:
                                deps, plan = resolve_execution_plan(
                                    cells_map, tgts, sess.executed_hashes, sess.cell_exec_seq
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
                                current_cn = cn
                                if (
                                    sess.interrupt_event.is_set()
                                    or sess.restarting_event.is_set()
                                ):
                                    all_ok = False
                                    break
                                code = cells_map.get(cn, "")
                                attempted_pkgs: set[str] = set()
                                retries = 0
                                while True:
                                    st = sess.execute_cell(rid, cn, code)
                                    if (
                                        sess.interrupt_event.is_set()
                                        or sess.restarting_event.is_set()
                                        or _SHUTTING_DOWN.is_set()
                                    ):
                                        break
                                    if st == "ok" or not do_auto or retries >= 10:
                                        break
                                    err_info = sess.last_cell_error
                                    if not err_info:
                                        break
                                    missing_mod = _extract_missing_module(err_info[0], err_info[1])
                                    if not missing_mod:
                                        break
                                    pkg = _resolve_pypi_package(missing_mod)
                                    if pkg in attempted_pkgs:
                                        break
                                    attempted_pkgs.add(pkg)
                                    retries += 1
                                    emit(
                                        {
                                            "event": "status_info",
                                            "notebook": norm_nb,
                                            "message": f"pyo: auto-installing {pkg} for cell {cn}...",
                                        }
                                    )
                                    ok_i, msg_i = _SERVER.install_packages(nb, [pkg], [])
                                    if not ok_i:
                                        emit(
                                            {
                                                "event": "server_warn",
                                                "notebook": norm_nb,
                                                "message": msg_i,
                                            }
                                        )
                                        break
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
                        emit(
                            {
                                "id": rid,
                                "event": "cell_output",
                                "notebook": norm_nb,
                                "cell_num": current_cn,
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
                                "cell_num": current_cn,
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
            elif cmd == "prepare_root":
                nb = str(req.get("notebook") or "")

                def _do_prepare(target_path: str = nb, rid: t.Any = req_id) -> None:
                    norm_target = os.path.abspath(target_path) if target_path else os.getcwd()
                    if os.path.isdir(norm_target):
                        root_raw = norm_target
                    else:
                        root_raw = find_repo_root(norm_target)
                    canon_root = os.path.realpath(root_raw)
                    if not _SERVER._cache_enabled:
                        emit(
                            {
                                "id": rid,
                                "event": "root_prepared",
                                "notebook": norm_target,
                                "repo_root": canon_root,
                                "ok": True,
                            }
                        )
                        return
                    try:
                        venv_py = _SERVER._ensure_session_venv(canon_root, norm_target)
                        emit(
                            {
                                "id": rid,
                                "event": "root_prepared",
                                "notebook": norm_target,
                                "repo_root": canon_root,
                                "ok": venv_py is not None,
                            }
                        )
                    except Exception as exc:
                        emit(
                            {
                                "id": rid,
                                "event": "root_prepared",
                                "notebook": norm_target,
                                "repo_root": canon_root,
                                "ok": False,
                                "error": str(exc),
                            }
                        )

                threading.Thread(target=_do_prepare, daemon=True).start()
            elif cmd == "interrupt":
                nb = str(req.get("notebook") or "")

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
                nb = str(req.get("notebook") or "")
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
            elif cmd == "install_packages":
                nb = str(req.get("notebook") or "")
                raw_pkgs = req.get("packages")
                raw_reqs = req.get("req_files")
                if raw_pkgs is None:
                    raw_pkgs = []
                if raw_reqs is None:
                    raw_reqs = []
                if not isinstance(raw_pkgs, list) or not isinstance(raw_reqs, list):
                    emit(
                        {
                            "id": req_id,
                            "event": "install_done",
                            "notebook": os.path.abspath(nb) if nb else "",
                            "ok": False,
                            "error": "Invalid install payload: 'packages' and 'req_files' must be lists",
                        }
                    )
                    continue
                if any(not isinstance(p, str) for p in raw_pkgs) or any(
                    not isinstance(r, str) for r in raw_reqs
                ):
                    emit(
                        {
                            "id": req_id,
                            "event": "install_done",
                            "notebook": os.path.abspath(nb) if nb else "",
                            "ok": False,
                            "error": "Invalid install payload: package entries must be strings",
                        }
                    )
                    continue

                def _do_install(
                    target_path: str = nb,
                    pkgs: list[str] = list(raw_pkgs),
                    rfiles: list[str] = list(raw_reqs),
                    rid: t.Any = req_id,
                ) -> None:
                    norm_target = os.path.abspath(target_path) if target_path else os.getcwd()
                    try:
                        ok, msg = _SERVER.install_packages(target_path, pkgs, rfiles)
                        payload: dict[str, t.Any] = {
                            "id": rid,
                            "event": "install_done",
                            "notebook": norm_target,
                            "ok": ok,
                            "message": msg,
                        }
                        if not ok:
                            payload["error"] = msg
                        emit(payload)
                    except Exception as exc:
                        emit(
                            {
                                "id": rid,
                                "event": "install_done",
                                "notebook": norm_target,
                                "ok": False,
                                "error": str(exc),
                            }
                        )

                threading.Thread(target=_do_install, daemon=True).start()
            elif cmd == "comm_update":
                sess = _SERVER.get_session(str(req.get("notebook") or ""))
                if sess is not None:
                    try:
                        sess.send_comm_update(
                            str(req.get("comm_id") or ""), req.get("state") or {}
                        )
                    except Exception as exc:
                        emit({"event": "server_error", "error": str(exc)})
            elif cmd == "comm_custom":
                sess = _SERVER.get_session(str(req.get("notebook") or ""))
                if sess is not None:
                    try:
                        sess.send_comm_custom(
                            str(req.get("comm_id") or ""), req.get("content") or {}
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
    except (_ShutdownSignal, KeyboardInterrupt):
        pass
    finally:
        _cleanup()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
