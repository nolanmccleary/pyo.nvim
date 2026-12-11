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
import shutil
import signal
import subprocess
import sys
import threading
import typing as t

try:
    from PIL import Image, ImageDraw, ImageFont, ImageOps

    _HAS_PIL = True
except Exception:
    Image = None  # type: ignore[assignment]
    ImageDraw = None  # type: ignore[assignment]
    ImageFont = None  # type: ignore[assignment]
    ImageOps = None  # type: ignore[assignment]
    _HAS_PIL = False

_MATPLOTLIB_CHECKED = False
_MATPLOTLIB_MODS: tuple[t.Any, t.Any, t.Any] | None = None
_MATHTEXT_CHECKED = False
_MATHTEXT_MODS: tuple[t.Any, t.Any, t.Any, t.Any] | None = None
_MPL_LOCK = threading.Lock()
_FONT_PROP_CACHE: dict[float, t.Any] = {}

_STDOUT_LOCK = threading.Lock()
_SHUTTING_DOWN = threading.Event()
_MAX_CACHE = 2048
_CACHE: OrderedDict[str, dict[str, t.Any]] = OrderedDict()
_FONT_CACHE: dict[tuple[str, int], t.Any] = {}
_NOTDEF_CACHE: dict[int, bytes] = {}
_GLYPH_CACHE: dict[tuple[int, str], bool] = {}
_MPL_TTF_DIR: str | None = None
_MPL_TTF_SEARCHED = False
_SYSTEM_FONTS_CACHE: list[dict[str, t.Any]] | None = None

_VALID_MATH_FONTSETS = frozenset({"cm", "stix", "stixsans", "dejavusans", "dejavuserif"})
_HEX_COLOR_RE = re.compile(r"^#[0-9a-fA-F]{6}$")
_LANCZOS = (
    getattr(getattr(Image, "Resampling", Image), "LANCZOS", Image.BICUBIC)
    if _HAS_PIL
    else None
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
    with _MPL_LOCK:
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


def _lazy_mathtext() -> tuple[t.Any, t.Any, t.Any, t.Any] | None:
    """Lazy-init reusable MathTextParser('agg'), FontProperties, and optional numpy."""
    global _MATHTEXT_CHECKED, _MATHTEXT_MODS
    if _MATHTEXT_CHECKED:
        return _MATHTEXT_MODS
    mods = _lazy_matplotlib()
    if mods is None:
        _MATHTEXT_CHECKED = True
        _MATHTEXT_MODS = None
        return None
    matplotlib = mods[0]
    with _MPL_LOCK:
        if _MATHTEXT_CHECKED:
            return _MATHTEXT_MODS
        _MATHTEXT_CHECKED = True
        try:
            from matplotlib.font_manager import FontProperties
            from matplotlib.mathtext import MathTextParser

            try:
                import numpy as np
            except Exception:
                np = None  # type: ignore[assignment]

            _MATHTEXT_MODS = (matplotlib, MathTextParser("agg"), FontProperties, np)
        except Exception:
            _MATHTEXT_MODS = None
    return _MATHTEXT_MODS


def _render_mathtext_atom(
    expr_s: str,
    dpi: float,
    fontsize: float,
    fg_rgb: tuple[int, int, int],
) -> t.Any:
    """Rasterize a single TeX expression directly to a tight RGBA Image without Figure overhead."""
    mt_mods = _lazy_mathtext()
    if mt_mods is None:
        return None
    _, parser, FontProperties, np = mt_mods
    fsize = round(float(fontsize), 2)
    prop = _FONT_PROP_CACHE.get(fsize)
    if prop is None:
        prop = FontProperties(size=fsize)
        _FONT_PROP_CACHE[fsize] = prop

    parsed = parser.parse(f"${expr_s}$", dpi=dpi, prop=prop)
    raw_img = parsed.image if hasattr(parsed, "image") else parsed[0]

    if np is not None:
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
        return Image.fromarray(rgba, mode="RGBA")

    w_raw = int(getattr(raw_img, "get_width", lambda: 0)())
    h_raw = int(getattr(raw_img, "get_height", lambda: 0)())
    if w_raw <= 0 or h_raw <= 0:
        return None
    alpha_img = Image.frombytes("L", (w_raw, h_raw), bytes(raw_img.as_str()))
    bb = alpha_img.getbbox()
    if not bb:
        return None
    alpha_img = alpha_img.crop(bb)
    out = Image.new("RGBA", alpha_img.size, (fg_rgb[0], fg_rgb[1], fg_rgb[2], 0))
    out.putalpha(alpha_img)
    return out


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


def _valid_hex_color(color: t.Any, default: str = "#e6e6e6") -> str:
    s = str(color or "").strip()
    if _HEX_COLOR_RE.fullmatch(s):
        return s
    return default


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

    if sys.platform.startswith("win"):
        wfonts = os.path.join(os.environ.get("WINDIR") or r"C:\Windows", "Fonts")
        if bold:
            candidates.extend([
                os.path.join(wfonts, "timesbd.ttf"),
                os.path.join(wfonts, "arialbd.ttf"),
                os.path.join(wfonts, "segoeui.ttf"),
            ])
        else:
            candidates.extend([
                os.path.join(wfonts, "times.ttf"),
                os.path.join(wfonts, "arial.ttf"),
                os.path.join(wfonts, "segoeui.ttf"),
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


def _bundled_fonts() -> list[dict[str, t.Any]]:
    """Return cross-platform bundled matplotlib font families (fast, no OS walk)."""
    mpl_ttf = _find_mpl_ttf_dir()
    if not mpl_ttf:
        return []
    specs = [
        ("Computer Modern", "cmr10.ttf", "cmb10.ttf", "cm"),
        ("Computer Modern Sans", "cmss10.ttf", "cmss10.ttf", "cm"),
        ("Computer Modern Typewriter", "cmtt10.ttf", "cmtt10.ttf", "cm"),
        ("STIX General", "STIXGeneral.ttf", "STIXGeneralBol.ttf", "stix"),
        ("DejaVu Serif", "DejaVuSerif.ttf", "DejaVuSerif-Bold.ttf", "dejavuserif"),
        ("DejaVu Sans", "DejaVuSans.ttf", "DejaVuSans-Bold.ttf", "dejavusans"),
    ]
    out: list[dict[str, t.Any]] = []
    for name, reg_fn, bold_fn, math_fs in specs:
        reg_p = os.path.join(mpl_ttf, reg_fn)
        bold_p = os.path.join(mpl_ttf, bold_fn)
        has_r = os.path.isfile(reg_p)
        has_b = os.path.isfile(bold_p)
        if has_r or has_b:
            out.append({
                "name": name,
                "source": "bundled",
                "regular": reg_p if has_r else bold_p,
                "bold": bold_p if has_b else reg_p,
                "mathtext_fontset": math_fs,
            })
    return out


def _system_font_dirs() -> list[str]:
    if sys.platform == "darwin":
        return [
            "/System/Library/Fonts",
            "/Library/Fonts",
            os.path.expanduser("~/Library/Fonts"),
        ]
    if sys.platform.startswith("win"):
        windir = os.environ.get("WINDIR") or r"C:\Windows"
        return [
            os.path.join(windir, "Fonts"),
            os.path.expanduser("~/AppData/Local/Microsoft/Windows/Fonts"),
        ]
    return [
        "/usr/share/fonts",
        "/usr/local/share/fonts",
        os.path.expanduser("~/.local/share/fonts"),
        os.path.expanduser("~/.fonts"),
    ]


def _pick_best_style(variants: list[tuple[str, str]], want_bold: bool) -> str | None:
    best_path: str | None = None
    best_score = -999
    for style, path in variants:
        sl = (style or "").lower()
        is_italic = ("italic" in sl) or ("oblique" in sl) or ("slanted" in sl)
        if want_bold:
            score = 0
            if "bold" in sl or "semibold" in sl or "demi" in sl:
                score += 10
            if "black" in sl or "heavy" in sl or "condensed" in sl or "narrow" in sl:
                score -= 3
            if not is_italic:
                score += 4
        else:
            score = 0
            if "regular" in sl or "roman" in sl or "book" in sl or "medium" in sl or sl == "":
                score += 10
            if "bold" in sl or "black" in sl or "heavy" in sl or "thin" in sl or "light" in sl:
                score -= 5
            if not is_italic:
                score += 4
        if score > best_score:
            best_score = score
            best_path = path
    return best_path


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
    except Exception:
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
                    except Exception:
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
    for entry in _bundled_fonts():
        if entry["name"].lower() == target:
            return entry.get("bold") if bold else entry.get("regular")
    for entry in _system_fonts():
        if entry["name"].lower() == target:
            return entry.get("bold") if bold else entry.get("regular")
    return None


def _candidate_font_paths(
    bold: bool,
    override_bold: str | None,
    override_regular: str | None,
    font_family: str | None = None,
) -> list[str]:
    candidates: list[str] = []
    if bold and override_bold:
        candidates.append(override_bold)
    elif not bold and override_regular:
        candidates.append(override_regular)
    elif bold and override_regular:
        candidates.append(override_regular)

    if font_family:
        fam_path = _find_family_font_path(font_family, bold)
        if fam_path:
            candidates.append(fam_path)

    mpl_ttf = _find_mpl_ttf_dir()
    if mpl_ttf:
        if bold:
            candidates.append(os.path.join(mpl_ttf, "cmb10.ttf"))
        else:
            candidates.append(os.path.join(mpl_ttf, "cmr10.ttf"))

    candidates.extend(_fallback_candidates(bold))
    return [p for p in candidates if p and os.path.isfile(p)]


def _resolve_font_path(
    bold: bool,
    override_bold: str | None,
    override_regular: str | None,
    font_family: str | None = None,
) -> str | None:
    paths = _candidate_font_paths(bold, override_bold, override_regular, font_family=font_family)
    return paths[0] if paths else None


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
    font_family: str | None = None,
) -> tuple[t.Any, t.Any]:
    primary_path = None
    primary = None
    for cand in _candidate_font_paths(bold, override_bold, override_regular, font_family=font_family):
        try:
            loaded = _FONT_CACHE.get((cand, size_px)) or ImageFont.truetype(cand, size=size_px)
            _FONT_CACHE[(cand, size_px)] = loaded
            primary = loaded
            primary_path = cand
            break
        except Exception:
            continue
    if primary is None:
        primary = _load_font_by_path(None, size_px)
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
    if not seg:
        return 0.0
    try:
        return float(font.getlength(seg))
    except Exception:
        try:
            bbox = font.getbbox(seg)
            return float(bbox[2] - bbox[0]) if bbox else 0.0
        except Exception:
            return float(len(seg) * 8.0)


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
    img.save(buf, format="PNG", optimize=False, compress_level=1)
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
    font_family = block.get("font_family")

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
        font_family=font_family,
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

    px_w = max(1, min(8192, int(round(cols * scw))))
    px_h = max(1, min(8192, int(round(rows * sch))))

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


_LATEX_SIZE_MULTS = {
    "tiny": 0.50,
    "scriptsize": 0.70,
    "footnotesize": 0.80,
    "small": 0.90,
    "normalsize": 1.00,
    "large": 1.20,
    "Large": 1.44,
    "LARGE": 1.73,
    "huge": 2.07,
    "Huge": 2.49,
}
_LATEX_SIZE_RE = re.compile(
    r"(?<!\\)((?:\\\\)*)\\(tiny|scriptsize|footnotesize|small|normalsize|large|Large|LARGE|huge|Huge)(?![A-Za-z])"
)


def _extract_internal_size(tex: str) -> tuple[str, float]:
    """Extract standard LaTeX size command multiplier and strip commands for mathtext."""
    mult = 1.0

    def _repl(match: re.Match[str]) -> str:
        nonlocal mult
        mult = _LATEX_SIZE_MULTS.get(match.group(2), 1.0)
        return match.group(1)

    cleaned = _LATEX_SIZE_RE.sub(_repl, tex)
    return cleaned.strip(), mult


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
    "frac", "dfrac", "tfrac", "overset", "underset",
    "text", "mbox", "hbox", "operatorname", "boxed",
})
_FONT_ACCENT_GROUP_RE = re.compile(
    r"(?<!\\)((?:\\\\)*)\\(" + "|".join(_FONT_OR_ACCENT_CMDS) + r")\s*\{"
)
_FONT_ACCENT_START_RE = re.compile(
    r"(?<!\\)((?:\\\\)*)\\(" + "|".join(_FONT_OR_ACCENT_CMDS) + r")(?![A-Za-z])"
)
_STRIP_MODIFIER_CMDS_RE = re.compile(
    r"(?<!\\)((?:\\\\)*)\\(?:limits|nolimits|displaystyle|textstyle|scriptstyle|scriptscriptstyle|nonumber|notag)(?![A-Za-z])"
)
_STRIP_DELIM_SIZE_RE = re.compile(
    r"(?<!\\)((?:\\\\)*)\\(?:big|Big|bigg|Bigg)[lrm]?(?![A-Za-z])"
)
_SUP_SUB_CMD_RE = re.compile(r"([_^])\s*(\\[A-Za-z]+)")
_ENV_TAG_RE = re.compile(r"(?<!\\)(?:\\\\)*\\(begin|end)\{([A-Za-z0-9_*:-]+)\}")
_BOXED_RE = re.compile(r"(?<!\\)((?:\\\\)*)\\boxed\s*\{")
_FRAC_CMD_RE = re.compile(r"(?<!\\)((?:\\\\)*)\\frac(?![A-Za-z])")
_COMMENT_RE = re.compile(r"(?<!\\)((?:\\\\)*)%[^\r\n]*")
_ROW_OPT_ARG_RE = re.compile(r"^\s*\[[^\]]*\]\s*")
_TEX_ALIASES = {
    "qquad": r"\quad\quad",
    "boldsymbol": r"\mathbf",
    "bm": r"\mathbf",
    "stackrel": r"\overset",
    "square": r"\blacksquare",
    "Box": r"\blacksquare",
    "qed": r"\blacksquare",
    "implies": r"\Rightarrow",
    "impliedby": r"\Leftarrow",
    "iff": r"\Leftrightarrow",
    "to": r"\rightarrow",
    "dots": r"\ldots",
    "le": r"\leq",
    "ge": r"\geq",
    "ne": r"\neq",
    "coloneqq": r":=",
    "eqqcolon": r"=:",
    "lvert": r"|",
    "rvert": r"|",
    "lVert": r"\|",
    "rVert": r"\|",
    "cfrac": r"\frac",
    "tbinom": r"\binom",
    "dbinom": r"\binom",
    "thickspace": r"\;",
    "medspace": r"\:",
    "thinspace": r"\,",
    "negthinspace": r"\!",
    "enskip": r"\quad",
    "enspace": r"\quad",
    "hphantom": r"\phantom",
    "strut": r"",
    "argmax": r"\mathrm{arg\,max}",
    "argmin": r"\mathrm{arg\,min}",
    "Var": r"\mathrm{Var}",
    "Cov": r"\mathrm{Cov}",
    "Tr": r"\mathrm{Tr}",
    "tr": r"\mathrm{tr}",
    "rank": r"\mathrm{rank}",
    "diag": r"\mathrm{diag}",
    "sign": r"\mathrm{sign}",
    "sgn": r"\mathrm{sgn}",
    "sinc": r"\mathrm{sinc}",
    "sech": r"\mathrm{sech}",
    "csch": r"\mathrm{csch}",
    "erf": r"\mathrm{erf}",
    "erfc": r"\mathrm{erfc}",
    "arcsec": r"\mathrm{arcsec}",
    "arccsc": r"\mathrm{arccsc}",
    "arccot": r"\mathrm{arccot}",
    "supp": r"\mathrm{supp}",
    "span": r"\mathrm{span}",
    "bmod": r"\mathrm{mod}",
}
_TEX_ALIAS_RE = re.compile(
    r"(?<!\\)((?:\\\\)*)\\(" + "|".join(_TEX_ALIASES.keys()) + r")(?![A-Za-z])"
)
_TEX_LINEBREAK_RE = re.compile(
    r"(?<!\\)((?:\\\\)*)\\(?:newline|linebreak|cr)(?![A-Za-z])"
)


def _extract_braced(s: str, open_idx: int) -> tuple[str, int] | None:
    """Given s[open_idx] == '{', return (inner, idx_after_close)."""
    if open_idx >= len(s) or s[open_idx] != "{":
        return None
    depth = 0
    i = open_idx
    n = len(s)
    while i < n:
        ch = s[i]
        if ch == "\\":
            i += 2
            continue
        if ch == "{":
            depth += 1
        elif ch == "}":
            depth -= 1
            if depth == 0:
                return s[open_idx + 1:i], i + 1
        i += 1
    return None


def _extract_bracketed(s: str, open_idx: int) -> tuple[str, int] | None:
    """Given s[open_idx] == '[', return (inner, idx_after_close)."""
    if open_idx >= len(s) or s[open_idx] != "[":
        return None
    depth = 0
    i = open_idx
    n = len(s)
    while i < n:
        ch = s[i]
        if ch == "\\":
            i += 2
            continue
        if ch == "[":
            depth += 1
        elif ch == "]":
            depth -= 1
            if depth == 0:
                return s[open_idx + 1:i], i + 1
        i += 1
    return None


def _split_inline_math_in_text(s: str) -> list[tuple[bool, str]]:
    """Split text content into (is_math, chunk) around unescaped $...$."""
    parts: list[tuple[bool, str]] = []
    pos = 0
    n = len(s)
    in_math = False
    start = 0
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
    if start < n:
        parts.append((False, s[start:n]) if in_math else (False, s[start:n]))
    if in_math and len(parts) >= 1:
        # Unclosed single `$` -> treat entire segment as literal escaped text
        return [(False, s.replace("$", r"\$"))]
    return [(is_m, txt) for is_m, txt in parts if txt]


def _replace_cmd_with_text_arg(
    s: str,
    cmd: str,
    target_cmd: str = "mathrm",
    strip_cmd: bool = False,
) -> str:
    """Replace \\cmd{...} handling nested braces, nested commands, and inline $...$."""
    pat = re.compile(r"(?<!\\)((?:\\\\)*)\\" + re.escape(cmd) + r"\s*\{")
    out: list[str] = []
    pos = 0
    while True:
        m = pat.search(s, pos)
        if not m:
            out.append(s[pos:])
            break
        out.append(s[pos:m.start()] + m.group(1))
        ext = _extract_braced(s, m.end() - 1)
        if not ext:
            out.append(s[m.start() + len(m.group(1)):m.end()])
            pos = m.end()
            continue
        inner, end_idx = ext
        if not strip_cmd:
            flat_inner = _replace_cmd_with_text_arg(inner, cmd, target_cmd=target_cmd, strip_cmd=True)
            rendered_pieces: list[str] = []
            for is_math, piece in _split_inline_math_in_text(flat_inner):
                if is_math:
                    rendered_pieces.append(piece)
                else:
                    trimmed = piece.strip()
                    if not trimmed:
                        if piece:
                            rendered_pieces.append(r"\ ")
                    else:
                        lead = r"\ " if piece[0].isspace() else ""
                        trail = r"\ " if piece[-1].isspace() else ""
                        spaced = re.sub(r"\s+", r"\\ ", trimmed)
                        rendered_pieces.append(f"{lead}\\{target_cmd}{{{spaced}}}{trail}")
            out.append("".join(rendered_pieces))
        else:
            out.append(_replace_cmd_with_text_arg(inner, cmd, target_cmd=target_cmd, strip_cmd=True))
        pos = end_idx
    return "".join(out)


def _read_tex_arg(s: str, pos: int) -> tuple[str, int] | None:
    """Read one normalized TeX argument (balanced {...}, \\frac, \\font/accent arg, \\cmd, or char)."""
    n = len(s)
    while pos < n and s[pos].isspace():
        pos += 1
    if pos >= n:
        return None
    if s[pos] == "{":
        ext = _extract_braced(s, pos)
        if ext:
            return _normalize_frac(ext[0]), ext[1]
        return None
    if s[pos] == "\\":
        m = re.match(r"\\([A-Za-z]+)|\\.", s[pos:])
        if m:
            cmd = m.group(1)
            end = pos + m.end()
            if cmd == "frac":
                a1 = _read_tex_arg(s, end)
                if a1:
                    a2 = _read_tex_arg(s, a1[1])
                    if a2:
                        return f"\\frac{{{a1[0]}}}{{{a2[0]}}}", a2[1]
            elif cmd in _FONT_OR_ACCENT_SET:
                scan_pos = end
                root_prefix = ""
                if cmd == "sqrt":
                    while scan_pos < n and s[scan_pos].isspace():
                        scan_pos += 1
                    if scan_pos < n and s[scan_pos] == "[":
                        opt = _extract_bracketed(s, scan_pos)
                        if opt:
                            root_prefix = f"[{opt[0]}]"
                            scan_pos = opt[1]
                sub = _read_tex_arg(s, scan_pos)
                if sub:
                    return f"\\{cmd}{root_prefix}{{{sub[0]}}}", sub[1]
            return m.group(0), end
    return s[pos], pos + 1


def _brace_font_accents(s: str) -> str:
    """Brace unbraced font/accent/sqrt args (e.g. \\hat \\mathbf{x} -> \\hat{\\mathbf{x}})."""
    s = _FONT_ACCENT_GROUP_RE.sub(r"\1\\\2{", s)
    out: list[str] = []
    pos = 0
    while True:
        m = _FONT_ACCENT_START_RE.search(s, pos)
        if not m:
            out.append(s[pos:])
            break
        out.append(s[pos:m.start()] + m.group(1))
        cmd = m.group(2)
        after = m.end()
        root_prefix = ""
        if cmd == "sqrt":
            scan_pos = after
            while scan_pos < len(s) and s[scan_pos].isspace():
                scan_pos += 1
            if scan_pos < len(s) and s[scan_pos] == "[":
                opt = _extract_bracketed(s, scan_pos)
                if opt:
                    root_prefix = f"[{opt[0]}]"
                    after = opt[1]
                    while after < len(s) and s[after].isspace():
                        after += 1
        if after < len(s) and s[after] == "{":
            out.append(f"\\{cmd}{root_prefix}{{")
            pos = after + 1
            continue
        arg = _read_tex_arg(s, after)
        if not arg:
            out.append(f"\\{cmd}{root_prefix}")
            pos = after
            continue
        out.append(f"\\{cmd}{root_prefix}{{{arg[0]}}}")
        pos = arg[1]
    return "".join(out)


def _normalize_frac(s: str) -> str:
    """Normalize \\frac a b -> \\frac{a}{b} (recursively) for matplotlib.mathtext."""
    out: list[str] = []
    pos = 0
    while True:
        m = _FRAC_CMD_RE.search(s, pos)
        if not m:
            out.append(s[pos:])
            break
        a1 = _read_tex_arg(s, m.end())
        if not a1:
            out.append(s[pos:m.end()])
            pos = m.end()
            continue
        a2 = _read_tex_arg(s, a1[1])
        if not a2:
            out.append(s[pos:m.end()])
            pos = m.end()
            continue
        out.append(s[pos:m.start()] + m.group(1))
        out.append(f"\\frac{{{a1[0]}}}{{{a2[0]}}}")
        pos = a2[1]
    return "".join(out)


def _brace_sup_sub_cmds(s: str) -> str:
    """Convert ^\\mathsf{T} or ^\\frac{1}{2} into ^{\\mathsf{T}} / ^{\\frac{1}{2}}."""
    out: list[str] = []
    pos = 0
    n = len(s)
    while pos < n:
        m = _SUP_SUB_CMD_RE.search(s, pos)
        if not m:
            out.append(s[pos:])
            break
        if m.start() > 0 and s[m.start() - 1] == "\\":
            out.append(s[pos:m.end()])
            pos = m.end()
            continue
        out.append(s[pos:m.start()])
        op = m.group(1)
        cmd = m.group(2)
        cmd_name = cmd[1:]
        after = m.end()
        while after < n and s[after] == " ":
            after += 1
        if cmd_name in _SUP_SUB_ARG_CMDS and after < n and s[after] == "{":
            ext1 = _extract_braced(s, after)
            if ext1:
                inner1, end1 = ext1
                if cmd in _TWO_ARG_CMDS:
                    a2_pos = end1
                    while a2_pos < n and s[a2_pos] == " ":
                        a2_pos += 1
                    if a2_pos < n and s[a2_pos] == "{":
                        ext2 = _extract_braced(s, a2_pos)
                        if ext2:
                            inner2, end2 = ext2
                            out.append(f"{op}{{{cmd}{{{inner1}}}{{{inner2}}}}}")
                            pos = end2
                            continue
                out.append(f"{op}{{{cmd}{{{inner1}}}}}")
                pos = end1
                continue
        out.append(f"{op}{{{cmd}}}")
        pos = m.end()
    return "".join(out)


def _normalize_color_and_spacing_cmds(s: str) -> str:
    """Normalize unsupported braced TeX formatting/spacing/decoration commands for mathtext."""
    # \textcolor{color}{body} -> body, \color{color} -> ""
    tc_pat = re.compile(r"(?<!\\)((?:\\\\)*)\\textcolor\s*\{")
    out: list[str] = []
    pos = 0
    while True:
        m = tc_pat.search(s, pos)
        if not m:
            out.append(s[pos:])
            break
        out.append(s[pos:m.start()] + m.group(1))
        c_ext = _extract_braced(s, m.end() - 1)
        if not c_ext:
            out.append(s[m.start() + len(m.group(1)):m.end()])
            pos = m.end()
            continue
        q = c_ext[1]
        while q < len(s) and s[q].isspace():
            q += 1
        b_ext = _extract_braced(s, q) if q < len(s) and s[q] == "{" else None
        if b_ext:
            out.append(b_ext[0])
            pos = b_ext[1]
        else:
            pos = c_ext[1]
    s = "".join(out)

    # Single-arg strip-entirely commands
    for cmd, repl in (("color", ""), ("hspace", r"\quad"), ("vspace", "")):
        pat = re.compile(r"(?<!\\)((?:\\\\)*)\\" + cmd + r"\s*\{")
        out = []
        pos = 0
        while True:
            m = pat.search(s, pos)
            if not m:
                out.append(s[pos:])
                break
            out.append(s[pos:m.start()] + m.group(1))
            ext = _extract_braced(s, m.end() - 1)
            if not ext:
                out.append(s[m.start() + len(m.group(1)):m.end()])
                pos = m.end()
                continue
            out.append(repl)
            pos = ext[1]
        s = "".join(out)

    # Single-arg unwrap commands: keep inner body (wrapped in {...})
    unwrap_pat = re.compile(
        r"(?<!\\)((?:\\\\)*)\\(?:underbrace|overbrace|cancel|smash|mathclap|vphantom)\s*\{"
    )
    for _ in range(3):
        out = []
        pos = 0
        changed = False
        while True:
            m = unwrap_pat.search(s, pos)
            if not m:
                out.append(s[pos:])
                break
            out.append(s[pos:m.start()] + m.group(1))
            ext = _extract_braced(s, m.end() - 1)
            if not ext:
                out.append(s[m.start() + len(m.group(1)):m.end()])
                pos = m.end()
                continue
            out.append("{" + ext[0] + "}")
            pos = ext[1]
            changed = True
        s = "".join(out)
        if not changed:
            break

    # \pmod{n} -> (\mathrm{mod}\,n)
    pmod_pat = re.compile(r"(?<!\\)((?:\\\\)*)\\pmod\s*\{")
    out = []
    pos = 0
    while True:
        m = pmod_pat.search(s, pos)
        if not m:
            out.append(s[pos:])
            break
        out.append(s[pos:m.start()] + m.group(1))
        ext = _extract_braced(s, m.end() - 1)
        if not ext:
            out.append(s[m.start() + len(m.group(1)):m.end()])
            pos = m.end()
            continue
        out.append(rf"(\mathrm{{mod}}\,{ext[0]})")
        pos = ext[1]
    s = "".join(out)

    # \xrightarrow[sub]{sup} -> \overset{sup}{\longrightarrow}, same for \xleftarrow
    xarr_pat = re.compile(r"(?<!\\)((?:\\\\)*)\\x(right|left)arrow(?![A-Za-z])")
    out = []
    pos = 0
    while True:
        m = xarr_pat.search(s, pos)
        if not m:
            out.append(s[pos:])
            break
        out.append(s[pos:m.start()] + m.group(1))
        q = m.end()
        while q < len(s) and s[q].isspace():
            q += 1
        sub_txt = None
        if q < len(s) and s[q] == "[":
            b_sub = _extract_bracketed(s, q)
            if b_sub:
                sub_txt = b_sub[0]
                q = b_sub[1]
                while q < len(s) and s[q].isspace():
                    q += 1
        sup_ext = _extract_braced(s, q) if q < len(s) and s[q] == "{" else None
        base_arrow = r"\longrightarrow" if m.group(2) == "right" else r"\longleftarrow"
        if sup_ext:
            node = rf"\overset{{{sup_ext[0]}}}{{{base_arrow}}}"
            if sub_txt:
                node = rf"\underset{{{sub_txt}}}{{{node}}}"
            out.append(node)
            pos = sup_ext[1]
        else:
            out.append(base_arrow)
            pos = m.end()
    return "".join(out)


def _normalize_tex(tex: str) -> str:
    """Normalize standard LaTeX/MathJax math into matplotlib.mathtext-compatible syntax."""
    s = tex.strip()
    if s.startswith("$$") and s.endswith("$$") and len(s) >= 4:
        s = s[2:-2].strip()
    elif s.startswith("$") and s.endswith("$") and len(s) >= 2:
        s = s[1:-1].strip()
    elif s.startswith(r"\[") and s.endswith(r"\]") and len(s) >= 4:
        s = s[2:-2].strip()
    elif s.startswith(r"\(") and s.endswith(r"\)") and len(s) >= 4:
        s = s[2:-2].strip()

    # Strip unescaped LaTeX % comments before collapsing newlines
    s = _COMMENT_RE.sub(r"\1", s)
    s = _TEX_LINEBREAK_RE.sub(lambda m: m.group(1) + r"\\", s)
    s = _normalize_color_and_spacing_cmds(s)

    # Text-mode wrappers & label/tag/ref removal
    for strip_cmd in ("label", "tag"):
        s = _replace_cmd_with_text_arg(s, strip_cmd, strip_cmd=True)
    for ref_cmd, fmt in (("eqref", lambda x: f"({x})"), ("ref", lambda x: x)):
        pat = re.compile(r"(?<!\\)((?:\\\\)*)\\" + ref_cmd + r"\s*\{")
        out_r: list[str] = []
        pos_r = 0
        while True:
            mr = pat.search(s, pos_r)
            if not mr:
                out_r.append(s[pos_r:])
                break
            out_r.append(s[pos_r:mr.start()] + mr.group(1))
            ext_r = _extract_braced(s, mr.end() - 1)
            if not ext_r:
                out_r.append(s[mr.start() + len(mr.group(1)):mr.end()])
                pos_r = mr.end()
                continue
            cleaned_ref = re.sub(r"\s+", r"\\ ", ext_r[0].strip()) or "?"
            out_r.append(fmt(rf"\mathrm{{{cleaned_ref}}}"))
            pos_r = ext_r[1]
        s = "".join(out_r)
    for txt_cmd, target_cmd in (
        ("texttt", "mathtt"),
        ("textsf", "mathsf"),
        ("textbf", "mathbf"),
        ("textit", "mathit"),
        ("text", "mathrm"),
        ("textrm", "mathrm"),
        ("intertext", "mathrm"),
        ("shortintertext", "mathrm"),
        ("operatorname", "mathrm"),
        ("mbox", "mathrm"),
        ("hbox", "mathrm"),
    ):
        s = _replace_cmd_with_text_arg(s, txt_cmd, target_cmd=target_cmd, strip_cmd=False)

    s = _TEX_ALIAS_RE.sub(lambda m: m.group(1) + _TEX_ALIASES[m.group(2)], s)
    s = _STRIP_MODIFIER_CMDS_RE.sub(r"\1", s)
    s = _STRIP_DELIM_SIZE_RE.sub(r"\1", s)

    s = _brace_font_accents(s)
    s = _normalize_frac(s)

    # Brace font/accent/\frac commands in ^ and _ scripts (loop for nested cases)
    for _ in range(2):
        s = _brace_sup_sub_cmds(s)

    # Collapse internal newlines so matplotlib mathtext never falls back to literal '$...$' text
    s = re.sub(r"[\r\n]+", " ", s)

    return s.strip()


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


def _draw_bracket(style: str, side: str, height_px: int, fg_rgb: tuple[int, int, int], scale: float) -> t.Any:
    """Render an antialiased RGBA matrix/cases delimiter matching height_px."""
    h = max(12, int(height_px))
    if style in ("vmatrix",):
        w = max(4, int(round(5 * scale)))
    elif style in ("Vmatrix",):
        w = max(7, int(round(9 * scale)))
    elif style in ("Bmatrix", "cases", "dcases", "rcases"):
        w = max(8, int(round(10 * scale)))
    else:
        w = max(6, int(round(8 * scale)))

    # Supersample 2x for smooth curves on parens and curly braces
    ss = 2
    W, H = w * ss, h * ss
    canvas = Image.new("RGBA", (W, H), (0, 0, 0, 0))
    draw = ImageDraw.Draw(canvas)
    col = (fg_rgb[0], fg_rgb[1], fg_rgb[2], 255)
    t_px = max(2, int(round(1.4 * scale * ss)))
    pad_y = max(1, int(round(1.5 * scale * ss)))
    y0, y1 = pad_y, H - 1 - pad_y
    if y1 <= y0 + 2:
        y0, y1 = 0, H - 1

    if style == "bmatrix":
        serif = max(3 * ss, int(round(W * 0.55)))
        if side == "left":
            x = max(1, int(round(W * 0.35)))
            draw.line([(x, y0), (x, y1)], fill=col, width=t_px)
            draw.line([(x, y0), (x + serif, y0)], fill=col, width=t_px)
            draw.line([(x, y1), (x + serif, y1)], fill=col, width=t_px)
        else:
            x = min(W - 2, int(round(W * 0.65)))
            draw.line([(x, y0), (x, y1)], fill=col, width=t_px)
            draw.line([(x - serif, y0), (x, y0)], fill=col, width=t_px)
            draw.line([(x - serif, y1), (x, y1)], fill=col, width=t_px)
    elif style == "pmatrix":
        steps = max(16, (y1 - y0) // 3)
        pts = []
        inset = max(1, t_px)
        span = max(2, W - 2 * inset)
        for k in range(steps + 1):
            frac = k / float(steps)
            ang = frac * math.pi
            curve = math.sin(ang) * (span * 0.72)
            py = y0 + frac * (y1 - y0)
            px = (W - inset - curve) if side == "left" else (inset + curve)
            pts.append((px, py))
        draw.line(pts, fill=col, width=t_px, joint="curve")
    elif style == "vmatrix":
        x = W // 2
        draw.line([(x, y0), (x, y1)], fill=col, width=t_px)
    elif style == "Vmatrix":
        dx = max(2, W // 4)
        cx = W // 2
        draw.line([(cx - dx // 2, y0), (cx - dx // 2, y1)], fill=col, width=max(1, t_px - 1))
        draw.line([(cx + dx // 2, y0), (cx + dx // 2, y1)], fill=col, width=max(1, t_px - 1))
    elif style in ("Bmatrix", "cases", "dcases", "rcases"):
        mid_y = (y0 + y1) / 2.0
        half_h = max(4.0, (y1 - y0) / 2.0)
        x_tip = max(1, t_px) if side == "left" else min(W - 2, W - 1 - t_px)
        x_out = min(W - 2, W - 1 - t_px) if side == "left" else max(1, t_px)
        x_mid = (x_tip + x_out) / 2.0
        curve_r = min(half_h * 0.35, max(3.0, abs(x_out - x_tip) * 0.5))
        pts_top = []
        steps = 10
        for k in range(steps + 1):
            u = k / float(steps)
            # Top tip smoothly curving into vertical stem
            py = y0 + u * curve_r
            px = x_out + (x_mid - x_out) * math.sin(u * math.pi * 0.5)
            pts_top.append((px, py))
        pts_top.append((x_mid, mid_y - curve_r))
        for k in range(steps + 1):
            u = k / float(steps)
            py = (mid_y - curve_r) + u * curve_r
            px = x_mid + (x_tip - x_mid) * (1.0 - math.cos(u * math.pi * 0.5))
            pts_top.append((px, py))
        for k in range(steps + 1):
            u = k / float(steps)
            py = mid_y + u * curve_r
            px = x_tip + (x_mid - x_tip) * math.sin(u * math.pi * 0.5)
            pts_top.append((px, py))
        pts_top.append((x_mid, y1 - curve_r))
        for k in range(steps + 1):
            u = k / float(steps)
            py = (y1 - curve_r) + u * curve_r
            px = x_mid + (x_out - x_mid) * (1.0 - math.cos(u * math.pi * 0.5))
            pts_top.append((px, py))
        draw.line(pts_top, fill=col, width=t_px, joint="curve")

    return canvas.resize((w, h), _LANCZOS)


def _hstack_images(imgs: list[t.Any], gap: int) -> t.Any:
    valid = [im for im in imgs if im is not None and im.width > 0 and im.height > 0]
    if not valid:
        return Image.new("RGBA", (1, 1), (0, 0, 0, 0))
    if len(valid) == 1:
        return valid[0]
    total_w = sum(im.width for im in valid) + gap * (len(valid) - 1)
    max_h = max(im.height for im in valid)
    out = Image.new("RGBA", (total_w, max_h), (0, 0, 0, 0))
    x = 0
    for im in valid:
        out.paste(im, (x, (max_h - im.height) // 2), im)
        x += im.width + gap
    return out


def _vstack_images(imgs: list[t.Any], gap: int, align: str = "center") -> t.Any:
    valid = [im for im in imgs if im is not None and im.width > 0 and im.height > 0]
    if not valid:
        return Image.new("RGBA", (1, 1), (0, 0, 0, 0))
    if len(valid) == 1:
        return valid[0]
    max_w = max(im.width for im in valid)
    total_h = sum(im.height for im in valid) + gap * (len(valid) - 1)
    out = Image.new("RGBA", (max_w, total_h), (0, 0, 0, 0))
    y = 0
    for im in valid:
        px = 0 if align == "left" else (max_w - im.width) // 2
        out.paste(im, (px, y), im)
        y += im.height + gap
    return out


def _render_math(block: dict[str, t.Any], cell_w: float, cell_h: float) -> dict[str, t.Any]:
    key = block.get("key", "")
    if not _HAS_PIL:
        return {"key": key, "ok": False, "error": "Pillow is not installed"}

    mt_mods = _lazy_mathtext()
    if mt_mods is None:
        return {"key": key, "ok": False, "error": "matplotlib is not installed"}

    matplotlib = mt_mods[0]
    raw_tex = str(block.get("tex", "") or "")
    cleaned_tex, internal_mult = _extract_internal_size(raw_tex)
    norm_tex = _normalize_tex(cleaned_tex)

    user_scale = float(block.get("scale") or 1.0)
    user_scale = max(0.1, min(10.0, user_scale))
    effective_scale = user_scale * internal_mult

    base_factor = float(block.get("base_factor") or 1.46)
    base_factor = max(0.5, min(4.0, base_factor))

    mathtext_fontset = str(block.get("mathtext_fontset") or "cm")
    if mathtext_fontset not in _VALID_MATH_FONTSETS:
        mathtext_fontset = "cm"

    max_cols = max(8, min(512, int(block.get("max_cols", 80))))
    fg_hex = _valid_hex_color(block.get("fg"), "#e6e6e6")
    fg_rgb = _parse_hex_rgb(fg_hex, (230, 230, 230))

    scale = _supersample_scale(cell_h)
    scw = cell_w * scale
    sch = cell_h * scale
    # 0.75 * 1.95 = 1.46 default base factor (configurable via opts.latex.base_factor)
    target_px = max(14.0 * scale, sch * base_factor * effective_scale)
    dpi = 144.0 * scale
    fontsize = target_px * 72.0 / dpi

    def render_atom(expr: str, custom_fontsize: float | None = None) -> t.Any:
        expr_s = " ".join(expr.split())
        expr_s = re.sub(r"(?<!\\)((?:\\\\)*)\\&", r"\1&", expr_s)
        if not expr_s:
            return None
        return _render_mathtext_atom(expr_s, dpi, custom_fontsize or fontsize, fg_rgb)

    def _apply_matrix_accent(img: t.Any, accent_cmd: str) -> t.Any:
        bar_pad = max(3, int(round(4 * scale)))
        bar_t = max(2, int(round(1.5 * scale)))
        out = Image.new("RGBA", (img.width, img.height + bar_pad + bar_t), (0, 0, 0, 0))
        out.paste(img, (0, bar_pad + bar_t), img)
        draw = ImageDraw.Draw(out)
        col = (fg_rgb[0], fg_rgb[1], fg_rgb[2], 255)
        y_line = max(1, bar_t)
        if accent_cmd in ("hat",):
            mx = out.width // 2
            draw.line([(2, y_line + bar_pad - 2), (mx, 1), (out.width - 3, y_line + bar_pad - 2)], fill=col, width=bar_t)
        else:
            draw.rectangle([(2, 1), (max(3, out.width - 3), y_line)], fill=col)
        return out

    def _apply_matrix_scripts(img: t.Any, sup_tex: str | None, sub_tex: str | None) -> t.Any:
        sup_im = render_atom(sup_tex, fontsize * 0.72) if sup_tex else None
        sub_im = render_atom(sub_tex, fontsize * 0.72) if sub_tex else None
        if sup_im is None and sub_im is None:
            return img
        extra_w = max(sup_im.width if sup_im else 0, sub_im.width if sub_im else 0) + max(2, int(round(2 * scale)))
        top_ext = max(0, (sup_im.height // 2) if sup_im else 0)
        bot_ext = max(0, (sub_im.height // 2) if sub_im else 0)
        out = Image.new("RGBA", (img.width + extra_w, img.height + top_ext + bot_ext), (0, 0, 0, 0))
        out.paste(img, (0, top_ext), img)
        sx = img.width + max(2, int(round(2 * scale)))
        if sup_im is not None:
            out.paste(sup_im, (sx, 0), sup_im)
        if sub_im is not None:
            out.paste(sub_im, (sx, out.height - sub_im.height), sub_im)
        return out

    def render_matrix(env_name: str, body: str, override_bracket: str | None = None, depth: int = 0) -> t.Any:
        mat_body = body
        if env_name == "array":
            stripped = mat_body.lstrip()
            if stripped.startswith("{"):
                ext = _extract_braced(stripped, 0)
                if ext:
                    mat_body = stripped[ext[1]:]
            mat_body = re.sub(r"(?<!\\)((?:\\\\)*)\\hline(?![A-Za-z])", r"\1", mat_body)

        raw_rows = [
            _ROW_OPT_ARG_RE.sub("", r)
            for r in _split_top_level(mat_body, r"\\")
            if _ROW_OPT_ARG_RE.sub("", r).strip() != ""
        ]
        if not raw_rows:
            return None
        grid: list[list[t.Any]] = []
        n_cols = 1
        for r in raw_rows:
            cols_raw = _split_top_level(r, "&")
            n_cols = max(n_cols, len(cols_raw))
            row_imgs = [render_inline(c, depth + 1) for c in cols_raw]
            grid.append(row_imgs)

        col_widths = [0] * n_cols
        row_heights = [max(4, int(round(sch * 0.6)))] * len(grid)
        for ri, row_imgs in enumerate(grid):
            for ci, im in enumerate(row_imgs):
                if im is not None:
                    col_widths[ci] = max(col_widths[ci], im.width)
                    row_heights[ri] = max(row_heights[ri], im.height)

        col_gap = max(4, int(round(scw * 1.1)))
        row_gap = max(3, int(round(sch * 0.22)))
        inner_w = sum(col_widths) + col_gap * max(0, n_cols - 1)
        inner_h = sum(row_heights) + row_gap * max(0, len(grid) - 1)
        inner_img = Image.new("RGBA", (max(1, inner_w), max(1, inner_h)), (0, 0, 0, 0))
        cy = 0
        for ri, row_imgs in enumerate(grid):
            cx = 0
            rh = row_heights[ri]
            for ci in range(n_cols):
                im = row_imgs[ci] if ci < len(row_imgs) else None
                cw_c = col_widths[ci]
                if im is not None:
                    px = cx if env_name in ("cases", "dcases", "rcases") else cx + (cw_c - im.width) // 2
                    py = cy + (rh - im.height) // 2
                    inner_img.paste(im, (px, py), im)
                cx += cw_c + col_gap
            cy += rh + row_gap

        pad_h = max(2, int(round(sch * 0.12)))
        delim_h = inner_h + pad_h * 2
        delim_gap = max(2, int(round(2 * scale)))
        style = override_bracket or env_name
        parts: list[t.Any] = []
        if style not in ("matrix", "smallmatrix", "array", "rcases"):
            parts.append(_draw_bracket(style, "left", delim_h, fg_rgb, scale))
        parts.append(inner_img)
        if style not in ("matrix", "smallmatrix", "array", "cases", "dcases"):
            parts.append(_draw_bracket(style, "right", delim_h, fg_rgb, scale))
        return _hstack_images(parts, delim_gap)

    _LEFT_WRAP_PATS = (
        (r"\\left\s*\[\s*$", r"^\s*\\right\s*\]", "bmatrix"),
        (r"\\left\s*\(\s*$", r"^\s*\\right\s*\)", "pmatrix"),
        (r"\\left\s*\|\s*$", r"^\s*\\right\s*\|", "vmatrix"),
        (r"\\left\s*\\\{\s*$", r"^\s*\\right\s*\\\}", "Bmatrix"),
        (r"\\left\s*\\\{\s*$", r"^\s*\\right\s*\.", "cases"),
        (r"\\left\s*\\\|\s*$", r"^\s*\\right\s*\\\|", "Vmatrix"),
    )

    def render_inline(expr: str, depth: int = 0) -> t.Any:
        if depth > 16:
            return render_atom(expr)
        s = expr.strip()
        if not s:
            return None
        parts: list[t.Any] = []
        pos = 0
        n = len(s)
        while pos < n:
            m = _ENV_TAG_RE.search(s, pos)
            mb = _BOXED_RE.search(s, pos)
            if mb and (m is None or mb.start() < m.start()):
                ext = _extract_braced(s, mb.end() - 1)
                if ext:
                    if mb.start() > pos:
                        pre = render_atom(s[pos:mb.start()])
                        if pre is not None:
                            parts.append(pre)
                    box_inner, next_pos = ext
                    inner_img = render_tree(box_inner)
                    if inner_img is not None:
                        bpad = max(3, int(round(3 * scale)))
                        bw = max(1, int(round(1.2 * scale)))
                        boxed = Image.new("RGBA", (inner_img.width + bpad * 2, inner_img.height + bpad * 2), (0, 0, 0, 0))
                        boxed.paste(inner_img, (bpad, bpad), inner_img)
                        bdraw = ImageDraw.Draw(boxed)
                        bdraw.rectangle([(0, 0), (boxed.width - 1, boxed.height - 1)], outline=(fg_rgb[0], fg_rgb[1], fg_rgb[2], 255), width=bw)
                        parts.append(boxed)
                    pos = next_pos
                    continue
            if m and m.group(1) == "begin" and m.group(2) in _MATRIX_ENVS:
                env_name = m.group(2)
                end_bounds = _find_matching_end(s, m.end(), env_name)
                if not end_bounds:
                    raise ValueError(f"Unclosed \\begin{{{env_name}}}")

                pre_slice = s[pos:m.start()]
                next_pos = end_bounds[1]
                override_bracket = None
                wrapper_accent = None

                # Check \left[ ... \right] wrapping the matrix/array
                for lpat, rpat, bstyle in _LEFT_WRAP_PATS:
                    lm = re.search(lpat, pre_slice)
                    rm = re.match(rpat, s[next_pos:])
                    if lm and rm:
                        pre_slice = pre_slice[:lm.start()]
                        next_pos += rm.end()
                        override_bracket = bstyle
                        break

                # Check \bar{...} / \hat{...} / \overline{...} or {...} wrapping the matrix
                if override_bracket is None:
                    am = re.search(r"\\(bar|overline|hat)\s*\{\s*$", pre_slice)
                    rm_brace = re.match(r"^\s*\}", s[next_pos:])
                    if am and rm_brace:
                        wrapper_accent = am.group(1)
                        pre_slice = pre_slice[:am.start()]
                        next_pos += rm_brace.end()
                    else:
                        gm = re.search(r"(?<!\\)\{\s*$", pre_slice)
                        if gm and rm_brace:
                            pre_slice = pre_slice[:gm.start()]
                            next_pos += rm_brace.end()

                # Parse trailing ^sup or _sub attached directly to the matrix / grouped matrix
                sup_tex = None
                sub_tex = None
                for _ in range(2):
                    sm = re.match(r"^\s*([_^])", s[next_pos:])
                    if not sm:
                        break
                    arg = _read_tex_arg(s, next_pos + sm.end())
                    if not arg:
                        break
                    if sm.group(1) == "^":
                        sup_tex = arg[0]
                    else:
                        sub_tex = arg[0]
                    next_pos = arg[1]

                if pre_slice.strip():
                    pre = render_atom(pre_slice)
                    if pre is not None:
                        parts.append(pre)

                body = s[m.end():end_bounds[0]]
                mat_img = render_matrix(env_name, body, override_bracket=override_bracket, depth=depth + 1)
                if mat_img is not None:
                    if wrapper_accent:
                        mat_img = _apply_matrix_accent(mat_img, wrapper_accent)
                    if sup_tex or sub_tex:
                        mat_img = _apply_matrix_scripts(mat_img, sup_tex, sub_tex)
                    parts.append(mat_img)
                pos = next_pos
            elif m and m.group(1) == "begin":
                env_name = m.group(2)
                end_bounds = _find_matching_end(s, m.end(), env_name)
                if not end_bounds:
                    tail = render_atom(s[pos:])
                    if tail is not None:
                        parts.append(tail)
                    pos = n
                else:
                    if m.start() > pos:
                        pre = render_atom(s[pos:m.start()])
                        if pre is not None:
                            parts.append(pre)
                    if env_name in _OUTER_BLOCK_ENVS:
                        sub_img = render_tree(s[m.start():end_bounds[1]], depth + 1)
                    else:
                        sub_img = render_tree(s[m.end():end_bounds[0]], depth + 1)
                    if sub_img is not None:
                        parts.append(sub_img)
                    pos = end_bounds[1]
            else:
                tail = render_atom(s[pos:])
                if tail is not None:
                    parts.append(tail)
                break
        if not parts:
            return None
        return _hstack_images(parts, max(2, int(round(3 * scale))))

    def render_tree(s: str, depth: int = 0) -> t.Any:
        if depth > 16:
            return render_atom(s)
        cur = s.strip()
        outer_aligned = False
        while True:
            m = _ENV_TAG_RE.match(cur)
            if m and m.group(1) == "begin" and m.group(2) in _OUTER_BLOCK_ENVS:
                end_bounds = _find_matching_end(cur, m.end(), m.group(2))
                if end_bounds and cur[end_bounds[1]:].strip() == "":
                    outer_aligned = outer_aligned or (m.group(2) in _OUTER_ALIGN_ENVS)
                    cur = cur[m.end():end_bounds[0]].strip()
                    if m.group(2) in ("alignat", "alignat*") and cur.startswith("{"):
                        col_ext = _extract_braced(cur, 0)
                        if col_ext:
                            cur = cur[col_ext[1]:].strip()
                    continue
            break

        raw_rows = [
            _ROW_OPT_ARG_RE.sub("", r)
            for r in _split_top_level(cur, r"\\")
            if _ROW_OPT_ARG_RE.sub("", r).strip() != ""
        ]
        if not raw_rows:
            return None

        has_amp = any(len(_split_top_level(r, "&")) > 1 for r in raw_rows)
        row_gap = max(int(round(4 * scale)), int(round(sch * 0.25)))

        if outer_aligned or has_amp:
            grid: list[list[t.Any]] = []
            n_cols = 1
            for r in raw_rows:
                cols_raw = _split_top_level(r, "&")
                n_cols = max(n_cols, len(cols_raw))
                grid.append([render_inline(c, depth + 1) for c in cols_raw])

            col_widths = [0] * n_cols
            row_heights = [0] * len(grid)
            for ri, row_imgs in enumerate(grid):
                for ci, im in enumerate(row_imgs):
                    if im is not None:
                        col_widths[ci] = max(col_widths[ci], im.width)
                        row_heights[ri] = max(row_heights[ri], im.height)

            col_gap = max(2, int(round(4 * scale)))
            total_w = max(1, sum(col_widths) + col_gap * max(0, n_cols - 1))
            total_h = max(1, sum(row_heights) + row_gap * max(0, len(grid) - 1))
            out = Image.new("RGBA", (total_w, total_h), (0, 0, 0, 0))
            cy = 0
            for ri, row_imgs in enumerate(grid):
                cx = 0
                rh = row_heights[ri]
                for ci in range(n_cols):
                    im = row_imgs[ci] if ci < len(row_imgs) else None
                    cw_c = col_widths[ci]
                    if im is not None:
                        # Standard LaTeX aligned: even cols right-aligned, odd cols left-aligned
                        px = (cx + cw_c - im.width) if (ci % 2 == 0 and n_cols > 1) else cx
                        py = cy + (rh - im.height) // 2
                        out.paste(im, (px, py), im)
                    cx += cw_c + col_gap
                cy += rh + row_gap
            return out

        row_imgs = [im for im in (render_inline(r, depth + 1) for r in raw_rows) if im is not None]
        if not row_imgs:
            return None
        return _vstack_images(row_imgs, row_gap, align="center")

    try:
        with _MPL_LOCK:
            with matplotlib.rc_context({"mathtext.fontset": mathtext_fontset}):
                content = render_tree(norm_tex)
    except Exception as exc:
        return {"key": key, "ok": False, "error": str(exc)}

    if content is None or content.width == 0 or content.height == 0:
        return {"key": key, "ok": False, "error": "empty math expression"}

    pad_v = max(int(round(4 * scale)), int(round(sch * 0.16)))
    max_content_w = max(int(round(scw * 4)), int(round(max_cols * scw)) - int(round(8 * scale)))
    max_content_h = max(int(round(sch)), int(round(120 * sch)) - pad_v * 2)
    fit_ratio = 1.0
    if content.width > max_content_w and content.width > 0:
        fit_ratio = min(fit_ratio, max_content_w / float(content.width))
    if content.height > max_content_h and content.height > 0:
        fit_ratio = min(fit_ratio, max_content_h / float(content.height))
    if fit_ratio < 1.0:
        new_w = max(1, int(round(content.width * fit_ratio)))
        new_h = max(1, int(round(content.height * fit_ratio)))
        content = content.resize((new_w, new_h), _LANCZOS)

    cols = min(512, min(max_cols, max(1, int(math.ceil((content.width + 4.0 * scale) / scw)))))
    rows = min(120, max(1, int(math.ceil((content.height + pad_v * 2) / sch))))

    px_w = max(1, min(8192, int(round(cols * scw))))
    px_h = max(1, min(8192, int(round(rows * sch))))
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


def _render_inline_math(block: dict[str, t.Any], cell_w: float, cell_h: float) -> dict[str, t.Any]:
    """Render single-dollar inline $...$ LaTeX to a 1-row transparent Kitty PNG."""
    key = str(block.get("key") or "")
    if not _HAS_PIL:
        return {"key": key, "ok": False, "error": "Pillow is not installed"}

    mt_mods = _lazy_mathtext()
    if mt_mods is None:
        return {"key": key, "ok": False, "error": "matplotlib is not installed"}

    matplotlib = mt_mods[0]

    raw_tex = str(block.get("tex", "") or "")
    cleaned_tex, _ = _extract_internal_size(raw_tex)
    norm_tex = _normalize_tex(cleaned_tex)
    norm_tex = re.sub(r"(?<!\\)\\\\", r"\\;\\;", norm_tex)
    norm_tex = re.sub(r"(?<!\\)((?:\\\\)*)\\&", r"\1&", norm_tex).strip()
    if not norm_tex:
        return {"key": key, "ok": False, "error": "empty inline math expression"}

    mathtext_fontset = str(block.get("mathtext_fontset") or "cm")
    if mathtext_fontset not in _VALID_MATH_FONTSETS:
        mathtext_fontset = "cm"

    max_cols = max(4, min(256, int(block.get("max_cols", 60))))
    fg_hex = _valid_hex_color(block.get("fg"), "#e6e6e6")
    fg_rgb = _parse_hex_rgb(fg_hex, (230, 230, 230))

    scale = _supersample_scale(cell_h)
    scw = cell_w * scale
    sch = cell_h * scale
    dpi = 144.0 * scale
    target_px = max(10.0 * scale, sch * 0.88)
    fontsize = target_px * 72.0 / dpi

    try:
        with _MPL_LOCK:
            with matplotlib.rc_context({"mathtext.fontset": mathtext_fontset}):
                content = _render_mathtext_atom(norm_tex, dpi, fontsize, fg_rgb)
    except Exception as exc:
        return {"key": key, "ok": False, "error": str(exc)}

    if content is None or content.width == 0 or content.height == 0:
        return {"key": key, "ok": False, "error": "empty inline math output"}

    max_h = max(4, int(round(sch * 0.94)))
    max_w = max(int(round(scw)), int(round(max_cols * scw)) - max(2, int(round(2 * scale))))
    fit_ratio = 1.0
    if content.height > max_h and content.height > 0:
        fit_ratio = min(fit_ratio, max_h / float(content.height))
    if content.width > max_w and content.width > 0:
        fit_ratio = min(fit_ratio, max_w / float(content.width))
    if fit_ratio < 1.0:
        new_w = max(1, int(round(content.width * fit_ratio)))
        new_h = max(1, int(round(content.height * fit_ratio)))
        content = content.resize((new_w, new_h), _LANCZOS)

    cols = min(max_cols, max(1, int(math.ceil((content.width + 2.0 * scale) / scw))))
    px_w = max(1, int(round(cols * scw)))
    px_h = max(1, int(round(sch)))
    canvas_img = Image.new("RGBA", (px_w, px_h), (0, 0, 0, 0))
    paste_x = max(0, (px_w - content.width) // 2)
    paste_y = max(0, (px_h - content.height) // 2)
    canvas_img.paste(content, (paste_x, paste_y), content)

    return {
        "key": key,
        "ok": True,
        "png_b64": _encode_png_b64(canvas_img),
        "cols": cols,
        "rows": 1,
        "px_w": px_w,
        "px_h": px_h,
    }


def _render_image(block: dict[str, t.Any], cell_w: float, cell_h: float) -> dict[str, t.Any]:
    """Convert local non-PNG image (JPEG/WebP/GIF/BMP/TIFF) to PNG sized within max_cols x max_rows."""
    key = str(block.get("key") or "")
    path = str(block.get("path") or "")
    if not _HAS_PIL:
        return {"key": key, "ok": False, "error": "Pillow not available"}
    if not path or not os.path.isfile(path):
        return {"key": key, "ok": False, "error": f"image not found: {path}"}

    max_cols = max(8, min(512, int(block.get("max_cols") or 80)))
    max_rows = max(2, min(127, int(block.get("max_rows") or 22)))
    max_w_px = max(64, int(round(max_cols * cell_w)))
    max_h_px = max(32, int(round(max_rows * cell_h)))

    try:
        with Image.open(path) as im:
            try:
                im_t = ImageOps.exif_transpose(im)
            except Exception:
                im_t = im
            img = im_t.convert("RGBA") if im_t.mode not in ("RGB", "RGBA") else im_t.copy()
    except Exception as exc:
        return {"key": key, "ok": False, "error": f"failed to decode image: {exc}"}

    w_px, h_px = img.size
    if w_px <= 0 or h_px <= 0:
        return {"key": key, "ok": False, "error": "empty image"}

    if w_px > max_w_px or h_px > max_h_px:
        scale = min(max_w_px / float(w_px), max_h_px / float(h_px))
        new_w = max(1, int(round(w_px * scale)))
        new_h = max(1, int(round(h_px * scale)))
        img = img.resize((new_w, new_h), _LANCZOS)
        w_px, h_px = img.size

    cols = max(1, min(max_cols, math.ceil(w_px / max(1.0, cell_w))))
    rows = max(1, min(max_rows, math.ceil(h_px / max(1.0, cell_h))))

    return {
        "key": key,
        "ok": True,
        "png_b64": _encode_png_b64(img),
        "cols": cols,
        "rows": rows,
        "px_w": w_px,
        "px_h": h_px,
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
    try:
        cell_w = float(req.get("cell_w") or 10.0)
    except (TypeError, ValueError):
        cell_w = 10.0
    try:
        cell_h = float(req.get("cell_h") or 20.0)
    except (TypeError, ValueError):
        cell_h = 20.0
    if not math.isfinite(cell_w) or cell_w <= 0 or cell_w > 256.0:
        cell_w = 10.0
    if not math.isfinite(cell_h) or cell_h <= 0 or cell_h > 256.0:
        cell_h = 20.0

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
        try:
            if kind == "heading":
                res = _render_heading(block, cell_w, cell_h)
            elif kind == "math":
                res = _render_math(block, cell_w, cell_h)
            elif kind == "inline_math":
                res = _render_inline_math(block, cell_w, cell_h)
            elif kind == "image":
                res = _render_image(block, cell_w, cell_h)
            else:
                res = {"key": key, "ok": False, "error": f"unknown block kind: {kind}"}
        except Exception as exc:
            res = {"key": key, "ok": False, "error": str(exc)}

        if res.get("ok") or kind != "image":
            _cache_put(key, res)
        results.append(res)

    return {"id": req_id, "event": "rendered_blocks", "results": results}


def _handle_warmup(req: dict[str, t.Any]) -> dict[str, t.Any]:
    """Start background matplotlib/mathtext initialization so first render has zero import/font stall."""
    def _warm() -> None:
        mt_mods = _lazy_mathtext()
        if mt_mods is None:
            return
        matplotlib = mt_mods[0]
        try:
            with _MPL_LOCK:
                with matplotlib.rc_context({"mathtext.fontset": "cm"}):
                    _render_mathtext_atom("x", 288.0, 12.0, (230, 230, 230))
        except Exception:
            pass

    threading.Thread(target=_warm, daemon=True).start()
    return {"id": req.get("id"), "event": "warmup_ok"}


def _is_pid_alive(pid: int) -> bool:
    if pid <= 1:
        return False
    if os.name == "nt":
        try:
            import ctypes

            handle = ctypes.windll.kernel32.OpenProcess(0x1000, False, int(pid))  # type: ignore[attr-defined]
            if not handle:
                return False
            try:
                code = ctypes.c_ulong()
                if ctypes.windll.kernel32.GetExitCodeProcess(handle, ctypes.byref(code)):  # type: ignore[attr-defined]
                    return code.value == 259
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
    except OSError:
        return True


def _start_ppid_watchdog(orig_ppid: int) -> None:
    def _watch() -> None:
        while not _SHUTTING_DOWN.is_set():
            ppid = os.getppid()
            if orig_ppid > 1 and (ppid != orig_ppid or not _is_pid_alive(orig_ppid)):
                os._exit(0)
            _SHUTTING_DOWN.wait(0.5)

    t_watch = threading.Thread(target=_watch, daemon=True)
    t_watch.start()


def main() -> int:
    orig_ppid = os.getppid()
    _start_ppid_watchdog(orig_ppid)

    def _on_signal(_signum: int, _frame: t.Any) -> None:
        os._exit(0)

    for sig_name in ("SIGHUP", "SIGTERM", "SIGINT"):
        sig = getattr(signal, sig_name, None)
        if sig is not None:
            try:
                signal.signal(sig, _on_signal)
            except Exception:
                pass

    stdin_buf = getattr(sys.stdin, "buffer", None)
    while not _SHUTTING_DOWN.is_set():
        if stdin_buf is not None:
            raw_bytes = stdin_buf.readline()
            if not raw_bytes:
                break
            raw = raw_bytes.decode("utf-8", errors="replace")
        else:
            raw = sys.stdin.readline()
            if not raw:
                break
        line = raw.strip()
        if not line:
            continue
        try:
            req = json.loads(line)
        except Exception as exc:
            emit({"event": "driver_error", "error": f"invalid json: {exc}"})
            continue

        if not isinstance(req, dict):
            emit({"event": "driver_error", "error": "request must be a JSON object"})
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
            _FONT_CACHE.clear()
            _NOTDEF_CACHE.clear()
            _GLYPH_CACHE.clear()
            emit({"id": req.get("id"), "event": "cache_cleared"})
        elif cmd == "list_fonts":
            emit({"id": req.get("id"), "event": "fonts_list", "fonts": _list_fonts()})
        elif cmd == "warmup":
            emit(_handle_warmup(req))
        elif cmd == "render_blocks":
            emit(_handle_render_blocks(req))
        else:
            emit({"id": req.get("id"), "event": "driver_error", "error": f"unknown cmd: {cmd}"})

    _SHUTTING_DOWN.set()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
