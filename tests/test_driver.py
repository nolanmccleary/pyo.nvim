"""Focused unit, render, cache, image, and daemon tests for python/pyo_driver.py."""

from __future__ import annotations

import base64
import io
import os
import signal
import subprocess
import tempfile
import unittest
from unittest import mock

import _test_helpers as H  # noqa: E402
import pyo_driver as drv  # noqa: E402


def _clear_driver_caches() -> None:
    for cache_dict in (drv._CACHE, drv._FONT_CACHE, drv._NOTDEF_CACHE, drv._GLYPH_CACHE):
        cache_dict.clear()


class DriverPureUnitTests(unittest.TestCase):
    def test_extract_internal_size_and_backslash_parity(self) -> None:
        body, mult = drv._extract_internal_size(r"\Large x + y")
        self.assertAlmostEqual(mult, 1.44)
        self.assertNotIn(r"\Large", body)

        esc_body, esc_mult = drv._extract_internal_size(r"a &= 1 \\small_x &= 2")
        self.assertAlmostEqual(esc_mult, 1.0)
        self.assertIn(r"\\small_x", esc_body)

    def test_normalize_tex_nested_spacing_and_labels(self) -> None:
        self.assertIn(r"\hat{\mathbf{x}}", drv._normalize_tex(r"\hat \mathbf{x}"))
        self.assertIn(r"\sqrt{\frac{1}{2}}", drv._normalize_tex(r"\sqrt \frac{1}{2}"))
        self.assertEqual(drv._normalize_tex(r"\frac{\frac a b}{c}"), r"\frac{\frac{a}{b}}{c}")
        self.assertEqual(drv._normalize_tex(r"\frac 1 \frac 2 3"), r"\frac{1}{\frac{2}{3}}")
        self.assertIn(r"\\\Rightarrow", drv._normalize_tex(r"a = b \\\implies c = d"))
        self.assertIn(r"\ \mathrm{if}\ ", drv._normalize_tex(r"x \text{ if } y"))

        ref_norm = drv._normalize_tex(r"\ref{eq: 1} + \eqref{a  b}")
        self.assertIn(r"\mathrm{eq:\ 1}", ref_norm)
        self.assertIn(r"(\mathrm{a\ b})", ref_norm)

        stripped = drv._normalize_tex(r"\label{eq:foo} x + \tag{1}")
        self.assertNotIn("eq:foo", stripped)
        self.assertNotIn("\\label", stripped)
        self.assertNotIn("\\tag", stripped)
        self.assertIn("x", stripped)

    def test_parse_hex_rgb_clamp_cell_and_pick_best_style(self) -> None:
        self.assertEqual(drv._parse_hex_rgb("#112233", (0, 0, 0)), (17, 34, 51))
        self.assertEqual(drv._parse_hex_rgb("not-hex", (9, 8, 7)), (9, 8, 7))
        self.assertEqual(drv._clamp_cell("nan", 10.0), 10.0)
        self.assertEqual(drv._clamp_cell(99999.0, 20.0), 20.0)
        self.assertEqual(drv._clamp_cell(12.5, 20.0), 12.5)
        self.assertEqual(
            drv._pick_best_style([("Regular", "/r.ttf"), ("Bold", "/b.ttf")], True),
            "/b.ttf",
        )
        self.assertEqual(
            drv._pick_best_style([("Bold", "/b.ttf"), ("Medium", "/m.ttf")], False),
            "/m.ttf",
        )

    def test_fc_list_fonts_parses_fc_output_and_handles_missing_binary(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            reg_p = os.path.join(td, "JetBrainsMono-Regular.ttf")
            bold_p = os.path.join(td, "JetBrainsMono-Bold.ttf")
            for p in (reg_p, bold_p):
                with open(p, "wb") as fh:
                    fh.write(b"0")
            fake = mock.Mock(
                returncode=0,
                stdout=f"JetBrains Mono,JetBrains\tRegular\t{reg_p}\n"
                       f"JetBrains Mono\tBold\t{bold_p}\n"
                       "Computer Modern\tRegular\t" + reg_p + "\n"
                       "malformed-line\n",
            )
            with mock.patch.object(drv.sys, "platform", "linux"), mock.patch.object(drv.os, "name", "posix"):
                with mock.patch("shutil.which", return_value="/usr/bin/fc-list"):
                    with mock.patch("subprocess.run", return_value=fake):
                        out = drv._fc_list_fonts({"computer modern"})
                    self.assertIsNotNone(out)
                    assert out is not None
                    self.assertIn("JetBrains Mono", out)
                    self.assertEqual(len(out["JetBrains Mono"]), 2)
                    self.assertNotIn("Computer Modern", out)

                    with mock.patch("subprocess.run", side_effect=OSError("no fc-list")):
                        self.assertIsNone(drv._fc_list_fonts(set()))


class DriverRenderTests(unittest.TestCase):
    def setUp(self) -> None:
        _clear_driver_caches()

    def tearDown(self) -> None:
        _clear_driver_caches()

    def _require_imaging(self) -> None:
        if not drv._HAS_PIL:
            self.skipTest("Pillow not installed")
        if drv._lazy_mathtext() is None:
            self.skipTest("matplotlib not installed")

    def test_headings_levels_wrapping_and_nan_cell_clamp(self) -> None:
        if not drv._HAS_PIL:
            self.skipTest("Pillow not installed")
        res = drv._handle_render_blocks({
            "id": 1,
            "cell_w": "nan",
            "cell_h": 20.0,
            "blocks": [
                {"key": "h1", "kind": "heading", "level": 1, "text": "Kalman Filters — Overview", "max_cols": 60, "fg": "#e6e6e6", "accent": "#61afef"},
                {"key": "h2", "kind": "heading", "level": 2, "text": "LongUnbrokenIdentifier" * 3, "max_cols": 24, "fg": "#e6e6e6"},
                {"key": "h3", "kind": "heading", "level": 3, "text": "Sub", "max_cols": 60, "fg": "#e6e6e6"},
            ],
        })
        self.assertEqual(res["event"], "rendered_blocks")
        by_k = {r["key"]: r for r in res["results"]}
        for k in ("h1", "h2", "h3"):
            H.assert_png_ok(self, by_k[k])
        self.assertLess(by_k["h3"]["cols"], 60)

    def test_math_matrices_accents_scripts_and_fontsets(self) -> None:
        self._require_imaging()
        tex_cases = [
            r"\hat{x} = x + K(z - H x)",
            r"\mathbf{P} = \begin{bmatrix} 1 & 0 \\ 0 & 2 \end{bmatrix}",
            r"\begin{aligned} a &= b + c \\ d &= \boxed{42} \end{aligned}",
            r"\mathbf{x}_k = \mathbf{F}\mathbf{x}_{k-1}, \qquad" + "\n" + r"\mathbf{F} = \begin{bmatrix} 1 & \Delta t \\ 0 & 1 \end{bmatrix}",
            r"\sqrt[3]{x} + \sum_{i=1}^\infty {a_i}",
            r"\left\{ \begin{array}{ll} 1 & x > 0 \\ 0 & x \le 0 \end{array} \right.",
            r"\bar{\begin{bmatrix} 1 & 2 \\ 3 & 4 \end{bmatrix}}^T_k",
            r"\left( \begin{vmatrix} a & b \\ c & d \end{vmatrix} \right)",
            r"\begin{Vmatrix} 1 \\ 2 \end{Vmatrix} + \begin{Bmatrix} a & b \end{Bmatrix}",
            r"J_0(\beta) \approx 1 - \frac{\beta^2}{4} \newline J_1(\beta) \approx \frac{\beta}{2}",
            r"\argmax_x f(x) + \begin{dcases} 1 & x > 0 \\ 0 & x \le 0 \end{dcases}",
            r"\label{eq:foo} a = b \tag{1}",
            r"\boxed{\boxed{\boxed{\boxed{x}}}}",
            r"A \xrightarrow[sub] B",
        ]
        blocks = [H.math_block(f"m-{i}", tex) for i, tex in enumerate(tex_cases)]
        blocks.append(H.math_block("m-stix", r"\alpha + \beta", fontset="stix"))
        blocks.append(H.math_block("m-deep22", "\\boxed{" * 22 + "x" + "}" * 22))
        res = drv._handle_render_blocks({"id": 2, "cell_w": 10.0, "cell_h": 20.0, "blocks": blocks})
        by_k = {it["key"]: it for it in res["results"]}
        for i in range(len(tex_cases)):
            H.assert_png_ok(self, by_k[f"m-{i}"])
        H.assert_png_ok(self, by_k["m-stix"])
        self.assertIn("ok", by_k["m-deep22"])  # depth-bounded without RecursionError

    def test_inline_math_scaling_transparent_rgba_and_dark_rc(self) -> None:
        self._require_imaging()
        from PIL import Image
        import matplotlib

        blocks = [
            H.math_block(f"im-{i}", tex, kind="inline_math", max_cols=40)
            for i, tex in enumerate(["x", r"\alpha_k + \beta", r"\frac{a}{b}", r"\mathbf{P}_{k|k-1}"])
        ]
        res = drv._handle_render_blocks({"id": 9, "cell_w": 10.0, "cell_h": 22.0, "blocks": blocks})
        for item in res["results"]:
            png = H.assert_png_ok(self, item)
            self.assertEqual(item["rows"], 1)
            im = Image.open(io.BytesIO(png))
            self.assertEqual(im.mode, "RGBA")
            self.assertEqual(im.size, (item["px_w"], item["px_h"]))
            self.assertEqual(im.getpixel((0, 0))[3], 0)

        scale_res = drv._handle_render_blocks({
            "id": 91,
            "cell_w": 10.0,
            "cell_h": 22.0,
            "blocks": [
                H.math_block("im-small", "x", kind="inline_math", max_cols=40, scale=0.5, base_factor=1.32),
                H.math_block("im-legacy", "x", kind="inline_math", max_cols=40, scale=1.0, base_factor=0.88),
                H.math_block("im-default", "x", kind="inline_math", max_cols=40),
            ],
        })
        bboxes: dict[str, tuple[int, int]] = {}
        for item in scale_res["results"]:
            png = H.assert_png_ok(self, item)
            bb = Image.open(io.BytesIO(png)).getbbox()
            assert bb is not None
            bboxes[item["key"]] = (bb[2] - bb[0], bb[3] - bb[1])
        self.assertLess(bboxes["im-small"][1], bboxes["im-default"][1])
        self.assertGreater(bboxes["im-default"][1], bboxes["im-legacy"][1])
        self.assertGreater(bboxes["im-default"][0], bboxes["im-legacy"][0])

        with matplotlib.rc_context({"text.color": "white", "savefig.facecolor": "#111111"}):
            rc_res = drv._handle_render_blocks({
                "id": 10,
                "cell_w": 10.0,
                "cell_h": 22.0,
                "blocks": [H.math_block("dark-rc", r"x_k + \alpha", kind="inline_math", max_cols=30, fg="badhex")],
            })
        im_rc = Image.open(io.BytesIO(H.assert_png_ok(self, rc_res["results"][0])))
        self.assertEqual(im_rc.getpixel((0, 0))[3], 0)

    def test_math_prose_continuous_scaling_baseline_and_styles(self) -> None:
        self._require_imaging()
        from PIL import Image

        scales = [0.6, 1.0, 1.5, 2.2]
        blocks = [
            {
                "key": f"mp-scale-{s}",
                "kind": "math_prose",
                "runs": [
                    {"t": "text", "s": "Value "},
                    {"t": "math", "s": r"\frac{1}{4} + \hat{D}(\alpha)"},
                    {"t": "text", "s": " in prose."},
                ],
                "max_cols": 64,
                "scale": s,
                "base_factor": 1.32,
                "fg": "#ece1d7",
                "accent": "#7f91b2",
                "code_fg": "#e49b5d",
            }
            for s in scales
        ]
        res = drv._handle_render_blocks({"id": 92, "cell_w": 10.0, "cell_h": 22.0, "blocks": blocks})
        by_k = {r["key"]: r for r in res["results"]}
        heights = {}
        for s in scales:
            item = by_k[f"mp-scale-{s}"]
            png = H.assert_png_ok(self, item)
            im = Image.open(io.BytesIO(png))
            self.assertEqual(im.mode, "RGBA")
            self.assertEqual(im.getpixel((0, 0))[3], 0)
            bb = im.getbbox()
            assert bb is not None
            heights[s] = bb[3] - bb[1]
        self.assertLess(heights[0.6], heights[1.0])
        self.assertLess(heights[1.0], heights[1.5])
        self.assertLess(heights[1.5], heights[2.2])
        self.assertGreater(by_k["mp-scale-2.2"]["rows"], 1)

        styled_res = drv._handle_render_blocks({
            "id": 93,
            "cell_w": 10.0,
            "cell_h": 22.0,
            "blocks": [
                {
                    "key": "mp-styled-wrap",
                    "kind": "math_prose",
                    "max_cols": 24,
                    "fg": "#ece1d7",
                    "accent": "#7f91b2",
                    "code_fg": "#e49b5d",
                    "runs": [
                        {"t": "text", "s": "Bold ", "style": "bold"},
                        {"t": "text", "s": "italic ", "style": "italic"},
                        {"t": "text", "s": "code", "style": "code"},
                        {"t": "text", "s": " "},
                        {"t": "text", "s": "link", "style": "link"},
                        {"t": "text", "s": " "},
                        {"t": "text", "s": "old", "style": "strike"},
                        {"t": "text", "s": " and math "},
                        {"t": "math", "s": r"\alpha_k"},
                        {"t": "text", "s": " plus bad "},
                        {"t": "math", "s": r"\frac{1}{"},
                        {"t": "text", "s": " fallback."},
                    ],
                },
                {"key": "mp-empty", "kind": "math_prose", "runs": []},
            ],
        })
        sby_k = {r["key"]: r for r in styled_res["results"]}
        H.assert_png_ok(self, sby_k["mp-styled-wrap"])
        self.assertGreater(sby_k["mp-styled-wrap"]["rows"], 1)
        self.assertFalse(sby_k["mp-empty"]["ok"])

    def test_images_formats_modes_downscale_b64_and_negative_cache_skip(self) -> None:
        if not drv._HAS_PIL:
            self.skipTest("Pillow not installed")
        from PIL import Image

        with tempfile.TemporaryDirectory() as tmp:
            for fmt, ext, mode in (("JPEG", "jpg", "RGB"), ("GIF", "gif", "P"), ("JPEG", "gray.jpg", "L")):
                path = os.path.join(tmp, f"sample.{ext}")
                Image.new(mode, (320, 240), 120).save(path, format=fmt)
                res = drv._handle_render_blocks({
                    "id": 3,
                    "cell_w": 10.0,
                    "cell_h": 20.0,
                    "blocks": [{"key": f"img-{ext}", "kind": "image", "path": path, "max_cols": 16, "max_rows": 6}],
                })
                item = res["results"][0]
                png = H.assert_png_ok(self, item)
                self.assertLessEqual(item["cols"], 16)
                self.assertLessEqual(item["rows"], 6)
                self.assertEqual(Image.open(io.BytesIO(png)).format, "PNG")

                with open(path, "rb") as fh:
                    raw_b64 = base64.b64encode(fh.read()).decode("ascii")
                res_b64 = drv._handle_render_blocks({
                    "id": 31,
                    "cell_w": 10.0,
                    "cell_h": 20.0,
                    "blocks": [{"key": f"img-b64-{ext}", "kind": "image", "data_b64": raw_b64, "max_cols": 60, "max_rows": 20}],
                })
                H.assert_png_ok(self, res_b64["results"][0])

            # Transient missing image must NOT stay negatively cached
            late_p = os.path.join(tmp, "late.jpg")
            r1 = drv._handle_render_blocks({"id": 11, "blocks": [{"key": "tr-img", "kind": "image", "path": late_p}]})
            self.assertFalse(r1["results"][0]["ok"])
            Image.new("RGB", (32, 32), (255, 0, 0)).save(late_p, format="JPEG")
            r2 = drv._handle_render_blocks({"id": 12, "blocks": [{"key": "tr-img", "kind": "image", "path": late_p}]})
            self.assertTrue(r2["results"][0]["ok"], r2)

        bad_b64 = drv._handle_render_blocks({"id": 32, "blocks": [{"key": "img-bad", "kind": "image", "data_b64": "!!!"}]})
        self.assertFalse(bad_b64["results"][0]["ok"])

    def test_cache_eviction_malformed_requests_and_missing_deps(self) -> None:
        self.assertEqual(drv._handle_render_blocks({"id": 21, "blocks": 123})["event"], "driver_error")
        self.assertEqual(drv._handle_render_blocks({"id": 22, "blocks": ["not-dict", {"key": "u", "kind": "bogus"}]})["results"][0]["ok"], False)

        # Cache hit & LRU eviction
        for idx in range(5):
            drv._cache_put(f"k-{idx}", {"ok": True, "idx": idx})
        self.assertEqual(drv._cache_get("k-0"), {"ok": True, "idx": 0})
        drv._cache_put("", {"ok": True})
        self.assertNotIn("", drv._CACHE)

        with mock.patch.object(drv, "_HAS_PIL", False):
            r_pil = drv._handle_render_blocks({"id": 23, "blocks": [{"key": "no-pil", "kind": "heading", "text": "x"}]})
            self.assertFalse(r_pil["results"][0]["ok"])
        with mock.patch.object(drv, "_lazy_mathtext", return_value=None):
            r_mpl = drv._handle_render_blocks({"id": 24, "blocks": [H.math_block("no-mpl", "x")]})
            self.assertFalse(r_mpl["results"][0]["ok"])

    def test_list_fonts_catalog(self) -> None:
        fonts = drv._list_fonts()
        self.assertGreaterEqual(len(fonts), 6)
        self.assertIn("Computer Modern", {f["name"] for f in fonts})


class DriverDaemonTests(unittest.TestCase):
    def test_daemon_commands_errors_and_shutdown(self) -> None:
        with H.DaemonClient("pyo_driver.py") as cli:
            pong = cli.send_recv({"id": 1, "cmd": "ping"})
            self.assertEqual(pong["event"], "pong")

            fonts_ev = cli.send_recv({"id": 10, "cmd": "list_fonts"})
            self.assertEqual(fonts_ev["event"], "fonts_list")
            self.assertGreaterEqual(len(fonts_ev["fonts"]), 1)

            cli.send_raw(b"{bad\n")
            self.assertEqual(cli.recv()["event"], "driver_error")
            cli.send_raw(b"[]\n")
            self.assertEqual(cli.recv()["event"], "driver_error")

            unk = cli.send_recv({"id": 11, "cmd": "nope"})
            self.assertEqual(unk["event"], "driver_error")
            self.assertEqual(unk["id"], 11)

            rendered = cli.send_recv({
                "id": 12,
                "cmd": "render_blocks",
                "cell_w": 10.0,
                "cell_h": 22.0,
                "blocks": [
                    {"key": "pipe-h1", "kind": "heading", "level": 1, "text": "Pipe", "max_cols": 40, "fg": "#e6e6e6"},
                    H.math_block("pipe-im", "x_k", kind="inline_math", max_cols=30),
                ],
            })
            self.assertEqual(rendered["event"], "rendered_blocks")
            self.assertEqual(len(rendered["results"]), 2)
            self.assertTrue(all(r["ok"] for r in rendered["results"]), rendered)

            self.assertEqual(cli.send_recv({"id": 14, "cmd": "warmup"}), {"id": 14, "event": "warmup_ok"})
            self.assertEqual(cli.send_recv({"id": 13, "cmd": "clear_cache"}), {"id": 13, "event": "cache_cleared"})
            self.assertEqual(cli.send_recv({"id": 2, "cmd": "shutdown"}), {"id": 2, "event": "shutdown_ok"})
            self.assertEqual(cli.wait(timeout=5.0), 0)

    def test_daemon_cold_warmup_then_immediate_shutdown(self) -> None:
        with H.DaemonClient("pyo_driver.py") as cli:
            cli.send({"id": 1, "cmd": "warmup"})
            cli.send({"id": 2, "cmd": "shutdown"})
            self.assertEqual(cli.recv(timeout=10.0), {"id": 1, "event": "warmup_ok"})
            self.assertEqual(cli.recv(timeout=10.0), {"id": 2, "event": "shutdown_ok"})
            self.assertEqual(cli.wait(timeout=10.0), 0)

    @unittest.skipUnless(H.signal_exit_supported(), "SIGHUP not supported")
    def test_daemon_exits_on_sighup(self) -> None:
        with H.DaemonClient("pyo_driver.py") as cli:
            self.assertEqual(cli.send_recv({"id": 1, "cmd": "ping"})["event"], "pong")
            cli.send_signal(signal.SIGHUP)
            cli.wait(timeout=3.0)


if __name__ == "__main__":
    unittest.main()
