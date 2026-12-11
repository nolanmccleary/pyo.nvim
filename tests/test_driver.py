from __future__ import annotations

import base64
import io
import json
import os
import signal
import subprocess
import sys
import tempfile
import time
import unittest

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PY_DIR = os.path.join(REPO_ROOT, "python")
if PY_DIR not in sys.path:
    sys.path.insert(0, PY_DIR)

import pyo_driver as drv  # noqa: E402


class DriverUnitTests(unittest.TestCase):
    def setUp(self) -> None:
        drv._CACHE.clear()

    def test_heading_render(self) -> None:
        res = drv._handle_render_blocks({
            "id": 1,
            "cell_w": 10.0,
            "cell_h": 20.0,
            "blocks": [{
                "key": "h1-test",
                "kind": "heading",
                "level": 1,
                "text": "Kalman Filters — Overview",
                "max_cols": 80,
                "fg": "#e6e6e6",
                "accent": "#61afef",
                "font_family": "Computer Modern",
            }],
        })
        self.assertEqual(res["event"], "rendered_blocks")
        item = res["results"][0]
        self.assertTrue(item["ok"], item)
        self.assertGreater(item["cols"], 1)
        self.assertGreater(item["rows"], 0)
        png = base64.b64decode(item["png_b64"])
        self.assertTrue(png.startswith(b"\x89PNG"))

    def test_math_and_matrix_render(self) -> None:
        tex_cases = [
            r"\hat{x} = x + K(z - H x)",
            r"\mathbf{P} = \begin{bmatrix} 1 & 0 \\ 0 & 2 \end{bmatrix}",
            r"\begin{aligned} a &= b + c \\ d &= \boxed{42} \end{aligned}",
            r"\mathbf{x}_k = \mathbf{F}\mathbf{x}_{k-1}, \qquad" + "\n" + r"\mathbf{F} = \begin{bmatrix} 1 & \Delta t \\ 0 & 1 \end{bmatrix}",
        ]
        blocks = [
            {
                "key": f"m-{i}",
                "kind": "math",
                "tex": tex,
                "max_cols": 80,
                "scale": 1.0,
                "base_factor": 1.46,
                "mathtext_fontset": "cm",
                "fg": "#e6e6e6",
            }
            for i, tex in enumerate(tex_cases)
        ]
        res = drv._handle_render_blocks({
            "id": 2,
            "cell_w": 10.0,
            "cell_h": 20.0,
            "blocks": blocks,
        })
        for item in res["results"]:
            self.assertTrue(item["ok"], item)
            png = base64.b64decode(item["png_b64"])
            self.assertTrue(png.startswith(b"\x89PNG"))

    def test_inline_math_render(self) -> None:
        from PIL import Image

        exprs = ["x", r"\alpha_k + \beta", r"\frac{a}{b}", r"\mathbf{P}_{k|k-1}"]
        blocks = [
            {
                "key": f"im-{i}",
                "kind": "inline_math",
                "tex": tex,
                "max_cols": 40,
                "mathtext_fontset": "cm",
                "fg": "#e6e6e6",
            }
            for i, tex in enumerate(exprs)
        ]
        res = drv._handle_render_blocks({
            "id": 9,
            "cell_w": 10.0,
            "cell_h": 22.0,
            "blocks": blocks,
        })
        self.assertEqual(res["event"], "rendered_blocks")
        for item in res["results"]:
            self.assertTrue(item["ok"], item)
            self.assertEqual(item["rows"], 1)
            self.assertGreaterEqual(item["cols"], 1)
            png = base64.b64decode(item["png_b64"])
            self.assertTrue(png.startswith(b"\x89PNG"))
            im = Image.open(io.BytesIO(png))
            self.assertEqual(im.mode, "RGBA")
            self.assertEqual(im.size, (item["px_w"], item["px_h"]))
            # Corner pixel must stay transparent
            self.assertEqual(im.getpixel((0, 0))[3], 0)

    def test_latex_normalizer_and_dark_matplotlibrc(self) -> None:
        from PIL import Image
        import matplotlib

        # Nested commands, nested fracs, backslash parity after \\, and boundary spaces in \text
        self.assertIn(r"\hat{\mathbf{x}}", drv._normalize_tex(r"\hat \mathbf{x}"))
        self.assertIn(r"\sqrt{\frac{1}{2}}", drv._normalize_tex(r"\sqrt \frac{1}{2}"))
        self.assertEqual(drv._normalize_tex(r"\frac{\frac a b}{c}"), r"\frac{\frac{a}{b}}{c}")
        self.assertEqual(drv._normalize_tex(r"\frac 1 \frac 2 3"), r"\frac{1}{\frac{2}{3}}")
        self.assertIn(r"\\\Rightarrow", drv._normalize_tex(r"a = b \\\implies c = d"))
        self.assertIn(r"\ \mathrm{if}\ ", drv._normalize_tex(r"x \text{ if } y"))
        ref_norm = drv._normalize_tex(r"\ref{eq: 1} + \eqref{a  b}")
        self.assertIn(r"\mathrm{eq:\ 1}", ref_norm)
        self.assertIn(r"(\mathrm{a\ b})", ref_norm)

        # Simulate dark user matplotlibrc settings and invalid fg hex: must still produce transparent RGBA
        with matplotlib.rc_context({"text.color": "white", "savefig.facecolor": "#111111"}):
            res = drv._handle_render_blocks({
                "id": 10,
                "cell_w": 10.0,
                "cell_h": 22.0,
                "blocks": [{
                    "key": "dark-rc-test",
                    "kind": "inline_math",
                    "tex": r"x_k + \alpha",
                    "max_cols": 30,
                    "fg": "not-a-hex",
                }],
            })
        item = res["results"][0]
        self.assertTrue(item["ok"], item)
        im = Image.open(io.BytesIO(base64.b64decode(item["png_b64"])))
        self.assertEqual(im.getpixel((0, 0))[3], 0)

        # Missing images must NOT stay permanently cached when the file appears later
        with tempfile.TemporaryDirectory() as tmp:
            p = os.path.join(tmp, "late.jpg")
            r1 = drv._handle_render_blocks({
                "id": 11,
                "cell_w": 10.0,
                "cell_h": 20.0,
                "blocks": [{"key": "transient-img", "kind": "image", "path": p}],
            })
            self.assertFalse(r1["results"][0]["ok"])
            Image.new("RGB", (32, 32), (255, 0, 0)).save(p, format="JPEG")
            r2 = drv._handle_render_blocks({
                "id": 12,
                "cell_w": 10.0,
                "cell_h": 20.0,
                "blocks": [{"key": "transient-img", "kind": "image", "path": p}],
            })
            self.assertTrue(r2["results"][0]["ok"], r2)

    def test_non_png_image_conversion(self) -> None:
        from PIL import Image

        with tempfile.TemporaryDirectory() as tmp:
            for fmt, ext in (("JPEG", "jpg"), ("GIF", "gif")):
                path = os.path.join(tmp, f"sample.{ext}")
                img = Image.new("RGB", (64, 48), (120, 40, 200))
                img.save(path, format=fmt)

                res = drv._handle_render_blocks({
                    "id": 3,
                    "cell_w": 10.0,
                    "cell_h": 20.0,
                    "blocks": [{
                        "key": f"img-{ext}",
                        "kind": "image",
                        "path": path,
                        "max_cols": 60,
                        "max_rows": 20,
                    }],
                })
                item = res["results"][0]
                self.assertTrue(item["ok"], item)
                png = base64.b64decode(item["png_b64"])
                self.assertTrue(png.startswith(b"\x89PNG"))
                parsed = Image.open(io.BytesIO(png))
                self.assertEqual(parsed.format, "PNG")

    def test_list_fonts_catalog(self) -> None:
        fonts = drv._list_fonts()
        self.assertGreaterEqual(len(fonts), 6)
        names = {f["name"] for f in fonts}
        self.assertIn("Computer Modern", names)

    def test_daemon_ping_shutdown_and_sighup(self) -> None:
        driver_py = os.path.join(PY_DIR, "pyo_driver.py")
        proc = subprocess.Popen(
            [sys.executable, driver_py],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        try:
            assert proc.stdin and proc.stdout
            proc.stdin.write(json.dumps({"id": 1, "cmd": "ping"}) + "\n")
            proc.stdin.flush()
            pong = json.loads(proc.stdout.readline())
            self.assertEqual(pong["event"], "pong")
            self.assertTrue(pong["pil"])

            def send_recv(payload: str | dict[str, object]) -> dict[str, object]:
                assert proc.stdin and proc.stdout
                line = payload if isinstance(payload, str) else json.dumps(payload)
                proc.stdin.write(line + "\n")
                proc.stdin.flush()
                return json.loads(proc.stdout.readline())

            fonts_ev = send_recv({"id": 10, "cmd": "list_fonts"})
            self.assertEqual(fonts_ev["event"], "fonts_list")
            self.assertGreaterEqual(len(fonts_ev["fonts"]), 1)

            bad_json = send_recv("{bad")
            self.assertEqual(bad_json["event"], "driver_error")

            bad_obj = send_recv("[]")
            self.assertEqual(bad_obj["event"], "driver_error")

            unknown_cmd = send_recv({"id": 11, "cmd": "nope"})
            self.assertEqual(unknown_cmd["event"], "driver_error")
            self.assertEqual(unknown_cmd["id"], 11)

            rendered = send_recv({
                "id": 12,
                "cmd": "render_blocks",
                "cell_w": 10.0,
                "cell_h": 22.0,
                "blocks": [
                    {"key": "pipe-h1", "kind": "heading", "level": 1, "text": "Pipe", "max_cols": 40, "fg": "#e6e6e6"},
                    {"key": "pipe-im", "kind": "inline_math", "tex": "x_k", "max_cols": 30, "fg": "#e6e6e6"},
                ],
            })
            self.assertEqual(rendered["event"], "rendered_blocks")
            self.assertEqual(rendered["id"], 12)
            self.assertEqual(len(rendered["results"]), 2)
            self.assertTrue(all(r["ok"] for r in rendered["results"]), rendered)

            warmed = send_recv({"id": 14, "cmd": "warmup"})
            self.assertEqual(warmed, {"id": 14, "event": "warmup_ok"})

            cleared = send_recv({"id": 13, "cmd": "clear_cache"})
            self.assertEqual(cleared, {"id": 13, "event": "cache_cleared"})

            proc.stdin.write(json.dumps({"id": 2, "cmd": "shutdown"}) + "\n")
            proc.stdin.flush()
            bye = json.loads(proc.stdout.readline())
            self.assertEqual(bye["event"], "shutdown_ok")
            rc = proc.wait(timeout=5)
            self.assertEqual(rc, 0)
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait()
            for pipe in (proc.stdin, proc.stdout, proc.stderr):
                if pipe is not None:
                    pipe.close()

        # Immediate warmup -> shutdown in a fresh cold driver must exit 0 without crashing in C extensions
        proc_w = subprocess.Popen(
            [sys.executable, driver_py],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        try:
            assert proc_w.stdin and proc_w.stdout
            proc_w.stdin.write(json.dumps({"id": 1, "cmd": "warmup"}) + "\n")
            proc_w.stdin.write(json.dumps({"id": 2, "cmd": "shutdown"}) + "\n")
            proc_w.stdin.flush()
            self.assertEqual(json.loads(proc_w.stdout.readline()), {"id": 1, "event": "warmup_ok"})
            self.assertEqual(json.loads(proc_w.stdout.readline()), {"id": 2, "event": "shutdown_ok"})
            self.assertEqual(proc_w.wait(timeout=10), 0)
        finally:
            if proc_w.poll() is None:
                proc_w.kill()
                proc_w.wait()
            for pipe in (proc_w.stdin, proc_w.stdout, proc_w.stderr):
                if pipe is not None:
                    pipe.close()

        if hasattr(signal, "SIGHUP"):
            proc2 = subprocess.Popen(
                [sys.executable, driver_py],
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
            )
            try:
                assert proc2.stdin and proc2.stdout
                proc2.stdin.write(json.dumps({"id": 1, "cmd": "ping"}) + "\n")
                proc2.stdin.flush()
                proc2.stdout.readline()
                proc2.send_signal(signal.SIGHUP)
                deadline = time.monotonic() + 3.0
                while time.monotonic() < deadline and proc2.poll() is None:
                    time.sleep(0.05)
                self.assertIsNotNone(proc2.poll(), "driver did not exit after SIGHUP")
            finally:
                if proc2.poll() is None:
                    proc2.kill()
                    proc2.wait()
                for pipe in (proc2.stdin, proc2.stdout, proc2.stderr):
                    if pipe is not None:
                        pipe.close()

    def test_latex_edge_cases_and_malformed_requests(self) -> None:
        tex_cases = [
            r"\sqrt[3]{x}",
            r"\sum_{i=1}^\infty {a_i}",
            r"a &= 1 \\small_x &= 2",
            r"\begin{equation}\begin{aligned} a &= 1 \\ b &= 2 \end{aligned}\end{equation}",
            r"\left\{ \begin{array}{ll} 1 & x > 0 \\ 0 & x \le 0 \end{array} \right.",
            r"\text{if $x > 0$} + \text{a \text{b}}",
        ]
        res = drv._handle_render_blocks({
            "id": 20,
            "cell_w": 10.0,
            "cell_h": 20.0,
            "blocks": [
                {
                    "key": f"edge-{i}",
                    "kind": "math",
                    "tex": tex,
                    "max_cols": 80,
                    "scale": 1.0,
                    "base_factor": 1.46,
                    "mathtext_fontset": "cm",
                    "fg": "#e6e6e6",
                }
                for i, tex in enumerate(tex_cases)
            ],
        })
        for item in res["results"]:
            self.assertTrue(item["ok"], item)
            png = base64.b64decode(item["png_b64"])
            self.assertTrue(png.startswith(b"\x89PNG"))

        bad_blocks = drv._handle_render_blocks({"id": 21, "blocks": 123})
        self.assertEqual(bad_blocks["event"], "driver_error")

        nan_cells = drv._handle_render_blocks({
            "id": 22,
            "cell_w": "nan",
            "cell_h": 99999.0,
            "blocks": [{"key": "h-nan", "kind": "heading", "level": 1, "text": "Safe", "max_cols": 40, "fg": "#e6e6e6"}],
        })
        self.assertTrue(nan_cells["results"][0]["ok"], nan_cells)

        cyc: dict = {}
        cyc["self"] = cyc
        san = drv._json_sanitize({"c": cyc, "s": {1}, "b": b"ok", "n": float("nan"), "obj": object()})
        self.assertEqual(san["c"]["self"], "[Circular]")
        self.assertEqual(san["s"], [1])
        self.assertEqual(san["b"], "ok")
        self.assertIsNone(san["n"])
        json.dumps(san, allow_nan=False)

        # Hall Pounder & extended TeX normalization / environment regressions
        ext_math = [
            r"J_0(\beta) \approx 1 - \frac{\beta^2}{4} \newline J_1(\beta) \approx \frac{\beta}{2}",
            r"a = 1 \linebreak b = 2 \cr c = 3",
            r"\[ E = mc^2 \]",
            r"\argmax_x f(x) + \argmin_y g(y) + \Var(X) + \Tr(A)",
            r"\begin{split} a &= 1 \\ b &= 2 \end{split}",
            r"\begin{multline} a + b \\ + c \end{multline}",
            r"\begin{flalign} a &= 1 \\ b &= 2 \end{flalign}",
            r"\begin{alignat}{2} a &= 1 & c &= 2 \end{alignat}",
            r"\begin{dcases} 1 & x > 0 \\ 0 & x \le 0 \end{dcases}",
            r"\begin{rcases} a \\ b \end{rcases} = c",
            r"\begin{unknown_env} a &= 1 \\ b &= 2 \end{unknown_env}",
            r"\textcolor{blue}{x+1} + \color{red}{y} + \hspace{1em} + (a \pmod{n}) + A \xrightarrow[i]{f} B + \text{A \& B}",
        ]
        ext_blocks = [
            {
                "key": f"ext-d-{i}",
                "kind": "math",
                "tex": tex,
                "max_cols": 80,
                "scale": 1.0,
                "base_factor": 1.46,
                "mathtext_fontset": "cm",
                "fg": "#e6e6e6",
            }
            for i, tex in enumerate(ext_math)
        ] + [
            {
                "key": "ext-i-0",
                "kind": "inline_math",
                "tex": r"\argmax_\omega f(\omega) \newline + \text{A \& B}",
                "max_cols": 80,
                "mathtext_fontset": "cm",
                "fg": "#e6e6e6",
            }
        ]
        ext_res = drv._handle_render_blocks({"id": 23, "cell_w": 10.0, "cell_h": 20.0, "blocks": ext_blocks})
        for item in ext_res["results"]:
            self.assertTrue(item["ok"], item)

        # Phase 5 regressions: label/tag stripping, deeply nested \boxed, and \xrightarrow[sub] without {sup}
        stripped = drv._normalize_tex(r"\label{eq:foo} x + \tag{1}")
        self.assertNotIn("eq:foo", stripped)
        self.assertNotIn("\\label", stripped)
        self.assertNotIn("\\tag", stripped)
        self.assertIn("x", stripped)

        boxed4 = r"\boxed{\boxed{\boxed{\boxed{x}}}}"
        deep_boxed = "x"
        for _ in range(22):
            deep_boxed = rf"\boxed{{{deep_boxed}}}"
        reg_blocks = [
            {
                "key": "reg-label-tag",
                "kind": "math",
                "tex": r"\label{eq:foo} a = b \tag{1}",
                "max_cols": 80,
                "scale": 1.0,
                "base_factor": 1.46,
                "mathtext_fontset": "cm",
                "fg": "#e6e6e6",
            },
            {
                "key": "reg-boxed4",
                "kind": "math",
                "tex": boxed4,
                "max_cols": 80,
                "scale": 1.0,
                "base_factor": 1.46,
                "mathtext_fontset": "cm",
                "fg": "#e6e6e6",
            },
            {
                "key": "reg-deep-boxed-22",
                "kind": "math",
                "tex": deep_boxed,
                "max_cols": 80,
                "scale": 1.0,
                "base_factor": 1.46,
                "mathtext_fontset": "cm",
                "fg": "#e6e6e6",
            },
            {
                "key": "reg-xrightarrow-sub-only",
                "kind": "math",
                "tex": r"A \xrightarrow[sub] B",
                "max_cols": 80,
                "scale": 1.0,
                "base_factor": 1.46,
                "mathtext_fontset": "cm",
                "fg": "#e6e6e6",
            },
        ]
        reg_res = drv._handle_render_blocks({"id": 24, "cell_w": 10.0, "cell_h": 20.0, "blocks": reg_blocks})
        by_key = {item["key"]: item for item in reg_res["results"]}
        for k in ("reg-label-tag", "reg-boxed4", "reg-xrightarrow-sub-only"):
            self.assertTrue(by_key[k]["ok"], by_key[k])
            png = base64.b64decode(by_key[k]["png_b64"])
            self.assertTrue(png.startswith(b"\x89PNG"))
        # 22-deep \boxed stops at MAX_DEPTH cleanly without raising RecursionError
        self.assertIn("ok", by_key["reg-deep-boxed-22"])


if __name__ == "__main__":
    unittest.main()
