-- Responsive VS Code-style Markdown & code-box renderer for pyo.nvim.
-- Shared between standalone .md/.markdown files and .ipynb markdown/code cells.

local driver = require("pyo.driver")
local graphics = require("pyo.graphics")
local util = require("pyo.util")

local M = {}
local uv = vim.uv

local function strw(s)
  if type(s) ~= "string" or s == "" then
    return 0
  end
  return util.strwidth((s:gsub("%z", "")))
end

M._new_fifo_cache = util.new_fifo_cache

function M._is_escaped_at(line, pos)
  local bs, p = 0, pos - 1
  while p >= 1 and line:sub(p, p) == "\\" do
    bs, p = bs + 1, p - 1
  end
  return (bs % 2) == 1
end

function M._find_unescaped_dd(line, start_pos)
  local p, n = start_pos or 1, #line
  while p <= n do
    local ds, de = line:find("$$", p, true)
    if not ds then
      return nil, nil
    end
    if not M._is_escaped_at(line, ds) then
      return ds, de
    end
    p = ds + 1
  end
  return nil, nil
end

function M._count_env_delta(line, env)
  local esc, d = vim.pesc(env), 0
  for _ in line:gmatch("\\begin%{" .. esc .. "%}") do d = d + 1 end
  for _ in line:gmatch("\\end%{" .. esc .. "%}") do d = d - 1 end
  return d
end

M._LATEX_ENV_SET = {
  equation = true, ["equation*"] = true, align = true, ["align*"] = true, aligned = true,
  gather = true, ["gather*"] = true, gathered = true, split = true,
  multline = true, ["multline*"] = true, cases = true, matrix = true,
  pmatrix = true, bmatrix = true, Bmatrix = true, vmatrix = true, Vmatrix = true,
  array = true, eqnarray = true, ["eqnarray*"] = true,
  flalign = true, ["flalign*"] = true, alignat = true, ["alignat*"] = true,
}

local function find_backtick_close(s, start_i, tick_len)
  local p, n = start_i, #s
  while p <= n do
    local cs, ce = s:find("`+", p)
    if not cs then
      return nil, nil
    end
    if (ce - cs + 1) == tick_len then
      return cs, ce
    end
    p = ce + 1
  end
  return nil, nil
end

M._find_backtick_close = find_backtick_close

local function try_driver_block(spec, ctx, on_img)
  spec.key = driver.make_key(spec, ctx.cell_w, ctx.cell_h)
  local cached = driver.get_cached(spec.key)
  if cached and cached.ok and cached.png_b64 then
    local img = graphics.transmit_png_exact(ctx.bufnr, cached.png_b64, cached.cols, cached.rows, spec.key)
    if img.supported and on_img(img, cached) ~= false then
      return true
    end
  elseif cached == nil and ctx.pending_driver_blocks then
    spec.line = (ctx.base_line_offset or 0) + (ctx.lines and #ctx.lines or 0) + 1
    table.insert(ctx.pending_driver_blocks, spec)
  end
  return false
end

local function emit_placeholder_rows(ctx, img, prefix)
  prefix = prefix or ""
  for _, pl in ipairs(graphics.placeholder_lines(img)) do
    local lidx = #ctx.lines + 1
    local fl = prefix .. pl
    table.insert(ctx.lines, fl)
    table.insert(ctx.hl_ops, { line = lidx - 1, col = #prefix, end_col = #fl, hl = img.hl, priority = 200 })
  end
end

--- Compute clean render width for a window, accounting for gutter/signcolumn.
---@param win integer|nil
---@param opts? table
---@return integer
function M.compute_width(win, opts)
  opts = opts or {}
  local max_cap = opts.max_width or opts.cell_width
  local avail = math.max(24, (vim.o.columns or 86) - 2)
  if win and win ~= -1 and vim.api.nvim_win_is_valid(win) then
    local info = vim.fn.getwininfo(win)[1]
    local textoff = info and info.textoff or 0
    avail = vim.api.nvim_win_get_width(win) - textoff - 2
  end
  if type(max_cap) == "number" and max_cap > 0 then
    avail = math.min(avail, max_cap)
  end
  return math.max(24, avail)
end

--- Split a string into UTF-8 char descriptors { bs, be, ch, w }.
local function utf8_chars(s)
  local chars = {}
  local i = 1
  local len = #s
  while i <= len do
    local b = s:byte(i)
    local clen = 1
    if b >= 0xF0 then
      clen = 4
    elseif b >= 0xE0 then
      clen = 3
    elseif b >= 0xC0 then
      clen = 2
    end
    local j = math.min(len, i + clen - 1)
    local ch = s:sub(i, j)
    table.insert(chars, {
      bs = i - 1, -- 0-indexed start byte
      be = j,     -- 0-indexed exclusive end byte
      ch = ch,
      w = strw(ch),
    })
    i = j + 1
  end
  return chars
end

--- Truncate string cleanly to at most max_w display cells.
local function fit_width(s, max_w)
  if max_w <= 0 then
    return ""
  end
  if strw(s) <= max_w then
    return s
  end
  if max_w == 1 then
    return "…"
  end
  local out = {}
  local w = 0
  for _, c in ipairs(utf8_chars(s)) do
    if w + c.w > max_w - 1 then
      break
    end
    table.insert(out, c.ch)
    w = w + c.w
  end
  table.insert(out, "…")
  return table.concat(out)
end

--- Compute GitHub/Jupyter-compatible heading anchor slug.
---@param text string
---@return string
function M.slugify(text)
  local s = tostring(text or "")
  s = s:gsub("<[^>]+>", "")
  s = s:lower()
  s = s:gsub("[^%w%s_%-]", "")
  s = vim.trim(s)
  s = s:gsub("%s+", "-")
  return s
end

local function register_anchor(ctx, text_or_id, line_nr, is_explicit)
  if not ctx or not ctx.anchors then
    return
  end
  local raw = vim.trim(tostring(text_or_id or ""))
  if raw == "" then
    return
  end
  if is_explicit then
    ctx.anchors[raw] = ctx.anchors[raw] or line_nr
    ctx.anchors[raw:lower()] = ctx.anchors[raw:lower()] or line_nr
    return
  end

  local base = M.slugify(raw)
  if base == "" then
    return
  end
  ctx.anchor_counts = ctx.anchor_counts or {}
  local count = ctx.anchor_counts[base] or 0
  ctx.anchor_counts[base] = count + 1
  local slug = (count == 0) and base or (base .. "-" .. tostring(count))
  ctx.anchors[slug] = ctx.anchors[slug] or line_nr

  local collapsed = slug:gsub("%-+", "-")
  if collapsed ~= slug and not ctx.anchors[collapsed] then
    ctx.anchors[collapsed] = line_nr
  end
end

local function find_matching_bracket(s, open_idx)
  local i = open_idx + 1
  local n = #s
  local depth = 1
  while i <= n do
    local c = s:sub(i, i)
    if c == "\\" and i < n then
      i = i + 2
    elseif c == "`" then
      local ticks = s:match("^(`+)", i)
      local ce = select(2, s:find(ticks, i + #ticks, true))
      if ce then
        i = ce + 1
      else
        i = i + #ticks
      end
    elseif c == "[" then
      depth = depth + 1
      i = i + 1
    elseif c == "]" then
      depth = depth - 1
      if depth == 0 then
        return i
      end
      i = i + 1
    else
      i = i + 1
    end
  end
  return nil
end

local function parse_link_dest(s, open_paren)
  local n = #s
  local i = open_paren + 1
  while i <= n and s:sub(i, i):match("%s") do
    i = i + 1
  end
  if i > n then
    return nil
  end

  local url = nil
  if s:sub(i, i) == "<" then
    local j = i + 1
    while j <= n do
      local c = s:sub(j, j)
      if c == "\\" and j < n then
        j = j + 2
      elseif c == ">" then
        url = s:sub(i + 1, j - 1):gsub("\\([<>])", "%1")
        i = j + 1
        break
      else
        j = j + 1
      end
    end
    if not url then
      return nil
    end
  else
    local j = i
    local pdepth = 0
    while j <= n do
      local c = s:sub(j, j)
      if c == "\\" and j < n then
        j = j + 2
      elseif c == "(" then
        pdepth = pdepth + 1
        j = j + 1
      elseif c == ")" then
        if pdepth == 0 then
          url = s:sub(i, j - 1)
          i = j
          break
        end
        pdepth = pdepth - 1
        j = j + 1
      elseif c:match("%s") then
        url = s:sub(i, j - 1)
        i = j
        break
      else
        j = j + 1
      end
    end
    if not url then
      return nil
    end
  end

  while i <= n and s:sub(i, i):match("%s") do
    i = i + 1
  end
  if i <= n and s:sub(i, i) ~= ")" then
    local q = s:sub(i, i)
    local close_q = (q == '"' or q == "'") and q or (q == "(" and ")" or nil)
    if not close_q then
      return nil
    end
    local j = i + 1
    while j <= n do
      local c = s:sub(j, j)
      if c == "\\" and j < n then
        j = j + 2
      elseif c == close_q then
        i = j + 1
        break
      else
        j = j + 1
      end
    end
    while i <= n and s:sub(i, i):match("%s") do
      i = i + 1
    end
  end

  if i <= n and s:sub(i, i) == ")" then
    return vim.trim(url), i
  end
  return nil
end

local function html_inner_to_md(inner)
  local s = tostring(inner or "")
  s = s:gsub("<[bB][rR]%s*/?>", " ")
  s = s:gsub("<[bB]>(.-)</[bB]>", "**%1**")
  s = s:gsub("<[sS][tT][rR][oO][nN][gG]>(.-)</[sS][tT][rR][oO][nN][gG]>", "**%1**")
  s = s:gsub("<[iI]>(.-)</[iI]>", "*%1*")
  s = s:gsub("<[eE][mM]>(.-)</[eE][mM]>", "*%1*")
  s = s:gsub("<[cC][oO][dD][eE]>(.-)</[cC][oO][dD][eE]>", "`%1`")
  s = s:gsub("</?[a-zA-Z][^>]*>", "")
  return s
end

local function parse_html_attr(attrs, name)
  local low = attrs:lower()
  local s_idx, e_idx = low:find("%f[%w_]" .. name:lower() .. "%s*=")
  if not s_idx then
    return nil
  end
  local i = e_idx + 1
  while i <= #attrs and attrs:sub(i, i):match("%s") do
    i = i + 1
  end
  local q = attrs:sub(i, i)
  if q == '"' or q == "'" then
    local ce = attrs:find(q, i + 1, true)
    if ce then
      return attrs:sub(i + 1, ce - 1)
    end
    return nil
  end
  return attrs:match("^([^%s>]+)", i)
end

local TEX_SYMBOLS = {
  alpha = "α", beta = "β", gamma = "γ", delta = "δ", epsilon = "ε", varepsilon = "ε",
  zeta = "ζ", eta = "η", theta = "θ", vartheta = "ϑ", iota = "ι", kappa = "κ",
  lambda = "λ", mu = "μ", nu = "ν", xi = "ξ", pi = "π", varpi = "ϖ",
  rho = "ρ", varrho = "ϱ", sigma = "σ", varsigma = "ς", tau = "τ", upsilon = "υ",
  phi = "φ", varphi = "ϕ", chi = "χ", psi = "ψ", omega = "ω",
  Gamma = "Γ", Delta = "Δ", Theta = "Θ", Lambda = "Λ", Xi = "Ξ", Pi = "Π",
  Sigma = "Σ", Upsilon = "Υ", Phi = "Φ", Psi = "Ψ", Omega = "Ω",
  times = "×", cdot = "·", cdotp = "·", pm = "±", mp = "∓", div = "÷", ast = "∗",
  star = "⋆", circ = "∘", bullet = "•", oplus = "⊕", otimes = "⊗",
  le = "≤", leq = "≤", ge = "≥", geq = "≥", ne = "≠", neq = "≠",
  approx = "≈", equiv = "≡", sim = "∼", simeq = "≃", cong = "≅", propto = "∝",
  ll = "≪", gg = "≫", prec = "≺", succ = "≻",
  ["in"] = "∈", notin = "∉", ni = "∋", subset = "⊂", supset = "⊃",
  subseteq = "⊆", supseteq = "⊇", cup = "∪", cap = "∩", emptyset = "∅", varnothing = "∅",
  forall = "∀", exists = "∃", nexists = "∄", neg = "¬", lnot = "¬",
  land = "∧", lor = "∨", wedge = "∧", vee = "∨",
  to = "→", rightarrow = "→", leftarrow = "←", leftrightarrow = "↔",
  Rightarrow = "⇒", Leftarrow = "⇐", Leftrightarrow = "⇔", mapsto = "↦",
  sum = "∑", prod = "∏", coprod = "∐", int = "∫", iint = "∬", iiint = "∭", oint = "∮",
  bigcup = "⋃", bigcap = "⋂", bigoplus = "⨁", bigotimes = "⨂", bigvee = "⋁", bigwedge = "⋀", bigsqcup = "⨆", biguplus = "⨄",
  partial = "∂", nabla = "∇", infty = "∞", aleph = "ℵ", ell = "ℓ", hbar = "ℏ",
  ["Re"] = "ℜ", ["Im"] = "ℑ", wp = "℘", top = "⊤", bot = "⊥", perp = "⊥",
  parallel = "∥", mid = "∣", angle = "∠", degree = "°", prime = "′",
  cdots = "⋯", ldots = "…", dots = "…", vdots = "⋮", ddots = "⋱",
  langle = "⟨", rangle = "⟩", lfloor = "⌊", rfloor = "⌋", lceil = "⌈", rceil = "⌉",
  Vert = "‖", backslash = "\\", ["%"] = "%", ["$"] = "$", ["_"] = "_", ["{"] = "{", ["}"] = "}",
}

local TEX_BLACKBOARD = {
  R = "ℝ", Z = "ℤ", N = "ℕ", Q = "ℚ", C = "ℂ", E = "𝔼", P = "ℙ", H = "ℍ", F = "𝔽",
}

local TEX_SUPER = {
  ["0"] = "⁰", ["1"] = "¹", ["2"] = "²", ["3"] = "³", ["4"] = "⁴",
  ["5"] = "⁵", ["6"] = "⁶", ["7"] = "⁷", ["8"] = "⁸", ["9"] = "⁹",
  ["+"] = "⁺", ["-"] = "⁻", ["="] = "⁼", ["("] = "⁽", [")"] = "⁾",
  n = "ⁿ", i = "ⁱ", k = "ᵏ", T = "ᵀ", ["*"] = "⁎",
}

local TEX_SUB = {
  ["0"] = "₀", ["1"] = "₁", ["2"] = "₂", ["3"] = "₃", ["4"] = "₄",
  ["5"] = "₅", ["6"] = "₆", ["7"] = "₇", ["8"] = "₈", ["9"] = "₉",
  ["+"] = "₊", ["-"] = "₋", ["="] = "₌", ["("] = "₍", [")"] = "₎",
  a = "ₐ", e = "ₑ", h = "ₕ", i = "ᵢ", j = "ⱼ", k = "ₖ", l = "ₗ", m = "ₘ",
  n = "ₙ", o = "ₒ", p = "ₚ", r = "ᵣ", s = "ₛ", t = "ₜ", u = "ᵤ", v = "ᵥ", x = "ₓ",
}

local function extract_brace_group(s, pos)
  if s:sub(pos, pos) ~= "{" then
    return nil, pos
  end
  local depth = 1
  local i = pos + 1
  local n = #s
  while i <= n do
    local ch = s:sub(i, i)
    if ch == "\\" and i < n then
      i = i + 2
    elseif ch == "{" then
      depth = depth + 1
      i = i + 1
    elseif ch == "}" then
      depth = depth - 1
      if depth == 0 then
        return s:sub(pos + 1, i - 1), i + 1
      end
      i = i + 1
    else
      i = i + 1
    end
  end
  return nil, pos
end

local function map_script(body, map_tbl, fallback_prefix)
  local inner = vim.trim(body or "")
  if inner == "" then
    return ""
  end
  local chars = utf8_chars(inner)
  local out = {}
  local ok = true
  for _, c in ipairs(chars) do
    local mapped = map_tbl[c.ch]
    if not mapped then
      ok = false
      break
    end
    table.insert(out, mapped)
  end
  if ok then
    return table.concat(out)
  end
  if #chars == 1 then
    return fallback_prefix .. inner
  end
  return fallback_prefix .. "(" .. inner .. ")"
end

local TEX_PASSTHROUGH = {
  text = true, mathrm = true, mathbf = true, mathit = true,
  mathcal = true, boldsymbol = true, operatorname = true,
}
local TEX_COMBINING = {
  hat = "\204\130", bar = "\204\132", overline = "\204\132",
  tilde = "\204\131", vec = "\226\131\151",
}

local function skip_ws(str, pos)
  while pos <= #str and str:sub(pos, pos):match("%s") do
    pos = pos + 1
  end
  return pos
end

local function handle_tex_script(str, i, transform)
  local ch = str:sub(i, i)
  local map_tbl = (ch == "^") and TEX_SUPER or TEX_SUB
  local j = skip_ws(str, i + 1)
  local n = #str
  if j <= n and str:sub(j, j) == "{" then
    local arg, p1 = extract_brace_group(str, j)
    if arg then
      return map_script(transform(arg), map_tbl, ch), p1
    end
    return ch, i + 1
  elseif j <= n and str:sub(j, j) == "\\" then
    local sym_cmd = str:match("^\\([A-Za-z]+)", j)
    local len = sym_cmd and (1 + #sym_cmd) or 2
    local sym_val = sym_cmd and transform("\\" .. sym_cmd) or str:sub(j + 1, j + 1)
    return map_script(sym_val, map_tbl, ch), j + len
  elseif j <= n then
    local ch1 = vim.fn.strcharpart(str:sub(j), 0, 1)
    ch1 = (ch1 ~= "") and ch1 or str:sub(j, j)
    return map_script(ch1, map_tbl, ch), j + #ch1
  end
  return ch, i + 1
end

local function handle_tex_cmd(str, i, cmd, transform)
  local after = skip_ws(str, i + 1 + #cmd)
  if cmd == "frac" or cmd == "dfrac" or cmd == "tfrac" then
    local num, p1 = extract_brace_group(str, after)
    local den, p2 = extract_brace_group(str, skip_ws(str, p1))
    if num and den then
      local nt, dt = transform(vim.trim(num)), transform(vim.trim(den))
      local wn = nt:find("[%s%+%-%*]") and ("(" .. nt .. ")") or nt
      local wd = dt:find("[%s%+%-%*]") and ("(" .. dt .. ")") or dt
      return wn .. "/" .. wd, p2
    end
    return "/", i + 1 + #cmd
  elseif cmd == "sqrt" then
    local root_idx
    if str:sub(after, after) == "[" then
      local close_br = str:find("]", after + 1, true)
      if close_br then
        root_idx = transform(vim.trim(str:sub(after + 1, close_br - 1)))
        after = skip_ws(str, close_br + 1)
      end
    end
    local arg, p1 = extract_brace_group(str, after)
    if arg then
      local inner = transform(vim.trim(arg))
      local prefix = (root_idx and map_script(root_idx, TEX_SUPER, "^") or "") .. "√"
      return (vim.fn.strchars(inner) <= 1) and (prefix .. inner) or (prefix .. "(" .. inner .. ")"), p1
    end
    return "√", i + 1 + #cmd
  elseif cmd == "mathbb" or TEX_PASSTHROUGH[cmd] or TEX_COMBINING[cmd] then
    local arg, p1 = extract_brace_group(str, after)
    if not arg then
      return nil, after
    end
    if cmd == "mathbb" then
      return TEX_BLACKBOARD[vim.trim(arg)] or transform(arg), p1
    elseif TEX_COMBINING[cmd] then
      local inner = vim.trim(transform(arg))
      return (vim.fn.strchars(inner) == 1) and (inner .. TEX_COMBINING[cmd]) or inner, p1
    end
    return transform(arg), p1
  end
  return TEX_SYMBOLS[cmd] or cmd, i + 1 + #cmd
end

--- Convert inline LaTeX math into crisp Unicode (used as instant fallback & in tables).
---@param tex string
---@return string
function M.tex_to_unicode(tex)
  local s = vim.trim(tostring(tex or ""):gsub("%z", ""))
  if s == "" then
    return ""
  end

  s = s:gsub("[%z\r\n]+", " ")
    :gsub("\\nolimits([^A-Za-z])", "%1"):gsub("\\nolimits$", "")
    :gsub("\\limits([^A-Za-z])", "%1"):gsub("\\limits$", "")
    :gsub("\\[lL]eft([^A-Za-z])", "%1"):gsub("\\[lL]eft$", "")
    :gsub("\\[rR]ight([^A-Za-z])", "%1"):gsub("\\[rR]ight$", "")
    :gsub("\\[bB]igg?[lr]?([^A-Za-z])", "%1"):gsub("\\[bB]igg?[lr]?$", "")
    :gsub("\\quad", " "):gsub("\\qquad", "  ")
    :gsub("\\[,;:!]", " "):gsub("\\|", "‖")

  local function transform(str)
    local out, i, n = {}, 1, #str
    while i <= n do
      local ch = str:sub(i, i)
      if ch == "\\" and i < n then
        local cmd = str:match("^\\([A-Za-z]+)", i)
        if cmd then
          local tok
          tok, i = handle_tex_cmd(str, i, cmd, transform)
          if tok then
            table.insert(out, tok)
          end
        else
          local esc = str:sub(i + 1, i + 1)
          table.insert(out, TEX_SYMBOLS[esc] or esc)
          i = i + 2
        end
      elseif ch == "^" or ch == "_" then
        local tok
        tok, i = handle_tex_script(str, i, transform)
        table.insert(out, tok)
      elseif ch == "{" or ch == "}" then
        i = i + 1
      else
        table.insert(out, ch)
        i = i + 1
      end
    end
    return table.concat(out)
  end

  return vim.trim(transform(s):gsub("%s+", " "))
end

--- Return true when `$inner$` is ordinary currency prose rather than inline TeX.
---@param inner string
---@param allow_bare_number? boolean
---@return boolean
function M._is_currency_inline(inner, allow_bare_number)
  if inner == "" then
    return true
  end
  if allow_bare_number and inner:match("^%d[%d.,]*$") then
    return true
  end
  local pat = allow_bare_number and "^%d[%d.,]*%s+%a" or "^%s*%d+[,%.%d]*%s+"
  return inner:match(pat) ~= nil and not inner:match("[\\^_=+%*/<>|{}]")
end

--- Check whether `$` at start_i opens a valid inline $...$ LaTeX span.
--- Guards against currency amounts such as "$5 and $10" or "$5 for lunch, and $x$".
local function match_inline_dollar(text, start_i)
  local n = #text
  if text:sub(start_i, start_i + 1) == "$$" then
    return nil
  end
  if start_i > 1 then
    local prev_ch = text:sub(start_i - 1, start_i - 1)
    if prev_ch == "$" or prev_ch:match("%w") then
      return nil
    end
  end

  local j = start_i + 1
  local close_i = nil
  while j <= n do
    local c = text:sub(j, j)
    if c == "\\" and j < n then
      j = j + 2
    elseif c == "$" then
      if text:sub(j, j + 1) == "$$" then
        return nil
      end
      close_i = j
      break
    else
      j = j + 1
    end
  end
  if not close_i then
    return nil
  end

  local inner = text:sub(start_i + 1, close_i - 1)
  if vim.trim(inner) == "" then
    return nil
  end

  local after_ch = (close_i < n) and text:sub(close_i + 1, close_i + 1) or ""
  if after_ch == "$" or after_ch:match("%d") or M._is_currency_inline(inner, false) then
    return nil
  end

  return inner, close_i
end

local function merge_nested_hl(base_hl, child_hl)
  if base_hl == "PyoMdLink" and child_hl == "PyoMdBold" then
    return "PyoMdLinkBold", 212
  elseif base_hl == "PyoMdBold" and child_hl == "PyoMdItalic" then
    return "PyoMdBoldItalic", 212
  elseif base_hl == "PyoMdBoldItalic" and child_hl == "PyoMdLink" then
    return "PyoMdLinkBold", 212
  end
  return child_hl, nil
end

local function inline_append_str(st, s, hl, prio)
  if s == "" then
    return
  end
  local start_b = st.out_len
  table.insert(st.out, s)
  st.out_len = st.out_len + #s
  if hl then
    table.insert(st.spans, { col = start_b, end_col = st.out_len, hl = hl, priority = prio or 210 })
  end
end

local function inline_append_nested(st, raw_inner, base_hl, base_prio, child_ctx)
  local start_b = st.out_len
  local child = (st.depth < 2)
    and M.parse_inline(raw_inner, st.ref_defs, st.depth + 1, child_ctx)
    or { text = raw_inner, spans = {}, links = {}, inline_anchors = {}, atomic_spans = {} }
  local ctxt = child.text or ""
  if ctxt == "" then
    return start_b
  end
  table.insert(st.out, ctxt)
  st.out_len = st.out_len + #ctxt
  if base_hl then
    table.insert(st.spans, { col = start_b, end_col = st.out_len, hl = base_hl, priority = base_prio or 210 })
  end
  for _, sp in ipairs(child.spans or {}) do
    local hl, prio = merge_nested_hl(base_hl, sp.hl)
    table.insert(st.spans, { col = start_b + sp.col, end_col = start_b + sp.end_col, hl = hl, priority = prio or sp.priority or 212 })
  end
  for _, lk in ipairs(child.links or {}) do
    table.insert(st.links, { label = lk.label, url = lk.url, col = start_b + lk.col, end_col = start_b + lk.end_col })
  end
  for _, aid in ipairs(child.inline_anchors or {}) do
    table.insert(st.inline_anchors, aid)
  end
  for _, asp in ipairs(child.atomic_spans or {}) do
    table.insert(st.atomic_spans, { bs = start_b + asp.bs, be = start_b + asp.be, w = asp.w })
  end
  return start_b
end

local function inline_append_link(st, raw_label, url)
  local start_b = inline_append_nested(st, raw_label, "PyoMdLink", 205, nil)
  if st.out_len > start_b then
    table.insert(st.links, { label = st.out[#st.out], url = url, col = start_b, end_col = st.out_len })
  end
end

local function parse_inline_math(st, text, i)
  local inner, close_i = match_inline_dollar(text, i)
  if not (inner and close_i) then
    inline_append_str(st, "$", nil)
    return i + 1
  end
  local norm_tex, placed_img = vim.trim(inner), false
  local inline_ctx = st.inline_ctx
  if inline_ctx and inline_ctx.use_driver_inline_math and norm_tex ~= "" then
    local spec = {
      kind = "inline_math",
      tex = norm_tex,
      max_cols = math.max(8, math.min(64, (inline_ctx.width or 80) - 4)),
      scale = inline_ctx.latex_inline_scale or 1.0,
      base_factor = inline_ctx.latex_inline_base_factor or 1.32,
      mathtext_fontset = inline_ctx.mathtext_fontset,
      fg = inline_ctx.inline_fg or inline_ctx.math_fg,
    }
    placed_img = try_driver_block(spec, inline_ctx, function(img, cached)
      local pl = graphics.placeholder_lines(img)[1] or ""
      if pl == "" then
        return false
      end
      local start_b = st.out_len
      table.insert(st.out, pl)
      st.out_len = st.out_len + #pl
      table.insert(st.spans, { col = start_b, end_col = st.out_len, hl = img.hl, priority = 220 })
      table.insert(st.atomic_spans, { bs = start_b, be = st.out_len, w = cached.cols })
      return true
    end)
  end
  if not placed_img then
    local uni = M.tex_to_unicode(norm_tex)
    inline_append_str(st, uni ~= "" and uni or norm_tex, "PyoMdMath", 212)
  end
  return close_i + 1
end

local function parse_html_or_autolink(st, text, i)
  local auto_url = text:match("^<(https?://[^%s<>]+)>", i)
    or text:match("^<(ftp://[^%s<>]+)>", i)
    or text:match("^<(mailto:[^%s<>]+)>", i)
  if auto_url then
    local start_b = st.out_len
    inline_append_str(st, auto_url, "PyoMdLink", 205)
    table.insert(st.links, { label = auto_url, url = auto_url, col = start_b, end_col = st.out_len })
    return i + #auto_url + 2
  end
  if text:sub(i):match("^<[Aa][%s>]") then
    local open_end = text:find(">", i + 2, true)
    local close_s, close_e = text:lower():find("</a>", (open_end or i) + 1, true)
    if open_end and close_s then
      local attrs = text:sub(i + 2, open_end - 1)
      local inner = text:sub(open_end + 1, close_s - 1)
      local aid = parse_html_attr(attrs, "id") or parse_html_attr(attrs, "name")
      if aid and aid ~= "" then
        table.insert(st.inline_anchors, aid)
      end
      local href = parse_html_attr(attrs, "href")
      local clean_inner = html_inner_to_md(inner)
      if href and href ~= "" then
        inline_append_link(st, clean_inner ~= "" and clean_inner or href, vim.trim(href))
      elseif clean_inner ~= "" then
        inline_append_nested(st, clean_inner, nil, 210, st.inline_ctx)
      end
      return close_e + 1
    end
  end
  inline_append_str(st, "<", nil)
  return i + 1
end

local function parse_bracket_link(st, text, i)
  local close_b = find_matching_bracket(text, i)
  local ref_defs = st.ref_defs
  if close_b then
    local raw_label = text:sub(i + 1, close_b - 1)
    if text:sub(close_b + 1, close_b + 1) == "(" then
      local url, close_p = parse_link_dest(text, close_b + 1)
      if url and close_p then
        inline_append_link(st, raw_label, url)
        return close_p + 1
      end
    elseif ref_defs and text:sub(close_b + 1, close_b + 1) == "[" then
      local ref_close = text:find("]", close_b + 2, true)
      if ref_close then
        local ref_key = vim.trim(text:sub(close_b + 2, ref_close - 1)):lower()
        if ref_key == "" then
          ref_key = vim.trim(raw_label):lower()
        end
        local url = ref_defs[ref_key]
        if url then
          inline_append_link(st, raw_label, url)
          return ref_close + 1
        end
      end
    elseif ref_defs then
      local url = ref_defs[vim.trim(raw_label):lower()]
      if url then
        inline_append_link(st, raw_label, url)
        return close_b + 1
      end
    end
  end
  inline_append_str(st, "[", nil)
  return i + 1
end

local function parse_emphasis(st, text, i, n)
  local ch, c3, c2 = text:sub(i, i), text:sub(i, i + 2), text:sub(i, i + 1)
  local mark, hl, pat, negate_pat, no_edge_ws
  if c3 == "***" then
    mark, hl = "***", "PyoMdBoldItalic"
  elseif c2 == "**" or c2 == "__" or c2 == "~~" then
    mark = c2
    hl = (c2 == "~~") and "PyoMdStrike" or "PyoMdBold"
    if c2 == "__" then
      pat, negate_pat = "[%w_]", true
    end
  else
    mark, hl, no_edge_ws = ch, "PyoMdItalic", true
    if ch == "_" then
      pat = "[%s%p]"
    end
  end

  local mlen = #mark
  local function bound_ok(adj)
    if not pat or adj == "" then
      return true
    end
    local m = adj:match(pat) ~= nil
    return negate_pat and (not m) or m
  end
  local prev_ch = (i > 1) and text:sub(i - 1, i - 1) or ""
  local nxt_ch = (i + mlen <= n) and text:sub(i + mlen, i + mlen) or ""
  local prev_ok = bound_ok(prev_ch) and (not no_edge_ws or (nxt_ch ~= "" and not nxt_ch:match("%s")))

  local close_s = nil
  if prev_ok then
    local sp = i + mlen
    while sp <= n do
      local cs = text:find(mark, sp, true)
      if not cs then
        break
      end
      local after = (cs + mlen - 1 < n) and text:sub(cs + mlen, cs + mlen) or ""
      local before = text:sub(cs - 1, cs - 1)
      if cs > i + mlen and bound_ok(after) and (not no_edge_ws or not before:match("%s")) then
        close_s = cs
        break
      end
      sp = cs + 1
    end
  end

  if close_s then
    inline_append_nested(st, text:sub(i + mlen, close_s - 1), hl, 208, st.inline_ctx)
    return close_s + mlen
  end
  inline_append_str(st, mark, nil)
  return i + mlen
end

--- Parse inline markdown spans and strip raw delimiters.
---@param text string
---@param ref_defs? table
---@param depth? integer
---@param inline_ctx? table
---@return table { text = string, spans = table[], links = table[], inline_anchors = string[], atomic_spans = table[] }
function M.parse_inline(text, ref_defs, depth, inline_ctx)
  local st = {
    out = {},
    out_len = 0,
    spans = {},
    links = {},
    inline_anchors = {},
    atomic_spans = {},
    ref_defs = ref_defs,
    depth = depth or 0,
    inline_ctx = inline_ctx,
  }
  local i, n = 1, #text
  while i <= n do
    local ch = text:sub(i, i)
    if ch == "\\" and i < n then
      local nxt = text:sub(i + 1, i + 1)
      if nxt:match("[\\`*_{}%[%]%(%)#+.!|~<>%$-]") then
        inline_append_str(st, nxt, nil)
        i = i + 2
      else
        inline_append_str(st, ch, nil)
        i = i + 1
      end
    elseif ch == "$" then
      i = parse_inline_math(st, text, i)
    elseif ch == "`" then
      local ticks = text:match("^(`+)", i)
      local close_s, close_e = find_backtick_close(text, i + #ticks, #ticks)
      if close_s then
        inline_append_str(st, text:sub(i + #ticks, close_s - 1), "PyoMdCode", 214)
        i = close_e + 1
      else
        inline_append_str(st, ticks, nil)
        i = i + #ticks
      end
    elseif ch == "<" then
      i = parse_html_or_autolink(st, text, i)
    elseif ch == "[" then
      i = parse_bracket_link(st, text, i)
    elseif ch == "*" or ch == "_" or text:sub(i, i + 1) == "~~" then
      i = parse_emphasis(st, text, i, n)
    else
      local next_special = text:find("[\\`%[%*_~<%$]", i + 1)
      local chunk = next_special and text:sub(i, next_special - 1) or text:sub(i)
      inline_append_str(st, chunk, nil)
      i = i + #chunk
    end
  end

  return {
    text = table.concat(st.out),
    spans = st.spans,
    links = st.links,
    inline_anchors = st.inline_anchors,
    atomic_spans = st.atomic_spans,
  }
end

--- Tokenize text into word/space runs with 0-indexed byte offsets.
local function tokenize_runs(s)
  local tokens = {}
  local i = 1
  local len = #s
  while i <= len do
    local is_ws = s:sub(i, i):match("%s") ~= nil
    local j = i + 1
    while j <= len and ((s:sub(j, j):match("%s") ~= nil) == is_ws) do
      j = j + 1
    end
    local txt = s:sub(i, j - 1)
    table.insert(tokens, {
      text = txt,
      bs = i - 1,
      be = j - 1,
      w = strw(txt),
      is_ws = is_ws,
    })
    i = j
  end
  return tokens
end

--- Word-wrap a parsed inline line into ctx.lines preserving byte-accurate highlights.
---@param parsed table
---@param width integer
---@param first_prefix string
---@param cont_prefix string
---@param prefix_hl string|nil
local function split_hard_units(tok, atomics)
  if not atomics or #atomics == 0 then
    return utf8_chars(tok.text)
  end
  local units, pos = {}, tok.bs
  while pos < tok.be do
    local matched_atom = nil
    for _, sp in ipairs(atomics) do
      if pos >= sp.bs and pos < sp.be then
        matched_atom = sp
        break
      end
    end
    if matched_atom then
      local s_off = pos - tok.bs
      local e_off = math.min(tok.be, matched_atom.be) - tok.bs
      local sub_txt = tok.text:sub(s_off + 1, e_off)
      table.insert(units, {
        bs = s_off,
        be = e_off,
        ch = sub_txt,
        w = (pos == matched_atom.bs and matched_atom.be <= tok.be) and (matched_atom.w or strw(sub_txt)) or strw(sub_txt),
      })
      pos = math.min(tok.be, matched_atom.be)
    else
      local next_atom = tok.be
      for _, sp in ipairs(atomics) do
        if sp.bs > pos and sp.bs < next_atom then
          next_atom = sp.bs
        end
      end
      local s_off = pos - tok.bs
      for _, c in ipairs(utf8_chars(tok.text:sub(s_off + 1, next_atom - tok.bs))) do
        table.insert(units, { bs = s_off + c.bs, be = s_off + c.be, ch = c.ch, w = c.w })
      end
      pos = next_atom
    end
  end
  return units
end

local function layout_wrapped_segments(parsed, width, first_prefix, cont_prefix, prefix_hl, min_w)
  local segs = {}
  local function new_seg(is_first)
    local pref = is_first and first_prefix or cont_prefix
    return {
      prefix = pref,
      prefix_hl = is_first and prefix_hl or (prefix_hl and "PyoBoxBorder" or nil),
      max_w = math.max(min_w, width - strw(pref)),
      cur_w = 0,
      pieces = {},
    }
  end

  local cur = new_seg(true)
  local function flush_seg()
    while #cur.pieces > 0 and cur.pieces[#cur.pieces].is_ws do
      table.remove(cur.pieces)
    end
    table.insert(segs, cur)
    cur = new_seg(false)
  end

  for _, tok in ipairs(tokenize_runs(parsed.text or "")) do
    if tok.is_ws then
      if #cur.pieces > 0 then
        if cur.cur_w + tok.w <= cur.max_w then
          table.insert(cur.pieces, tok)
          cur.cur_w = cur.cur_w + tok.w
        else
          flush_seg()
        end
      end
    elseif cur.cur_w + tok.w <= cur.max_w then
      table.insert(cur.pieces, tok)
      cur.cur_w = cur.cur_w + tok.w
    elseif tok.w <= cur.max_w then
      if #cur.pieces > 0 then
        flush_seg()
      end
      table.insert(cur.pieces, tok)
      cur.cur_w = tok.w
    else
      if #cur.pieces > 0 then
        flush_seg()
      end
      local chars = split_hard_units(tok, parsed.atomic_spans)
      local idx = 1
      while idx <= #chars do
        if cur.cur_w >= cur.max_w and #cur.pieces > 0 then
          flush_seg()
        end
        local piece_chars, piece_bs = {}, tok.bs + chars[idx].bs
        local piece_be, pw = piece_bs, 0
        while idx <= #chars do
          local c = chars[idx]
          if #piece_chars > 0 and (cur.cur_w + pw + c.w > cur.max_w) then
            break
          end
          table.insert(piece_chars, c.ch)
          piece_be, pw, idx = tok.bs + c.be, pw + c.w, idx + 1
          if cur.cur_w + pw >= cur.max_w then
            break
          end
        end
        table.insert(cur.pieces, { text = table.concat(piece_chars), bs = piece_bs, be = piece_be, is_ws = false })
        cur.cur_w = cur.cur_w + pw
        if idx <= #chars then
          flush_seg()
        end
      end
    end
  end

  if #cur.pieces > 0 or #segs == 0 then
    flush_seg()
  end
  return segs
end

local function for_each_overlap(items, seg_bs, seg_be, fn)
  for _, item in ipairs(items or {}) do
    local ov_s = math.max(seg_bs, item.col)
    local ov_e = math.min(seg_be, item.end_col)
    if ov_e > ov_s then
      fn(item, ov_s - seg_bs, ov_e - seg_bs)
    end
  end
end

local function emit_wrapped_segments(segs, parsed, base_hl, ctx)
  for seg_idx, seg in ipairs(segs) do
    local line_idx = #ctx.lines + 1
    local body_parts = {}
    for _, p in ipairs(seg.pieces) do
      table.insert(body_parts, p.text)
    end
    local body = table.concat(body_parts)
    table.insert(ctx.lines, seg.prefix .. body)

    local p_bytes = #seg.prefix
    if seg.prefix_hl and p_bytes > 0 then
      table.insert(ctx.hl_ops, { line = line_idx - 1, col = 0, end_col = p_bytes, hl = seg.prefix_hl, priority = 200 })
    end
    if base_hl and #body > 0 then
      table.insert(ctx.hl_ops, { line = line_idx - 1, col = p_bytes, end_col = p_bytes + #body, hl = base_hl, priority = 180 })
    end

    if #seg.pieces > 0 then
      local seg_bs, seg_be = seg.pieces[1].bs, seg.pieces[#seg.pieces].be
      for_each_overlap(parsed.spans, seg_bs, seg_be, function(sp, rel_s, rel_e)
        table.insert(ctx.hl_ops, {
          line = line_idx - 1,
          col = p_bytes + rel_s,
          end_col = p_bytes + rel_e,
          hl = sp.hl,
          priority = sp.priority or 210,
        })
      end)
      if ctx.link_spans then
        for_each_overlap(parsed.links, seg_bs, seg_be, function(lk, rel_s, rel_e)
          ctx.link_spans[line_idx] = ctx.link_spans[line_idx] or {}
          table.insert(ctx.link_spans[line_idx], { col = p_bytes + rel_s, end_col = p_bytes + rel_e, url = lk.url })
          if ctx.link_lines and not ctx.link_lines[line_idx] then
            ctx.link_lines[line_idx] = lk.url
          end
        end)
      elseif parsed.links and #parsed.links > 0 and ctx.link_lines then
        ctx.link_lines[line_idx] = parsed.links[1].url
      end
    end

    if seg_idx == 1 and ctx.anchors then
      for _, aid in ipairs(parsed.inline_anchors or {}) do
        register_anchor(ctx, aid, line_idx, true)
      end
    end
  end
end

--- Wrap parsed inline text into lines bounded to width, preserving prefixes & highlights.
---@param parsed table
---@param width integer
---@param first_prefix string
---@param cont_prefix string
---@param prefix_hl string|nil
---@param base_hl string|nil
---@param ctx table
local function wrap_styled(parsed, width, first_prefix, cont_prefix, prefix_hl, base_hl, ctx)
  local segs = layout_wrapped_segments(parsed, width, first_prefix, cont_prefix, prefix_hl, (ctx and ctx.min_w) or 8)
  emit_wrapped_segments(segs, parsed, base_hl, ctx)
end

local code_box_cache = M._new_fifo_cache(256)

function M.clear_caches()
  code_box_cache.clear()
end

local function emit_code_box_header(lang, header_left, header_right, status_hl, width, ctx)
  local left_prefix = "╭─ "
  local right_body = (header_right and header_right ~= "") and (" " .. header_right .. " ╮") or " ╮"
  local max_left_w = math.max(4, width - strw(left_prefix) - strw(right_body) - 3)
  local hdr_left = fit_width(header_left or (lang or "text"), max_left_w)
  local left_str = left_prefix .. hdr_left .. " "
  local fill_n = math.max(1, width - strw(left_str) - strw(right_body))
  local top = left_str .. string.rep("─", fill_n) .. right_body

  local top_idx = #ctx.lines + 1
  table.insert(ctx.lines, top)
  table.insert(ctx.hl_ops, { line = top_idx - 1, col = 0, end_col = #left_prefix, hl = "PyoBoxBorder", priority = 200 })

  local num_part = hdr_left:match("^(%[%d+%])")
  if num_part then
    local ns = #left_prefix
    local ne = ns + #num_part
    table.insert(ctx.hl_ops, { line = top_idx - 1, col = ns, end_col = ne, hl = "PyoCellNum", priority = 200 })
    table.insert(ctx.hl_ops, { line = top_idx - 1, col = ne, end_col = #left_str, hl = "PyoCellHeader", priority = 200 })
  else
    table.insert(ctx.hl_ops, { line = top_idx - 1, col = #left_prefix, end_col = #left_str, hl = "PyoCellHeader", priority = 200 })
  end

  local right_byte_start = #left_str + #string.rep("─", fill_n)
  table.insert(ctx.hl_ops, { line = top_idx - 1, col = #left_str, end_col = right_byte_start, hl = "PyoBoxBorder", priority = 200 })
  if header_right and header_right ~= "" and status_hl then
    table.insert(ctx.hl_ops, { line = top_idx - 1, col = right_byte_start, end_col = #top - #" ╮", hl = status_hl, priority = 200 })
    table.insert(ctx.hl_ops, { line = top_idx - 1, col = #top - #" ╮", end_col = #top, hl = "PyoBoxBorder", priority = 200 })
  else
    table.insert(ctx.hl_ops, { line = top_idx - 1, col = right_byte_start, end_col = #top, hl = "PyoBoxBorder", priority = 200 })
  end
end

local function collect_ts_highlights(src, ts_lang, code_lines)
  local per_row_hls = {}
  if src == "" or not ts_lang:match("^[A-Za-z0-9_+%-]+$") then
    return per_row_hls
  end
  local ok_p, parser = pcall(vim.treesitter.get_string_parser, src, ts_lang)
  local ok_q, query = pcall(vim.treesitter.query.get, ts_lang, "highlights")
  if not (ok_p and parser and ok_q and query) then
    return per_row_hls
  end
  local ok_parse, trees = pcall(parser.parse, parser)
  if not (ok_parse and trees and trees[1]) then
    return per_row_hls
  end
  local root = trees[1]:root()
  for id, node in query:iter_captures(root, src, 0, -1) do
    local hl_group = "@" .. query.captures[id] .. "." .. ts_lang
    local sr, sc, er, ec = node:range()
    for row = sr, er do
      local cl = code_lines[row + 1] or ""
      local s_col = (row == sr) and sc or 0
      local e_col = (row == er) and ec or #cl
      if e_col > s_col then
        per_row_hls[row] = per_row_hls[row] or {}
        table.insert(per_row_hls[row], { col = s_col, end_col = e_col, hl = hl_group })
      end
    end
  end
  return per_row_hls
end

local function wrap_code_body(code_lines, per_row_hls, width)
  local body_lines, rel_hl_ops, line_map = {}, {}, {}
  local first_pref, cont_pref = "│ ", "│ ↪ "
  local max_w1 = math.max(8, width - strw(first_pref))
  local max_w2 = math.max(8, width - strw(cont_pref))

  for row1, cl in ipairs(code_lines) do
    local row0, chars = row1 - 1, utf8_chars(cl)
    if #chars == 0 then
      local rel_l = #body_lines
      table.insert(body_lines, first_pref)
      table.insert(rel_hl_ops, { line = rel_l, col = 0, end_col = #first_pref, hl = "PyoBoxBorder", priority = 200 })
      line_map[rel_l] = { src_row = row0, src_col_start = 0, src_col_end = 0, prefix_bytes = #first_pref }
    else
      local idx, first_seg = 1, true
      while idx <= #chars do
        local pref = first_seg and first_pref or cont_pref
        local max_w = first_seg and max_w1 or max_w2
        local seg_bs, w, end_idx, last_space_idx = chars[idx].bs, 0, idx - 1, nil
        local scan = idx
        while scan <= #chars do
          local c = chars[scan]
          if w + c.w > max_w then
            break
          end
          w, end_idx = w + c.w, scan
          if c.ch == " " or c.ch == "\t" then
            last_space_idx = scan
          end
          scan = scan + 1
        end
        if scan <= #chars and last_space_idx and last_space_idx > idx then
          end_idx = last_space_idx
        elseif end_idx < idx then
          end_idx = idx
        end

        local seg_be = chars[end_idx].be
        local rel_l = #body_lines
        table.insert(body_lines, pref .. cl:sub(seg_bs + 1, seg_be))
        table.insert(rel_hl_ops, { line = rel_l, col = 0, end_col = #"│ ", hl = "PyoBoxBorder", priority = 200 })
        if not first_seg then
          table.insert(rel_hl_ops, { line = rel_l, col = #"│ ", end_col = #pref, hl = "PyoWrapMarker", priority = 200 })
        end
        local pbytes = #pref
        line_map[rel_l] = { src_row = row0, src_col_start = seg_bs, src_col_end = seg_be, prefix_bytes = pbytes }
        for _, cap in ipairs(per_row_hls[row0] or {}) do
          local ov_s, ov_e = math.max(seg_bs, cap.col), math.min(seg_be, cap.end_col)
          if ov_e > ov_s then
            table.insert(rel_hl_ops, {
              line = rel_l,
              col = pbytes + (ov_s - seg_bs),
              end_col = pbytes + (ov_e - seg_bs),
              hl = cap.hl,
              priority = 200,
            })
          end
        end
        idx, first_seg = end_idx + 1, false
      end
    end
  end
  return { lines = body_lines, hl_ops = rel_hl_ops, line_map = line_map }
end

--- Render a responsive boxed code block with wrapped lines & Treesitter highlighting.
function M.render_code_box(code_src, lang, header_left, header_right, status_hl, width, ctx)
  width = math.max(24, width or 80)
  emit_code_box_header(lang, header_left, header_right, status_hl, width, ctx)

  local src = (code_src or ""):gsub("\n$", "")
  local raw_lang = (lang or ""):match("^(%S+)") or ""
  local ts_lang = (raw_lang ~= "" and raw_lang ~= "text")
    and ((vim.treesitter.language.get_lang and vim.treesitter.language.get_lang(raw_lang)) or raw_lang)
    or ""

  local body_key = ts_lang .. "\0" .. tostring(width) .. "\0" .. src
  local cached = code_box_cache.get(body_key)
  if not cached then
    local code_lines = (src == "") and { "" } or vim.split(src, "\n", { plain = true })
    cached = wrap_code_body(code_lines, collect_ts_highlights(src, ts_lang, code_lines), width)
    code_box_cache.put(body_key, cached)
  end

  local base_line0 = #ctx.lines
  for _, bl in ipairs(cached.lines) do
    table.insert(ctx.lines, bl)
  end
  if ctx.code_line_map and type(ctx.src_body_start_line0) == "number" then
    for rel_l, m in pairs(cached.line_map or {}) do
      ctx.code_line_map[base_line0 + rel_l] = {
        src_line0 = ctx.src_body_start_line0 + m.src_row,
        src_col_start = m.src_col_start,
        src_col_end = m.src_col_end,
        prefix_bytes = m.prefix_bytes,
      }
    end
  end
  for _, op in ipairs(cached.hl_ops) do
    table.insert(ctx.hl_ops, {
      line = base_line0 + op.line,
      col = op.col,
      end_col = op.end_col,
      hl = op.hl,
      priority = op.priority,
    })
  end

  local bot = "╰" .. string.rep("─", math.max(2, width - 2)) .. "╯"
  local bot_idx = #ctx.lines + 1
  table.insert(ctx.lines, bot)
  table.insert(ctx.hl_ops, { line = bot_idx - 1, col = 0, end_col = #bot, hl = "PyoBoxBorder", priority = 200 })
end

-- ── Table parsing & responsive rendering ─────────────────────────────────────

local function split_table_row(line)
  local s = vim.trim(line)
  if s:sub(1, 1) == "|" then
    s = s:sub(2)
  end
  if s:sub(-1) == "|" then
    local bs = 0
    local k = #s - 1
    while k >= 1 and s:sub(k, k) == "\\" do
      bs = bs + 1
      k = k - 1
    end
    if (bs % 2) == 0 then
      s = s:sub(1, -2)
    end
  end
  local cells = {}
  local cur = {}
  local in_bt = nil
  local i = 1
  while i <= #s do
    local ch = s:sub(i, i)
    local bt = s:match("^(`+)", i)
    if bt then
      if not in_bt then
        in_bt = #bt
      elseif #bt == in_bt then
        in_bt = nil
      end
      table.insert(cur, bt)
      i = i + #bt
    elseif ch == "\\" and i < #s and s:sub(i + 1, i + 1) == "|" then
      table.insert(cur, "|")
      i = i + 2
    elseif ch == "|" and not in_bt then
      table.insert(cells, vim.trim(table.concat(cur)))
      cur = {}
      i = i + 1
    else
      table.insert(cur, ch)
      i = i + 1
    end
  end
  table.insert(cells, vim.trim(table.concat(cur)))
  return cells
end

local function parse_alignments(sep_line)
  local raw = split_table_row(sep_line)
  if #raw == 0 then
    return nil
  end
  local aligns = {}
  for _, cell in ipairs(raw) do
    local left = cell:sub(1, 1) == ":"
    local right = cell:sub(-1) == ":"
    local core = cell:gsub("^:", ""):gsub(":$", "")
    if not core:match("^%-+$") then
      return nil
    end
    if left and right then
      table.insert(aligns, "center")
    elseif right then
      table.insert(aligns, "right")
    else
      table.insert(aligns, "left")
    end
  end
  return aligns
end

local function pad_cell(text, target_w, align)
  local w = strw(text)
  local pad = math.max(0, target_w - w)
  if align == "right" then
    return string.rep(" ", pad) .. text
  elseif align == "center" then
    local l = math.floor(pad / 2)
    return string.rep(" ", l) .. text .. string.rep(" ", pad - l)
  end
  return text .. string.rep(" ", pad)
end

local function compute_col_widths(rows_raw, ncols, width, ref_defs)
  local parsed_rows, natural_w, col_w = {}, {}, {}
  for c = 1, ncols do
    natural_w[c] = 3
  end
  for r_idx, raw_cells in ipairs(rows_raw) do
    local prow = {}
    for c = 1, ncols do
      local p = M.parse_inline(raw_cells[c] or "", ref_defs)
      prow[c] = p
      natural_w[c] = math.max(natural_w[c], strw(p.text))
    end
    parsed_rows[r_idx] = prow
  end

  local budget, sum_w = math.max(ncols * 3, width - 1 - 3 * ncols), 0
  for c = 1, ncols do
    col_w[c] = natural_w[c]
    sum_w = sum_w + col_w[c]
  end
  while sum_w > budget do
    local widest = 1
    for c = 2, ncols do
      if col_w[c] > col_w[widest] then
        widest = c
      end
    end
    if col_w[widest] <= 3 then
      break
    end
    col_w[widest] = col_w[widest] - 1
    sum_w = sum_w - 1
  end
  return parsed_rows, col_w
end

local function emit_table_row(prow, r_idx, ncols, col_w, aligns, ctx)
  local cell_wrapped, max_sub = {}, 1
  local hdr_hl = (r_idx == 1) and "PyoMdTableHeader" or nil
  for c = 1, ncols do
    local tmp_ctx = { lines = {}, hl_ops = {}, link_lines = {}, link_spans = {}, min_w = 1 }
    wrap_styled(prow[c], col_w[c], "", "", nil, hdr_hl, tmp_ctx)
    cell_wrapped[c] = tmp_ctx
    max_sub = math.max(max_sub, #tmp_ctx.lines)
  end

  local bar_bytes = #"│"
  for sub = 1, max_sub do
    local line_idx = #ctx.lines + 1
    local parts, border_cols, text_starts, cur_bytes = { "│" }, { { 0, bar_bytes } }, {}, bar_bytes
    for c = 1, ncols do
      local sub_txt = cell_wrapped[c].lines[sub] or ""
      local padded = pad_cell(sub_txt, col_w[c], aligns[c])
      local pad_gap = math.max(0, col_w[c] - strw(sub_txt))
      local left_pad_bytes = (aligns[c] == "right") and pad_gap
        or ((aligns[c] == "center") and math.floor(pad_gap / 2) or 0)
      text_starts[c] = cur_bytes + 1 + left_pad_bytes
      table.insert(parts, " " .. padded .. " │")
      local bar_start = cur_bytes + 1 + #padded + 1
      cur_bytes = bar_start + bar_bytes
      table.insert(border_cols, { bar_start, cur_bytes })
    end

    table.insert(ctx.lines, table.concat(parts))
    for _, bspan in ipairs(border_cols) do
      table.insert(ctx.hl_ops, { line = line_idx - 1, col = bspan[1], end_col = bspan[2], hl = "PyoMdTableBorder", priority = 200 })
    end
    for c = 1, ncols do
      local tstart = text_starts[c]
      for _, op in ipairs(cell_wrapped[c].hl_ops) do
        if op.line == sub - 1 then
          table.insert(ctx.hl_ops, {
            line = line_idx - 1,
            col = tstart + op.col,
            end_col = tstart + op.end_col,
            hl = op.hl,
            priority = op.priority or 200,
          })
        end
      end
      for _, sp in ipairs(cell_wrapped[c].link_spans[sub] or {}) do
        if ctx.link_spans then
          ctx.link_spans[line_idx] = ctx.link_spans[line_idx] or {}
          table.insert(ctx.link_spans[line_idx], { col = tstart + sp.col, end_col = tstart + sp.end_col, url = sp.url })
        end
        if ctx.link_lines and not ctx.link_lines[line_idx] then
          ctx.link_lines[line_idx] = sp.url
        end
      end
    end
  end
end

local function render_table(rows_raw, aligns, width, ctx)
  local ncols = #aligns
  local parsed_rows, col_w = compute_col_widths(rows_raw, ncols, width, ctx.ref_defs)

  local function border_line(l, mid, r)
    local parts = {}
    for c = 1, ncols do
      parts[c] = string.rep("─", col_w[c] + 2)
    end
    local s = l .. table.concat(parts, mid) .. r
    local idx = #ctx.lines + 1
    table.insert(ctx.lines, s)
    table.insert(ctx.hl_ops, { line = idx - 1, col = 0, end_col = #s, hl = "PyoMdTableBorder", priority = 200 })
  end

  border_line("┌", "┬", "┐")
  for r_idx, prow in ipairs(parsed_rows) do
    emit_table_row(prow, r_idx, ncols, col_w, aligns, ctx)
    if r_idx == 1 then
      border_line("├", "┼", "┤")
    end
  end
  border_line("└", "┴", "┘")
end

-- ── Block image renderer for .md files ───────────────────────────────────────

local CONVERTIBLE_IMAGE_EXTS = {
  jpg = true, jpeg = true, webp = true, gif = true, bmp = true, tiff = true, tif = true,
}

local function parse_image_dest(raw_src)
  local s = vim.trim(tostring(raw_src or ""))
  if s:sub(1, 1) == "<" then
    local close_ang = s:find(">", 2, true)
    if close_ang then
      s = vim.trim(s:sub(2, close_ang - 1))
    end
  else
    local path_only = s:match("^(%S+)%s+[\"'(].*$")
    if path_only then
      s = path_only
    end
  end
  return s:gsub("[?#].*$", "")
end

local function render_image_block(alt, src, width, ctx)
  local clean_src = parse_image_dest(src)
  local resolved = util.resolve_rel_path(ctx.base_dir, clean_src)
  local b64 = nil
  local is_remote = resolved:match("^https?://") ~= nil
  if not is_remote and vim.fn.filereadable(resolved) ~= 1 then
    local decoded = util.url_decode(resolved)
    if vim.fn.filereadable(decoded) == 1 then
      resolved = decoded
    end
  end
  local ext = (resolved:match("%.([^./\\]+)$") or ""):lower()

  if not is_remote and vim.fn.filereadable(resolved) == 1 then
    local f = io.open(resolved, "rb")
    if f then
      local hdr = f:read(8)
      if hdr == "\137PNG\r\n\26\n" then
        b64 = vim.base64.encode(hdr .. (f:read("*a") or ""))
      end
      f:close()
    end

    if not b64 and CONVERTIBLE_IMAGE_EXTS[ext] and ctx.use_driver_images then
      local abs_img = vim.fn.fnamemodify(resolved, ":p")
      local st_fs = (uv and uv.fs_stat) and uv.fs_stat(abs_img) or nil
      local spec = {
        kind = "image",
        path = abs_img,
        mtime = st_fs and st_fs.mtime and st_fs.mtime.sec or 0,
        size = st_fs and st_fs.size or 0,
        max_cols = math.max(12, width - 2),
        max_rows = ctx.max_image_rows or 22,
      }
      if try_driver_block(spec, ctx, function(img) emit_placeholder_rows(ctx, img, "  ") end) then
        return
      end
    end
  end

  if b64 then
    local img = graphics.transmit_png(ctx.bufnr, b64, math.max(12, width - 2), ctx.max_image_rows or 22)
    if img.supported then
      emit_placeholder_rows(ctx, img, "  ")
      return
    else
      local dims = (img.width and img.height) and string.format(" (%dx%d)", img.width, img.height) or ""
      local label = fit_width(string.format("[image: %s%s]", (alt ~= "" and alt or src), dims), width - 2)
      local lidx = #ctx.lines + 1
      table.insert(ctx.lines, "  " .. label)
      table.insert(ctx.hl_ops, { line = lidx - 1, col = 2, end_col = 2 + #label, hl = "PyoStub", priority = 200 })
      return
    end
  end

  local label = fit_width(string.format("[image: %s → %s]", alt ~= "" and alt or "img", src), width - 2)
  local lidx = #ctx.lines + 1
  table.insert(ctx.lines, "  " .. label)
  table.insert(ctx.hl_ops, { line = lidx - 1, col = 2, end_col = 2 + #label, hl = "PyoStub", priority = 200 })
end

local function render_math_block(tex_body, width, ctx)
  local body = vim.trim(tex_body or "")
  if body == "" then
    return
  end

  ctx.math_counter = ctx.math_counter or { count = 0 }
  ctx.math_counter.count = ctx.math_counter.count + 1
  local math_idx = ctx.math_counter.count

  local tag = string.format("[%d] ", math_idx)
  local tag_pad = string.rep(" ", #tag)
  local scale = (ctx.latex_overrides and ctx.latex_overrides[math_idx]) or ctx.latex_default_scale or 1.0

  if ctx.use_driver_math then
    local spec = {
      kind = "math",
      tex = body,
      max_cols = math.max(12, width - #tag),
      scale = scale,
      base_factor = ctx.latex_base_factor,
      mathtext_fontset = ctx.mathtext_fontset,
      fg = ctx.math_fg,
      font_bold = ctx.font_bold,
      font_regular = ctx.font_regular,
    }
    if try_driver_block(spec, ctx, function(img)
      for r_idx, pl in ipairs(graphics.placeholder_lines(img)) do
        local lidx = #ctx.lines + 1
        local pref = (r_idx == 1) and tag or tag_pad
        local fl = pref .. pl
        table.insert(ctx.lines, fl)
        if r_idx == 1 then
          table.insert(ctx.hl_ops, { line = lidx - 1, col = 0, end_col = #tag, hl = "PyoCellNum", priority = 200 })
        end
        table.insert(ctx.hl_ops, { line = lidx - 1, col = #pref, end_col = #fl, hl = img.hl, priority = 200 })
      end
    end) then
      return
    end
  end

  local raw_parts = vim.split(body, "\n", { plain = true })
  local first = true
  for _, p in ipairs(raw_parts) do
    local trimmed = vim.trim(p)
    if trimmed ~= "" then
      local pref = first and (tag .. "∑ ") or (tag_pad .. "  ")
      local text = fit_width(trimmed, math.max(8, width - strw(pref)))
      local lidx = #ctx.lines + 1
      local full = pref .. text
      table.insert(ctx.lines, full)
      if first then
        table.insert(ctx.hl_ops, { line = lidx - 1, col = 0, end_col = #tag, hl = "PyoCellNum", priority = 200 })
        table.insert(ctx.hl_ops, { line = lidx - 1, col = #tag, end_col = #pref, hl = "PyoMdH2", priority = 200 })
      end
      table.insert(ctx.hl_ops, { line = lidx - 1, col = #pref, end_col = #full, hl = "PyoMdCode", priority = 200 })
      first = false
    end
  end
end

local function emit_text_heading(lvl, parsed, width, ctx)
  local hl = "PyoMdH" .. math.min(lvl, 4)
  wrap_styled(parsed, width, "", "", nil, hl, ctx)
  if lvl == 1 then
    local rule = string.rep("━", width)
    local ridx = #ctx.lines + 1
    table.insert(ctx.lines, rule)
    table.insert(ctx.hl_ops, { line = ridx - 1, col = 0, end_col = #rule, hl = "PyoMdH1Rule", priority = 200 })
  elseif lvl == 2 then
    local rule = string.rep("─", width)
    local ridx = #ctx.lines + 1
    table.insert(ctx.lines, rule)
    table.insert(ctx.hl_ops, { line = ridx - 1, col = 0, end_col = #rule, hl = "PyoMdH2Rule", priority = 200 })
  end
end

-- ── Main markdown block parser ───────────────────────────────────────────────

local function match_html_heading(line)
  local s = vim.trim(line or "")
  -- Strip optional wrapping <center>...</center>
  local inner_center = s:match("^<[Cc][Ee][Nn][Tt][Ee][Rr]%s*>(.*)</[Cc][Ee][Nn][Tt][Ee][Rr]>$")
  if inner_center then
    s = vim.trim(inner_center)
  end
  local lvl, body = s:match("^<[Hh]([1-6])[^>]*>(.-)</[Hh]%1>$")
  if lvl then
    return tonumber(lvl), html_inner_to_md(body)
  end
  return nil, nil
end

local function match_heading(line)
  local hashes, title = line:match("^(#+)%s+(.-)%s*#*%s*$")
  if hashes and #hashes <= 6 then
    return #hashes, title
  end
  return match_html_heading(line)
end

local function is_html_spacer_line(line)
  local s = vim.trim(line or ""):lower()
  if s == "<p>" or s == "</p>" or s == "<br>" or s == "<br/>" or s == "<br />"
    or s == "<center>" or s == "</center>" or s == "<div>" or s == "</div>" then
    return true
  end
  if s:match("^<p%s+[^>]*>$") or s:match("^<div%s+[^>]*>$") or s:match("^<center%s+[^>]*>$") then
    return true
  end
  return false
end

local function match_html_image(line)
  local s = vim.trim(line or "")
  local inner_p = s:match("^<[Pp][^>]*>(.*)</[Pp]>$") or s:match("^<[Cc][Ee][Nn][Tt][Ee][Rr][^>]*>(.*)</[Cc][Ee][Nn][Tt][Ee][Rr]>$")
  if inner_p then
    s = vim.trim(inner_p)
  end
  local attrs = s:match("^<[Ii][Mm][Gg]%s+([^>]*)/?>$")
  if not attrs then
    return nil, nil
  end
  local src = parse_html_attr(attrs, "src")
  if not src or src == "" then
    return nil, nil
  end
  local alt = parse_html_attr(attrs, "alt") or ""
  return alt, src
end

local function match_standalone_anchor(line)
  local s = vim.trim(line or "")
  local attrs = s:match("^<[Aa]([^>]*)>%s*</[Aa]>$")
  if not attrs then
    return nil
  end
  if parse_html_attr(attrs, "href") then
    return nil
  end
  return parse_html_attr(attrs, "id") or parse_html_attr(attrs, "name")
end

local function match_fence_open(line)
  if type(line) ~= "string" then
    return nil
  end
  return line:match("^%s*(```+)[^`]*$") or line:match("^%s*(~~~+)")
end

local function match_standalone_image(line)
  local s = vim.trim(line or "")
  if s:sub(1, 2) ~= "![" then
    return nil, nil
  end
  local close_b = find_matching_bracket(s, 2)
  if not close_b or s:sub(close_b + 1, close_b + 1) ~= "(" then
    return nil, nil
  end
  local url, close_p = parse_link_dest(s, close_b + 1)
  if not url or close_p ~= #s then
    return nil, nil
  end
  return s:sub(3, close_b - 1), url
end

local function is_fence_close(line, fence)
  return line:match("^%s*" .. string.rep(fence:sub(1, 1), #fence) .. "+%s*$") ~= nil
end

M._match_fence_open = match_fence_open
M._is_fence_close = is_fence_close

local function consume_fence(raw_lines, i, fence, out_lines)
  local n = #raw_lines
  i = i + 1
  while i <= n do
    local cur = raw_lines[i]
    if is_fence_close(cur, fence) then
      return i + 1
    end
    if out_lines then
      table.insert(out_lines, cur)
    end
    i = i + 1
  end
  return i
end

local function extract_ref_defs(raw_lines)
  local defs, ref_lines, i, n = {}, {}, 1, #(raw_lines or {})
  while i <= n do
    local line = raw_lines[i]
    local fence = match_fence_open(line)
    if fence then
      i = consume_fence(raw_lines, i, fence)
    else
      local id, rest = line:match("^%s*%[([^%]]+)%]:%s*(.+)$")
      if id and rest then
        local url = rest:match("^<([^%s>]+)>") or rest:match("^([^%s]+)")
        if url and url ~= "" then
          defs[vim.trim(id):lower()] = url
          ref_lines[i] = true
        end
      end
      i = i + 1
    end
  end
  return defs, ref_lines
end

local function find_unescaped_dollar(s, from_idx)
  local i, n = from_idx or 1, #s
  while i <= n do
    local p = s:find("$", i, true)
    if not p then
      return nil
    end
    local bs, k = 0, p - 1
    while k >= 1 and s:sub(k, k) == "\\" do
      bs = bs + 1
      k = k - 1
    end
    if bs % 2 == 0 then
      return p
    end
    i = p + 1
  end
  return nil
end

local function consume_single_dollar_math(lines, i)
  local line, n = lines[i], #lines
  if not line or line:match("^%s*%$%$") then
    return nil, i
  end
  local _, open_e = line:find("^%s*%$")
  if not open_e then
    return nil, i
  end
  local close1 = find_unescaped_dollar(line, open_e + 1)
  if close1 then
    if line:sub(close1, close1 + 1) == "$$" then
      return nil, i
    end
    local post = line:sub(close1 + 1)
    if post:match("^[%.,;:%?!%s]*$") and not find_unescaped_dollar(post, 1) then
      local inner = vim.trim(line:sub(open_e + 1, close1 - 1))
      if inner ~= "" then
        return inner, i + 1
      end
    end
    return nil, i
  end

  local mlines = {}
  local first_rest = line:sub(open_e + 1)
  if vim.trim(first_rest) ~= "" then
    table.insert(mlines, first_rest)
  end
  local j = i + 1
  while j <= n do
    local cur = lines[j]
    if cur:match("^%s*$") or match_fence_open(cur) then
      return nil, i
    end
    local ds = find_unescaped_dollar(cur, 1)
    if ds then
      if cur:sub(ds, ds + 1) == "$$" then
        return nil, i
      end
      local cpost = cur:sub(ds + 1)
      if cpost:match("^[%.,;:%?!%s]*$") and not find_unescaped_dollar(cpost, 1) then
        local pre = cur:sub(1, ds - 1)
        if vim.trim(pre) ~= "" then
          table.insert(mlines, pre)
        end
        local joined = vim.trim(table.concat(mlines, "\n"))
        if joined ~= "" then
          return joined, j + 1
        end
      end
      return nil, i
    end
    table.insert(mlines, cur)
    j = j + 1
  end
  return nil, i
end

local function match_standalone_math_env(line)
  local env = line and line:match("^%s*\\begin%{([A-Za-z0-9*]+)%}")
  return (env and M._LATEX_ENV_SET[env]) and env or nil
end

--- Consume a display math block (single/multi-line $$...$$, standalone \begin{...}, or $...$).
--- Returns (tex_body, next_i) or (nil, i) if lines[i] is not a math block start.
---@param lines string[]
---@param i integer
---@return string|nil, integer
local function consume_math_block(lines, i)
  local line, n = lines[i], #lines
  if not line then
    return nil, i
  end

  local _, lead_e = line:find("^%s*%$%$")
  if lead_e then
    local close_s, close_e = M._find_unescaped_dd(line, lead_e + 1)
    if close_s then
      local post = line:sub(close_e + 1)
      if post:match("^[%.,;:%?!%s]*$") and not M._find_unescaped_dd(post, 1) then
        return vim.trim(line:sub(lead_e + 1, close_s - 1)), i + 1
      end
      return nil, i
    end
    local mlines = {}
    local first_rest = line:sub(lead_e + 1)
    if vim.trim(first_rest) ~= "" then
      table.insert(mlines, first_rest)
    end
    local j = i + 1
    while j <= n do
      local cur = lines[j]
      local cs, ce = M._find_unescaped_dd(cur, 1)
      if cs then
        local cpost = cur:sub(ce + 1)
        if cpost:match("^[%.,;:%?!%s]*$") and not M._find_unescaped_dd(cpost, 1) then
          local pre = cur:sub(1, cs - 1)
          if vim.trim(pre) ~= "" then
            table.insert(mlines, pre)
          end
          j = j + 1
          break
        end
      end
      table.insert(mlines, cur)
      j = j + 1
    end
    return vim.trim(table.concat(mlines, "\n")), j
  end

  local env = match_standalone_math_env(line)
  if env then
    local mlines, depth, j = { line }, M._count_env_delta(line, env), i + 1
    while j <= n and depth > 0 do
      local cur = lines[j]
      table.insert(mlines, cur)
      depth = depth + M._count_env_delta(cur, env)
      j = j + 1
    end
    return vim.trim(table.concat(mlines, "\n")), j
  end

  return consume_single_dollar_math(lines, i)
end

local function split_inline_dd(line)
  if type(line) ~= "string" or line == "" then
    return nil
  end
  local n, i, open_s = #line, 1, nil
  while i <= n do
    local ch = line:sub(i, i)
    if ch == "\\" then
      i = i + 2
    elseif not open_s and ch == "`" then
      local ticks = line:match("^(`+)", i)
      local _, close_e = find_backtick_close(line, i + #ticks, #ticks)
      i = close_e and (close_e + 1) or (i + #ticks)
    elseif line:sub(i, i + 1) == "$$" then
      if not open_s then
        open_s, i = i, i + 2
      else
        local inner = vim.trim(line:sub(open_s + 2, i - 1))
        if inner ~= "" then
          return vim.trim(line:sub(1, open_s - 1)), inner, vim.trim(line:sub(i + 2))
        end
        open_s, i = nil, i + 2
      end
    else
      i = i + 1
    end
  end
  return nil
end

local function emit_prose_segment(seg_text, width, first_prefix, cont_prefix, prefix_hl, base_hl, ctx)
  local inline_ctx = (base_hl == "PyoMdQuote" and ctx and ctx.quote_fg)
    and vim.tbl_extend("force", ctx, { inline_fg = ctx.quote_fg })
    or ctx
  local parsed = M.parse_inline(seg_text, ctx.ref_defs, 0, inline_ctx)
  wrap_styled(parsed, width, first_prefix, cont_prefix, prefix_hl, base_hl, ctx)
end

local function emit_prose_with_inline_dd(raw_text, width, first_prefix, cont_prefix, prefix_hl, base_hl, ctx)
  local cur, is_first = raw_text, true
  while cur ~= "" do
    local pre, inner, post = split_inline_dd(cur)
    local pref = is_first and first_prefix or cont_prefix
    local phl = is_first and prefix_hl or (prefix_hl and "PyoBoxBorder" or nil)
    if not pre then
      emit_prose_segment(cur, width, pref, cont_prefix, phl, base_hl, ctx)
      break
    end
    if pre ~= "" then
      emit_prose_segment(pre, width, pref, cont_prefix, phl, base_hl, ctx)
    end
    render_math_block(inner, width, ctx)
    is_first, cur = false, post
  end
end

--- Count numbered LaTeX blocks ($$...$$, standalone \begin{...}, and $...$) in raw markdown lines.
---@param raw_lines string[]
---@return integer
function M.count_math_blocks(raw_lines)
  local count, i, n = 0, 1, #(raw_lines or {})
  while i <= n do
    local fence = match_fence_open(raw_lines[i])
    if fence then
      i = consume_fence(raw_lines, i, fence)
    else
      local mtex, next_i = consume_math_block(raw_lines, i)
      if mtex ~= nil then
        if mtex ~= "" then
          count = count + 1
        end
        i = next_i
      else
        local scan = raw_lines[i]
        while scan ~= "" do
          local pre, inner, post = split_inline_dd(scan)
          if not pre then
            break
          end
          if inner ~= "" then
            count = count + 1
          end
          scan = post
        end
        i = i + 1
      end
    end
  end
  return count
end

local function is_hr_line(line)
  if not line:match("^%s*[%-%*_][%-%*_][%-%*_]+%s*$") then
    return false
  end
  local s = line:gsub("%s+", "")
  return s:match("^%-+$") or s:match("^%*+$") or s:match("^_+$")
end

local function is_block_start(lines, i)
  local line = lines[i]
  if not line or line:match("^%s*$") or match_fence_open(line) then
    return true
  end
  if (select(1, consume_math_block(lines, i))) ~= nil or split_inline_dd(line) ~= nil then
    return true
  end
  if match_heading(line) or is_html_spacer_line(line) or match_standalone_anchor(line) ~= nil or is_hr_line(line) then
    return true
  end
  if line:match("^%s*>%s?") or line:match("^%s*[%-%*%+]%s+") or line:match("^%s*%d+[%.%)]%s+") then
    return true
  end
  if match_standalone_image(line) ~= nil or match_html_image(line) ~= nil then
    return true
  end
  return line:match("^%s*|.*|%s*$") ~= nil and lines[i + 1] ~= nil and parse_alignments(lines[i + 1]) ~= nil
end

--- Render markdown raw_lines into ctx.{lines, hl_ops, link_lines, link_spans, anchors}.
---@param raw_lines string[]
local function render_heading(lvl, title, width, ctx)
  local parsed = M.parse_inline(title or "", ctx.ref_defs)
  local heading_start_line = #ctx.lines + 1
  register_anchor(ctx, parsed.text or "", heading_start_line, false)
  local rendered_img = false
  if lvl <= 3 and ctx.use_driver_headings then
    local spec = {
      kind = "heading",
      level = lvl,
      text = parsed.text or "",
      max_cols = math.max(8, width),
      fg = ctx.heading_fg and ctx.heading_fg[lvl],
      accent = ctx.heading_accent and ctx.heading_accent[lvl],
      font_family = ctx.font_family,
      font_bold = ctx.font_bold,
      font_regular = ctx.font_regular,
    }
    rendered_img = try_driver_block(spec, ctx, function(img)
      emit_placeholder_rows(ctx, img, "")
      for _, aid in ipairs(parsed.inline_anchors or {}) do
        register_anchor(ctx, aid, heading_start_line, true)
      end
      if parsed.links and parsed.links[1] then
        for ln = heading_start_line, #ctx.lines do
          ctx.link_lines[ln] = ctx.link_lines[ln] or parsed.links[1].url
        end
      end
    end)
  end
  if not rendered_img then
    emit_text_heading(lvl, parsed, width, ctx)
  end
end

local function consume_list_or_para(raw_lines, ref_lines, i, n, width, ctx)
  local line = raw_lines[i]
  local indent, mark, rest = line:match("^(%s*)([%-%*%+])%s+(.*)$")
  local is_ordered = false
  if not indent then
    indent, mark, rest = line:match("^(%s*)(%d+[%.%)])%s+(.*)$")
    is_ordered = (indent ~= nil)
  end
  local first_pref, cont_pref, pref_hl, item_parts = "", "", nil, nil
  if indent then
    local depth = math.floor(#indent / 2)
    local pad = string.rep("  ", depth)
    if not is_ordered then
      local chk, body = rest:match("^%[([xX ])%]%s*(.*)$")
      if chk then
        local done = (chk == "x" or chk == "X")
        first_pref, pref_hl, rest = pad .. (done and "☑ " or "☐ "), done and "PyoMdTaskDone" or "PyoMdTaskTodo", body
      else
        first_pref, pref_hl = pad .. ((depth % 2 == 0) and "• " or "◦ "), "PyoMdH2"
      end
      cont_pref = pad .. "  "
    else
      first_pref, cont_pref, pref_hl = pad .. mark .. " ", pad .. string.rep(" ", #mark + 1), "PyoCellNum"
    end
    item_parts = { vim.trim(rest) }
  else
    item_parts = { vim.trim(line) }
  end
  i = i + 1
  while i <= n and not ref_lines[i] and not is_block_start(raw_lines, i) do
    table.insert(item_parts, vim.trim(raw_lines[i]))
    i = i + 1
  end
  emit_prose_with_inline_dd(table.concat(item_parts, " "), width, first_pref, cont_pref, pref_hl, nil, ctx)
  return i
end

local function append_code_box_spans(line_spans, box_map, header_src, footer_src, box_start, box_end)
  table.insert(line_spans, { src_start = header_src, src_end = header_src, prev_start = box_start, prev_end = box_start })
  local cur_s, first_p, last_p = nil, nil, nil
  for pl0 = box_start, box_end - 2 do
    local m = box_map and box_map[pl0]
    if m then
      local s = m.src_line0 + 1
      if s == cur_s then
        last_p = pl0 + 1
      else
        if cur_s then
          table.insert(line_spans, { src_start = cur_s, src_end = cur_s, prev_start = first_p, prev_end = last_p })
        end
        cur_s, first_p, last_p = s, pl0 + 1, pl0 + 1
      end
    end
  end
  if cur_s then
    table.insert(line_spans, { src_start = cur_s, src_end = cur_s, prev_start = first_p, prev_end = last_p })
  end
  if box_end > box_start then
    table.insert(line_spans, { src_start = footer_src, src_end = footer_src, prev_start = box_end, prev_end = box_end })
  end
end

---@param ctx table
function M.render(raw_lines, ctx)
  local clean_lines = {}
  for idx, l in ipairs(raw_lines or {}) do
    clean_lines[idx] = (type(l) == "string" and l or tostring(l or "")):gsub("[%z\r]", "")
  end
  raw_lines = clean_lines
  local width = ctx.width or 80
  local ref_defs, ref_lines = extract_ref_defs(raw_lines)
  ctx.ref_defs = vim.tbl_extend("force", ctx.ref_defs or {}, ref_defs)
  local i, n = 1, #raw_lines

  while i <= n do
    local src_start = i
    local prev_start = #ctx.lines + 1
    local line = raw_lines[i]
    local fence = (not ref_lines[i]) and match_fence_open(line) or nil
    local mtex, next_m_i
    if not ref_lines[i] and not fence then
      mtex, next_m_i = consume_math_block(raw_lines, i)
    end
    local anchor_id = match_standalone_anchor(line)
    local h_lvl, h_title = match_heading(line)
    local img_alt, img_src = match_standalone_image(line)
    if img_alt == nil then
      img_alt, img_src = match_html_image(line)
    end

    if ref_lines[i] then
      i = i + 1
    elseif anchor_id then
      register_anchor(ctx, anchor_id, #ctx.lines + 1, true)
      i = i + 1
    elseif is_html_spacer_line(line) or line:match("^%s*$") then
      if #ctx.lines > 0 and ctx.lines[#ctx.lines] ~= "" then
        table.insert(ctx.lines, "")
      end
      i = i + 1
    elseif fence then
      local info_str = vim.trim(line:gsub("^%s*" .. fence, "", 1))
      local lang = info_str:match("^(%S+)") or "text"
      local block = {}
      i = consume_fence(raw_lines, i, fence, block)
      local box_ctx = ctx
      local box_map = ctx.code_line_map or (ctx.line_spans and {} or nil)
      if box_map then
        box_ctx = vim.tbl_extend("force", ctx, { code_line_map = box_map, src_body_start_line0 = src_start })
      end
      M.render_code_box(table.concat(block, "\n"), lang, (info_str ~= "") and info_str or lang, nil, nil, width, box_ctx)
      if ctx.line_spans and #ctx.lines >= prev_start then
        append_code_box_spans(ctx.line_spans, box_map, src_start, math.max(src_start, i - 1), prev_start, #ctx.lines)
      end
    elseif mtex ~= nil then
      if mtex ~= "" then
        render_math_block(mtex, width, ctx)
      end
      i = next_m_i
    elseif h_lvl then
      render_heading(h_lvl, h_title, width, ctx)
      i = i + 1
    elseif is_hr_line(line) then
      local rule, ridx = string.rep("─", width), #ctx.lines + 1
      table.insert(ctx.lines, rule)
      table.insert(ctx.hl_ops, { line = ridx - 1, col = 0, end_col = #rule, hl = "PyoMdRule", priority = 200 })
      i = i + 1
    elseif img_alt ~= nil then
      render_image_block(img_alt or "", img_src or "", width, ctx)
      i = i + 1
    elseif line:match("^%s*|.*|%s*$") and raw_lines[i + 1] and parse_alignments(raw_lines[i + 1]) then
      local aligns, rows = parse_alignments(raw_lines[i + 1]), { split_table_row(line) }
      i = i + 2
      while i <= n and raw_lines[i]:match("^%s*|.*|%s*$") do
        table.insert(rows, split_table_row(raw_lines[i]))
        i = i + 1
      end
      render_table(rows, aligns, width, ctx)
    elseif line:match("^%s*>%s?") then
      local qparts = {}
      while i <= n and raw_lines[i]:match("^%s*>%s?") do
        table.insert(qparts, vim.trim(raw_lines[i]:gsub("^%s*>%s?", "", 1)))
        i = i + 1
      end
      local joined = table.concat(qparts, " ")
      if joined == "" then
        local idx = #ctx.lines + 1
        table.insert(ctx.lines, "▌ ")
        table.insert(ctx.hl_ops, { line = idx - 1, col = 0, end_col = #"▌ ", hl = "PyoMdQuote", priority = 200 })
      else
        emit_prose_with_inline_dd(joined, width, "▌ ", "▌ ", "PyoMdQuote", "PyoMdQuote", ctx)
      end
    elseif split_inline_dd(line) then
      emit_prose_with_inline_dd(line, width, "", "", nil, nil, ctx)
      i = i + 1
    else
      i = consume_list_or_para(raw_lines, ref_lines, i, n, width, ctx)
    end
    if ctx.line_spans and not fence and #ctx.lines >= prev_start then
      table.insert(ctx.line_spans, {
        src_start = src_start,
        src_end = math.max(src_start, i - 1),
        prev_start = prev_start,
        prev_end = #ctx.lines,
      })
    end
  end
end

local HTML_ENTITIES = {
  amp = "&",
  lt = "<",
  gt = ">",
  quot = '"',
  apos = "'",
  nbsp = " ",
  ndash = "–",
  mdash = "—",
}

local function decode_html_entities(s)
  return (tostring(s or ""):gsub("&(#?x?[A-Za-z0-9]+);", function(ent)
    local named = HTML_ENTITIES[ent:lower()]
    if named then
      return named
    end
    local num = ent:match("^#x([0-9a-fA-F]+)$")
    local cp = num and tonumber(num, 16) or tonumber(ent:match("^#(%d+)$"))
    if cp and cp >= 32 and cp <= 0x10FFFF and not (cp >= 0xD800 and cp <= 0xDFFF) then
      return vim.fn.nr2char(cp)
    end
    if cp == 9 or cp == 10 or cp == 13 then
      return " "
    end
    return ""
  end))
end

local function strip_html_tag_blocks(s, tag)
  local open_pat = "<" .. tag
  local close_pat = "</" .. tag .. ">"
  local out, pos, n = {}, 1, #s
  local low = s:lower()
  while pos <= n do
    local s0 = low:find(open_pat, pos, true)
    if not s0 then
      table.insert(out, s:sub(pos))
      break
    end
    local nxt = low:sub(s0 + #open_pat, s0 + #open_pat)
    if nxt ~= "" and not nxt:match("[%s>/]") then
      table.insert(out, s:sub(pos, s0 + #open_pat - 1))
      pos = s0 + #open_pat
    else
      table.insert(out, s:sub(pos, s0 - 1))
      local _, c1 = low:find(close_pat, s0 + #open_pat, true)
      if not c1 then
        break
      end
      pos = c1 + 1
    end
  end
  return table.concat(out)
end

local function strip_html_comments(s)
  local out, pos, n = {}, 1, #s
  while pos <= n do
    local s0 = s:find("<!--", pos, true)
    if not s0 then
      table.insert(out, s:sub(pos))
      break
    end
    table.insert(out, s:sub(pos, s0 - 1))
    local _, c1 = s:find("-->", s0 + 4, true)
    if not c1 then
      break
    end
    pos = c1 + 1
  end
  return table.concat(out)
end

local function find_html_tag_span(src, low, tag, start_pos)
  local pat = "<" .. tag
  local pos, n = start_pos, #low
  while pos <= n do
    local s0 = low:find(pat, pos, true)
    if not s0 then
      return nil
    end
    local nxt = low:sub(s0 + #pat, s0 + #pat)
    if nxt == ">" or nxt:match("%s") then
      local gt = low:find(">", s0 + #pat, true)
      if not gt then
        return nil
      end
      return s0, gt
    end
    pos = s0 + #pat
  end
  return nil
end

local function find_matching_close_tag(low, tag, content_start)
  local cpat = "</" .. tag
  local pos, n = content_start, #low
  while pos <= n do
    local c0 = low:find(cpat, pos, true)
    if not c0 then
      return nil
    end
    local gt = low:find(">", c0 + #cpat, true)
    if not gt then
      return nil
    end
    if vim.trim(low:sub(c0 + #cpat, gt - 1)) == "" then
      return c0, gt
    end
    pos = c0 + #cpat
  end
  return nil
end

local function extract_html_cells(row_html)
  local low = row_html:lower()
  local cells, pos, n = {}, 1, #low
  while pos <= n do
    local th_s, th_g = find_html_tag_span(row_html, low, "th", pos)
    local td_s, td_g = find_html_tag_span(row_html, low, "td", pos)
    local tag, s_open, g_open
    if th_s and (not td_s or th_s <= td_s) then
      tag, s_open, g_open = "th", th_s, th_g
    elseif td_s then
      tag, s_open, g_open = "td", td_s, td_g
    else
      break
    end
    local c0, c1 = find_matching_close_tag(low, tag, g_open + 1)
    local raw_inner = c0 and row_html:sub(g_open + 1, c0 - 1) or row_html:sub(g_open + 1)
    local txt = decode_html_entities(html_inner_to_md(raw_inner))
    txt = vim.trim((txt:gsub("[%z\r\n%s]+", " ")))
    table.insert(cells, txt)
    pos = c1 and (c1 + 1) or (n + 1)
  end
  return cells
end

local function parse_html_table(tbl_html)
  local low = tbl_html:lower()
  local caption = nil
  local cap_s, cap_g = find_html_tag_span(tbl_html, low, "caption", 1)
  if cap_s then
    local cc0 = find_matching_close_tag(low, "caption", cap_g + 1)
    if cc0 then
      caption = vim.trim((decode_html_entities(tbl_html:sub(cap_g + 1, cc0 - 1):gsub("<[^>]*>", " ")):gsub("[%z\r\n%s]+", " ")))
    end
  end

  local rows, max_cols, pos, n = {}, 0, 1, #low
  while pos <= n do
    local tr_s, tr_g = find_html_tag_span(tbl_html, low, "tr", pos)
    if not tr_s then
      break
    end
    local c0, c1 = find_matching_close_tag(low, "tr", tr_g + 1)
    local row_inner = c0 and tbl_html:sub(tr_g + 1, c0 - 1) or tbl_html:sub(tr_g + 1)
    local cells = extract_html_cells(row_inner)
    if #cells > 0 then
      max_cols = math.max(max_cols, #cells)
      table.insert(rows, cells)
    end
    pos = c1 and (c1 + 1) or (n + 1)
  end

  if #rows == 0 or max_cols == 0 then
    return caption, nil, nil
  end
  for _, r in ipairs(rows) do
    while #r < max_cols do
      table.insert(r, "")
    end
  end
  local aligns = {}
  for c = 1, max_cols do
    aligns[c] = "left"
  end
  return caption, rows, aligns
end

local function emit_html_fragment(raw_frag, width, ctx)
  local s = tostring(raw_frag or ""):gsub("[%z\r]", "")
  s = s:gsub("<[bB][rR]%s*/?>", "\n"):gsub("<[hH][rR]%s*/?>", "\n")
  s = s:gsub("<[lL][iI][^>]*>", "\n• ")
  s = s:gsub("</([pPdDlLhHbBtT][iIvrRlLhHbBoOuU1-6]*)%s*>", function(tag)
    local t = tag:lower()
    if t == "p" or t == "div" or t == "li" or t:match("^h[1-6]$") or t == "blockquote" or t == "tr" or t == "ul" or t == "ol" then
      return "\n"
    end
    return ""
  end)
  s = s:gsub("<[^>]*>", "")
  s = decode_html_entities(s)

  for _, raw_ln in ipairs(vim.split(s, "\n", { plain = true })) do
    local trimmed = vim.trim((raw_ln:gsub("[%z\r\n]+", " ")))
    if trimmed ~= "" then
      wrap_styled({ text = trimmed, spans = {}, links = {} }, math.max(8, width), "", "", nil, "PyoOutputText", ctx)
    end
  end
end

--- Render an HTML output fragment (tables and basic text/lists) into preview lines/highlights.
---@param raw_html string
---@param width integer
---@param ctx table { lines: string[], hl_ops: table[] }
function M.render_html(raw_html, width, ctx)
  local cleaned = tostring(raw_html or ""):gsub("[%z\r]", "")
  cleaned = strip_html_comments(cleaned)
  cleaned = strip_html_tag_blocks(cleaned, "style")
  cleaned = strip_html_tag_blocks(cleaned, "script")

  local low = cleaned:lower()
  local pos, n = 1, #cleaned
  while pos <= n do
    local t0, tg = find_html_tag_span(cleaned, low, "table", pos)
    if not t0 then
      emit_html_fragment(cleaned:sub(pos), width, ctx)
      break
    end
    if t0 > pos then
      emit_html_fragment(cleaned:sub(pos, t0 - 1), width, ctx)
    end
    local c0, c1 = find_matching_close_tag(low, "table", tg + 1)
    if not c0 then
      emit_html_fragment(cleaned:sub(t0), width, ctx)
      break
    end
    local caption, rows, aligns = parse_html_table(cleaned:sub(tg + 1, c0 - 1))
    if caption and caption ~= "" then
      local cap = fit_width(caption, width)
      local idx = #ctx.lines + 1
      table.insert(ctx.lines, cap)
      table.insert(ctx.hl_ops, { line = idx - 1, col = 0, end_col = #cap, hl = "PyoMdBold", priority = 200 })
    end
    if rows and aligns then
      render_table(rows, aligns, width, ctx)
    else
      emit_html_fragment(cleaned:sub(t0, c1), width, ctx)
    end
    pos = c1 + 1
  end
end

return M
