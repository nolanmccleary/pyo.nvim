#!/usr/bin/env python3
"""Persistent cross-platform Kitty typography & LaTeX math render driver for pyo.nvim.

Speaks NDJSON over stdin/stdout so it stays warm across live edits without
starting a Jupyter kernel or writing temp files to disk. Uses Pillow for
theme-matched transparent-PNG headings and lazy-loads matplotlib mathtext only
when $$...$$ display math blocks are rendered.
"""

from __future__ import annotations

import base64
from collections import OrderedDict
import importlib.util
import io
import json
import math
import os
import re
import signal
import sys
import threading
import typing as t

try:
    from PIL import Image, ImageDraw, ImageFont

    _HAS_PIL = True
except Exception:
    Image = None  # type: ignore[assignment]
    ImageDraw = None  # type: ignore[assignment]
    ImageFont = None  # type: ignore[assignment]
    _HAS_PIL = False

_MATPLOTLIB_CHECKED = False
_MATPLOTLIB_MODS: tuple[t.Any, t.Any, t.Any] | None = None

_STDOUT_LOCK = threading.Lock()
_SHUTTING_DOWN = threading.Event()
_MAX_CACHE = 512
_CACHE: OrderedDict[str, dict[str, t.Any]] = OrderedDict()
_FONT_CACHE: dict[tuple[str, int], t.Any] = {}
_NOTDEF_CACHE: dict[int, bytes] = {}
_GLYPH_CACHE: dict[tuple[int, str], bool] = {}
_MPL_TTF_DIR: str | None = None
_MPL_TTF_SEARCHED = False


def emit(payload: dict[str, t.Any]) -> None:
    """Write a single JSON line to stdout thread-safely."""
    line = json.dumps(payload, separators=(",", ":"))
    with _STDOUT_LOCK:
        sys.stdout.write(line + "\n")
        sys.stdout.flush()


def _find_mpl_ttf_dir() -> str | None:
    """Locate matplotlib's bundled TTF directory without importing matplotlib."""
    global _MPL_TTF_DIR, _MPL_TTF_SEARCHED
    if _MPL_TTF_SEARCHED:
        return _MPL_TTF_DIR
    _MPL_TTF_SEARCHED = True
    try:
        spec = importlib.util.find_spec("matplotlib")
        if spec and spec.submodule_search_locations:
            pkg_dir = spec.submodule_search_locations[0]
            ttf_dir = os.path.join(pkg_dir, "mpl-data", "fonts", "ttf")
            if os.path.isdir(ttf_dir):
                _MPL_TTF_DIR = ttf_dir
    except Exception:
        _MPL_TTF_DIR = None
    return _MPL_TTF_DIR


def _lazy_matplotlib() -> tuple[t.Any, t.Any, t.Any] | None:
    """Lazy-import matplotlib Figure & FigureCanvasAgg only when math blocks appear."""
    global _MATPLOTLIB_CHECKED, _MATPLOTLIB_MODS
    if _MATPLOTLIB_CHECKED:
        return _MATPLOTLIB_MODS
    _MATPLOTLIB_CHECKED = True
    try:
        import matplotlib

        matplotlib.use("Agg")
        from matplotlib.backends.backend_agg import FigureCanvasAgg
        from matplotlib.figure import Figure

        _MATPLOTLIB_MODS = (matplotlib, Figure, FigureCanvasAgg)
    except Exception:
        _MATPLOTLIB_MODS = None
    return _MATPLOTLIB_MODS


def _has_matplotlib() -> bool:
    try:
        return importlib.util.find_spec("matplotlib") is not None
    except Exception:
        return False


def _parse_hex_rgb(hex_color: str | None, fallback: tuple[int, int, int]) -> tuple[int, int, int]:
    if not isinstance(hex_color, str):
        return fallback
    s = hex_color.strip().lstrip("#")
    if len(s) != 6:
        return fallback
    try:
        return (int(s[0:2], 16), int(s[2:4], 16), int(s[4:6], 16))
    except ValueError:
        return fallback


def _fallback_candidates(bold: bool) -> list[str]:
    candidates: list[str] = []
    mpl_ttf = _find_mpl_ttf_dir()
    if mpl_ttf:
        if bold:
            candidates.extend([
                os.path.join(mpl_ttf, "DejaVuSerif-Bold.ttf"),
                os.path.join(mpl_ttf, "DejaVuSerif.ttf"),
                os.path.join(mpl_ttf, "DejaVuSans-Bold.ttf"),
                os.path.join(mpl_ttf, "DejaVuSans.ttf"),
            ])
        else:
            candidates.extend([
                os.path.join(mpl_ttf, "DejaVuSerif.ttf"),
                os.path.join(mpl_ttf, "DejaVuSans.ttf"),
            ])

    # Cross-platform system fallbacks (Linux & macOS) — never OS-locked
    if bold:
        candidates.extend([
            "/usr/share/fonts/truetype/dejavu/DejaVuSerif-Bold.ttf",
            "/usr/share/fonts/TTF/DejaVuSerif-Bold.ttf",
            "/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf",
            "/usr/share/fonts/TTF/DejaVuSans-Bold.ttf",
            "/usr/share/fonts/dejavu-sans-fonts/DejaVuSans-Bold.ttf",
            "/usr/share/fonts/truetype/liberation/LiberationSerif-Bold.ttf",
            "/usr/share/fonts/truetype/noto/NotoSerif-Bold.ttf",
            "/Library/Fonts/Arial Bold.ttf",
            "/System/Library/Fonts/Supplemental/Times New Roman Bold.ttf",
        ])
    else:
        candidates.extend([
            "/usr/share/fonts/truetype/dejavu/DejaVuSerif.ttf",
            "/usr/share/fonts/TTF/DejaVuSerif.ttf",
            "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf",
            "/usr/share/fonts/TTF/DejaVuSans.ttf",
            "/usr/share/fonts/dejavu-sans-fonts/DejaVuSans.ttf",
            "/usr/share/fonts/truetype/liberation/LiberationSerif-Regular.ttf",
            "/usr/share/fonts/truetype/noto/NotoSerif-Regular.ttf",
            "/Library/Fonts/Arial.ttf",
            "/System/Library/Fonts/Supplemental/Times New Roman.ttf",
        ])
    return candidates


def _resolve_font_path(bold: bool, override_bold: str | None, override_regular: str | None) -> str | None:
    candidates: list[str] = []
    if bold and override_bold:
        candidates.append(override_bold)
    elif not bold and override_regular:
        candidates.append(override_regular)
    elif bold and override_regular:
        candidates.append(override_regular)

    mpl_ttf = _find_mpl_ttf_dir()
    if mpl_ttf:
        if bold:
            candidates.append(os.path.join(mpl_ttf, "cmb10.ttf"))
        else:
            candidates.append(os.path.join(mpl_ttf, "cmr10.ttf"))

    candidates.extend(_fallback_candidates(bold))

    for path in candidates:
        if path and os.path.isfile(path):
            return path
    return None


def _resolve_fallback_font_path(bold: bool) -> str | None:
    for path in _fallback_candidates(bold):
        if path and os.path.isfile(path):
            return path
    return None


def _load_font_by_path(path: str | None, size_px: int) -> t.Any:
    key = (path or "__default__", size_px)
    cached = _FONT_CACHE.get(key)
    if cached is not None:
        return cached
    font = None
    if path:
        try:
            font = ImageFont.truetype(path, size=size_px)
        except Exception:
            font = None
    if font is None:
        try:
            font = ImageFont.load_default(size=size_px)
        except TypeError:
            font = ImageFont.load_default()
    _FONT_CACHE[key] = font
    return font


def _load_font(
    size_px: int,
    bold: bool = True,
    override_bold: str | None = None,
    override_regular: str | None = None,
) -> tuple[t.Any, t.Any]:
    primary_path = _resolve_font_path(bold, override_bold, override_regular)
    primary = _load_font_by_path(primary_path, size_px)
    fb_path = _resolve_fallback_font_path(bold)
    if fb_path and fb_path != primary_path:
        fallback = _load_font_by_path(fb_path, size_px)
    else:
        fallback = primary
    return primary, fallback


def _font_has_glyph(font: t.Any, ch: str) -> bool:
    if not ch or ch == " ":
        return True
    fid = id(font)
    gkey = (fid, ch)
    cached = _GLYPH_CACHE.get(gkey)
    if cached is not None:
        return cached
    notdef = _NOTDEF_CACHE.get(fid)
    if notdef is None:
        try:
            notdef = bytes(font.getmask("\uffff"))
        except Exception:
            notdef = b""
        _NOTDEF_CACHE[fid] = notdef
    ok = True
    try:
        m = font.getmask(ch)
        if m.size == (0, 0) or (notdef and bytes(m) == notdef):
            ok = False
    except Exception:
        ok = False
    _GLYPH_CACHE[gkey] = ok
    return ok


def _split_font_runs(text: str, primary: t.Any, fallback: t.Any) -> list[tuple[str, t.Any]]:
    if not text or fallback is primary:
        return [(text, primary)] if text else []
    runs: list[tuple[str, t.Any]] = []
    cur_chars: list[str] = []
    cur_font: t.Any = None
    for ch in text:
        target = primary if _font_has_glyph(primary, ch) else fallback
        if cur_font is None or target is cur_font:
            cur_font = target
            cur_chars.append(ch)
        else:
            runs.append(("".join(cur_chars), cur_font))
            cur_font = target
            cur_chars = [ch]
    if cur_chars and cur_font is not None:
        runs.append(("".join(cur_chars), cur_font))
    return runs


def _measure_segment(seg: str, font: t.Any) -> float:
    try:
        return float(font.getlength(seg))
    except Exception:
        bbox = font.getbbox(seg)
        return float(bbox[2] - bbox[0])


def _measure_text_px(text: str, primary: t.Any, fallback: t.Any) -> float:
    total = 0.0
    for seg, fnt in _split_font_runs(text, primary, fallback):
        total += _measure_segment(seg, fnt)
    return total


def _wrap_text_px(text: str, primary: t.Any, fallback: t.Any, max_px_w: float) -> list[str]:
    """Word-wrap text cleanly to fit within max_px_w pixels using run-aware metrics."""
    words = text.split()
    if not words:
        return [""]

    lines: list[str] = []
    cur = ""

    def measure(s: str) -> float:
        return _measure_text_px(s, primary, fallback)

    def split_long_word(word: str) -> list[str]:
        parts: list[str] = []
        piece = ""
        for ch in word:
            cand = piece + ch
            if piece and measure(cand) > max_px_w:
                parts.append(piece)
                piece = ch
            else:
                piece = cand
        if piece:
            parts.append(piece)
        return parts or [word]

    for word in words:
        cand = (cur + " " + word) if cur else word
        if cur and measure(cand) <= max_px_w:
            cur = cand
        elif not cur and measure(word) <= max_px_w:
            cur = word
        else:
            if cur:
                lines.append(cur)
                cur = ""
            if measure(word) <= max_px_w:
                cur = word
            else:
                chunks = split_long_word(word)
                lines.extend(chunks[:-1])
                cur = chunks[-1]

    if cur:
        lines.append(cur)
    return lines or [""]


def _encode_png_b64(img: t.Any) -> str:
    buf = io.BytesIO()
    img.save(buf, format="PNG", optimize=False)
    return base64.b64encode(buf.getvalue()).decode("ascii")


def _supersample_scale(cell_h: float) -> float:
    """Render 2x backing pixels on HiDPI/small-point cells so thin serifs stay crisp."""
    return 2.0 if cell_h < 28.0 else 1.0


def _render_heading(block: dict[str, t.Any], cell_w: float, cell_h: float) -> dict[str, t.Any]:
    key = block.get("key", "")
    if not _HAS_PIL:
        return {"key": key, "ok": False, "error": "Pillow is not installed"}

    level = max(1, min(3, int(block.get("level", 1))))
    text = str(block.get("text", "") or "")
    max_cols = max(8, min(512, int(block.get("max_cols", 80))))

    fg_rgb = _parse_hex_rgb(block.get("fg"), (230, 230, 230))
    accent_rgb = _parse_hex_rgb(block.get("accent"), fg_rgb)
    font_bold = block.get("font_bold")
    font_regular = block.get("font_regular")

    scale = _supersample_scale(cell_h)
    scw = cell_w * scale
    sch = cell_h * scale

    if level == 1:
        font_px = max(int(round(20 * scale)), int(round(sch * 2.00)))
        rule_thick = max(int(round(2 * scale)), int(round(sch * 0.09)))
        rule_alpha = 160
        is_bold = True
    elif level == 2:
        font_px = max(int(round(16 * scale)), int(round(sch * 1.55)))
        rule_thick = max(int(round(1 * scale)), int(round(sch * 0.05)))
        rule_alpha = 110
        is_bold = True
    else:
        font_px = max(int(round(14 * scale)), int(round(sch * 1.25)))
        rule_thick = 0
        rule_alpha = 0
        is_bold = True

    font, fallback_font = _load_font(
        font_px,
        bold=is_bold,
        override_bold=font_bold,
        override_regular=font_regular,
    )
    max_px_w = max(scw * 4.0, max_cols * scw - 4.0 * scale)
    wrapped = _wrap_text_px(text, font, fallback_font, max_px_w)

    try:
        ascent, descent = font.getmetrics()
    except Exception:
        ascent, descent = int(round(font_px * 0.8)), int(round(font_px * 0.25))

    line_step = max(font_px + int(round(2 * scale)), int(round((ascent + descent) * 1.12)))
    top_pad = max(int(round(2 * scale)), int(round(sch * 0.12)))
    rule_gap = max(int(round(3 * scale)), int(round(sch * 0.18))) if rule_thick > 0 else 0
    bottom_pad = max(int(round(2 * scale)), int(round(sch * 0.10)))

    total_text_h = len(wrapped) * line_step
    total_h = top_pad + total_text_h + (rule_gap + rule_thick if rule_thick > 0 else 0) + bottom_pad

    max_line_w = 0.0
    for ln in wrapped:
        lw = _measure_text_px(ln, font, fallback_font)
        if lw > max_line_w:
            max_line_w = lw

    if level in (1, 2):
        cols = max_cols
    else:
        cols = min(512, min(max_cols, max(1, int(math.ceil((max_line_w + 4.0 * scale) / scw)))))
    rows = min(120, max(1, int(math.ceil(total_h / sch))))

    px_w = max(1, int(round(cols * scw)))
    px_h = max(1, int(round(rows * sch)))

    img = Image.new("RGBA", (px_w, px_h), (0, 0, 0, 0))
    draw = ImageDraw.Draw(img)

    fill_rgba = (fg_rgb[0], fg_rgb[1], fg_rgb[2], 255)
    y = top_pad
    for ln in wrapped:
        x = 1.0 * scale
        for seg, seg_font in _split_font_runs(ln, font, fallback_font):
            draw.text((int(round(x)), y), seg, font=seg_font, fill=fill_rgba)
            x += _measure_segment(seg, seg_font)
        y += line_step

    if rule_thick > 0:
        ry0 = min(px_h - rule_thick - 1, top_pad + total_text_h + rule_gap)
        ry1 = min(px_h - 1, ry0 + rule_thick - 1)
        draw.rectangle(
            [(0, max(0, ry0)), (px_w - 1, max(0, ry1))],
            fill=(accent_rgb[0], accent_rgb[1], accent_rgb[2], rule_alpha),
        )

    return {
        "key": key,
        "ok": True,
        "png_b64": _encode_png_b64(img),
        "cols": cols,
        "rows": rows,
        "px_w": px_w,
        "px_h": px_h,
    }


def _strip_tex_delimiters(tex: str) -> list[str]:
    s = tex.strip()
    if s.startswith("$$") and s.endswith("$$") and len(s) >= 4:
        s = s[2:-2].strip()
    # Replace \begin{aligned} / \end{aligned} / \begin{cases} subtly if present for mathtext
    s = re.sub(r"\\begin\{[a-zA-Z*]+\}", "", s)
    s = re.sub(r"\\end\{[a-zA-Z*]+\}", "", s)
    lines = [part.strip() for part in s.split(r"\\") if part.strip()]
    return lines or [s]


def _render_math(block: dict[str, t.Any], cell_w: float, cell_h: float) -> dict[str, t.Any]:
    key = block.get("key", "")
    if not _HAS_PIL:
        return {"key": key, "ok": False, "error": "Pillow is not installed"}

    mods = _lazy_matplotlib()
    if mods is None:
        return {"key": key, "ok": False, "error": "matplotlib is not installed"}

    matplotlib, Figure, FigureCanvasAgg = mods
    tex = str(block.get("tex", "") or "")
    max_cols = max(8, min(512, int(block.get("max_cols", 80))))
    fg_hex = str(block.get("fg") or "#e6e6e6")
    if not fg_hex.startswith("#") or len(fg_hex) != 7:
        fg_hex = "#e6e6e6"

    expr_lines = _strip_tex_delimiters(tex)
    scale = _supersample_scale(cell_h)
    scw = cell_w * scale
    sch = cell_h * scale
    target_px = max(14.0 * scale, sch * 1.15)
    dpi = 144.0 * scale
    fontsize = target_px * 72.0 / dpi

    rendered_crops: list[t.Any] = []
    try:
        with matplotlib.rc_context({"mathtext.fontset": "cm"}):
            for expr in expr_lines:
                fig = Figure(figsize=(8.0, 2.0), dpi=dpi)
                fig.patch.set_alpha(0.0)
                canvas = FigureCanvasAgg(fig)
                fig.text(
                    0.5,
                    0.5,
                    f"${expr}$",
                    fontsize=fontsize,
                    color=fg_hex,
                    ha="center",
                    va="center",
                    usetex=False,
                )
                buf = io.BytesIO()
                canvas.print_figure(
                    buf,
                    format="png",
                    dpi=dpi,
                    facecolor="none",
                    edgecolor="none",
                    bbox_inches="tight",
                    pad_inches=0.06,
                )
                buf.seek(0)
                sub = Image.open(buf).convert("RGBA")
                bb = sub.getbbox()
                if bb:
                    sub = sub.crop(bb)
                rendered_crops.append(sub)
    except Exception as exc:
        return {"key": key, "ok": False, "error": str(exc)}

    if not rendered_crops:
        return {"key": key, "ok": False, "error": "empty math expression"}

    if len(rendered_crops) == 1:
        content = rendered_crops[0]
    else:
        gap = max(int(round(4 * scale)), int(round(sch * 0.25)))
        cw = max(im.width for im in rendered_crops)
        ch = sum(im.height for im in rendered_crops) + gap * (len(rendered_crops) - 1)
        content = Image.new("RGBA", (cw, ch), (0, 0, 0, 0))
        cy = 0
        for im in rendered_crops:
            content.paste(im, ((cw - im.width) // 2, cy), im)
            cy += im.height + gap

    max_content_w = max(int(round(scw * 4)), int(round(max_cols * scw)) - int(round(8 * scale)))
    if content.width > max_content_w and content.width > 0:
        fit_ratio = max_content_w / float(content.width)
        new_w = max(1, int(round(content.width * fit_ratio)))
        new_h = max(1, int(round(content.height * fit_ratio)))
        resample = Image.Resampling.LANCZOS if hasattr(Image, "Resampling") else Image.LANCZOS
        content = content.resize((new_w, new_h), resample)

    pad_v = max(int(round(4 * scale)), int(round(sch * 0.16)))
    cols = min(512, min(max_cols, max(1, int(math.ceil((content.width + 4.0 * scale) / scw)))))
    rows = min(120, max(1, int(math.ceil((content.height + pad_v * 2) / sch))))

    px_w = max(1, int(round(cols * scw)))
    px_h = max(1, int(round(rows * sch)))
    canvas_img = Image.new("RGBA", (px_w, px_h), (0, 0, 0, 0))
    paste_x = max(0, (px_w - content.width) // 2)
    paste_y = max(0, (px_h - content.height) // 2)
    canvas_img.paste(content, (paste_x, paste_y), content)

    return {
        "key": key,
        "ok": True,
        "png_b64": _encode_png_b64(canvas_img),
        "cols": cols,
        "rows": rows,
        "px_w": px_w,
        "px_h": px_h,
    }


def _cache_get(key: str) -> dict[str, t.Any] | None:
    if not key:
        return None
    val = _CACHE.get(key)
    if val is not None:
        _CACHE.move_to_end(key)
    return val


def _cache_put(key: str, val: dict[str, t.Any]) -> None:
    if not key:
        return
    _CACHE[key] = val
    _CACHE.move_to_end(key)
    while len(_CACHE) > _MAX_CACHE:
        _CACHE.popitem(last=False)


def _handle_render_blocks(req: dict[str, t.Any]) -> dict[str, t.Any]:
    req_id = req.get("id")
    cell_w = float(req.get("cell_w") or 10.0)
    cell_h = float(req.get("cell_h") or 20.0)
    if cell_w <= 0:
        cell_w = 10.0
    if cell_h <= 0:
        cell_h = 20.0

    results: list[dict[str, t.Any]] = []
    for block in req.get("blocks") or []:
        if not isinstance(block, dict):
            continue
        key = str(block.get("key") or "")
        cached = _cache_get(key)
        if cached is not None:
            results.append(cached)
            continue

        kind = block.get("kind")
        if kind == "heading":
            res = _render_heading(block, cell_w, cell_h)
        elif kind == "math":
            res = _render_math(block, cell_w, cell_h)
        else:
            res = {"key": key, "ok": False, "error": f"unknown block kind: {kind}"}

        _cache_put(key, res)
        results.append(res)

    return {"id": req_id, "event": "rendered_blocks", "results": results}


def _start_ppid_watchdog(orig_ppid: int) -> None:
    def _watch() -> None:
        while not _SHUTTING_DOWN.is_set():
            ppid = os.getppid()
            if ppid != orig_ppid or ppid <= 1:
                os._exit(0)
            _SHUTTING_DOWN.wait(0.5)

    t_watch = threading.Thread(target=_watch, daemon=True)
    t_watch.start()


def main() -> int:
    orig_ppid = os.getppid()
    _start_ppid_watchdog(orig_ppid)

    def _on_signal(_signum: int, _frame: t.Any) -> None:
        _SHUTTING_DOWN.set()
        os._exit(0)

    for sig_name in ("SIGHUP", "SIGTERM", "SIGINT"):
        sig = getattr(signal, sig_name, None)
        if sig is not None:
            try:
                signal.signal(sig, _on_signal)
            except Exception:
                pass

    for raw in sys.stdin:
        if _SHUTTING_DOWN.is_set():
            break
        line = raw.strip()
        if not line:
            continue
        try:
            req = json.loads(line)
        except Exception as exc:
            emit({"event": "driver_error", "error": f"invalid json: {exc}"})
            continue

        cmd = req.get("cmd")
        if cmd == "shutdown":
            emit({"id": req.get("id"), "event": "shutdown_ok"})
            _SHUTTING_DOWN.set()
            break
        elif cmd == "ping":
            emit({
                "id": req.get("id"),
                "event": "pong",
                "pil": _HAS_PIL,
                "matplotlib": _has_matplotlib(),
            })
        elif cmd == "clear_cache":
            _CACHE.clear()
            emit({"id": req.get("id"), "event": "cache_cleared"})
        elif cmd == "render_blocks":
            emit(_handle_render_blocks(req))
        else:
            emit({"id": req.get("id"), "event": "driver_error", "error": f"unknown cmd: {cmd}"})

    _SHUTTING_DOWN.set()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
