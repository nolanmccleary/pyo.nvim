"""Seed-reproducible Python fuzz suite covering _pyo_ipc, pyo_server, and pyo_driver."""

from __future__ import annotations

import base64
import importlib.util
import io
import json
import math
import os
import random
import tempfile
import threading
import time
import unittest

import _test_helpers as H  # noqa: E402
import _pyo_ipc  # noqa: E402
import pyo_driver  # noqa: E402

SEED = int(os.environ.get("PYO_FUZZ_SEED", "42"))
SCALE = max(1, int(os.environ.get("PYO_FUZZ_SCALE", "1")))

SERVER_DAEMON_FUZZ_CMDS = (
    "ping",
    "execute",
    "execute_batch",
    "prepare_root",
    "interrupt",
    "restart",
    "install_packages",
    "input_reply",
    "comm_update",
    "comm_custom",
)

DRIVER_DAEMON_FUZZ_CMDS = (
    "ping",
    "clear_cache",
    "list_fonts",
    "warmup",
    "render_blocks",
)

PY_TOKENS = [
    "x", "y", "z", "foo", "bar", "np", "plt", "_", "__name__",
    "=", "+=", " = 1", " = [1, 2]", "def f(a=1):\n    return a",
    "class C:\n    pass", "import math", "from os import path as p",
    "for i in range(3):\n    x += i", "[i for i in range(4)]",
    "{k: k for k in 'ab'}", "global x", "nonlocal y", "lambda a: a + 1",
    "try:\n    pass\nexcept Exception as e:\n    pass",
    "async def g():\n    await h()", "del x", "assert True",
    "@dec\ndef h(): pass", "(((", ")))", '"""', "'''", "\r", "\n", "\x00",
    "α = 1", "return 1", "%matplotlib inline", "!ls",
    "type Alias = list[int]", "except* ValueError:\n    pass",
]

LATEX_TOKENS = [
    "$", "$$", r"\frac{a}{b}", r"\sqrt{x}", r"\alpha", r"\beta", r"\gamma",
    r"\begin{equation}", r"\end{equation}", r"\begin{align*}", r"\end{align*}",
    r"\left(", r"\right)", r"\text{hi}", r"\mathbf{A}", r"\hat{x}", r"\bar{y}",
    r"\sum_{i=1}^n", r"\int_0^\infty", "{", "}", "^", "_", r"\\", "\n", "\r", "\x00",
    "  ", "x_1^2", r"\[", r"\]", r"\(", r"\)", "pyo:size=2.5", "pyo:size=nan",
]

GRAMMAR_ATOMS = [
    "x", "y", "z_i", "a^2", r"\alpha", r"\beta", r"\omega_m",
    r"\frac{a}{b}", r"\binom{n}{k}", r"\argmax_x f(x)", r"\Var(X)",
    r"\sqrt{x+1}", r"\textcolor{red}{t}", r"\hat{x}", r"\tilde{y}",
    r"\text{hi \& ok}", r"a \coloneqq b", r"x \xrightarrow{f} y",
    r"a \equiv b \pmod{n}", r"\cancel{u}", r"\underbrace{a+b}",
]
GRAMMAR_JOINERS = [" + ", " = ", r" \newline ", r" \\ ", r" \quad ", r" \implies "]


def _rand_py_cell(rng: random.Random) -> str:
    mode = rng.randint(0, 5)
    if mode == 0:
        snippets = [
            "a = 1", "b = a + 2", "c = foo(a)", "def foo(t):\n    return t * 2",
            "class Box:\n    v = 1", "import math as m", "res = [k for k in range(3)]",
            "for k in range(2):\n    b += k", "print(b)", "",
        ]
        return "\n".join(rng.choice(snippets) for _ in range(rng.randint(1, 6)))
    if mode == 1:
        return " ".join(rng.choice(PY_TOKENS) for _ in range(rng.randint(0, 20)))
    if mode == 2:
        d = rng.randint(50, 180)
        return "x = " + ("(" * d) + "1" + (")" * d)
    if mode == 3:
        return bytes(rng.randint(0, 255) for _ in range(rng.randint(0, 80))).decode("latin1")
    if mode == 4:
        return "x = '\x00'\n" + ("if True:\n" * rng.randint(1, 10))
    return ""


def _rand_obj(rng: random.Random, depth: int = 0) -> object:
    if depth >= 4:
        return rng.choice([None, True, False, 0, 1, -1, 1.5, float("nan"), float("inf"), float("-inf"), "s", "\n\x00"])
    kind = rng.randint(0, 8)
    if kind == 0:
        return [_rand_obj(rng, depth + 1) for _ in range(rng.randint(0, 4))]
    if kind == 1:
        return {str(rng.choice(["a", 1, "nan", "\x00"])): _rand_obj(rng, depth + 1) for _ in range(rng.randint(0, 4))}
    if kind == 2:
        return rng.choice([float("nan"), float("inf"), float("-inf"), 1e308, -1e308, 0.0])
    if kind == 3:
        return (1, float("nan"), {"k": {1, 2}})
    if kind == 4:
        return b"\x89PNG\r\n\x1a\n\xff\x00"
    if kind == 5:
        return object()
    return rng.choice([None, True, False, 42, "hello", "line\nbreak"])


def _rand_tex(rng: random.Random) -> str:
    return "".join(rng.choice(LATEX_TOKENS) for _ in range(rng.randint(0, 25)))


def _assert_json_strict(failures: list[str], obj: object, surface: str, cid: int | str) -> bool:
    try:
        json.loads(json.dumps(obj, allow_nan=False))
        return True
    except Exception as exc:
        failures.append(f"[{surface} #{cid}] non-JSON-safe output: {exc}")
        return False


def _format_buckets(failures: list[str]) -> str:
    seen: dict[str, int] = {}
    sample: dict[str, str] = {}
    for item in failures:
        head, _, tail = item.partition("] ")
        bucket = f"{head}]: {tail[:90]}"
        seen[bucket] = seen.get(bucket, 0) + 1
        sample.setdefault(bucket, item)
    lines = [f"{len(failures)} fuzz failure(s) in {len(seen)} bucket(s):"]
    for b, cnt in list(seen.items())[:15]:
        lines.append(f"  - ({cnt}x) {sample[b]}")
    return "\n".join(lines)


def tearDownModule() -> None:
    H.close_jupyter_event_loop()


class FuzzTests(unittest.TestCase):
    def setUp(self) -> None:
        pyo_driver._CACHE.clear()

    def tearDown(self) -> None:
        pyo_driver._CACHE.clear()

    def _require_server(self):
        if (
            importlib.util.find_spec("jupyter_client") is None
            or importlib.util.find_spec("ipykernel") is None
        ):
            self.skipTest("jupyter_client/ipykernel not installed")
        import pyo_server

        return pyo_server

    def test_fuzz_ipc_sanitize(self) -> None:
        rng = random.Random(SEED)
        failures: list[str] = []
        san_cases = 200 * SCALE
        for i in range(san_cases):
            obj = _rand_obj(rng)
            if i % 5 == 0:
                cyc_list: list[object] = []
                cyc_list.append(cyc_list)
                obj = {"cycle": cyc_list, "val": obj}
            elif i % 7 == 0:
                cyc_dict: dict[str, object] = {}
                cyc_dict["self"] = cyc_dict
                obj = cyc_dict
            _assert_json_strict(failures, _pyo_ipc._json_sanitize(obj), "ipc._json_sanitize", i)
        if failures:
            self.fail(_format_buckets(failures))
        print(f"FUZZ_IPC_OK scale={SCALE} san={san_cases}")

    def test_fuzz_server_ast_plan(self) -> None:
        srv = self._require_server()
        rng = random.Random(SEED + 1)
        failures: list[str] = []
        ast_cases = 200 * SCALE
        for i in range(ast_cases):
            n_cells = rng.randint(0, 12)
            all_cells = {c: _rand_py_cell(rng) for c in range(1, n_cells + 1)}
            if i % 7 == 0 and n_cells > 2:
                all_cells.pop(rng.randint(1, n_cells), None)
            targets = [rng.randint(0, n_cells + 2) for _ in range(rng.randint(0, 5))]
            executed_hashes: dict[int, str] = {}
            seq_map: dict[int, int] = {}
            for c, code in all_cells.items():
                res = srv.analyze_cell_ast(code)
                if not isinstance(res, tuple) or len(res) != 4:
                    failures.append(f"[server.analyze_cell_ast #{i}] unexpected return: {res!r}")
                h = srv._code_hash(code)
                if rng.random() < 0.5:
                    executed_hashes[c] = h if rng.random() < 0.7 else "stale"
                    seq_map[c] = rng.randint(1, 20)
            plan, missing = srv.resolve_execution_plan(all_cells, targets, executed_hashes, seq_map)
            if not isinstance(plan, list) or not isinstance(missing, list):
                failures.append(f"[server.resolve_execution_plan #{i}] non-list return")
        if failures:
            self.fail(_format_buckets(failures))
        print(f"FUZZ_SERVER_AST_OK scale={SCALE} ast={ast_cases}")

    def test_fuzz_server_stdin(self) -> None:
        srv = self._require_server()
        rng = random.Random(SEED + 2)
        failures: list[str] = []

        client = H.FakeKernelClient()
        sess = srv.NotebookKernelSession("/tmp/fuzz_stdin.ipynb", "kf", H.FakeKernelManager(alive=True), client)  # type: ignore[arg-type]
        server = H.managed_server(self, srv)
        try:
            with server.session_lock:
                server.sessions[srv._canon_nb(sess.notebook_path)] = sess

            ready_map: dict[str, threading.Event] = {}
            ready_lock = threading.Lock()

            def _on_ev(ev: dict[str, object]) -> None:
                if ev.get("event") == "input_request":
                    iid = str(ev.get("input_id") or "")
                    with ready_lock:
                        ev_sig = ready_map.setdefault(iid, threading.Event())
                        ev_sig.set()

            with H.capture_emit(srv, on_event=_on_ev) as emitted:
                stdin_cases = 100 * SCALE
                for i in range(stdin_cases):
                    mode = i % 4
                    if mode == 0:
                        before = len(emitted)
                        sess._handle_stdin_request({
                            "msg_type": rng.choice(["execute_reply", "status", "", 123]),
                            "header": {"msg_id": f"h-{i}"},
                            "parent_header": {"msg_id": "old"},
                            "content": {"prompt": "Ignored? "},
                        }, i, "cur")
                        if len(emitted) != before:
                            failures.append(f"[server.stdin_filter #{i}] non-input_request emitted")
                    elif mode == 1:
                        sess.interrupt_event.set()
                        t0 = time.monotonic()
                        sess._handle_stdin_request({
                            "msg_type": "input_request",
                            "header": {"msg_id": f"int-{i}"},
                            "parent_header": {"msg_id": "cur"},
                            "content": {"prompt": rng.choice(["P?", None, 42]), "password": rng.choice([True, False, None])},
                        }, i, "cur")
                        if time.monotonic() - t0 > 0.5:
                            failures.append(f"[server.stdin_preint #{i}] hung despite interrupt_event")
                        sess.interrupt_event.clear()
                    elif mode == 2:
                        req_id = f"req-{i}"
                        with ready_lock:
                            ev_sig = ready_map.setdefault(req_id, threading.Event())
                        t_w = threading.Thread(
                            target=lambda m=i, rid=req_id: sess._handle_stdin_request({
                                "msg_type": "input_request",
                                "header": {"msg_id": rid},
                                "parent_header": {"msg_id": "cur"},
                                "content": {"prompt": f"Prompt {m}: ", "password": bool(m % 2)},
                            }, m, "cur"),
                            daemon=True,
                        )
                        t_w.start()
                        ev_sig.wait(timeout=2.0)
                        srv._cmd_input_reply(server, None, {"notebook": sess.notebook_path, "input_id": req_id, "value": rng.choice(["", "ok", "x\n\0", 123, None])})
                        t_w.join(timeout=2.0)
                        if t_w.is_alive():
                            sess.interrupt_event.set()
                            sess._wake_pending_stdin()
                            t_w.join(timeout=1.0)
                            sess.interrupt_event.clear()
                            failures.append(f"[server.stdin_reply #{i}] worker hung")
                    else:
                        srv._cmd_input_reply(server, i, rng.choice([
                            {},
                            {"notebook": "/no/such/nb.ipynb", "input_id": "x", "value": "y"},
                            {"notebook": None, "input_id": None, "value": 99},
                        ]))
                        sess.provide_input("", "orphan")
        finally:
            with server.session_lock:
                server.sessions.clear()
            sess.close()

        if failures:
            self.fail(_format_buckets(failures))
        print(f"FUZZ_SERVER_STDIN_OK scale={SCALE} cases={stdin_cases}")

    def test_fuzz_server_daemon(self) -> None:
        self._require_server()
        rng = random.Random(SEED + 3)
        failures: list[str] = []

        with tempfile.TemporaryDirectory() as td:
            nb_p = os.path.join(td, "repo space", "nb.ipynb")
            os.makedirs(os.path.dirname(nb_p), exist_ok=True)
            adv_cmd_payloads = [
                {"id": 1001, "cmd": "ping"},
                {"id": 1002, "cmd": "execute"},
                {"id": 1003, "cmd": "execute_batch", "notebook": None, "targets": "bad", "all_cells": []},
                {"id": 1004, "cmd": "prepare_root", "notebook": nb_p},
                {"id": 1005, "cmd": "interrupt", "notebook": ""},
                {"id": 1006, "cmd": "restart", "notebook": ""},
                {"id": 1007, "cmd": "install_packages", "notebook": nb_p, "packages": [123, None], "req_files": ["/no/such.txt"]},
                {"id": 1008, "cmd": "input_reply", "notebook": None, "input_id": 123, "value": ["bad"]},
                {"id": 1009, "cmd": "comm_update", "notebook": "/tmp/n.ipynb", "comm_id": None, "state": "bad"},
                {"id": 1010, "cmd": "comm_custom", "notebook": "/tmp/n.ipynb", "comm_id": None, "content": "bad"},
                {"id": 1011, "cmd": "unknown_cmd"},
                {"id": 1012},
                {"id": 1013, "cmd": 123},
            ]
            payloads: list[bytes] = [(json.dumps(m) + "\n").encode("utf-8") for m in adv_cmd_payloads]
            for i in range(60 * SCALE):
                if i % 3 == 0:
                    payloads.append(rng.choice([b"\n", b"not json\n", b"{bad json\n", b"[]\n", b"123\n", b"\xff\xfe\xfd\n"]))
                elif i % 3 == 1:
                    payloads.append((json.dumps(rng.choice(adv_cmd_payloads) | {"id": i}) + "\n").encode("utf-8"))
                else:
                    payloads.append((json.dumps({"id": i, "cmd": "ping"}) + "\n").encode("utf-8"))

            daemon_ok = H.pump_daemon_fuzz(
                "pyo_server.py",
                payloads,
                {"id": 999999, "cmd": "ping"},
                failures,
                "server.daemon",
            )

        if failures:
            self.fail(_format_buckets(failures))
        print(f"FUZZ_SERVER_DAEMON_OK scale={SCALE} daemon_resp={daemon_ok}")

    def test_fuzz_driver_tex_norm(self) -> None:
        rng = random.Random(SEED + 4)
        failures: list[str] = []
        tex_cases = 300 * SCALE
        for i in range(tex_cases):
            t = _rand_tex(rng)
            body, mult = pyo_driver._extract_internal_size(t)
            norm = pyo_driver._normalize_tex(body)
            if not isinstance(body, str) or not isinstance(norm, str):
                failures.append(f"[driver.tex_types #{i}] non-str return")
            elif not (isinstance(mult, (int, float)) and math.isfinite(mult)):
                failures.append(f"[driver.tex_mult #{i}] non-finite mult: {mult}")
        if failures:
            self.fail(_format_buckets(failures))
        print(f"FUZZ_DRIVER_TEX_OK scale={SCALE} tex={tex_cases}")

    def test_fuzz_driver_render_adv(self) -> None:
        if not pyo_driver._HAS_PIL:
            self.skipTest("Pillow not installed")
        if pyo_driver._lazy_mathtext() is None:
            self.skipTest("matplotlib not installed")

        from PIL import Image

        rng = random.Random(SEED + 5)
        failures: list[str] = []

        # Generative math grammar combinations (display + inline)
        grammar_exprs: list[str] = []
        for _ in range(40 * SCALE):
            parts = [rng.choice(GRAMMAR_ATOMS) for _ in range(rng.randint(1, 4))]
            joined = parts[0]
            for p in parts[1:]:
                joined += rng.choice(GRAMMAR_JOINERS) + p
            if rng.random() < 0.25:
                env = rng.choice(["align*", "split", "bmatrix", "pmatrix", "dcases", "rcases", "gather"])
                if env in ("bmatrix", "pmatrix", "dcases", "rcases"):
                    joined = "\\begin{" + env + "} " + parts[0] + " & x \\\\ y & " + parts[-1] + " \\end{" + env + "}"
                else:
                    joined = "\\begin{" + env + "} " + joined + " \\end{" + env + "}"
            grammar_exprs.append(joined)

        d_res = pyo_driver._handle_render_blocks({
            "id": 9001, "cell_w": 10.0, "cell_h": 20.0,
            "blocks": [H.math_block(f"gd-{i}", expr) for i, expr in enumerate(grammar_exprs)],
        })
        for i, (expr, r) in enumerate(zip(grammar_exprs, d_res.get("results", []))):
            if not r.get("ok"):
                failures.append(f"[driver.grammar_display #{i}] {r.get('error', '')[-100:]} tex={expr!r}")

        inl_exprs = [e for e in grammar_exprs if "\\begin{" not in e]
        i_res = pyo_driver._handle_render_blocks({
            "id": 9002, "cell_w": 10.0, "cell_h": 20.0,
            "blocks": [H.math_block(f"gi-{idx}", expr, kind="inline_math", scale=rng.choice([0.5, 1.0, 1.5]), base_factor=1.32) for idx, expr in enumerate(inl_exprs)],
        })
        for i, (expr, r) in enumerate(zip(inl_exprs, i_res.get("results", []))):
            if not r.get("ok"):
                failures.append(f"[driver.grammar_inline #{i}] {r.get('error', '')[-100:]} tex={expr!r}")

        # Adversarial math, headings, and image payloads
        adv_cases = 60 * SCALE
        for i in range(adv_cases):
            mode = i % 5
            if mode == 0:
                env = rng.choice(["custom_env", "foo*", "theorem", "weirdmatrix", "alignat", "split", "eqnarray"])
                tex = "\\begin{" + env + "} a & b \\\\ \\begin{unknown2} c \\end{unknown2} \\end{" + env + "}"
            elif mode == 1:
                d = rng.randint(5, 25)
                tex = ("\\begin{align}" * d) + "x=1" + ("\\end{align}" * d)
            elif mode == 2:
                d = rng.randint(15, 45)
                tex = ("\\frac{" * d) + "1" + ("}{2}" * d)
            elif mode == 3:
                tex = rng.choice([r"\begin{bmatrix} 1 & 2", r"\color{", r"\textcolor{red}{", r"\xrightarrow[", r"\pmod{", r"\boxed{unclosed"])
            else:
                tex = "x\x00 + " + _rand_tex(rng)
            kind = ("math_prose", "inline_math", "math")[i % 3]
            blk = {
                "key": f"adv-{i}",
                "kind": kind,
                "tex": tex,
                "max_cols": rng.choice([10, 80]),
                "scale": rng.choice([1.0, float("nan"), float("inf"), -5.0]),
                "base_factor": rng.choice([1.46, 1.32, float("nan")]),
                "mathtext_fontset": rng.choice(["cm", "invalid_fontset"]),
                "fg": rng.choice(["#e6e6e6", "badhex", None]),
            }
            if kind == "math_prose":
                blk["runs"] = [
                    {"t": "text", "s": "Word ", "style": rng.choice([None, "bold", "code", "link", "strike"])},
                    {"t": "math", "s": tex},
                    {"t": "text", "s": " end."},
                ]
            resp = pyo_driver._handle_render_blocks({"id": 9100 + i, "cell_w": 10.0, "cell_h": 20.0, "blocks": [blk]})
            _assert_json_strict(failures, resp, "driver.latex_adv", i)

        for i in range(30 * SCALE):
            resp = pyo_driver._handle_render_blocks({
                "id": 9300 + i,
                "cell_w": rng.choice([10.0, 0, -1, float("nan")]),
                "cell_h": rng.choice([20.0, 0, float("inf")]),
                "blocks": [{
                    "key": f"hd-{i}", "kind": "heading",
                    "level": rng.choice([1, 2, 3, 9, -1, None]),
                    "text": rng.choice(["", "Heading", "日本語 🚀 αβγ", "Long " * 20, 123]),
                    "max_cols": rng.choice([8, 40, 80, 999]),
                    "fg": rng.choice(["#ffffff", "nope", None]),
                }],
            })
            _assert_json_strict(failures, resp, "driver.heading_adv", i)

        img_samples: list[str] = []
        im_src = Image.new("RGB", (6, 4), (40, 120, 200))
        for fmt in ("JPEG", "GIF", "WEBP"):
            buf = io.BytesIO()
            try:
                im_src.save(buf, format=fmt)
                img_samples.append(base64.b64encode(buf.getvalue()).decode("ascii"))
            except OSError:
                pass
        with tempfile.TemporaryDirectory() as td:
            for i in range(45 * SCALE):
                if i % 3 == 0 and img_samples:
                    blk = {"key": f"img-ok-{i}", "kind": "image", "data_b64": rng.choice(img_samples), "max_cols": 40, "max_rows": 12}
                else:
                    blk = rng.choice([
                        {"key": f"img-bad-{i}", "kind": "image", "data_b64": rng.choice(["", "not-b64!!!", "AAAA", None, 123])},
                        {"key": f"img-path-{i}", "kind": "image", "path": rng.choice(["", td, "/no/such/file.jpg", "bad\x00path"])},
                    ])
                resp = pyo_driver._handle_render_blocks({"id": 9500 + i, "cell_w": 10.0, "cell_h": 20.0, "blocks": [blk]})
                _assert_json_strict(failures, resp, "driver.image_adv", i)

        if failures:
            self.fail(_format_buckets(failures))
        print(f"FUZZ_DRIVER_RENDER_OK scale={SCALE} grammar={len(grammar_exprs) + len(inl_exprs)} adv={adv_cases}")

    def test_fuzz_driver_daemon(self) -> None:
        rng = random.Random(SEED + 6)
        failures: list[str] = []
        adv_msgs = [
            {"id": 1, "cmd": "ping"},
            {"id": 2, "cmd": "clear_cache", "unknown": [1, 2]},
            {"id": 3, "cmd": "list_fonts"},
            {"id": 4, "cmd": "warmup"},
            {"id": 5, "cmd": "render_blocks", "blocks": "bad"},
            {"id": 6, "cmd": "render_blocks", "blocks": [{"kind": "image", "data_b64": "!!!"}], "cell_w": "nan"},
            {"id": 7, "cmd": "nope"},
            {"id": 8, "cmd": 99},
            {"id": 9},
        ]
        payloads: list[bytes] = [(json.dumps(m) + "\n").encode("utf-8") for m in adv_msgs]
        for i in range(45 * SCALE):
            if i % 3 == 0:
                payloads.append(rng.choice([b"\n", b"{bad\n", b"[]\n", b"42\n", b"\xff\xfe\n"]))
            elif i % 3 == 1:
                payloads.append((json.dumps(rng.choice(adv_msgs) | {"id": i + 20}) + "\n").encode("utf-8"))
            else:
                payloads.append((json.dumps({"id": i + 20, "cmd": "ping"}) + "\n").encode("utf-8"))

        daemon_ok = H.pump_daemon_fuzz(
            "pyo_driver.py",
            payloads,
            {"id": 888888, "cmd": "ping"},
            failures,
            "driver.daemon",
        )
        if failures:
            self.fail(_format_buckets(failures))
        print(f"FUZZ_DRIVER_DAEMON_OK scale={SCALE} daemon_resp={daemon_ok}")


if __name__ == "__main__":
    unittest.main()
