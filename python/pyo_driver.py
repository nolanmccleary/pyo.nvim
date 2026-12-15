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
from collections.abc import Callable
import importlib.util
import io
import math
import os
import re
import shutil
import subprocess
import sys
import threading
import typing as t

_PYO_PY_DIR = os.path.dirname(os.path.abspath(__file__))
if _PYO_PY_DIR not in sys.path:
    sys.path.insert(0, _PYO_PY_DIR)

from _pyo_ipc import _json_sanitize, emit, install_exit_signals, iter_ndjson_stdin, start_ppid_watchdog  # noqa: E402, F401

try:
    from PIL import Image, ImageDraw, ImageFont, ImageOps

    _HAS_PIL = True
except ImportError:
    Image = None  # type: ignore[assignment]
    ImageDraw = None  # type: ignore[assignment]
    ImageFont = None  # type: ignore[assignment]
    ImageOps = None  # type: ignore[assignment]
    _HAS_PIL = False

_MATHTEXT_CHECKED = False
_MATHTEXT_MODS: tuple[t.Any, t.Any, t.Any, t.Any] | None = None
_MPL_LOCK = threading.RLock()

_SHUTTING_DOWN = threading.Event()
_WARMUP_LOCK = threading.Lock()
_WARMUP_THREAD: threading.Thread | None = None
_WARMUP_DONE = False
_MAX_CACHE = 2048
_MAX_FONT_CACHE = 128
_CACHE: OrderedDict[str, dict[str, t.Any]] = OrderedDict()
_FONT_PROP_CACHE: OrderedDict[float, t.Any] = OrderedDict()
_FONT_CACHE: OrderedDict[tuple[str, int], t.Any] = OrderedDict()
_NOTDEF_CACHE: OrderedDict[tuple[str, int], bytes] = OrderedDict()
_GLYPH_CACHE: OrderedDict[tuple[tuple[str, int], str], bool] = OrderedDict()
_MPL_TTF_DIR: str | None = None
_MPL_TTF_SEARCHED = False
_BUNDLED_FONTS_CACHE: list[dict[str, t.Any]] | None = None
_SYSTEM_FONTS_CACHE: list[dict[str, t.Any]] | None = None

_VALID_MATH_FONTSETS = frozenset({"cm", "stix", "stixsans", "dejavusans", "dejavuserif"})
_LANCZOS = (
    getattr(getattr(Image, "Resampling", Image), "LANCZOS", Image.BICUBIC)
    if _HAS_PIL
    else None
)


def _lru_get(cache: OrderedDict[t.Any, t.Any], key: t.Any) -> t.Any:
    val = cache.get(key)
    if val is not None:
        cache.move_to_end(key)
    return val


def _lru_put(cache: OrderedDict[t.Any, t.Any], key: t.Any, val: t.Any, limit: int) -> None:
    cache[key] = val
    cache.move_to_end(key)
    while len(cache) > limit:
        cache.popitem(last=False)


def _find_mpl_ttf_dir() -> str | None:
    """Locate matplotlib's bundled TTF directory without importing matplotlib."""
    global _MPL_TTF_DIR, _MPL_TTF_SEARCHED
    if _MPL_TTF_SEARCHED:
        return _MPL_TTF_DIR
    _MPL_TTF_SEARCHED = True
    try:
        spec = importlib.util.find_spec("matplotlib")
        if spec and spec.submodule_search_locations:
            ttf_dir = os.path.join(spec.submodule_search_locations[0], "mpl-data", "fonts", "ttf")
            if os.path.isdir(ttf_dir):
                _MPL_TTF_DIR = ttf_dir
    except (ImportError, OSError, ValueError):
        _MPL_TTF_DIR = None
    return _MPL_TTF_DIR


def _lazy_mathtext() -> tuple[t.Any, t.Any, t.Any, t.Any] | None:
    """Lazy-init matplotlib Agg + MathTextParser('agg'), FontProperties, and numpy."""
    global _MATHTEXT_CHECKED, _MATHTEXT_MODS
    with _MPL_LOCK:
        if _MATHTEXT_CHECKED:
            return _MATHTEXT_MODS
        try:
            import matplotlib

            matplotlib.use("Agg")
            from matplotlib.font_manager import FontProperties
            from matplotlib.mathtext import MathTextParser
            import numpy as np

            _MATHTEXT_MODS = (matplotlib, MathTextParser("agg"), FontProperties, np)
        except ImportError:
            _MATHTEXT_MODS = None
        finally:
            _MATHTEXT_CHECKED = True
    return _MATHTEXT_MODS


def _render_mathtext_atom_metrics(
    expr_s: str,
    dpi: float,
    fontsize: float,
    fg_rgb: tuple[int, int, int],
) -> tuple[t.Any, float] | None:
    """Rasterize a single TeX expression to a tight RGBA Image and return (img, depth_px)."""
    mt_mods = _lazy_mathtext()
    if mt_mods is None:
        return None
    _, parser, FontProperties, np = mt_mods
    fsize = round(float(fontsize), 2)
    prop = _lru_get(_FONT_PROP_CACHE, fsize)
    if prop is None:
        prop = FontProperties(size=fsize)
        _lru_put(_FONT_PROP_CACHE, fsize, prop, 64)

    parsed = parser.parse(f"${expr_s}$", dpi=dpi, prop=prop)
    raw_img = parsed.image if hasattr(parsed, "image") else parsed[0]
    arr = np.asarray(raw_img, dtype=np.uint8)
    if arr.size == 0:
        return None
    rows = np.any(arr, axis=1)
    if not rows.any():
        return None
    cols = np.any(arr, axis=0)
    r0 = int(np.argmax(rows))
    r1 = int(len(rows) - 1 - np.argmax(rows[::-1]))
    c0 = int(np.argmax(cols))
    c1 = int(len(cols) - 1 - np.argmax(cols[::-1]))
    alpha = arr[r0 : r1 + 1, c0 : c1 + 1]
    rgba = np.empty((alpha.shape[0], alpha.shape[1], 4), dtype=np.uint8)
    rgba[..., 0] = fg_rgb[0]
    rgba[..., 1] = fg_rgb[1]
    rgba[..., 2] = fg_rgb[2]
    rgba[..., 3] = alpha
    raw_depth = float(getattr(parsed, "depth", 0.0) or 0.0)
    bottom_trim = (arr.shape[0] - 1) - r1
    depth_px = max(0.0, min(float(alpha.shape[0]), raw_depth - bottom_trim))
    return Image.fromarray(rgba, mode="RGBA"), depth_px


def _render_mathtext_atom(
    expr_s: str,
    dpi: float,
    fontsize: float,
    fg_rgb: tuple[int, int, int],
) -> t.Any:
    """Rasterize a single TeX expression directly to a tight RGBA Image without Figure overhead."""
    res = _render_mathtext_atom_metrics(expr_s, dpi, fontsize, fg_rgb)
    return res[0] if res is not None else None


def _has_matplotlib() -> bool:
    try:
        return importlib.util.find_spec("matplotlib") is not None
    except (ImportError, ValueError):
        return False


def _parse_hex_rgb(hex_color: t.Any, fallback: tuple[int, int, int]) -> tuple[int, int, int]:
    if not isinstance(hex_color, str):
        return fallback
    s = hex_color.strip()
    if len(s) != 7 or not s.startswith("#"):
        return fallback
    try:
        return (int(s[1:3], 16), int(s[3:5], 16), int(s[5:7], 16))
    except ValueError:
        return fallback


def _fallback_candidates(bold: bool) -> list[str]:
    candidates: list[str] = []
    mpl_ttf = _find_mpl_ttf_dir()
    if mpl_ttf:
        names = (
            ("DejaVuSerif-Bold.ttf", "DejaVuSerif.ttf", "DejaVuSans-Bold.ttf", "DejaVuSans.ttf")
            if bold
            else ("DejaVuSerif.ttf", "DejaVuSans.ttf")
        )
        candidates.extend(os.path.join(mpl_ttf, fn) for fn in names)

    s_suf = " Bold" if bold else ""
    if sys.platform.startswith("win"):
        wfonts = os.path.join(os.environ.get("WINDIR") or r"C:\Windows", "Fonts")
        wnames = ("timesbd.ttf", "arialbd.ttf", "segoeui.ttf") if bold else ("times.ttf", "arial.ttf", "segoeui.ttf")
        candidates.extend(os.path.join(wfonts, fn) for fn in wnames)
    elif sys.platform == "darwin":
        candidates.extend([
            f"/Library/Fonts/Arial{s_suf}.ttf",
            f"/System/Library/Fonts/Supplemental/Times New Roman{s_suf}.ttf",
        ])
    else:
        b_suf = "-Bold" if bold else ""
        r_suf = "Bold" if bold else "Regular"
        candidates.extend([
            f"/usr/share/fonts/truetype/dejavu/DejaVuSerif{b_suf}.ttf",
            f"/usr/share/fonts/TTF/DejaVuSerif{b_suf}.ttf",
            f"/usr/share/fonts/truetype/dejavu/DejaVuSans{b_suf}.ttf",
            f"/usr/share/fonts/TTF/DejaVuSans{b_suf}.ttf",
            f"/usr/share/fonts/dejavu-sans-fonts/DejaVuSans{b_suf}.ttf",
            f"/usr/share/fonts/truetype/liberation/LiberationSerif-{r_suf}.ttf",
            f"/usr/share/fonts/truetype/noto/NotoSerif-{r_suf}.ttf",
        ])
    return candidates


def _bundled_fonts() -> list[dict[str, t.Any]]:
    """Return cross-platform bundled matplotlib font families (fast, no OS walk)."""
    global _BUNDLED_FONTS_CACHE
    if _BUNDLED_FONTS_CACHE is not None:
        return _BUNDLED_FONTS_CACHE
    mpl_ttf = _find_mpl_ttf_dir()
    if not mpl_ttf:
        _BUNDLED_FONTS_CACHE = []
        return _BUNDLED_FONTS_CACHE
    specs = (
        ("Computer Modern", "cmr10.ttf", "cmb10.ttf", "cm"),
        ("Computer Modern Sans", "cmss10.ttf", "cmss10.ttf", "cm"),
        ("Computer Modern Typewriter", "cmtt10.ttf", "cmtt10.ttf", "cm"),
        ("STIX General", "STIXGeneral.ttf", "STIXGeneralBol.ttf", "stix"),
        ("DejaVu Serif", "DejaVuSerif.ttf", "DejaVuSerif-Bold.ttf", "dejavuserif"),
        ("DejaVu Sans", "DejaVuSans.ttf", "DejaVuSans-Bold.ttf", "dejavusans"),
    )
    out: list[dict[str, t.Any]] = []
    for name, reg_fn, bold_fn, math_fs in specs:
        reg_p, bold_p = os.path.join(mpl_ttf, reg_fn), os.path.join(mpl_ttf, bold_fn)
        has_r, has_b = os.path.isfile(reg_p), os.path.isfile(bold_p)
        if has_r or has_b:
            out.append({
                "name": name,
                "source": "bundled",
                "regular": reg_p if has_r else bold_p,
                "bold": bold_p if has_b else reg_p,
                "mathtext_fontset": math_fs,
            })
    _BUNDLED_FONTS_CACHE = out
    return out


def _system_font_dirs() -> list[str]:
    if sys.platform == "darwin":
        return ["/System/Library/Fonts", "/Library/Fonts", os.path.expanduser("~/Library/Fonts")]
    if sys.platform.startswith("win"):
        windir = os.environ.get("WINDIR") or r"C:\Windows"
        return [os.path.join(windir, "Fonts"), os.path.expanduser("~/AppData/Local/Microsoft/Windows/Fonts")]
    return ["/usr/share/fonts", "/usr/local/share/fonts", os.path.expanduser("~/.local/share/fonts"), os.path.expanduser("~/.fonts")]


def _pick_best_style(variants: list[tuple[str, str]], want_bold: bool) -> str | None:
    pos_terms = ("bold", "semibold", "demi") if want_bold else ("regular", "roman", "book", "medium")
    neg_terms = ("black", "heavy", "condensed", "narrow") if want_bold else ("bold", "black", "heavy", "thin", "light")
    neg_pen = 3 if want_bold else 5

    def _score(item: tuple[str, str]) -> int:
        sl = (item[0] or "").lower()
        is_italic = any(k in sl for k in ("italic", "oblique", "slanted"))
        pos_hit = (not want_bold and not sl) or any(k in sl for k in pos_terms)
        return (10 if pos_hit else 0) - (neg_pen if any(k in sl for k in neg_terms) else 0) + (0 if is_italic else 4)

    return max(variants, key=_score)[1] if variants else None


def _fc_list_fonts(bundled_names: set[str]) -> dict[str, list[tuple[str, str]]] | None:
    """Fast Linux/BSD font enumeration via fontconfig (`fc-list`) when available."""
    if sys.platform == "darwin" or os.name == "nt":
        return None
    fc_bin = shutil.which("fc-list")
    if not fc_bin:
        return None
    try:
        res = subprocess.run(
            [fc_bin, "--format=%{family}\t%{style}\t%{file}\n"],
            capture_output=True,
            text=True,
            timeout=3,
        )
    except (OSError, subprocess.SubprocessError):
        return None
    if res.returncode != 0 or not res.stdout.strip():
        return None

    grouped: dict[str, list[tuple[str, str]]] = {}
    for line in res.stdout.splitlines():
        parts = line.split("\t")
        if len(parts) < 3:
            continue
        fam_raw, style_raw, path = parts[0], parts[1], parts[2]
        path = path.strip()
        if not path.lower().endswith((".ttf", ".otf", ".ttc")) or not os.path.isfile(path):
            continue
        fam = fam_raw.split(",")[0].strip()
        if not fam or fam.startswith(".") or fam.lower() in bundled_names:
            continue
        style = style_raw.split(",")[0].strip()
        grouped.setdefault(fam, []).append((style, path))
    return grouped if grouped else None


def _system_fonts() -> list[dict[str, t.Any]]:
    """Scan standard OS font directories once and cache discovered font families."""
    global _SYSTEM_FONTS_CACHE
    if _SYSTEM_FONTS_CACHE is not None:
        return _SYSTEM_FONTS_CACHE
    if not _HAS_PIL:
        _SYSTEM_FONTS_CACHE = []
        return _SYSTEM_FONTS_CACHE

    bundled_names = {entry["name"].lower() for entry in _bundled_fonts()}
    grouped = _fc_list_fonts(bundled_names)
    if grouped is None:
        grouped = {}
        for root_dir in _system_font_dirs():
            if not root_dir or not os.path.isdir(root_dir):
                continue
            for cur_root, _, files in os.walk(root_dir):
                for fn in files:
                    if not fn.lower().endswith((".ttf", ".otf", ".ttc")):
                        continue
                    path = os.path.join(cur_root, fn)
                    try:
                        f = ImageFont.truetype(path, 16)
                        fam, style = f.getname()
                    except (OSError, ValueError):
                        continue
                    if not fam or fam.startswith(".") or fam.lower() in bundled_names:
                        continue
                    grouped.setdefault(fam, []).append((style or "", path))

    out: list[dict[str, t.Any]] = []
    for fam in sorted(grouped.keys(), key=lambda s: s.lower()):
        variants = grouped[fam]
        reg = _pick_best_style(variants, want_bold=False)
        bold = _pick_best_style(variants, want_bold=True)
        out.append({
            "name": fam,
            "source": "system",
            "regular": reg or bold,
            "bold": bold or reg,
            "mathtext_fontset": None,
        })

    _SYSTEM_FONTS_CACHE = out
    return _SYSTEM_FONTS_CACHE


def _list_fonts() -> list[dict[str, t.Any]]:
    return _bundled_fonts() + _system_fonts()


def _find_family_font_path(family: str, bold: bool) -> str | None:
    target = family.strip().lower()
    if not target:
        return None
    for pool in (_bundled_fonts, _system_fonts):
        for entry in pool():
            if entry["name"].lower() == target:
                return entry.get("bold" if bold else "regular")
    return None


def _try_truetype(path: str, size_px: int) -> t.Any:
    key = (path, size_px)
    cached = _lru_get(_FONT_CACHE, key)
    if cached is not None:
        return cached
    try:
        font = ImageFont.truetype(path, size=size_px)
    except (OSError, ValueError):
        return None
    _lru_put(_FONT_CACHE, key, font, _MAX_FONT_CACHE)
    return font


def _load_default_font(size_px: int) -> t.Any:
    key = ("__default__", size_px)
    cached = _lru_get(_FONT_CACHE, key)
    if cached is not None:
        return cached
    try:
        font = ImageFont.load_default(size=size_px)
    except TypeError:
        font = ImageFont.load_default()
    _lru_put(_FONT_CACHE, key, font, _MAX_FONT_CACHE)
    return font


def _load_font(
    size_px: int,
    bold: bool = True,
    override_bold: str | None = None,
    override_regular: str | None = None,
    font_family: str | None = None,
) -> tuple[t.Any, t.Any]:
    primary_candidates: list[str] = []
    ov = (override_bold or override_regular) if bold else override_regular
    if ov:
        primary_candidates.append(ov)
    if font_family:
        fam_path = _find_family_font_path(font_family, bold)
        if fam_path:
            primary_candidates.append(fam_path)
    mpl_ttf = _find_mpl_ttf_dir()
    if mpl_ttf:
        primary_candidates.append(os.path.join(mpl_ttf, "cmb10.ttf" if bold else "cmr10.ttf"))

    fallback_cands = _fallback_candidates(bold)
    primary = primary_path = fallback = None

    for cand in primary_candidates:
        if cand and os.path.isfile(cand):
            font = _try_truetype(cand, size_px)
            if font is not None:
                primary, primary_path = font, cand
                break

    for fb_cand in fallback_cands:
        if fb_cand and os.path.isfile(fb_cand):
            if fb_cand == primary_path:
                fallback = primary
                break
            font = _try_truetype(fb_cand, size_px)
            if font is not None:
                if primary is None:
                    primary, primary_path = font, fb_cand
                fallback = font
                break

    if primary is None:
        primary = _load_default_font(size_px)
    return primary, fallback if fallback is not None else primary


def _font_cache_key(font: t.Any) -> tuple[str, int]:
    path = getattr(font, "path", None)
    size = int(getattr(font, "size", 0) or 0)
    return (str(path), size) if path else (f"mem:{id(font)}", size)


def _font_has_glyph(font: t.Any, ch: str) -> bool:
    if not ch or ch == " ":
        return True
    fkey = _font_cache_key(font)
    gkey = (fkey, ch)
    cached = _lru_get(_GLYPH_CACHE, gkey)
    if cached is not None:
        return cached
    notdef = _lru_get(_NOTDEF_CACHE, fkey)
    if notdef is None:
        try:
            notdef = bytes(font.getmask("\uffff"))
        except (AttributeError, OSError, TypeError, ValueError):
            notdef = b""
        _lru_put(_NOTDEF_CACHE, fkey, notdef, _MAX_FONT_CACHE)
    ok = True
    try:
        m = font.getmask(ch)
        if m.size == (0, 0) or (notdef and bytes(m) == notdef):
            ok = False
    except (AttributeError, OSError, TypeError, ValueError):
        ok = False
    _lru_put(_GLYPH_CACHE, gkey, ok, _MAX_CACHE)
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
    if not seg:
        return 0.0
    try:
        return float(font.getlength(seg))
    except (AttributeError, OSError, TypeError, ValueError):
        try:
            bbox = font.getbbox(seg)
            return float(bbox[2] - bbox[0]) if bbox else 0.0
        except (AttributeError, OSError, TypeError, ValueError):
            return float(len(seg) * 8.0)


def _measure_text_px(text: str, primary: t.Any, fallback: t.Any) -> float:
    total = 0.0
    for seg, fnt in _split_font_runs(text, primary, fallback):
        total += _measure_segment(seg, fnt)
    return total


_HEADING_SPECS = {
    1: (20, 2.00, 2, 0.09, 160),
    2: (16, 1.55, 1, 0.05, 110),
    3: (14, 1.25, 0, 0.00, 0),
}


def _ok_block(key: str, img: t.Any, cols: int, rows: int) -> dict[str, t.Any]:
    return {"key": key, "ok": True, "png_b64": _encode_png_b64(img), "cols": cols, "rows": rows, "px_w": img.width, "px_h": img.height}


def _err_block(key: str, error: str) -> dict[str, t.Any]:
    return {"key": key, "ok": False, "error": error}


def _fit_image(img: t.Any, max_w: int, max_h: int) -> t.Any:
    if (img.width <= max_w and img.height <= max_h) or img.width <= 0 or img.height <= 0:
        return img
    ratio = min(max_w / float(img.width), max_h / float(img.height))
    return img.resize((max(1, int(round(img.width * ratio))), max(1, int(round(img.height * ratio)))), _LANCZOS)


def _center_on_canvas(content: t.Any, px_w: int, px_h: int) -> t.Any:
    canvas = Image.new("RGBA", (px_w, px_h), (0, 0, 0, 0))
    canvas.paste(content, (max(0, (px_w - content.width) // 2), max(0, (px_h - content.height) // 2)), content)
    return canvas


def _wrap_text_px(text: str, primary: t.Any, fallback: t.Any, max_px_w: float) -> list[str]:
    """Word-wrap text cleanly to fit within max_px_w pixels using run-aware metrics."""
    words = text.split()
    if not words:
        return [""]
    lines: list[str] = []
    cur = ""

    def split_long_word(word: str) -> list[str]:
        parts: list[str] = []
        piece = ""
        for ch in word:
            cand = piece + ch
            if piece and _measure_text_px(cand, primary, fallback) > max_px_w:
                parts.append(piece)
                piece = ch
            else:
                piece = cand
        if piece:
            parts.append(piece)
        return parts or [word]

    for word in words:
        cand = (cur + " " + word) if cur else word
        if _measure_text_px(cand, primary, fallback) <= max_px_w:
            cur = cand
        else:
            if cur:
                lines.append(cur)
                cur = ""
            if _measure_text_px(word, primary, fallback) <= max_px_w:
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
    img.save(buf, format="PNG", optimize=False, compress_level=1)
    return base64.b64encode(buf.getvalue()).decode("ascii")


def _supersample_scale(cell_h: float) -> float:
    """Render 2x backing pixels on HiDPI/small-point cells so thin serifs stay crisp."""
    return 2.0 if cell_h < 28.0 else 1.0


def _render_heading(block: dict[str, t.Any], cell_w: float, cell_h: float) -> dict[str, t.Any]:
    key = block.get("key", "")
    if not _HAS_PIL:
        return _err_block(key, "Pillow is not installed")

    level = max(1, min(3, int(block.get("level", 1))))
    text = str(block.get("text", "") or "")
    max_cols = max(8, min(512, int(block.get("max_cols", 80))))

    fg_rgb = _parse_hex_rgb(block.get("fg"), (230, 230, 230))
    accent_rgb = _parse_hex_rgb(block.get("accent"), fg_rgb)

    scale = _supersample_scale(cell_h)
    scw, sch = cell_w * scale, cell_h * scale
    min_px, h_mult, min_rule, r_mult, rule_alpha = _HEADING_SPECS[level]
    font_px = max(int(round(min_px * scale)), int(round(sch * h_mult)))
    rule_thick = max(int(round(min_rule * scale)), int(round(sch * r_mult))) if min_rule > 0 else 0

    font, fallback_font = _load_font(
        font_px,
        bold=True,
        override_bold=block.get("font_bold"),
        override_regular=block.get("font_regular"),
        font_family=block.get("font_family"),
    )
    max_px_w = max(scw * 4.0, max_cols * scw - 4.0 * scale)
    wrapped = _wrap_text_px(text, font, fallback_font, max_px_w)

    try:
        ascent, descent = font.getmetrics()
    except (AttributeError, OSError, TypeError, ValueError):
        ascent, descent = int(round(font_px * 0.8)), int(round(font_px * 0.25))

    line_step = max(font_px + int(round(2 * scale)), int(round((ascent + descent) * 1.12)))
    top_pad = max(int(round(2 * scale)), int(round(sch * 0.12)))
    rule_gap = max(int(round(3 * scale)), int(round(sch * 0.18))) if rule_thick > 0 else 0
    bottom_pad = max(int(round(2 * scale)), int(round(sch * 0.10)))
    total_text_h = len(wrapped) * line_step
    total_h = top_pad + total_text_h + (rule_gap + rule_thick if rule_thick > 0 else 0) + bottom_pad

    max_line_w = max((_measure_text_px(ln, font, fallback_font) for ln in wrapped), default=0.0)
    cols = max_cols if level in (1, 2) else min(512, min(max_cols, max(1, int(math.ceil((max_line_w + 4.0 * scale) / scw)))))
    rows = min(120, max(1, int(math.ceil(total_h / sch))))

    px_w = max(1, min(8192, int(round(cols * scw))))
    px_h = max(1, min(8192, int(round(rows * sch))))
    img = Image.new("RGBA", (px_w, px_h), (0, 0, 0, 0))
    draw = ImageDraw.Draw(img)

    fill_rgba = (*fg_rgb, 255)
    y = top_pad
    for ln in wrapped:
        x = 1.0 * scale
        for seg, seg_font in _split_font_runs(ln, font, fallback_font):
            draw.text((int(round(x)), y), seg, font=seg_font, fill=fill_rgba)
            x += _measure_segment(seg, seg_font)
        y += line_step

    if rule_thick > 0:
        ry0 = min(px_h - rule_thick - 1, top_pad + total_text_h + rule_gap)
        draw.rectangle([(0, max(0, ry0)), (px_w - 1, min(px_h - 1, ry0 + rule_thick - 1))], fill=(*accent_rgb, rule_alpha))

    return _ok_block(key, img, cols, rows)


_LATEX_SIZE_MULTS = {
    "tiny": 0.50, "scriptsize": 0.70, "footnotesize": 0.80, "small": 0.90, "normalsize": 1.00,
    "large": 1.20, "Large": 1.44, "LARGE": 1.73, "huge": 2.07, "Huge": 2.49,
}
_LATEX_SIZE_RE = re.compile(r"(?<!\\)((?:\\\\)*)\\(" + "|".join(_LATEX_SIZE_MULTS) + r")(?![A-Za-z])")


def _extract_internal_size(tex: str) -> tuple[str, float]:
    """Extract standard LaTeX size command multiplier and strip commands for mathtext."""
    mult = 1.0

    def _repl(match: re.Match[str]) -> str:
        nonlocal mult
        mult = _LATEX_SIZE_MULTS.get(match.group(2), 1.0)
        return match.group(1)

    return _LATEX_SIZE_RE.sub(_repl, tex).strip(), mult


_MATRIX_ENVS = frozenset({
    "bmatrix", "pmatrix", "vmatrix", "Bmatrix", "Vmatrix",
    "matrix", "smallmatrix", "cases", "dcases", "rcases", "array",
})
_TWO_ARG_CMDS = frozenset({r"\frac", r"\dfrac", r"\tfrac", r"\overset", r"\underset"})
_OUTER_ALIGN_ENVS = frozenset({
    "aligned", "align", "align*", "eqnarray", "eqnarray*",
    "split", "flalign", "flalign*", "alignat", "alignat*",
})
_OUTER_BLOCK_ENVS = _OUTER_ALIGN_ENVS | frozenset({
    "gathered", "gather", "gather*", "equation", "equation*",
    "multline", "multline*", "subequations",
})
_FONT_OR_ACCENT_CMDS = (
    "mathbf", "mathbb", "mathsf", "mathrm", "mathit", "mathcal", "mathtt", "mathfrak",
    "dot", "ddot", "hat", "bar", "tilde", "vec", "overline", "underline", "sqrt",
)
_FONT_OR_ACCENT_SET = frozenset(_FONT_OR_ACCENT_CMDS)
_SUP_SUB_ARG_CMDS = _FONT_OR_ACCENT_SET | frozenset({
    "frac", "dfrac", "tfrac", "overset", "underset", "text", "mbox", "hbox", "operatorname", "boxed",
})
_FONT_ACCENT_START_RE = re.compile(r"(?<!\\)((?:\\\\)*)\\(" + "|".join(_FONT_OR_ACCENT_CMDS) + r")(?![A-Za-z])")
_STRIP_MODIFIER_CMDS_RE = re.compile(
    r"(?<!\\)((?:\\\\)*)\\(?:limits|nolimits|displaystyle|textstyle|scriptstyle|scriptscriptstyle|nonumber|notag)(?![A-Za-z])"
)
_STRIP_DELIM_SIZE_RE = re.compile(r"(?<!\\)((?:\\\\)*)\\(?:big|Big|bigg|Bigg)[lrm]?(?![A-Za-z])")
_SUP_SUB_CMD_RE = re.compile(r"([_^])\s*(\\[A-Za-z]+)")
_ENV_TAG_RE = re.compile(r"(?<!\\)(?:\\\\)*\\(begin|end)\{([A-Za-z0-9_*:-]+)\}")
_BOXED_RE = re.compile(r"(?<!\\)((?:\\\\)*)\\boxed\s*\{")
_FRAC_CMD_RE = re.compile(r"(?<!\\)((?:\\\\)*)\\frac(?![A-Za-z])")
_COMMENT_RE = re.compile(r"(?<!\\)((?:\\\\)*)%[^\r\n]*")
_ROW_OPT_ARG_RE = re.compile(r"^\s*\[[^\]]*\]\s*")
_TEXTCOLOR_RE = re.compile(r"(?<!\\)((?:\\\\)*)\\textcolor\s*\{")
_STRIP_BRACE_CMD_RE = re.compile(r"(?<!\\)((?:\\\\)*)\\(color|hspace|vspace|label|tag)\s*\{")
_UNWRAP_CMD_RE = re.compile(r"(?<!\\)((?:\\\\)*)\\(?:underbrace|overbrace|cancel|smash|mathclap|vphantom)\s*\{")
_PMOD_RE = re.compile(r"(?<!\\)((?:\\\\)*)\\pmod\s*\{")
_XARROW_RE = re.compile(r"(?<!\\)((?:\\\\)*)\\x(right|left)arrow(?![A-Za-z])")
_REF_CMD_RE = re.compile(r"(?<!\\)((?:\\\\)*)\\(eqref|ref)\s*\{")
_READ_CMD_RE = re.compile(r"\\([A-Za-z]+)|\\.")
_AMP_ESC_RE = re.compile(r"(?<!\\)((?:\\\\)*)\\&")
_INLINE_LINEBREAK_RE = re.compile(r"\\([A-Za-z]+|[^\\A-Za-z])|(\\\\)")
_HLINE_RE = re.compile(r"(?<!\\)((?:\\\\)*)\\hline(?![A-Za-z])")
_WRAP_ACCENT_RE = re.compile(r"\\(bar|overline|hat)\s*\{\s*$")
_WRAP_OPEN_BRACE_RE = re.compile(r"(?<!\\)\{\s*$")
_WRAP_CLOSE_BRACE_RE = re.compile(r"^\s*\}")
_TRAIL_SCRIPT_RE = re.compile(r"^\s*([_^])")
_LEFT_WRAP_PATS = tuple(
    (re.compile(lp), re.compile(rp), bs)
    for lp, rp, bs in (
        (r"\\left\s*\[\s*$", r"^\s*\\right\s*\]", "bmatrix"),
        (r"\\left\s*\(\s*$", r"^\s*\\right\s*\)", "pmatrix"),
        (r"\\left\s*\|\s*$", r"^\s*\\right\s*\|", "vmatrix"),
        (r"\\left\s*\\\{\s*$", r"^\s*\\right\s*\\\}", "Bmatrix"),
        (r"\\left\s*\\\{\s*$", r"^\s*\\right\s*\.", "cases"),
        (r"\\left\s*\\\|\s*$", r"^\s*\\right\s*\\\|", "Vmatrix"),
    )
)
_RM_OPS = (
    "Var", "Cov", "Tr", "tr", "rank", "diag", "sign", "sgn", "sinc",
    "sech", "csch", "erf", "erfc", "arcsec", "arccsc", "arccot", "supp", "span",
)
_TEX_ALIASES = {
    **{op: rf"\mathrm{{{op}}}" for op in _RM_OPS},
    "qquad": r"\quad\quad", "boldsymbol": r"\mathbf", "bm": r"\mathbf", "stackrel": r"\overset",
    "square": r"\blacksquare", "Box": r"\blacksquare", "qed": r"\blacksquare",
    "implies": r"\Rightarrow", "impliedby": r"\Leftarrow", "iff": r"\Leftrightarrow",
    "to": r"\rightarrow", "dots": r"\ldots", "le": r"\leq", "ge": r"\geq", "ne": r"\neq",
    "coloneqq": r":=", "eqqcolon": r"=:", "lvert": "|", "rvert": "|", "lVert": r"\|", "rVert": r"\|",
    "cfrac": r"\frac", "tbinom": r"\binom", "dbinom": r"\binom", "thickspace": r"\;",
    "medspace": r"\:", "thinspace": r"\,", "negthinspace": r"\!", "enskip": r"\quad",
    "enspace": r"\quad", "hphantom": r"\phantom", "strut": "",
    "argmax": r"\mathrm{arg\,max}", "argmin": r"\mathrm{arg\,min}", "bmod": r"\mathrm{mod}",
}
_TEX_ALIAS_RE = re.compile(r"(?<!\\)((?:\\\\)*)\\(" + "|".join(_TEX_ALIASES) + r")(?![A-Za-z])")
_TEX_LINEBREAK_RE = re.compile(r"(?<!\\)((?:\\\\)*)\\(?:newline|linebreak|cr)(?![A-Za-z])")
_TEXT_WRAP_CMDS = tuple(
    (cmd, re.compile(r"(?<!\\)((?:\\\\)*)\\" + cmd + r"\s*\{"), target)
    for cmd, target in (
        ("texttt", "mathtt"), ("textsf", "mathsf"), ("textbf", "mathbf"), ("textit", "mathit"),
        ("text", "mathrm"), ("textrm", "mathrm"), ("intertext", "mathrm"), ("shortintertext", "mathrm"),
        ("operatorname", "mathrm"), ("mbox", "mathrm"), ("hbox", "mathrm"),
    )
)


def _skip_ws(s: str, pos: int) -> int:
    n = len(s)
    while pos < n and s[pos].isspace():
        pos += 1
    return pos


def _is_escaped(s: str, idx: int) -> bool:
    bs = 0
    p = idx - 1
    while p >= 0 and s[p] == "\\":
        bs += 1
        p -= 1
    return (bs % 2) == 1


def _extract_delimited(s: str, open_idx: int, open_ch: str = "{", close_ch: str = "}") -> tuple[str, int] | None:
    """Given s[open_idx] == open_ch, return (inner, idx_after_close)."""
    if open_idx >= len(s) or s[open_idx] != open_ch:
        return None
    depth, i, n = 0, open_idx, len(s)
    while i < n:
        ch = s[i]
        if ch == "\\":
            i += 2
            continue
        if ch == open_ch:
            depth += 1
        elif ch == close_ch:
            depth -= 1
            if depth == 0:
                return s[open_idx + 1:i], i + 1
        i += 1
    return None


def _read_opt_bracket(s: str, pos: int) -> tuple[str | None, int]:
    """Read optional whitespace + [...] returning (inner_or_none, next_pos)."""
    q = _skip_ws(s, pos)
    if q < len(s) and s[q] == "[":
        ext = _extract_delimited(s, q, "[", "]")
        if ext:
            return ext[0], ext[1]
    return None, pos


def _sub_braced(s: str, pat: re.Pattern[str], repl_fn: Callable[[re.Match[str], str], str]) -> str:
    """Substitute matched \\cmd{...} with balanced brace extraction and backslash parity."""
    out: list[str] = []
    pos = 0
    while True:
        m = pat.search(s, pos)
        if not m:
            out.append(s[pos:])
            return "".join(out)
        out.append(s[pos:m.start()] + m.group(1))
        ext = _extract_delimited(s, m.end() - 1)
        if not ext:
            out.append(s[m.start() + len(m.group(1)):m.end()])
            pos = m.end()
            continue
        out.append(repl_fn(m, ext[0]))
        pos = ext[1]


def _split_inline_math_in_text(s: str) -> list[tuple[bool, str]]:
    """Split text content into (is_math, chunk) around unescaped $...$."""
    parts: list[tuple[bool, str]] = []
    pos, start, n, in_math = 0, 0, len(s), False
    while pos < n:
        ch = s[pos]
        if ch == "\\":
            pos += 2
            continue
        if ch == "$":
            parts.append((in_math, s[start:pos]))
            in_math = not in_math
            pos += 1
            start = pos
            continue
        pos += 1
    if in_math:
        return [(False, s.replace("$", r"\$"))]
    if start < n:
        parts.append((False, s[start:n]))
    return [(is_m, txt) for is_m, txt in parts if txt]


def _replace_cmd_with_text_arg(
    s: str,
    cmd: str,
    target_cmd: str = "mathrm",
    strip_cmd: bool = False,
    _pat: re.Pattern[str] | None = None,
) -> str:
    """Replace \\cmd{...} handling nested braces, nested commands, and inline $...$."""
    pat = _pat or re.compile(r"(?<!\\)((?:\\\\)*)\\" + re.escape(cmd) + r"\s*\{")

    def _repl(_m: re.Match[str], inner: str) -> str:
        flat_inner = _replace_cmd_with_text_arg(inner, cmd, target_cmd=target_cmd, strip_cmd=True, _pat=pat)
        if strip_cmd:
            return flat_inner
        pieces: list[str] = []
        for is_math, piece in _split_inline_math_in_text(flat_inner):
            if is_math:
                pieces.append(piece)
            elif not piece.strip():
                if piece:
                    pieces.append(r"\ ")
            else:
                lead = r"\ " if piece[0].isspace() else ""
                trail = r"\ " if piece[-1].isspace() else ""
                spaced = re.sub(r"\s+", r"\\ ", piece.strip())
                pieces.append(f"{lead}\\{target_cmd}{{{spaced}}}{trail}")
        return "".join(pieces)

    return _sub_braced(s, pat, _repl)


def _read_tex_arg(s: str, pos: int) -> tuple[str, int] | None:
    """Read one normalized TeX argument (balanced {...}, \\frac, \\font/accent arg, \\cmd, or char)."""
    pos = _skip_ws(s, pos)
    if pos >= len(s):
        return None
    if s[pos] == "{":
        ext = _extract_delimited(s, pos)
        return (_normalize_frac(ext[0]), ext[1]) if ext else None
    if s[pos] == "\\":
        m = _READ_CMD_RE.match(s, pos)
        if m:
            cmd, end = m.group(1), m.end()
            if cmd == "frac":
                a1 = _read_tex_arg(s, end)
                a2 = _read_tex_arg(s, a1[1]) if a1 else None
                if a1 and a2:
                    return f"\\frac{{{a1[0]}}}{{{a2[0]}}}", a2[1]
            elif cmd in _FONT_OR_ACCENT_SET:
                scan_pos, root_prefix = end, ""
                if cmd == "sqrt":
                    opt_txt, scan_pos = _read_opt_bracket(s, scan_pos)
                    if opt_txt is not None:
                        root_prefix = f"[{opt_txt}]"
                sub = _read_tex_arg(s, scan_pos)
                if sub:
                    return f"\\{cmd}{root_prefix}{{{sub[0]}}}", sub[1]
            return m.group(0), end
    return s[pos], pos + 1


def _brace_font_accents(s: str) -> str:
    """Brace unbraced font/accent/sqrt args (e.g. \\hat \\mathbf{x} -> \\hat{\\mathbf{x}})."""
    out: list[str] = []
    pos = 0
    while True:
        m = _FONT_ACCENT_START_RE.search(s, pos)
        if not m:
            out.append(s[pos:])
            return "".join(out)
        out.append(s[pos:m.start()] + m.group(1))
        cmd, after, root_prefix = m.group(2), m.end(), ""
        if cmd == "sqrt":
            opt_txt, next_pos = _read_opt_bracket(s, after)
            if opt_txt is not None:
                root_prefix, after = f"[{opt_txt}]", next_pos
        after_ws = _skip_ws(s, after)
        if after_ws < len(s) and s[after_ws] == "{":
            out.append(f"\\{cmd}{root_prefix}{{")
            pos = after_ws + 1
            continue
        arg = _read_tex_arg(s, after_ws)
        if not arg:
            out.append(f"\\{cmd}{root_prefix}")
            pos = after
        else:
            out.append(f"\\{cmd}{root_prefix}{{{arg[0]}}}")
            pos = arg[1]


def _normalize_frac(s: str) -> str:
    """Normalize \\frac a b -> \\frac{a}{b} (recursively) for matplotlib.mathtext."""
    out: list[str] = []
    pos = 0
    while True:
        m = _FRAC_CMD_RE.search(s, pos)
        if not m:
            out.append(s[pos:])
            return "".join(out)
        a1 = _read_tex_arg(s, m.end())
        a2 = _read_tex_arg(s, a1[1]) if a1 else None
        if not a1 or not a2:
            out.append(s[pos:m.end()])
            pos = m.end()
            continue
        out.append(f"{s[pos:m.start()]}{m.group(1)}\\frac{{{a1[0]}}}{{{a2[0]}}}")
        pos = a2[1]


def _brace_sup_sub_cmds(s: str) -> str:
    """Convert ^\\mathsf{T} or ^\\frac{1}{2} into ^{\\mathsf{T}} / ^{\\frac{1}{2}}."""
    out: list[str] = []
    pos, n = 0, len(s)
    while pos < n:
        m = _SUP_SUB_CMD_RE.search(s, pos)
        if not m:
            out.append(s[pos:])
            break
        if _is_escaped(s, m.start()):
            out.append(s[pos:m.end()])
            pos = m.end()
            continue
        out.append(s[pos:m.start()])
        op, cmd = m.group(1), m.group(2)
        after = _skip_ws(s, m.end())
        ext1 = _extract_delimited(s, after) if cmd[1:] in _SUP_SUB_ARG_CMDS and after < n and s[after] == "{" else None
        if ext1:
            inner1, end1 = ext1
            if cmd in _TWO_ARG_CMDS:
                a2_pos = _skip_ws(s, end1)
                ext2 = _extract_delimited(s, a2_pos) if a2_pos < n and s[a2_pos] == "{" else None
                if ext2:
                    out.append(f"{op}{{{cmd}{{{inner1}}}{{{ext2[0]}}}}}")
                    pos = ext2[1]
                    continue
            out.append(f"{op}{{{cmd}{{{inner1}}}}}")
            pos = end1
        else:
            out.append(f"{op}{{{cmd}}}")
            pos = m.end()
    return "".join(out)


def _replace_textcolor(s: str) -> str:
    out: list[str] = []
    pos = 0
    while True:
        m = _TEXTCOLOR_RE.search(s, pos)
        if not m:
            out.append(s[pos:])
            return "".join(out)
        out.append(s[pos:m.start()] + m.group(1))
        c_ext = _extract_delimited(s, m.end() - 1)
        if not c_ext:
            out.append(s[m.start() + len(m.group(1)):m.end()])
            pos = m.end()
            continue
        q = _skip_ws(s, c_ext[1])
        b_ext = _extract_delimited(s, q) if q < len(s) and s[q] == "{" else None
        if b_ext:
            out.append(b_ext[0])
            pos = b_ext[1]
        else:
            pos = c_ext[1]


def _replace_xarrows(s: str) -> str:
    out: list[str] = []
    pos = 0
    while True:
        m = _XARROW_RE.search(s, pos)
        if not m:
            out.append(s[pos:])
            return "".join(out)
        out.append(s[pos:m.start()] + m.group(1))
        sub_txt, q_opt = _read_opt_bracket(s, m.end())
        q = _skip_ws(s, q_opt)
        sup_ext = _extract_delimited(s, q) if q < len(s) and s[q] == "{" else None
        base_arrow = r"\longrightarrow" if m.group(2) == "right" else r"\longleftarrow"
        if sup_ext:
            node = rf"\overset{{{sup_ext[0]}}}{{{base_arrow}}}"
            out.append(rf"\underset{{{sub_txt}}}{{{node}}}" if sub_txt else node)
            pos = sup_ext[1]
        else:
            out.append(rf"\underset{{{sub_txt}}}{{{base_arrow}}}" if sub_txt else base_arrow)
            pos = q_opt


def _normalize_color_and_spacing_cmds(s: str) -> str:
    """Normalize unsupported braced TeX formatting/spacing/decoration commands for mathtext."""
    s = _replace_textcolor(s)
    s = _sub_braced(s, _STRIP_BRACE_CMD_RE, lambda m, _in: r"\quad" if m.group(2) == "hspace" else "")
    for _ in range(3):
        next_s = _sub_braced(s, _UNWRAP_CMD_RE, lambda _m, inner: "{" + inner + "}")
        if next_s == s:
            break
        s = next_s
    s = _sub_braced(s, _PMOD_RE, lambda _m, inner: rf"(\mathrm{{mod}}\,{inner})")
    return _replace_xarrows(s)


def _replace_ref_cmd(m: re.Match[str], inner: str) -> str:
    label = re.sub(r"\s+", r"\\ ", inner.strip()) or "?"
    ref = rf"\mathrm{{{label}}}"
    return f"({ref})" if m.group(2) == "eqref" else ref


def _normalize_tex(tex: str) -> str:
    """Normalize standard LaTeX/MathJax math into matplotlib.mathtext-compatible syntax."""
    s = tex.strip()
    for l_d, r_d in (("$$", "$$"), ("$", "$"), (r"\[", r"\]"), (r"\(", r"\)")):
        if len(s) >= len(l_d) + len(r_d) and s.startswith(l_d) and s.endswith(r_d):
            s = s[len(l_d):-len(r_d)].strip()
            break

    s = _COMMENT_RE.sub(r"\1", s)
    s = _TEX_LINEBREAK_RE.sub(lambda m: m.group(1) + r"\\", s)
    s = _normalize_color_and_spacing_cmds(s)
    s = _sub_braced(s, _REF_CMD_RE, _replace_ref_cmd)
    for cmd, pat, target_cmd in _TEXT_WRAP_CMDS:
        s = _replace_cmd_with_text_arg(s, cmd, target_cmd=target_cmd, strip_cmd=False, _pat=pat)

    s = _TEX_ALIAS_RE.sub(lambda m: m.group(1) + _TEX_ALIASES[m.group(2)], s)
    s = _STRIP_MODIFIER_CMDS_RE.sub(r"\1", s)
    s = _STRIP_DELIM_SIZE_RE.sub(r"\1", s)
    s = _brace_font_accents(s)
    s = _normalize_frac(s)
    for _ in range(2):
        s = _brace_sup_sub_cmds(s)
    return re.sub(r"[\r\n]+", " ", s).strip()


def _find_matching_end(s: str, search_from: int, env_name: str) -> tuple[int, int] | None:
    depth = 1
    pos = search_from
    while True:
        m = _ENV_TAG_RE.search(s, pos)
        if not m:
            return None
        tag_kind, tag_env = m.group(1), m.group(2)
        if tag_env == env_name:
            if tag_kind == "begin":
                depth += 1
            else:
                depth -= 1
                if depth == 0:
                    return m.start(), m.end()
        pos = m.end()


def _split_top_level(s: str, sep: str) -> list[str]:
    """Split s by sep only at brace_depth == 0 and env_depth == 0."""
    parts: list[str] = []
    brace_depth = 0
    env_depth = 0
    last = 0
    i = 0
    n = len(s)
    sep_len = len(sep)
    while i < n:
        ch = s[i]
        if ch == "\\":
            if brace_depth == 0 and env_depth == 0 and s.startswith(sep, i):
                parts.append(s[last:i])
                i += sep_len
                last = i
                continue
            m = _ENV_TAG_RE.match(s, i)
            if m:
                if m.group(1) == "begin":
                    env_depth += 1
                else:
                    env_depth = max(0, env_depth - 1)
                i = m.end()
                continue
            i += 2
            continue
        if ch == "{":
            brace_depth += 1
        elif ch == "}":
            brace_depth = max(0, brace_depth - 1)
        elif brace_depth == 0 and env_depth == 0 and s.startswith(sep, i):
            parts.append(s[last:i])
            i += sep_len
            last = i
            continue
        i += 1
    parts.append(s[last:])
    return parts


_BRACKET_WIDTHS = {"vmatrix": 5, "Vmatrix": 9, "Bmatrix": 10, "cases": 10, "dcases": 10, "rcases": 10}


def _draw_bracket(style: str, side: str, height_px: int, fg_rgb: tuple[int, int, int], scale: float) -> t.Any:
    """Render an antialiased RGBA matrix/cases delimiter matching height_px."""
    h = max(12, int(height_px))
    w = max(4, int(round(_BRACKET_WIDTHS.get(style, 8) * scale)))
    ss = 2
    W, H = w * ss, h * ss
    canvas = Image.new("RGBA", (W, H), (0, 0, 0, 0))
    draw = ImageDraw.Draw(canvas)
    col = (*fg_rgb, 255)
    t_px = max(2, int(round(1.4 * scale * ss)))
    pad_y = max(1, int(round(1.5 * scale * ss)))
    y0, y1 = (pad_y, H - 1 - pad_y)
    if y1 <= y0 + 2:
        y0, y1 = 0, H - 1

    if style == "bmatrix":
        serif = max(3 * ss, int(round(W * 0.55)))
        x = max(1, int(round(W * 0.35))) if side == "left" else min(W - 2, int(round(W * 0.65)))
        sx = x + serif if side == "left" else x - serif
        draw.line([(x, y0), (x, y1)], fill=col, width=t_px)
        draw.line([(x, y0), (sx, y0)], fill=col, width=t_px)
        draw.line([(x, y1), (sx, y1)], fill=col, width=t_px)
    elif style == "pmatrix":
        steps = max(16, (y1 - y0) // 3)
        inset = max(1, t_px)
        span = max(2, W - 2 * inset)
        pts = [
            (
                (W - inset - math.sin((k / steps) * math.pi) * span * 0.72)
                if side == "left"
                else (inset + math.sin((k / steps) * math.pi) * span * 0.72),
                y0 + (k / steps) * (y1 - y0),
            )
            for k in range(steps + 1)
        ]
        draw.line(pts, fill=col, width=t_px, joint="curve")
    elif style == "vmatrix":
        draw.line([(W // 2, y0), (W // 2, y1)], fill=col, width=t_px)
    elif style == "Vmatrix":
        dx, cx = max(2, W // 4), W // 2
        for off in (-dx // 2, dx // 2):
            draw.line([(cx + off, y0), (cx + off, y1)], fill=col, width=max(1, t_px - 1))
    elif style in ("Bmatrix", "cases", "dcases", "rcases"):
        mid_y = (y0 + y1) / 2.0
        half_h = max(4.0, (y1 - y0) / 2.0)
        x_tip = max(1, t_px) if side == "left" else min(W - 2, W - 1 - t_px)
        x_out = min(W - 2, W - 1 - t_px) if side == "left" else max(1, t_px)
        x_mid = (x_tip + x_out) / 2.0
        cr = min(half_h * 0.35, max(3.0, abs(x_out - x_tip) * 0.5))
        pts: list[tuple[float, float]] = []

        def _arc(ys: float, xs: float, xe: float, use_sin: bool) -> None:
            for k in range(11):
                u = k / 10.0
                f = math.sin(u * math.pi * 0.5) if use_sin else (1.0 - math.cos(u * math.pi * 0.5))
                pts.append((xs + (xe - xs) * f, ys + u * cr))

        _arc(y0, x_out, x_mid, True)
        pts.append((x_mid, mid_y - cr))
        _arc(mid_y - cr, x_mid, x_tip, False)
        _arc(mid_y, x_tip, x_mid, True)
        pts.append((x_mid, y1 - cr))
        _arc(y1 - cr, x_mid, x_out, False)
        draw.line(pts, fill=col, width=t_px, joint="curve")

    return canvas.resize((w, h), _LANCZOS)


def _stack_images(imgs: list[t.Any], gap: int, vertical: bool = False, align: str = "center") -> t.Any:
    valid = [im for im in imgs if im is not None and im.width > 0 and im.height > 0]
    if not valid:
        return Image.new("RGBA", (1, 1), (0, 0, 0, 0))
    if len(valid) == 1:
        return valid[0]
    if vertical:
        w, h = max(im.width for im in valid), sum(im.height for im in valid) + gap * (len(valid) - 1)
    else:
        w, h = sum(im.width for im in valid) + gap * (len(valid) - 1), max(im.height for im in valid)
    out = Image.new("RGBA", (w, h), (0, 0, 0, 0))
    pos = 0
    for im in valid:
        if vertical:
            out.paste(im, (0 if align == "left" else (w - im.width) // 2, pos), im)
            pos += im.height + gap
        else:
            out.paste(im, (pos, (h - im.height) // 2), im)
            pos += im.width + gap
    return out


def _split_math_rows(tex: str) -> list[str]:
    rows: list[str] = []
    for r in _split_top_level(tex, r"\\"):
        cleaned = _ROW_OPT_ARG_RE.sub("", r)
        if cleaned.strip():
            rows.append(cleaned)
    return rows


def _prepare_math_ctx(
    block: dict[str, t.Any],
    cell_w: float,
    cell_h: float,
    is_inline: bool,
) -> tuple[dict[str, t.Any] | None, dict[str, t.Any] | None]:
    key = str(block.get("key") or "")
    if not _HAS_PIL:
        return None, _err_block(key, "Pillow is not installed")
    mt_mods = _lazy_mathtext()
    if mt_mods is None:
        return None, _err_block(key, "matplotlib is not installed")

    fontset = str(block.get("mathtext_fontset") or "cm")
    if fontset not in _VALID_MATH_FONTSETS:
        fontset = "cm"

    fg_rgb = _parse_hex_rgb(block.get("fg"), (230, 230, 230))
    scale = _supersample_scale(cell_h)
    scw, sch = cell_w * scale, cell_h * scale
    dpi = 144.0 * scale

    if is_inline:
        max_cols = max(4, min(256, int(block.get("max_cols", 60))))
        user_scale = max(0.1, min(10.0, float(block.get("scale") or 1.0)))
        inline_base = max(0.3, min(4.0, float(block.get("base_factor") or 1.32)))
        fontsize = max(6.0 * scale, sch * inline_base * user_scale) * 72.0 / dpi
    else:
        max_cols = max(8, min(512, int(block.get("max_cols", 80))))
        user_scale = max(0.1, min(10.0, float(block.get("scale") or 1.0)))
        base_factor = max(0.5, min(4.0, float(block.get("base_factor") or 1.46)))
        _, internal_mult = _extract_internal_size(str(block.get("tex", "") or ""))
        fontsize = max(14.0 * scale, sch * base_factor * user_scale * internal_mult) * 72.0 / dpi

    return {
        "key": key,
        "matplotlib": mt_mods[0],
        "fontset": fontset,
        "fg_rgb": fg_rgb,
        "scale": scale,
        "scw": scw,
        "sch": sch,
        "dpi": dpi,
        "fontsize": fontsize,
        "max_cols": max_cols,
    }, None


class _MathRenderer:
    """Hierarchical Pillow/mathtext renderer for display TeX expressions."""

    def __init__(
        self,
        dpi: float,
        fontsize: float,
        fg_rgb: tuple[int, int, int],
        scale: float,
        scw: float,
        sch: float,
    ) -> None:
        self.dpi = dpi
        self.fontsize = fontsize
        self.fg_rgb = fg_rgb
        self.scale = scale
        self.scw = scw
        self.sch = sch

    def render_atom(self, expr: str, custom_fontsize: float | None = None) -> t.Any:
        expr_s = _AMP_ESC_RE.sub(r"\1&", " ".join(expr.split()))
        return _render_mathtext_atom(expr_s, self.dpi, custom_fontsize or self.fontsize, self.fg_rgb) if expr_s else None

    def _apply_matrix_accent(self, img: t.Any, accent_cmd: str) -> t.Any:
        bar_pad, bar_t = max(3, int(round(4 * self.scale))), max(2, int(round(1.5 * self.scale)))
        out = Image.new("RGBA", (img.width, img.height + bar_pad + bar_t), (0, 0, 0, 0))
        out.paste(img, (0, bar_pad + bar_t), img)
        draw = ImageDraw.Draw(out)
        col, y_line = (*self.fg_rgb, 255), max(1, bar_t)
        if accent_cmd == "hat":
            draw.line([(2, y_line + bar_pad - 2), (out.width // 2, 1), (out.width - 3, y_line + bar_pad - 2)], fill=col, width=bar_t)
        else:
            draw.rectangle([(2, 1), (max(3, out.width - 3), y_line)], fill=col)
        return out

    def _apply_matrix_scripts(self, img: t.Any, sup_tex: str | None, sub_tex: str | None) -> t.Any:
        sup_im = self.render_atom(sup_tex, self.fontsize * 0.72) if sup_tex else None
        sub_im = self.render_atom(sub_tex, self.fontsize * 0.72) if sub_tex else None
        if sup_im is None and sub_im is None:
            return img
        gap = max(2, int(round(2 * self.scale)))
        extra_w = max(sup_im.width if sup_im else 0, sub_im.width if sub_im else 0) + gap
        top_ext = (sup_im.height // 2) if sup_im else 0
        bot_ext = (sub_im.height // 2) if sub_im else 0
        out = Image.new("RGBA", (img.width + extra_w, img.height + top_ext + bot_ext), (0, 0, 0, 0))
        out.paste(img, (0, top_ext), img)
        sx = img.width + gap
        if sup_im is not None:
            out.paste(sup_im, (sx, 0), sup_im)
        if sub_im is not None:
            out.paste(sub_im, (sx, out.height - sub_im.height), sub_im)
        return out

    def render_grid(self, raw_rows: list[str], col_gap: int, row_gap: int, min_row_h: int, align_mode: str, depth: int) -> t.Any:
        grid: list[list[t.Any]] = []
        n_cols = 1
        for r in raw_rows:
            cols_raw = _split_top_level(r, "&")
            n_cols = max(n_cols, len(cols_raw))
            grid.append([self.render_inline(c, depth + 1) for c in cols_raw])
        col_widths = [0] * n_cols
        row_heights = [min_row_h] * len(grid)
        for ri, row_imgs in enumerate(grid):
            for ci, im in enumerate(row_imgs):
                if im is not None:
                    col_widths[ci] = max(col_widths[ci], im.width)
                    row_heights[ri] = max(row_heights[ri], im.height)
        out_w = max(1, sum(col_widths) + col_gap * max(0, n_cols - 1))
        out_h = max(1, sum(row_heights) + row_gap * max(0, len(grid) - 1))
        out = Image.new("RGBA", (out_w, out_h), (0, 0, 0, 0))
        cy = 0
        for ri, row_imgs in enumerate(grid):
            cx, rh = 0, row_heights[ri]
            for ci in range(n_cols):
                im = row_imgs[ci] if ci < len(row_imgs) else None
                cw_c = col_widths[ci]
                if im is not None:
                    if align_mode == "left":
                        px = cx
                    elif align_mode == "aligned":
                        px = (cx + cw_c - im.width) if (ci % 2 == 0 and n_cols > 1) else cx
                    else:
                        px = cx + (cw_c - im.width) // 2
                    out.paste(im, (px, cy + (rh - im.height) // 2), im)
                cx += cw_c + col_gap
            cy += rh + row_gap
        return out

    def render_matrix(self, env_name: str, body: str, override_bracket: str | None = None, depth: int = 0) -> t.Any:
        mat_body = body
        if env_name == "array":
            stripped = mat_body.lstrip()
            ext = _extract_delimited(stripped, 0) if stripped.startswith("{") else None
            if ext:
                mat_body = stripped[ext[1]:]
            mat_body = _HLINE_RE.sub(r"\1", mat_body)
        raw_rows = _split_math_rows(mat_body)
        if not raw_rows:
            return None
        inner_img = self.render_grid(
            raw_rows,
            col_gap=max(4, int(round(self.scw * 1.1))),
            row_gap=max(3, int(round(self.sch * 0.22))),
            min_row_h=max(4, int(round(self.sch * 0.6))),
            align_mode="left" if env_name in ("cases", "dcases", "rcases") else "center",
            depth=depth,
        )
        delim_h = inner_img.height + max(2, int(round(self.sch * 0.12))) * 2
        style = override_bracket or env_name
        parts: list[t.Any] = []
        if style not in ("matrix", "smallmatrix", "array", "rcases"):
            parts.append(_draw_bracket(style, "left", delim_h, self.fg_rgb, self.scale))
        parts.append(inner_img)
        if style not in ("matrix", "smallmatrix", "array", "cases", "dcases"):
            parts.append(_draw_bracket(style, "right", delim_h, self.fg_rgb, self.scale))
        return _stack_images(parts, max(2, int(round(2 * self.scale))))

    def _render_matrix_match(self, s: str, pos: int, m: re.Match[str], depth: int) -> tuple[str, list[t.Any], int]:
        env_name = m.group(2)
        end_bounds = _find_matching_end(s, m.end(), env_name)
        if not end_bounds:
            raise ValueError(f"Unclosed \\begin{{{env_name}}}")
        pre_slice, next_pos = s[pos:m.start()], end_bounds[1]
        override_bracket = wrapper_accent = None
        for lp, rp, bstyle in _LEFT_WRAP_PATS:
            lm, rm = lp.search(pre_slice), rp.match(s[next_pos:])
            if lm and rm:
                pre_slice, next_pos, override_bracket = pre_slice[:lm.start()], next_pos + rm.end(), bstyle
                break
        if override_bracket is None:
            rm_brace = _WRAP_CLOSE_BRACE_RE.match(s[next_pos:])
            if rm_brace:
                am = _WRAP_ACCENT_RE.search(pre_slice)
                gm = _WRAP_OPEN_BRACE_RE.search(pre_slice) if not am else None
                if am:
                    wrapper_accent, pre_slice, next_pos = am.group(1), pre_slice[:am.start()], next_pos + rm_brace.end()
                elif gm:
                    pre_slice, next_pos = pre_slice[:gm.start()], next_pos + rm_brace.end()
        sup_tex = sub_tex = None
        for _ in range(2):
            sm = _TRAIL_SCRIPT_RE.match(s[next_pos:])
            arg = _read_tex_arg(s, next_pos + sm.end()) if sm else None
            if not sm or not arg:
                break
            if sm.group(1) == "^":
                sup_tex = arg[0]
            else:
                sub_tex = arg[0]
            next_pos = arg[1]
        parts: list[t.Any] = []
        if pre_slice.strip():
            pre = self.render_atom(pre_slice)
            if pre is not None:
                parts.append(pre)
        mat_img = self.render_matrix(env_name, s[m.end():end_bounds[0]], override_bracket=override_bracket, depth=depth + 1)
        if mat_img is not None:
            if wrapper_accent:
                mat_img = self._apply_matrix_accent(mat_img, wrapper_accent)
            if sup_tex or sub_tex:
                mat_img = self._apply_matrix_scripts(mat_img, sup_tex, sub_tex)
            parts.append(mat_img)
        return env_name, parts, next_pos

    def render_inline(self, expr: str, depth: int = 0) -> t.Any:
        if depth > 16:
            return self.render_atom(expr)
        s = expr.strip()
        if not s:
            return None
        parts: list[t.Any] = []
        pos, n = 0, len(s)
        while pos < n:
            m = _ENV_TAG_RE.search(s, pos)
            mb = _BOXED_RE.search(s, pos)
            if mb and (m is None or mb.start() < m.start()):
                ext = _extract_delimited(s, mb.end() - 1)
                if ext:
                    if mb.start() > pos:
                        pre = self.render_atom(s[pos:mb.start()])
                        if pre is not None:
                            parts.append(pre)
                    inner_img = self.render_tree(ext[0], depth + 1)
                    if inner_img is not None:
                        bpad, bw = max(3, int(round(3 * self.scale))), max(1, int(round(1.2 * self.scale)))
                        boxed = Image.new("RGBA", (inner_img.width + bpad * 2, inner_img.height + bpad * 2), (0, 0, 0, 0))
                        boxed.paste(inner_img, (bpad, bpad), inner_img)
                        ImageDraw.Draw(boxed).rectangle([(0, 0), (boxed.width - 1, boxed.height - 1)], outline=(*self.fg_rgb, 255), width=bw)
                        parts.append(boxed)
                    pos = ext[1]
                    continue
            if m and m.group(1) == "begin" and m.group(2) in _MATRIX_ENVS:
                _, mat_parts, pos = self._render_matrix_match(s, pos, m, depth)
                parts.extend(mat_parts)
            elif m and m.group(1) == "begin":
                env_name = m.group(2)
                end_bounds = _find_matching_end(s, m.end(), env_name)
                if not end_bounds:
                    tail = self.render_atom(s[pos:])
                    if tail is not None:
                        parts.append(tail)
                    break
                if m.start() > pos:
                    pre = self.render_atom(s[pos:m.start()])
                    if pre is not None:
                        parts.append(pre)
                span = s[m.start():end_bounds[1]] if env_name in _OUTER_BLOCK_ENVS else s[m.end():end_bounds[0]]
                sub_img = self.render_tree(span, depth + 1)
                if sub_img is not None:
                    parts.append(sub_img)
                pos = end_bounds[1]
            else:
                tail = self.render_atom(s[pos:])
                if tail is not None:
                    parts.append(tail)
                break
        return _stack_images(parts, max(2, int(round(3 * self.scale)))) if parts else None

    def render_tree(self, s: str, depth: int = 0) -> t.Any:
        if depth > 16:
            return self.render_atom(s)
        cur, outer_aligned = s.strip(), False
        while True:
            m = _ENV_TAG_RE.match(cur)
            end_bounds = _find_matching_end(cur, m.end(), m.group(2)) if (m and m.group(1) == "begin" and m.group(2) in _OUTER_BLOCK_ENVS) else None
            if end_bounds and cur[end_bounds[1]:].strip() == "":
                outer_aligned = outer_aligned or (m.group(2) in _OUTER_ALIGN_ENVS)
                cur = cur[m.end():end_bounds[0]].strip()
                if m.group(2) in ("alignat", "alignat*") and cur.startswith("{"):
                    col_ext = _extract_delimited(cur, 0)
                    if col_ext:
                        cur = cur[col_ext[1]:].strip()
                continue
            break
        raw_rows = _split_math_rows(cur)
        if not raw_rows:
            return None
        row_gap = max(int(round(4 * self.scale)), int(round(self.sch * 0.25)))
        if outer_aligned or any(len(_split_top_level(r, "&")) > 1 for r in raw_rows):
            return self.render_grid(raw_rows, col_gap=max(2, int(round(4 * self.scale))), row_gap=row_gap, min_row_h=0, align_mode="aligned", depth=depth)
        row_imgs = [im for im in (self.render_inline(r, depth + 1) for r in raw_rows) if im is not None]
        return _stack_images(row_imgs, row_gap, vertical=True, align="center") if row_imgs else None


def _render_math(block: dict[str, t.Any], cell_w: float, cell_h: float) -> dict[str, t.Any]:
    ctx, err = _prepare_math_ctx(block, cell_w, cell_h, is_inline=False)
    if err is not None:
        return err
    assert ctx is not None
    key = ctx["key"]
    cleaned_tex, _ = _extract_internal_size(str(block.get("tex", "") or ""))
    norm_tex = _normalize_tex(cleaned_tex)
    renderer = _MathRenderer(ctx["dpi"], ctx["fontsize"], ctx["fg_rgb"], ctx["scale"], ctx["scw"], ctx["sch"])

    try:
        with _MPL_LOCK:
            with ctx["matplotlib"].rc_context({"mathtext.fontset": ctx["fontset"]}):
                content = renderer.render_tree(norm_tex)
    except Exception as exc:
        return _err_block(key, str(exc))

    if content is None or content.width == 0 or content.height == 0:
        return _err_block(key, "empty math expression")

    scale, scw, sch, max_cols = ctx["scale"], ctx["scw"], ctx["sch"], ctx["max_cols"]
    pad_v = max(int(round(4 * scale)), int(round(sch * 0.16)))
    content = _fit_image(
        content,
        max(int(round(scw * 4)), int(round(max_cols * scw)) - int(round(8 * scale))),
        max(int(round(sch)), int(round(120 * sch)) - pad_v * 2),
    )
    cols = min(512, min(max_cols, max(1, int(math.ceil((content.width + 4.0 * scale) / scw)))))
    rows = min(120, max(1, int(math.ceil((content.height + pad_v * 2) / sch))))
    canvas = _center_on_canvas(content, max(1, min(8192, int(round(cols * scw)))), max(1, min(8192, int(round(rows * sch)))))
    return _ok_block(key, canvas, cols, rows)


def _render_inline_math(block: dict[str, t.Any], cell_w: float, cell_h: float) -> dict[str, t.Any]:
    """Render single-dollar inline $...$ LaTeX to a 1-row transparent Kitty PNG."""
    ctx, err = _prepare_math_ctx(block, cell_w, cell_h, is_inline=True)
    if err is not None:
        return err
    assert ctx is not None
    key = ctx["key"]
    norm_tex, _ = _prose_norm_inline_tex(str(block.get("tex", "") or ""))
    if not norm_tex:
        return _err_block(key, "empty inline math expression")

    try:
        with _MPL_LOCK:
            with ctx["matplotlib"].rc_context({"mathtext.fontset": ctx["fontset"]}):
                content = _render_mathtext_atom(norm_tex, ctx["dpi"], ctx["fontsize"], ctx["fg_rgb"])
    except Exception as exc:
        return _err_block(key, str(exc))

    if content is None or content.width == 0 or content.height == 0:
        return _err_block(key, "empty inline math output")

    scale, scw, sch, max_cols = ctx["scale"], ctx["scw"], ctx["sch"], ctx["max_cols"]
    content = _fit_image(
        content,
        max(int(round(scw)), int(round(max_cols * scw)) - max(2, int(round(2 * scale)))),
        max(4, int(round(sch * 0.96))),
    )
    cols = min(max_cols, max(1, int(math.ceil((content.width + 2.0 * scale) / scw))))
    canvas = _center_on_canvas(content, max(1, int(round(cols * scw))), max(1, int(round(sch))))
    return _ok_block(key, canvas, cols, 1)


_PROSE_CHUNK_RE = re.compile(r"\s+|\S+")


def _prose_norm_inline_tex(tex: str) -> tuple[str, float]:
    cleaned_tex, mult = _extract_internal_size(tex)
    lb_norm = _INLINE_LINEBREAK_RE.sub(lambda m: m.group(0) if m.group(1) else r"\;\;", _normalize_tex(cleaned_tex))
    return _AMP_ESC_RE.sub(r"\1&", lb_norm).strip(), mult


def _wrap_prose_tokens(tokens: list[dict[str, t.Any]], max_px_w: float) -> list[list[dict[str, t.Any]]]:
    """Group adjacent non-whitespace tokens into clusters and wrap cleanly to max_px_w."""
    clusters: list[list[dict[str, t.Any]]] = []
    cur_cluster: list[dict[str, t.Any]] = []
    for tok in tokens:
        if tok["ws"]:
            if cur_cluster:
                clusters.append(cur_cluster)
                cur_cluster = []
            clusters.append([tok])
        else:
            cur_cluster.append(tok)
    if cur_cluster:
        clusters.append(cur_cluster)

    lines: list[list[dict[str, t.Any]]] = []
    cur_line: list[dict[str, t.Any]] = []
    cur_w = 0.0

    def flush() -> None:
        nonlocal cur_line, cur_w
        while cur_line and cur_line[-1]["ws"]:
            cur_line.pop()
        if cur_line:
            lines.append(cur_line)
        cur_line, cur_w = [], 0.0

    for cl in clusters:
        is_ws = cl[0]["ws"]
        cw = sum(tok["w"] for tok in cl)
        if is_ws:
            if cur_line:
                cur_line.extend(cl)
                cur_w += cw
            continue
        if cur_line and cur_w + cw > max_px_w:
            flush()
        if cw > max_px_w and len(cl) == 1 and cl[0]["t"] == "text":
            # Break an over-wide single word by characters so it stays within max_px_w
            t0 = cl[0]
            buf: list[str] = []
            bw = 0.0
            for ch in t0["s"]:
                chw = _measure_text_px(ch, t0["font"], t0["fb"])
                if buf and bw + chw > max_px_w:
                    cur_line.append({**t0, "s": "".join(buf), "w": bw})
                    flush()
                    buf, bw = [ch], chw
                else:
                    buf.append(ch)
                    bw += chw
            if buf:
                cur_line.append({**t0, "s": "".join(buf), "w": bw})
                cur_w += bw
        else:
            cur_line.extend(cl)
            cur_w += cw

    flush()
    return lines


def _safe_alpha_composite(dst: t.Any, src: t.Any, dx: int, dy: int) -> None:
    """Alpha-composite src onto dst safely even if partially outside bounds."""
    if dx >= dst.width or dy >= dst.height or dx + src.width <= 0 or dy + src.height <= 0:
        return
    sx0 = max(0, -dx)
    sy0 = max(0, -dy)
    sx1 = min(src.width, dst.width - dx)
    sy1 = min(src.height, dst.height - dy)
    if sx1 <= sx0 or sy1 <= sy0:
        return
    patch = src if (sx0 == 0 and sy0 == 0 and sx1 == src.width and sy1 == src.height) else src.crop((sx0, sy0, sx1, sy1))
    dst.alpha_composite(patch, (max(0, dx), max(0, dy)))


def _render_math_prose(block: dict[str, t.Any], cell_w: float, cell_h: float) -> dict[str, t.Any]:
    """Composite prose with inline $...$ LaTeX onto a baseline-aligned multi-row Kitty PNG."""
    ctx, err = _prepare_math_ctx(block, cell_w, cell_h, is_inline=True)
    if err is not None:
        return err
    assert ctx is not None
    key = ctx["key"]
    raw_runs = block.get("runs")
    if not isinstance(raw_runs, list) or len(raw_runs) == 0:
        return _err_block(key, "empty math_prose runs")

    scale, scw, sch = ctx["scale"], ctx["scw"], ctx["sch"]
    max_cols = max(8, min(512, int(block.get("max_cols") or 80)))
    max_px_w = max(scw * 4.0, max_cols * scw - 4.0 * scale)

    fg_rgb = ctx["fg_rgb"]
    accent_rgb = _parse_hex_rgb(block.get("accent"), fg_rgb)
    code_rgb = _parse_hex_rgb(block.get("code_fg"), fg_rgb)

    prose_px = max(int(round(12 * scale)), int(round(sch * 0.98)))
    reg_font, reg_fb = _load_font(
        prose_px,
        bold=False,
        override_bold=block.get("font_bold"),
        override_regular=block.get("font_regular"),
        font_family=block.get("font_family"),
    )
    bold_font, bold_fb = _load_font(
        prose_px,
        bold=True,
        override_bold=block.get("font_bold"),
        override_regular=block.get("font_regular"),
        font_family=block.get("font_family"),
    )
    mono_font = reg_font
    mpl_ttf = _find_mpl_ttf_dir()
    if mpl_ttf:
        mf = _try_truetype(os.path.join(mpl_ttf, "DejaVuSansMono.ttf"), max(8, int(round(prose_px * 0.92))))
        if mf is not None:
            mono_font = mf

    try:
        prose_ascent, prose_descent = reg_font.getmetrics()
    except (AttributeError, OSError, TypeError, ValueError):
        prose_ascent, prose_descent = int(round(prose_px * 0.8)), int(round(prose_px * 0.25))

    def style_props(style: str) -> tuple[t.Any, t.Any, tuple[int, int, int], bool, bool, bool]:
        if style in ("bold", "bold_italic"):
            return bold_font, bold_fb, fg_rgb, False, False, False
        if style == "link_bold":
            return bold_font, bold_fb, accent_rgb, True, False, False
        if style == "link":
            return reg_font, reg_fb, accent_rgb, True, False, False
        if style == "code":
            return mono_font, reg_fb, code_rgb, False, False, True
        if style == "strike":
            return reg_font, reg_fb, fg_rgb, False, True, False
        return reg_font, reg_fb, fg_rgb, False, False, False

    tokens: list[dict[str, t.Any]] = []

    def append_text_chunks(raw_s: str, style: str = "") -> None:
        fnt, fb, rgb, ul, strike, code_bg = style_props(style)
        for chunk in _PROSE_CHUNK_RE.findall(raw_s):
            tokens.append({
                "t": "text", "s": chunk, "ws": chunk.isspace(),
                "font": fnt, "fb": fb, "rgb": rgb,
                "underline": ul, "strike": strike, "code_bg": code_bg,
                "w": _measure_text_px(chunk, fnt, fb),
                "ascent": float(prose_ascent), "descent": float(prose_descent),
            })

    for run in raw_runs:
        if not isinstance(run, dict):
            continue
        rtype = run.get("t")
        txt = str(run.get("s") or "")
        if not txt:
            continue
        if rtype == "math":
            norm_tex, mult = _prose_norm_inline_tex(txt)
            atom_res = None
            if norm_tex:
                try:
                    with _MPL_LOCK:
                        with ctx["matplotlib"].rc_context({"mathtext.fontset": ctx["fontset"]}):
                            atom_res = _render_mathtext_atom_metrics(norm_tex, ctx["dpi"], ctx["fontsize"] * mult, fg_rgb)
                except Exception:
                    atom_res = None
            if atom_res is not None:
                m_img, depth_px = atom_res
                if m_img.width > max_px_w and m_img.width > 0:
                    old_h = float(m_img.height)
                    m_img = _fit_image(m_img, max(8, int(round(max_px_w))), max(4, m_img.height))
                    if old_h > 0:
                        depth_px *= float(m_img.height) / old_h
                ascent = max(1.0, float(m_img.height) - depth_px)
                m_pad = max(1, int(round(1.5 * scale)))
                tokens.append({
                    "t": "math", "ws": False, "img": m_img, "pad": m_pad,
                    "w": float(m_img.width + 2 * m_pad), "ascent": ascent, "descent": depth_px,
                })
                continue
            append_text_chunks(txt, "")
        elif rtype == "text":
            append_text_chunks(txt, str(run.get("style") or ""))

    if not tokens:
        return _err_block(key, "empty math_prose tokens")

    lines = _wrap_prose_tokens(tokens, max_px_w)
    if not lines:
        return _err_block(key, "empty math_prose lines")

    line_gap = max(int(round(3 * scale)), int(round(sch * 0.16)))
    pad_v = max(int(round(2 * scale)), int(round(sch * 0.08)))
    line_metrics: list[tuple[float, float]] = []
    total_h = float(pad_v * 2)
    max_line_w = 0.0
    for idx_l, ln in enumerate(lines):
        la = max([float(prose_ascent)] + [t_["ascent"] for t_ in ln])
        ld = max([float(prose_descent)] + [t_["descent"] for t_ in ln])
        line_metrics.append((la, ld))
        total_h += la + ld + (line_gap if idx_l > 0 else 0)
        max_line_w = max(max_line_w, sum(t_["w"] for t_ in ln))

    cols = min(512, min(max_cols, max(1, int(math.ceil((max_line_w + 4.0 * scale) / scw)))))
    rows = min(120, max(1, int(math.ceil(total_h / sch))))
    px_w = max(1, min(8192, int(round(cols * scw))))
    px_h = max(1, min(8192, int(round(rows * sch))))
    canvas = Image.new("RGBA", (px_w, px_h), (0, 0, 0, 0))
    draw = ImageDraw.Draw(canvas)

    cur_y = float(pad_v)
    for ln, (la, ld) in zip(lines, line_metrics):
        y_base = cur_y + la
        cur_x = 1.0 * scale
        for tok in ln:
            if tok["t"] == "math":
                _safe_alpha_composite(
                    canvas, tok["img"],
                    int(round(cur_x + tok.get("pad", 0))),
                    int(round(y_base - tok["ascent"])),
                )
            else:
                ty = int(round(y_base - prose_ascent))
                by = int(round(y_base))
                if tok["code_bg"] and not tok["ws"]:
                    pad_c = max(1, int(round(1.5 * scale)))
                    draw.rectangle(
                        [(max(0, int(round(cur_x)) - pad_c), max(0, ty)),
                         (min(px_w - 1, int(round(cur_x + tok["w"])) + pad_c), min(px_h - 1, int(round(y_base + prose_descent))))],
                        fill=(*code_rgb, 36),
                    )
                fill_rgba = (*tok["rgb"], 255)
                sx = cur_x
                for seg, seg_font in _split_font_runs(tok["s"], tok["font"], tok["fb"]):
                    try:
                        draw.text((int(round(sx)), by), seg, font=seg_font, fill=fill_rgba, anchor="ls")
                    except (ValueError, KeyError):
                        draw.text((int(round(sx)), ty), seg, font=seg_font, fill=fill_rgba)
                    sx += _measure_segment(seg, seg_font)
                if tok["underline"] and not tok["ws"]:
                    uy = min(px_h - 1, int(round(y_base + max(1.0, 2.0 * scale))))
                    draw.line([(int(round(cur_x)), uy), (int(round(cur_x + tok["w"])), uy)], fill=fill_rgba, width=max(1, int(round(scale))))
                if tok["strike"] and not tok["ws"]:
                    sy = max(0, int(round(y_base - prose_ascent * 0.35)))
                    draw.line([(int(round(cur_x)), sy), (int(round(cur_x + tok["w"])), sy)], fill=fill_rgba, width=max(1, int(round(scale))))
            cur_x += tok["w"]
        cur_y += la + ld + line_gap

    return _ok_block(key, canvas, cols, rows)


def _render_image(block: dict[str, t.Any], cell_w: float, cell_h: float) -> dict[str, t.Any]:
    """Convert local file or base64 non-PNG image (JPEG/WebP/GIF/BMP/TIFF) to PNG."""
    key = str(block.get("key") or "")
    path = str(block.get("path") or "")
    data_b64 = block.get("data_b64")
    if not _HAS_PIL:
        return _err_block(key, "Pillow not available")

    max_cols = max(8, min(512, int(block.get("max_cols") or 80)))
    max_rows = max(2, min(127, int(block.get("max_rows") or 22)))
    try:
        if isinstance(data_b64, str) and data_b64 != "":
            src: t.Any = io.BytesIO(base64.b64decode(data_b64, validate=False))
        elif path and os.path.isfile(path):
            src = path
        else:
            return _err_block(key, f"image not found: {path}")
        with Image.open(src) as im:
            try:
                im_t = ImageOps.exif_transpose(im)
            except (AttributeError, OSError, TypeError, ValueError):
                im_t = im
            img = im_t.convert("RGBA") if im_t.mode not in ("RGB", "RGBA") else im_t.copy()
    except (OSError, ValueError) as exc:
        return _err_block(key, f"failed to decode image: {exc}")

    if img.width <= 0 or img.height <= 0:
        return _err_block(key, "empty image")

    img = _fit_image(img, max(64, int(round(max_cols * cell_w))), max(32, int(round(max_rows * cell_h))))
    cols = max(1, min(max_cols, math.ceil(img.width / max(1.0, cell_w))))
    rows = max(1, min(max_rows, math.ceil(img.height / max(1.0, cell_h))))
    return _ok_block(key, img, cols, rows)


_RENDERERS = {
    "heading": _render_heading,
    "math": _render_math,
    "inline_math": _render_inline_math,
    "math_prose": _render_math_prose,
    "image": _render_image,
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


def _clamp_cell(val: t.Any, default: float) -> float:
    try:
        f = float(val or default)
    except (TypeError, ValueError):
        return default
    return f if math.isfinite(f) and 0 < f <= 256.0 else default


def _handle_render_blocks(req: dict[str, t.Any]) -> dict[str, t.Any]:
    req_id = req.get("id")
    cell_w, cell_h = _clamp_cell(req.get("cell_w"), 10.0), _clamp_cell(req.get("cell_h"), 20.0)
    raw_blocks = req.get("blocks")
    if raw_blocks is None:
        raw_blocks = []
    if not isinstance(raw_blocks, list):
        return {"id": req_id, "event": "driver_error", "error": "'blocks' must be a JSON array"}

    results: list[dict[str, t.Any]] = []
    for block in raw_blocks:
        if not isinstance(block, dict):
            continue
        key = str(block.get("key") or "")
        cached = _cache_get(key)
        if cached is not None:
            results.append(cached)
            continue
        kind = block.get("kind")
        renderer = _RENDERERS.get(kind) if isinstance(kind, str) else None
        try:
            res = renderer(block, cell_w, cell_h) if renderer else _err_block(key, f"unknown block kind: {kind}")
        except Exception as exc:
            res = _err_block(key, str(exc))
        if res.get("ok") or kind != "image":
            _cache_put(key, res)
        results.append(res)

    return {"id": req_id, "event": "rendered_blocks", "results": results}


def _handle_warmup(req: dict[str, t.Any]) -> dict[str, t.Any]:
    """Start background matplotlib/mathtext initialization so first render has zero import/font stall."""
    global _WARMUP_THREAD

    def _warm() -> None:
        global _WARMUP_DONE
        if _SHUTTING_DOWN.is_set():
            return
        mt_mods = _lazy_mathtext()
        if mt_mods is None or _SHUTTING_DOWN.is_set():
            return
        matplotlib = mt_mods[0]
        try:
            with _MPL_LOCK:
                if _SHUTTING_DOWN.is_set():
                    return
                with matplotlib.rc_context({"mathtext.fontset": "cm"}):
                    _render_mathtext_atom("x", 288.0, 12.0, (230, 230, 230))
        except (ImportError, OSError, RuntimeError, ValueError):
            pass
        finally:
            if not _SHUTTING_DOWN.is_set():
                with _WARMUP_LOCK:
                    _WARMUP_DONE = True

    with _WARMUP_LOCK:
        if not _WARMUP_DONE and not _SHUTTING_DOWN.is_set() and (_WARMUP_THREAD is None or not _WARMUP_THREAD.is_alive()):
            wt = threading.Thread(target=_warm, daemon=True)
            _WARMUP_THREAD = wt
            wt.start()
    return {"id": req.get("id"), "event": "warmup_ok"}


def _cmd_shutdown(req: dict[str, t.Any]) -> bool:
    emit({"id": req.get("id"), "event": "shutdown_ok"})
    _SHUTTING_DOWN.set()
    return True


def _cmd_ping(req: dict[str, t.Any]) -> bool:
    emit({"id": req.get("id"), "event": "pong", "pil": _HAS_PIL, "matplotlib": _has_matplotlib()})
    return False


def _cmd_clear_cache(req: dict[str, t.Any]) -> bool:
    for cache_dict in (_CACHE, _FONT_CACHE, _NOTDEF_CACHE, _GLYPH_CACHE):
        cache_dict.clear()
    emit({"id": req.get("id"), "event": "cache_cleared"})
    return False


def _cmd_list_fonts(req: dict[str, t.Any]) -> bool:
    emit({"id": req.get("id"), "event": "fonts_list", "fonts": _list_fonts()})
    return False


def _cmd_warmup(req: dict[str, t.Any]) -> bool:
    emit(_handle_warmup(req))
    return False


def _cmd_render_blocks(req: dict[str, t.Any]) -> bool:
    emit(_handle_render_blocks(req))
    return False


_COMMANDS: dict[str, t.Callable[[dict[str, t.Any]], bool]] = {
    "shutdown": _cmd_shutdown,
    "ping": _cmd_ping,
    "clear_cache": _cmd_clear_cache,
    "list_fonts": _cmd_list_fonts,
    "warmup": _cmd_warmup,
    "render_blocks": _cmd_render_blocks,
}


def main() -> int:
    start_ppid_watchdog(os.getppid(), _SHUTTING_DOWN)
    install_exit_signals(lambda _sig, _frame: os._exit(0))

    for req in iter_ndjson_stdin(
        _SHUTTING_DOWN,
        lambda msg: emit({"event": "driver_error", "error": msg}),
        "request must be a JSON object",
        "invalid json",
    ):
        cmd, rid = req.get("cmd"), req.get("id")
        handler = _COMMANDS.get(cmd) if isinstance(cmd, str) else None
        if handler is None:
            emit({"id": rid, "event": "driver_error", "error": f"unknown cmd: {cmd}"})
        elif handler(req):
            break

    _SHUTTING_DOWN.set()
    with _WARMUP_LOCK:
        wt = _WARMUP_THREAD
    if wt is not None and wt.is_alive():
        wt.join(timeout=5.0)
        if wt.is_alive():
            os._exit(0)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
