-- Responsive VS Code-style Markdown & code-box renderer for pyo.nvim.
-- Shared between standalone .md/.markdown files and .ipynb markdown/code cells.

local driver = require("pyo.driver")
local graphics = require("pyo.graphics")

local M = {}

local function strw(s)
  if type(s) ~= "string" or s == "" then
    return 0
  end
  return vim.fn.strdisplaywidth((s:gsub("%z", "")))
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

--- Convert inline LaTeX math into crisp Unicode (used as instant fallback & in tables).
---@param tex string
---@return string
function M.tex_to_unicode(tex)
  local s = vim.trim(tostring(tex or ""):gsub("%z", ""))
  if s == "" then
    return ""
  end

  s = s:gsub("[%z\r\n]+", " ")
  s = s:gsub("\\[lL]eft([^A-Za-z])", "%1"):gsub("\\[lL]eft$", "")
  s = s:gsub("\\[rR]ight([^A-Za-z])", "%1"):gsub("\\[rR]ight$", "")
  s = s:gsub("\\bigg?[lr]?([^A-Za-z])", "%1"):gsub("\\bigg?[lr]?$", "")
  s = s:gsub("\\Bigg?[lr]?([^A-Za-z])", "%1"):gsub("\\Bigg?[lr]?$", "")
  s = s:gsub("\\quad", " "):gsub("\\qquad", "  ")
  s = s:gsub("\\[,;:!]", " ")
  s = s:gsub("\\|", "‖")

  -- Transform structured commands with balanced brace groups
  local function transform(str)
    local out = {}
    local i = 1
    local n = #str
    while i <= n do
      local ch = str:sub(i, i)
      if ch == "\\" and i < n then
        local cmd = str:match("^\\([A-Za-z]+)", i)
        if cmd then
          local after = i + 1 + #cmd
          if cmd == "frac" or cmd == "dfrac" or cmd == "tfrac" then
            while after <= n and str:sub(after, after):match("%s") do after = after + 1 end
            local num, p1 = extract_brace_group(str, after)
            while p1 <= n and str:sub(p1, p1):match("%s") do p1 = p1 + 1 end
            local den, p2 = extract_brace_group(str, p1)
            if num and den then
              local nt = transform(vim.trim(num))
              local dt = transform(vim.trim(den))
              local wrap_n = nt:find("[%s%+%-%*]") and ("(" .. nt .. ")") or nt
              local wrap_d = dt:find("[%s%+%-%*]") and ("(" .. dt .. ")") or dt
              table.insert(out, wrap_n .. "/" .. wrap_d)
              i = p2
            else
              table.insert(out, "/")
              i = after
            end
          elseif cmd == "sqrt" then
            while after <= n and str:sub(after, after):match("%s") do after = after + 1 end
            local root_idx = nil
            if str:sub(after, after) == "[" then
              local close_br = str:find("]", after + 1, true)
              if close_br then
                root_idx = transform(vim.trim(str:sub(after + 1, close_br - 1)))
                after = close_br + 1
                while after <= n and str:sub(after, after):match("%s") do after = after + 1 end
              end
            end
            local arg, p1 = extract_brace_group(str, after)
            if arg then
              local inner = transform(vim.trim(arg))
              local prefix = root_idx and (map_script(root_idx, TEX_SUPER, "^") .. "√") or "√"
              local char_cnt = vim.fn.strchars(inner)
              table.insert(out, (char_cnt <= 1 and (prefix .. inner) or (prefix .. "(" .. inner .. ")")))
              i = p1
            else
              table.insert(out, "√")
              i = after
            end
          elseif cmd == "mathbb" then
            while after <= n and str:sub(after, after):match("%s") do after = after + 1 end
            local arg, p1 = extract_brace_group(str, after)
            if arg then
              local mapped = TEX_BLACKBOARD[vim.trim(arg)]
              table.insert(out, mapped or transform(arg))
              i = p1
            else
              i = after
            end
          elseif cmd == "text" or cmd == "mathrm" or cmd == "mathbf" or cmd == "mathit"
            or cmd == "mathcal" or cmd == "boldsymbol" or cmd == "operatorname" then
            while after <= n and str:sub(after, after):match("%s") do after = after + 1 end
            local arg, p1 = extract_brace_group(str, after)
            if arg then
              table.insert(out, transform(arg))
              i = p1
            else
              i = after
            end
          elseif cmd == "hat" or cmd == "bar" or cmd == "overline" or cmd == "tilde" or cmd == "vec" then
            local comb = (cmd == "hat" and "\204\130")
              or ((cmd == "bar" or cmd == "overline") and "\204\132")
              or (cmd == "tilde" and "\204\131")
              or "\226\131\151"
            while after <= n and str:sub(after, after):match("%s") do after = after + 1 end
            local arg, p1 = extract_brace_group(str, after)
            if arg then
              local inner = vim.trim(transform(arg))
              if vim.fn.strchars(inner) == 1 then
                table.insert(out, inner .. comb)
              else
                table.insert(out, inner)
              end
              i = p1
            else
              i = after
            end
          elseif TEX_SYMBOLS[cmd] then
            table.insert(out, TEX_SYMBOLS[cmd])
            i = after
          else
            table.insert(out, cmd)
            i = after
          end
        else
          local esc = str:sub(i + 1, i + 1)
          table.insert(out, TEX_SYMBOLS[esc] or esc)
          i = i + 2
        end
      elseif ch == "^" or ch == "_" then
        local map_tbl = (ch == "^") and TEX_SUPER or TEX_SUB
        local fallback_pref = ch
        local j = i + 1
        while j <= n and str:sub(j, j):match("%s") do j = j + 1 end
        if j <= n and str:sub(j, j) == "{" then
          local arg, p1 = extract_brace_group(str, j)
          if arg then
            table.insert(out, map_script(transform(arg), map_tbl, fallback_pref))
            i = p1
          else
            table.insert(out, ch)
            i = i + 1
          end
        elseif j <= n then
          if str:sub(j, j) == "\\" then
            local sym_cmd = str:match("^\\([A-Za-z]+)", j)
            if sym_cmd then
              local sym_val = transform("\\" .. sym_cmd)
              table.insert(out, map_script(sym_val, map_tbl, fallback_pref))
              i = j + 1 + #sym_cmd
            else
              local esc_c = str:sub(j + 1, j + 1)
              table.insert(out, map_script(esc_c, map_tbl, fallback_pref))
              i = j + 2
            end
          else
            local ch1 = vim.fn.strcharpart(str:sub(j), 0, 1)
            if ch1 == "" then ch1 = str:sub(j, j) end
            table.insert(out, map_script(ch1, map_tbl, fallback_pref))
            i = j + #ch1
          end
        else
          table.insert(out, ch)
          i = i + 1
        end
      elseif ch == "{" or ch == "}" then
        i = i + 1
      else
        table.insert(out, ch)
        i = i + 1
      end
    end
    return table.concat(out)
  end

  local res = transform(s)
  res = res:gsub("%s+", " ")
  return vim.trim(res)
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
  if after_ch == "$" or after_ch:match("%d") then
    return nil
  end

  -- Currency prose guard: "$5 and ..." without any TeX/math operator
  if inner:match("^%s*%d+[,%.%d]*%s+") and not inner:match("[\\^_=+%*/<>|{}]") then
    return nil
  end

  return inner, close_i
end

--- Parse inline markdown spans and strip raw delimiters.
---@param text string
---@param ref_defs? table
---@param depth? integer
---@param inline_ctx? table
---@return table { text = string, spans = table[], links = table[], inline_anchors = string[], atomic_spans = table[] }
function M.parse_inline(text, ref_defs, depth, inline_ctx)
  depth = depth or 0
  local out = {}
  local out_len = 0
  local spans = {}
  local links = {}
  local inline_anchors = {}
  local atomic_spans = {}

  local function append_str(s, hl, prio)
    if s == "" then
      return
    end
    local start_b = out_len
    table.insert(out, s)
    out_len = out_len + #s
    if hl then
      table.insert(spans, { col = start_b, end_col = out_len, hl = hl, priority = prio or 210 })
    end
  end

  local function append_nested(raw_inner, base_hl, base_prio, child_ctx)
    local start_b = out_len
    local child = (depth < 2)
      and M.parse_inline(raw_inner, ref_defs, depth + 1, child_ctx)
      or { text = raw_inner, spans = {}, links = {}, inline_anchors = {}, atomic_spans = {} }
    local ctxt = child.text or ""
    if ctxt == "" then
      return start_b
    end
    table.insert(out, ctxt)
    out_len = out_len + #ctxt
    if base_hl then
      table.insert(spans, { col = start_b, end_col = out_len, hl = base_hl, priority = base_prio or 210 })
    end
    for _, sp in ipairs(child.spans or {}) do
      local hl = sp.hl
      local prio = sp.priority or 212
      if base_hl == "PyoMdLink" and hl == "PyoMdBold" then
        hl = "PyoMdLinkBold"
        prio = 212
      elseif base_hl == "PyoMdBold" and hl == "PyoMdItalic" then
        hl = "PyoMdBoldItalic"
        prio = 212
      elseif base_hl == "PyoMdBoldItalic" and hl == "PyoMdLink" then
        hl = "PyoMdLinkBold"
        prio = 212
      end
      table.insert(spans, {
        col = start_b + sp.col,
        end_col = start_b + sp.end_col,
        hl = hl,
        priority = prio,
      })
    end
    for _, lk in ipairs(child.links or {}) do
      table.insert(links, {
        label = lk.label,
        url = lk.url,
        col = start_b + lk.col,
        end_col = start_b + lk.end_col,
      })
    end
    for _, aid in ipairs(child.inline_anchors or {}) do
      table.insert(inline_anchors, aid)
    end
    for _, asp in ipairs(child.atomic_spans or {}) do
      table.insert(atomic_spans, {
        bs = start_b + asp.bs,
        be = start_b + asp.be,
        w = asp.w,
      })
    end
    return start_b
  end

  local function append_link_parsed(raw_label, url)
    local start_b = append_nested(raw_label, "PyoMdLink", 205, nil)
    if out_len > start_b then
      table.insert(links, { label = out[#out], url = url, col = start_b, end_col = out_len })
    end
  end

  local i = 1
  local n = #text
  while i <= n do
    local ch = text:sub(i, i)

    -- Backslash escape
    if ch == "\\" and i < n then
      local nxt = text:sub(i + 1, i + 1)
      if nxt:match("[\\`*_{}%[%]%(%)#+.!|~<>%$-]") then
        append_str(nxt, nil)
        i = i + 2
      else
        append_str(ch, nil)
        i = i + 1
      end
    -- Inline LaTeX math $...$
    elseif ch == "$" then
      local inner, close_i = match_inline_dollar(text, i)
      if inner and close_i then
        local norm_tex = vim.trim(inner)
        local placed_img = false
        if inline_ctx and inline_ctx.use_driver_inline_math and norm_tex ~= "" then
          local spec = {
            kind = "inline_math",
            tex = norm_tex,
            max_cols = math.max(8, math.min(64, (inline_ctx.width or 80) - 4)),
            scale = inline_ctx.latex_default_scale or 1.0,
            base_factor = inline_ctx.latex_base_factor,
            mathtext_fontset = inline_ctx.mathtext_fontset,
            fg = inline_ctx.math_fg,
          }
          spec.key = driver.make_key(spec, inline_ctx.cell_w, inline_ctx.cell_h)
          local cached = driver.get_cached(spec.key)
          if cached and cached.ok and cached.png_b64 then
            local img = graphics.transmit_png_exact(inline_ctx.bufnr, cached.png_b64, cached.cols, cached.rows, spec.key)
            if img.supported then
              local plines = graphics.placeholder_lines(img)
              local pl = plines[1] or ""
              if pl ~= "" then
                local start_b = out_len
                table.insert(out, pl)
                out_len = out_len + #pl
                table.insert(spans, { col = start_b, end_col = out_len, hl = img.hl, priority = 220 })
                table.insert(atomic_spans, { bs = start_b, be = out_len, w = cached.cols })
                placed_img = true
              end
            end
          elseif cached == nil and inline_ctx.pending_driver_blocks then
            spec.line = (inline_ctx.base_line_offset or 0) + (inline_ctx.lines and #inline_ctx.lines or 0) + 1
            table.insert(inline_ctx.pending_driver_blocks, spec)
          end
        end
        if not placed_img then
          local uni = M.tex_to_unicode(norm_tex)
          append_str(uni ~= "" and uni or norm_tex, "PyoMdMath", 212)
        end
        i = close_i + 1
      else
        append_str("$", nil)
        i = i + 1
      end
    -- Inline `code` (exact backtick run length)
    elseif ch == "`" then
      local ticks = text:match("^(`+)", i)
      local pos_bt = i + #ticks
      local close_s, close_e = nil, nil
      while pos_bt <= n do
        local cs, ce = text:find("`+", pos_bt)
        if not cs then
          break
        end
        if (ce - cs + 1) == #ticks then
          close_s, close_e = cs, ce
          break
        end
        pos_bt = ce + 1
      end
      if close_s then
        local inner = text:sub(i + #ticks, close_s - 1)
        append_str(inner, "PyoMdCode", 214)
        i = close_e + 1
      else
        append_str(ticks, nil)
        i = i + #ticks
      end
    -- Autolinks or HTML <a ...>...</a>
    elseif ch == "<" then
      local auto_url = text:match("^<(https?://[^%s<>]+)>", i)
        or text:match("^<(ftp://[^%s<>]+)>", i)
        or text:match("^<(mailto:[^%s<>]+)>", i)
      if auto_url then
        local start_b = out_len
        append_str(auto_url, "PyoMdLink", 205)
        table.insert(links, { label = auto_url, url = auto_url, col = start_b, end_col = out_len })
        i = i + #auto_url + 2
      elseif text:sub(i):match("^<[Aa][%s>]") then
        local open_end = text:find(">", i + 2, true)
        local close_s, close_e = text:lower():find("</a>", (open_end or i) + 1, true)
        if open_end and close_s then
          local attrs = text:sub(i + 2, open_end - 1)
          local inner = text:sub(open_end + 1, close_s - 1)
          local aid = parse_html_attr(attrs, "id") or parse_html_attr(attrs, "name")
          if aid and aid ~= "" then
            table.insert(inline_anchors, aid)
          end
          local href = parse_html_attr(attrs, "href")
          local clean_inner = html_inner_to_md(inner)
          if href and href ~= "" then
            append_link_parsed(clean_inner ~= "" and clean_inner or href, vim.trim(href))
          elseif clean_inner ~= "" then
            append_nested(clean_inner, nil, 210, inline_ctx)
          end
          i = close_e + 1
        else
          append_str(ch, nil)
          i = i + 1
        end
      else
        append_str(ch, nil)
        i = i + 1
      end
    -- Markdown link [label](url), [label][ref], or [ref]
    elseif ch == "[" then
      local close_b = find_matching_bracket(text, i)
      local handled = false
      if close_b then
        local raw_label = text:sub(i + 1, close_b - 1)
        if text:sub(close_b + 1, close_b + 1) == "(" then
          local url, close_p = parse_link_dest(text, close_b + 1)
          if url and close_p then
            append_link_parsed(raw_label, url)
            i = close_p + 1
            handled = true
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
              append_link_parsed(raw_label, url)
              i = ref_close + 1
              handled = true
            end
          end
        elseif ref_defs then
          local url = ref_defs[vim.trim(raw_label):lower()]
          if url then
            append_link_parsed(raw_label, url)
            i = close_b + 1
            handled = true
          end
        end
      end
      if not handled then
        append_str(ch, nil)
        i = i + 1
      end
    -- ***bold italic***
    elseif text:sub(i, i + 2) == "***" then
      local close_s = text:find("***", i + 3, true)
      if close_s and close_s > i + 3 then
        append_nested(text:sub(i + 3, close_s - 1), "PyoMdBoldItalic", 208, inline_ctx)
        i = close_s + 3
      else
        append_str("***", nil)
        i = i + 3
      end
    -- **bold** or __bold__
    elseif text:sub(i, i + 1) == "**" or text:sub(i, i + 1) == "__" then
      local mark = text:sub(i, i + 1)
      local prev_ok = (mark == "**") or (i == 1) or not text:sub(i - 1, i - 1):match("[%w_]")
      local close_s = nil
      if prev_ok then
        local sp = i + 2
        while sp <= n do
          local cs = text:find(mark, sp, true)
          if not cs then
            break
          end
          local after = (cs + 1 < n) and text:sub(cs + 2, cs + 2) or ""
          local end_ok = (mark == "**") or (after == "" or not after:match("[%w_]"))
          if end_ok and cs > i + 2 then
            close_s = cs
            break
          end
          sp = cs + 1
        end
      end
      if close_s then
        append_nested(text:sub(i + 2, close_s - 1), "PyoMdBold", 208, inline_ctx)
        i = close_s + 2
      else
        append_str(mark, nil)
        i = i + 2
      end
    -- ~~strikethrough~~
    elseif text:sub(i, i + 1) == "~~" then
      local close_s = text:find("~~", i + 2, true)
      if close_s and close_s > i + 2 then
        append_nested(text:sub(i + 2, close_s - 1), "PyoMdStrike", 208, inline_ctx)
        i = close_s + 2
      else
        append_str("~~", nil)
        i = i + 2
      end
    -- *italic* or _italic_
    elseif ch == "*" or ch == "_" then
      local prev_ok = (ch == "*") or (i == 1) or text:sub(i - 1, i - 1):match("[%s%p]") ~= nil
      local nxt = (i < n) and text:sub(i + 1, i + 1) or ""
      if prev_ok and nxt ~= "" and not nxt:match("%s") then
        local close_s = text:find(ch, i + 1, true)
        while close_s do
          local after = (close_s < n) and text:sub(close_s + 1, close_s + 1) or ""
          local before = text:sub(close_s - 1, close_s - 1)
          local end_ok = (ch == "*") or (after == "" or after:match("[%s%p]") ~= nil)
          if not before:match("%s") and end_ok and close_s > i + 1 then
            break
          end
          close_s = text:find(ch, close_s + 1, true)
        end
        if close_s then
          append_nested(text:sub(i + 1, close_s - 1), "PyoMdItalic", 208, inline_ctx)
          i = close_s + 1
        else
          append_str(ch, nil)
          i = i + 1
        end
      else
        append_str(ch, nil)
        i = i + 1
      end
    else
      -- Batch plain runs up to next special marker
      local next_special = text:find("[\\`%[%*_~<%$]", i + 1)
      local chunk = next_special and text:sub(i, next_special - 1) or text:sub(i)
      append_str(chunk, nil)
      i = i + #chunk
    end
  end

  return {
    text = table.concat(out),
    spans = spans,
    links = links,
    inline_anchors = inline_anchors,
    atomic_spans = atomic_spans,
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
---@param base_hl string|nil
---@param ctx table
local function wrap_styled(parsed, width, first_prefix, cont_prefix, prefix_hl, base_hl, ctx)
  local txt = parsed.text or ""
  local tokens = tokenize_runs(txt)
  local segs = {} -- each seg: { prefix, prefix_hl, pieces = { { bs, be, text } } }
  local min_w = (ctx and ctx.min_w) or 8

  local function new_seg(is_first)
    return {
      prefix = is_first and first_prefix or cont_prefix,
      prefix_hl = is_first and prefix_hl or (prefix_hl and "PyoBoxBorder" or nil),
      max_w = math.max(min_w, width - strw(is_first and first_prefix or cont_prefix)),
      cur_w = 0,
      pieces = {},
    }
  end

  local cur = new_seg(true)

  local function flush_seg()
    -- Trim trailing whitespace piece
    while #cur.pieces > 0 and cur.pieces[#cur.pieces].is_ws do
      table.remove(cur.pieces)
    end
    table.insert(segs, cur)
    cur = new_seg(false)
  end

  local function split_hard_units(tok)
    local atomics = parsed.atomic_spans
    if not atomics or #atomics == 0 then
      return utf8_chars(tok.text)
    end
    local units = {}
    local pos = tok.bs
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
        local e_off = next_atom - tok.bs
        for _, c in ipairs(utf8_chars(tok.text:sub(s_off + 1, e_off))) do
          table.insert(units, {
            bs = s_off + c.bs,
            be = s_off + c.be,
            ch = c.ch,
            w = c.w,
          })
        end
        pos = next_atom
      end
    end
    return units
  end

  local function push_hard_word(tok)
    local chars = split_hard_units(tok)
    local idx = 1
    while idx <= #chars do
      if cur.cur_w >= cur.max_w and #cur.pieces > 0 then
        flush_seg()
      end
      local piece_chars = {}
      local piece_bs = tok.bs + chars[idx].bs
      local piece_be = piece_bs
      local pw = 0
      while idx <= #chars do
        local c = chars[idx]
        if #piece_chars > 0 and (cur.cur_w + pw + c.w > cur.max_w) then
          break
        end
        table.insert(piece_chars, c.ch)
        piece_be = tok.bs + c.be
        pw = pw + c.w
        idx = idx + 1
        if cur.cur_w + pw >= cur.max_w then
          break
        end
      end
      table.insert(cur.pieces, {
        text = table.concat(piece_chars),
        bs = piece_bs,
        be = piece_be,
        is_ws = false,
      })
      cur.cur_w = cur.cur_w + pw
      if idx <= #chars then
        flush_seg()
      end
    end
  end

  for _, tok in ipairs(tokens) do
    if tok.is_ws then
      if #cur.pieces > 0 then
        if cur.cur_w + tok.w <= cur.max_w then
          table.insert(cur.pieces, tok)
          cur.cur_w = cur.cur_w + tok.w
        else
          flush_seg()
        end
      end
    else
      if cur.cur_w + tok.w <= cur.max_w then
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
        push_hard_word(tok)
      end
    end
  end

  if #cur.pieces > 0 or #segs == 0 then
    flush_seg()
  end

  for seg_idx, seg in ipairs(segs) do
    local line_idx = #ctx.lines + 1
    local body_parts = {}
    for _, p in ipairs(seg.pieces) do
      table.insert(body_parts, p.text)
    end
    local body = table.concat(body_parts)
    local full = seg.prefix .. body
    table.insert(ctx.lines, full)

    local p_bytes = #seg.prefix
    if seg.prefix_hl and p_bytes > 0 then
      table.insert(ctx.hl_ops, {
        line = line_idx - 1,
        col = 0,
        end_col = p_bytes,
        hl = seg.prefix_hl,
        priority = 200,
      })
    end
    if base_hl and #body > 0 then
      table.insert(ctx.hl_ops, {
        line = line_idx - 1,
        col = p_bytes,
        end_col = p_bytes + #body,
        hl = base_hl,
        priority = 180,
      })
    end

    if #seg.pieces > 0 then
      local seg_bs = seg.pieces[1].bs
      local seg_be = seg.pieces[#seg.pieces].be
      for _, sp in ipairs(parsed.spans or {}) do
        local ov_s = math.max(seg_bs, sp.col)
        local ov_e = math.min(seg_be, sp.end_col)
        if ov_e > ov_s then
          table.insert(ctx.hl_ops, {
            line = line_idx - 1,
            col = p_bytes + (ov_s - seg_bs),
            end_col = p_bytes + (ov_e - seg_bs),
            hl = sp.hl,
            priority = sp.priority or 210,
          })
        end
      end
      if ctx.link_spans then
        for _, lk in ipairs(parsed.links or {}) do
          local ov_s = math.max(seg_bs, lk.col)
          local ov_e = math.min(seg_be, lk.end_col)
          if ov_e > ov_s then
            ctx.link_spans[line_idx] = ctx.link_spans[line_idx] or {}
            table.insert(ctx.link_spans[line_idx], {
              col = p_bytes + (ov_s - seg_bs),
              end_col = p_bytes + (ov_e - seg_bs),
              url = lk.url,
            })
            if ctx.link_lines and not ctx.link_lines[line_idx] then
              ctx.link_lines[line_idx] = lk.url
            end
          end
        end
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

local code_box_cache = {}
local code_box_cache_order = {}
local MAX_CODE_BOX_CACHE = 256

function M.clear_caches()
  code_box_cache = {}
  code_box_cache_order = {}
end

local function put_code_box_cache(key, val)
  if code_box_cache[key] == nil then
    table.insert(code_box_cache_order, key)
  end
  code_box_cache[key] = val
  while #code_box_cache_order > MAX_CODE_BOX_CACHE do
    local oldest = table.remove(code_box_cache_order, 1)
    code_box_cache[oldest] = nil
  end
end

--- Render a responsive boxed code block with wrapped lines & Treesitter highlighting.
function M.render_code_box(code_src, lang, header_left, header_right, status_hl, width, ctx)
  width = math.max(24, width or 80)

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

  -- Highlight [N] vs language label if present in hdr_left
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

  local src = code_src or ""
  if src:sub(-1) == "\n" then
    src = src:sub(1, -2)
  end

  local raw_lang = (lang or ""):match("^(%S+)") or ""
  local ts_lang = (raw_lang ~= "" and raw_lang ~= "text")
    and ((vim.treesitter.language.get_lang and vim.treesitter.language.get_lang(raw_lang)) or raw_lang)
    or ""

  local body_key = ts_lang .. "\0" .. tostring(width) .. "\0" .. src
  local cached = code_box_cache[body_key]
  if not cached then
    local code_lines = (src == "") and { "" } or vim.split(src, "\n", { plain = true })

    -- Collect Treesitter highlight spans per source row (0-indexed)
    local per_row_hls = {}
    if src ~= "" and ts_lang:match("^[A-Za-z0-9_+%-]+$") ~= nil then
      local ok_p, parser = pcall(vim.treesitter.get_string_parser, src, ts_lang)
      local ok_q, query = pcall(vim.treesitter.query.get, ts_lang, "highlights")
      if ok_p and parser and ok_q and query then
        local ok_parse, trees = pcall(parser.parse, parser)
        if ok_parse and trees and trees[1] then
          local root = trees[1]:root()
          pcall(function()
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
          end)
        end
      end
    end

    local body_lines = {}
    local rel_hl_ops = {}
    local first_pref = "│ "
    local cont_pref = "│ ↪ "
    local max_w1 = math.max(8, width - strw(first_pref))
    local max_w2 = math.max(8, width - strw(cont_pref))

    for row1, cl in ipairs(code_lines) do
      local row0 = row1 - 1
      local chars = utf8_chars(cl)
      if #chars == 0 then
        local rel_l = #body_lines
        table.insert(body_lines, first_pref)
        table.insert(rel_hl_ops, { line = rel_l, col = 0, end_col = #first_pref, hl = "PyoBoxBorder", priority = 200 })
      else
        local idx = 1
        local first_seg = true
        while idx <= #chars do
          local pref = first_seg and first_pref or cont_pref
          local max_w = first_seg and max_w1 or max_w2
          local seg_bs = chars[idx].bs
          local w = 0
          local end_idx = idx - 1
          local last_space_idx = nil

          local scan = idx
          while scan <= #chars do
            local c = chars[scan]
            if w + c.w > max_w then
              break
            end
            w = w + c.w
            end_idx = scan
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
          local slice = cl:sub(seg_bs + 1, seg_be)
          local rel_l = #body_lines
          table.insert(body_lines, pref .. slice)
          table.insert(rel_hl_ops, { line = rel_l, col = 0, end_col = #"│ ", hl = "PyoBoxBorder", priority = 200 })
          if not first_seg then
            table.insert(rel_hl_ops, { line = rel_l, col = #"│ ", end_col = #pref, hl = "PyoWrapMarker", priority = 200 })
          end

          local pbytes = #pref
          for _, cap in ipairs(per_row_hls[row0] or {}) do
            local ov_s = math.max(seg_bs, cap.col)
            local ov_e = math.min(seg_be, cap.end_col)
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

          idx = end_idx + 1
          first_seg = false
        end
      end
    end

    cached = { lines = body_lines, hl_ops = rel_hl_ops }
    put_code_box_cache(body_key, cached)
  end

  local base_line0 = #ctx.lines
  for _, bl in ipairs(cached.lines) do
    table.insert(ctx.lines, bl)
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

local function render_table(rows_raw, aligns, width, ctx)
  local ncols = #aligns
  local parsed_rows = {}
  local natural_w = {}
  for c = 1, ncols do
    natural_w[c] = 3
  end

  for r_idx, raw_cells in ipairs(rows_raw) do
    local prow = {}
    for c = 1, ncols do
      local p = M.parse_inline(raw_cells[c] or "", ctx.ref_defs)
      prow[c] = p
      natural_w[c] = math.max(natural_w[c], strw(p.text))
    end
    parsed_rows[r_idx] = prow
  end

  -- Budget inside borders: total = 1 + sum(col_w) + 3 * ncols
  local budget = math.max(ncols * 3, width - 1 - 3 * ncols)
  local col_w = {}
  local sum_w = 0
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
    local cell_wrapped = {}
    local max_sub = 1
    for c = 1, ncols do
      local tmp_ctx = { lines = {}, hl_ops = {}, link_lines = {}, link_spans = {}, min_w = 1 }
      wrap_styled(prow[c], col_w[c], "", "", nil, (r_idx == 1) and "PyoMdTableHeader" or nil, tmp_ctx)
      cell_wrapped[c] = tmp_ctx
      max_sub = math.max(max_sub, #tmp_ctx.lines)
    end

    for sub = 1, max_sub do
      local line_idx = #ctx.lines + 1
      local parts = { "│" }
      local border_cols = { { 0, #"│" } }
      local cell_byte_starts = {}
      local cur_bytes = #"│"

      for c = 1, ncols do
        local sub_txt = cell_wrapped[c].lines[sub] or ""
        local padded = pad_cell(sub_txt, col_w[c], aligns[c])
        local left_pad_bytes = (aligns[c] == "right")
          and math.max(0, col_w[c] - strw(sub_txt))
          or ((aligns[c] == "center") and math.floor(math.max(0, col_w[c] - strw(sub_txt)) / 2) or 0)
        local text_b_start = cur_bytes + 1 + left_pad_bytes
        cell_byte_starts[c] = { start = cur_bytes + 1, text_start = text_b_start, len = #padded }
        table.insert(parts, " " .. padded .. " │")
        local bar_start = cur_bytes + 1 + #padded + 1
        cur_bytes = bar_start + #"│"
        table.insert(border_cols, { bar_start, cur_bytes })
      end

      local full = table.concat(parts)
      table.insert(ctx.lines, full)

      -- Border highlights only for structural │ column separators
      for _, bspan in ipairs(border_cols) do
        table.insert(ctx.hl_ops, { line = line_idx - 1, col = bspan[1], end_col = bspan[2], hl = "PyoMdTableBorder", priority = 200 })
      end

      -- Transfer cell highlights and link spans
      for c = 1, ncols do
        local tb = cell_byte_starts[c]
        for _, op in ipairs(cell_wrapped[c].hl_ops) do
          if op.line == sub - 1 then
            table.insert(ctx.hl_ops, {
              line = line_idx - 1,
              col = tb.text_start + op.col,
              end_col = tb.text_start + op.end_col,
              hl = op.hl,
              priority = op.priority or 200,
            })
          end
        end
        for _, sp in ipairs(cell_wrapped[c].link_spans[sub] or {}) do
          if ctx.link_spans then
            ctx.link_spans[line_idx] = ctx.link_spans[line_idx] or {}
            table.insert(ctx.link_spans[line_idx], {
              col = tb.text_start + sp.col,
              end_col = tb.text_start + sp.end_col,
              url = sp.url,
            })
          end
          if ctx.link_lines and not ctx.link_lines[line_idx] then
            ctx.link_lines[line_idx] = sp.url
          end
        end
      end
    end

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
  local resolved = clean_src
  local is_abs = resolved:sub(1, 1) == "/" or resolved:match("^%a:[/\\]") ~= nil or resolved:match("^%a[%w+.-]*://") ~= nil
  if not is_abs and ctx.base_dir then
    resolved = ctx.base_dir .. "/" .. resolved
  end
  local b64 = nil
  local is_remote = resolved:match("^https?://") ~= nil
  if not is_remote and vim.fn.filereadable(resolved) ~= 1 then
    local decoded = resolved:gsub("%%(%x%x)", function(hex)
      return string.char(tonumber(hex, 16))
    end)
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
        local rest = f:read("*a") or ""
        b64 = vim.base64.encode(hdr .. rest)
      end
      f:close()
    end

    if not b64 and CONVERTIBLE_IMAGE_EXTS[ext] and ctx.use_driver_images then
      local max_cols = math.max(12, width - 2)
      local max_rows = ctx.max_image_rows or 22
      local abs_img = vim.fn.fnamemodify(resolved, ":p")
      local uv = vim.uv or vim.loop
      local st_fs = (uv and uv.fs_stat) and uv.fs_stat(abs_img) or nil
      local spec = {
        kind = "image",
        path = abs_img,
        mtime = st_fs and st_fs.mtime and st_fs.mtime.sec or 0,
        size = st_fs and st_fs.size or 0,
        max_cols = max_cols,
        max_rows = max_rows,
      }
      spec.key = driver.make_key(spec, ctx.cell_w, ctx.cell_h)
      local cached = driver.get_cached(spec.key)
      if cached and cached.ok and cached.png_b64 then
        local img = graphics.transmit_png_exact(ctx.bufnr, cached.png_b64, cached.cols, cached.rows, spec.key)
        if img.supported then
          for _, pl in ipairs(graphics.placeholder_lines(img)) do
            local lidx = #ctx.lines + 1
            local fl = "  " .. pl
            table.insert(ctx.lines, fl)
            table.insert(ctx.hl_ops, { line = lidx - 1, col = 2, end_col = #fl, hl = img.hl, priority = 200 })
          end
          return
        end
      elseif cached == nil and ctx.pending_driver_blocks then
        spec.line = (ctx.base_line_offset or 0) + #ctx.lines + 1
        table.insert(ctx.pending_driver_blocks, spec)
      end
    end
  end

  if b64 then
    local max_cols = math.max(12, width - 2)
    local img = graphics.transmit_png(ctx.bufnr, b64, max_cols, ctx.max_image_rows or 22)
    if img.supported then
      for _, pl in ipairs(graphics.placeholder_lines(img)) do
        local lidx = #ctx.lines + 1
        local fl = "  " .. pl
        table.insert(ctx.lines, fl)
        table.insert(ctx.hl_ops, { line = lidx - 1, col = 2, end_col = #fl, hl = img.hl, priority = 200 })
      end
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
    local max_m_cols = math.max(12, width - #tag)
    local spec = {
      kind = "math",
      tex = body,
      max_cols = max_m_cols,
      scale = scale,
      base_factor = ctx.latex_base_factor,
      mathtext_fontset = ctx.mathtext_fontset,
      fg = ctx.math_fg,
      font_bold = ctx.font_bold,
      font_regular = ctx.font_regular,
    }
    spec.key = driver.make_key(spec, ctx.cell_w, ctx.cell_h)
    local cached = driver.get_cached(spec.key)
    if cached and cached.ok and cached.png_b64 then
      local img = graphics.transmit_png_exact(ctx.bufnr, cached.png_b64, cached.cols, cached.rows, spec.key)
      if img.supported then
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
        return
      end
    elseif cached == nil and ctx.pending_driver_blocks then
      spec.line = (ctx.base_line_offset or 0) + #ctx.lines + 1
      table.insert(ctx.pending_driver_blocks, spec)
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

local function has_unescaped_dd(s)
  local i = 1
  local n = #s
  while i <= n do
    local ch = s:sub(i, i)
    if ch == "\\" then
      i = i + 2
    elseif s:sub(i, i + 1) == "$$" then
      return true
    else
      i = i + 1
    end
  end
  return false
end

local function extract_ref_defs(raw_lines)
  local defs = {}
  local ref_lines = {}
  local i = 1
  local n = #(raw_lines or {})
  while i <= n do
    local line = raw_lines[i]
    local fence = match_fence_open(line)
    if fence then
      local fence_ch = fence:sub(1, 1)
      i = i + 1
      while i <= n do
        if raw_lines[i]:match("^%s*" .. fence_ch .. string.rep(fence_ch, #fence - 1) .. "+%s*$") then
          i = i + 1
          break
        end
        i = i + 1
      end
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

local function match_single_dollar_math(line)
  if not line or line:match("^%s*%$%$") then
    return nil
  end
  local inner = line:match("^%s*%$([^%$]+)%$%s*$")
  if inner then
    inner = vim.trim(inner)
    if inner ~= "" then
      return inner
    end
  end
  return nil
end

local STANDALONE_MATH_ENVS = {
  equation = true, ["equation*"] = true,
  align = true, ["align*"] = true, aligned = true,
  gather = true, ["gather*"] = true, gathered = true,
  bmatrix = true, pmatrix = true, vmatrix = true,
  Bmatrix = true, Vmatrix = true, cases = true,
}

local function match_standalone_math_env(line)
  if not line then
    return nil
  end
  local env = line:match("^%s*\\begin%{([a-zA-Z]+%*?)%}")
  if env and STANDALONE_MATH_ENVS[env] then
    return env
  end
  return nil
end

--- Consume a display math block (single/multi-line $$...$$, standalone \begin{...}, or $...$).
--- Returns (tex_body, next_i) or (nil, i) if lines[i] is not a math block start.
---@param lines string[]
---@param i integer
---@return string|nil, integer
local function consume_math_block(lines, i)
  local line = lines[i]
  local n = #lines
  if not line then
    return nil, i
  end

  local single_dd, single_post = line:match("^%s*%$%$(.-)%$%$(.*)$")
  if single_dd ~= nil and not has_unescaped_dd(single_dd) and (single_post or ""):match("^[%.,;:%?!%s]*$") then
    return vim.trim(single_dd), i + 1
  end

  local first_rest = line:match("^%s*%$%$(.*)$")
  if first_rest ~= nil and not has_unescaped_dd(first_rest) then
    local mlines = {}
    if vim.trim(first_rest) ~= "" then
      table.insert(mlines, first_rest)
    end
    local j = i + 1
    while j <= n do
      local cur = lines[j]
      local close_pre = cur:match("^(.-)%$%$[%.,;:%?!%s]*$")
      if close_pre ~= nil and not has_unescaped_dd(close_pre) then
        if vim.trim(close_pre) ~= "" then
          table.insert(mlines, close_pre)
        end
        j = j + 1
        break
      end
      table.insert(mlines, cur)
      j = j + 1
    end
    return vim.trim(table.concat(mlines, "\n")), j
  end

  local env = match_standalone_math_env(line)
  if env then
    local mlines = { line }
    local esc_env = env:gsub("%*", "%%*")
    local open_pat = "\\begin%{" .. esc_env .. "%}"
    local close_pat = "\\end%{" .. esc_env .. "%}"
    local depth = 0
    for _ in line:gmatch(open_pat) do
      depth = depth + 1
    end
    for _ in line:gmatch(close_pat) do
      depth = depth - 1
    end
    local j = i + 1
    while j <= n and depth > 0 do
      local cur = lines[j]
      table.insert(mlines, cur)
      for _ in cur:gmatch(open_pat) do
        depth = depth + 1
      end
      for _ in cur:gmatch(close_pat) do
        depth = depth - 1
      end
      j = j + 1
    end
    return vim.trim(table.concat(mlines, "\n")), j
  end

  local sd = match_single_dollar_math(line)
  if sd then
    return sd, i + 1
  end

  return nil, i
end

local function split_inline_dd(line)
  if type(line) ~= "string" or line == "" then
    return nil
  end
  local n = #line
  local i = 1
  local open_s = nil
  while i <= n do
    local ch = line:sub(i, i)
    if ch == "\\" then
      i = i + 2
    elseif not open_s and ch == "`" then
      local ticks = line:match("^(`+)", i)
      local pos_bt = i + #ticks
      local close_e = nil
      while pos_bt <= n do
        local cs, ce = line:find("`+", pos_bt)
        if not cs then
          break
        end
        if (ce - cs + 1) == #ticks then
          close_e = ce
          break
        end
        pos_bt = ce + 1
      end
      i = close_e and (close_e + 1) or (i + #ticks)
    elseif line:sub(i, i + 1) == "$$" then
      if not open_s then
        open_s = i
        i = i + 2
      else
        local inner = vim.trim(line:sub(open_s + 2, i - 1))
        if inner ~= "" then
          return vim.trim(line:sub(1, open_s - 1)), inner, vim.trim(line:sub(i + 2))
        end
        open_s = nil
        i = i + 2
      end
    else
      i = i + 1
    end
  end
  return nil
end

local function emit_prose_with_inline_dd(raw_text, width, first_prefix, cont_prefix, prefix_hl, base_hl, ctx)
  local cur = raw_text
  local is_first = true
  while cur ~= "" do
    local pre, inner, post = split_inline_dd(cur)
    if not pre then
      local pref = is_first and first_prefix or cont_prefix
      local phl = is_first and prefix_hl or (prefix_hl and "PyoBoxBorder" or nil)
      wrap_styled(M.parse_inline(cur, ctx.ref_defs, 0, ctx), width, pref, cont_prefix, phl, base_hl, ctx)
      break
    end
    if pre ~= "" then
      local pref = is_first and first_prefix or cont_prefix
      local phl = is_first and prefix_hl or (prefix_hl and "PyoBoxBorder" or nil)
      wrap_styled(M.parse_inline(pre, ctx.ref_defs, 0, ctx), width, pref, cont_prefix, phl, base_hl, ctx)
      is_first = false
    end
    render_math_block(inner, width, ctx)
    is_first = false
    cur = post
  end
end

--- Count numbered LaTeX blocks ($$...$$, standalone \begin{...}, and $...$) in raw markdown lines.
---@param raw_lines string[]
---@return integer
function M.count_math_blocks(raw_lines)
  local count = 0
  local i = 1
  local n = #(raw_lines or {})
  while i <= n do
    local line = raw_lines[i]
    local fence = match_fence_open(line)
    if fence then
      local fence_ch = fence:sub(1, 1)
      i = i + 1
      while i <= n do
        local cur = raw_lines[i]
        if cur:match("^%s*" .. fence_ch .. string.rep(fence_ch, #fence - 1) .. "+%s*$") then
          i = i + 1
          break
        end
        i = i + 1
      end
    else
      local mtex, next_i = consume_math_block(raw_lines, i)
      if mtex ~= nil then
        if mtex ~= "" then
          count = count + 1
        end
        i = next_i
      elseif split_inline_dd(line) then
        local scan = line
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
      else
        i = i + 1
      end
    end
  end
  return count
end

local function is_block_start(lines, i)
  local line = lines[i]
  if not line or line:match("^%s*$") then
    return true
  end
  if match_fence_open(line) then
    return true
  end
  if (line:match("^%s*%$%$") and not has_unescaped_dd(line:match("^%s*%$%$(.*)$") or ""))
    or match_standalone_math_env(line) ~= nil
    or match_single_dollar_math(line)
    or split_inline_dd(line) ~= nil then
    return true
  end
  if match_heading(line) or is_html_spacer_line(line) or match_standalone_anchor(line) ~= nil then
    return true
  end
  if line:match("^%s*[%-%*_][%-%*_][%-%*_]+%s*$") then
    local stripped = line:gsub("%s+", "")
    if stripped:match("^%-+$") or stripped:match("^%*+$") or stripped:match("^_+$") then
      return true
    end
  end
  if line:match("^%s*>%s?") then
    return true
  end
  if line:match("^%s*[%-%*%+]%s+") or line:match("^%s*%d+[%.%)]%s+") then
    return true
  end
  if match_standalone_image(line) ~= nil or match_html_image(line) ~= nil then
    return true
  end
  if line:match("^%s*|.*|%s*$") and lines[i + 1] and parse_alignments(lines[i + 1]) then
    return true
  end
  return false
end

--- Render markdown raw_lines into ctx.{lines, hl_ops, link_lines, link_spans, anchors}.
---@param raw_lines string[]
---@param ctx table
function M.render(raw_lines, ctx)
  local clean_lines = {}
  for idx, l in ipairs(raw_lines or {}) do
    clean_lines[idx] = type(l) == "string" and (l:gsub("[%z\r]", "")) or tostring(l or ""):gsub("[%z\r]", "")
  end
  raw_lines = clean_lines
  local width = ctx.width or 80
  local ref_defs, ref_lines = extract_ref_defs(raw_lines)
  ctx.ref_defs = vim.tbl_extend("force", ctx.ref_defs or {}, ref_defs)
  local i = 1
  local n = #raw_lines

  while i <= n do
    local line = raw_lines[i]

    -- Reference link definitions (hidden in rendered view)
    if ref_lines[i] then
      i = i + 1

    -- Standalone HTML anchor (<a id="..."></a>) -> register anchor quietly
    elseif match_standalone_anchor(line) then
      local anc = match_standalone_anchor(line)
      register_anchor(ctx, anc, #ctx.lines + 1, true)
      i = i + 1

    -- Bare HTML spacer lines (<p>, <br/>, <center>, </center>)
    elseif is_html_spacer_line(line) then
      if #ctx.lines > 0 and ctx.lines[#ctx.lines] ~= "" then
        table.insert(ctx.lines, "")
      end
      i = i + 1

    -- Blank line (collapse runs of multiple blank lines cleanly)
    elseif line:match("^%s*$") then
      if #ctx.lines > 0 and ctx.lines[#ctx.lines] ~= "" then
        table.insert(ctx.lines, "")
      end
      i = i + 1

    -- Fenced code block ``` or ~~~
    elseif match_fence_open(line) then
      local fence = match_fence_open(line)
      local fence_ch = fence:sub(1, 1)
      local info_str = vim.trim(line:gsub("^%s*" .. fence, "", 1))
      local lang = info_str:match("^(%S+)") or "text"
      local label = (info_str ~= "") and info_str or lang
      local block = {}
      i = i + 1
      while i <= n do
        local cur = raw_lines[i]
        if cur:match("^%s*" .. fence_ch .. string.rep(fence_ch, #fence - 1) .. "+%s*$") then
          i = i + 1
          break
        end
        table.insert(block, cur)
        i = i + 1
      end
      M.render_code_box(table.concat(block, "\n"), lang, label, nil, nil, width, ctx)

    -- Display math $$...$$ (single or multi-line), standalone \begin{...}, or $...$
    elseif (function()
      if match_standalone_math_env(line) ~= nil or match_single_dollar_math(line) then
        return true
      end
      local dd_rest = line:match("^%s*%$%$(.*)$")
      if dd_rest ~= nil then
        if not has_unescaped_dd(dd_rest) then
          return true
        end
        local pre, _, post = split_inline_dd(line)
        if pre == "" and (post or ""):match("^[%.,;:%?!%s]*$") and not has_unescaped_dd(post or "") then
          return true
        end
      end
      return false
    end)() then
      local tex_body, next_i = consume_math_block(raw_lines, i)
      if tex_body and tex_body ~= "" then
        render_math_block(tex_body, width, ctx)
      end
      i = next_i

    -- Heading # .. ###### or <h1>..<h6>
    elseif match_heading(line) then
      local lvl, title = match_heading(line)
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
        spec.key = driver.make_key(spec, ctx.cell_w, ctx.cell_h)
        local cached = driver.get_cached(spec.key)
        if cached and cached.ok and cached.png_b64 then
          local img = graphics.transmit_png_exact(ctx.bufnr, cached.png_b64, cached.cols, cached.rows, spec.key)
          if img.supported then
            for _, pl in ipairs(graphics.placeholder_lines(img)) do
              local lidx = #ctx.lines + 1
              table.insert(ctx.lines, pl)
              table.insert(ctx.hl_ops, { line = lidx - 1, col = 0, end_col = #pl, hl = img.hl, priority = 200 })
            end
            for _, aid in ipairs(parsed.inline_anchors or {}) do
              register_anchor(ctx, aid, heading_start_line, true)
            end
            if parsed.links and parsed.links[1] then
              for ln = heading_start_line, #ctx.lines do
                ctx.link_lines[ln] = ctx.link_lines[ln] or parsed.links[1].url
              end
            end
            rendered_img = true
          end
        elseif cached == nil and ctx.pending_driver_blocks then
          spec.line = (ctx.base_line_offset or 0) + #ctx.lines + 1
          table.insert(ctx.pending_driver_blocks, spec)
        end
      end
      if not rendered_img then
        emit_text_heading(lvl, parsed, width, ctx)
      end
      i = i + 1

    -- Horizontal rule
    elseif line:match("^%s*[%-%*_][%-%*_][%-%*_]+%s*$")
      and (function(s) return s:match("^%-+$") or s:match("^%*+$") or s:match("^_+$") end)(line:gsub("%s+", "")) then
      local rule = string.rep("─", width)
      local ridx = #ctx.lines + 1
      table.insert(ctx.lines, rule)
      table.insert(ctx.hl_ops, { line = ridx - 1, col = 0, end_col = #rule, hl = "PyoMdRule", priority = 200 })
      i = i + 1

    -- Standalone image ![alt](src) or <img src="..." ... />
    elseif match_standalone_image(line) ~= nil then
      local alt, src = match_standalone_image(line)
      render_image_block(alt or "", src or "", width, ctx)
      i = i + 1
    elseif match_html_image(line) ~= nil then
      local alt, src = match_html_image(line)
      render_image_block(alt or "", src or "", width, ctx)
      i = i + 1

    -- Table
    elseif line:match("^%s*|.*|%s*$") and raw_lines[i + 1] and parse_alignments(raw_lines[i + 1]) then
      local aligns = parse_alignments(raw_lines[i + 1])
      local rows = { split_table_row(line) }
      i = i + 2
      while i <= n and raw_lines[i]:match("^%s*|.*|%s*$") do
        table.insert(rows, split_table_row(raw_lines[i]))
        i = i + 1
      end
      render_table(rows, aligns, width, ctx)

    -- Blockquote (> ...)
    elseif line:match("^%s*>%s?") then
      local qparts = {}
      while i <= n and raw_lines[i]:match("^%s*>%s?") do
        local stripped = raw_lines[i]:gsub("^%s*>%s?", "", 1)
        table.insert(qparts, vim.trim(stripped))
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

    -- Mid-line or multiple display math on one line: prose $$...$$ prose $$...$$
    elseif split_inline_dd(line) then
      emit_prose_with_inline_dd(line, width, "", "", nil, nil, ctx)
      i = i + 1

    -- Task list, bullet list, or ordered list
    elseif line:match("^%s*[%-%*%+]%s+") or line:match("^%s*%d+[%.%)]%s+") then
      local indent, mark, rest = line:match("^(%s*)([%-%*%+])%s+(.*)$")
      local is_ordered = false
      if not indent then
        indent, mark, rest = line:match("^(%s*)(%d+[%.%)])%s+(.*)$")
        is_ordered = true
      end
      local depth = math.floor(#(indent or "") / 2)
      local pad = string.rep("  ", depth)
      local first_pref, cont_pref, pref_hl

      if not is_ordered then
        local chk, body = rest:match("^%[([xX ])%]%s*(.*)$")
        if chk then
          if chk == "x" or chk == "X" then
            first_pref = pad .. "☑ "
            pref_hl = "PyoMdTaskDone"
          else
            first_pref = pad .. "☐ "
            pref_hl = "PyoMdTaskTodo"
          end
          rest = body
        else
          local bullet = (depth % 2 == 0) and "• " or "◦ "
          first_pref = pad .. bullet
          pref_hl = "PyoMdH2"
        end
        cont_pref = pad .. "  "
      else
        first_pref = pad .. mark .. " "
        cont_pref = pad .. string.rep(" ", #mark + 1)
        pref_hl = "PyoCellNum"
      end

      -- Join lazy continuation lines of the same list item
      local item_parts = { vim.trim(rest) }
      i = i + 1
      while i <= n and not ref_lines[i] and not is_block_start(raw_lines, i) do
        table.insert(item_parts, vim.trim(raw_lines[i]))
        i = i + 1
      end
      emit_prose_with_inline_dd(table.concat(item_parts, " "), width, first_pref, cont_pref, pref_hl, nil, ctx)

    -- Paragraph (reflow consecutive prose lines)
    else
      local p_parts = { vim.trim(line) }
      i = i + 1
      while i <= n and not ref_lines[i] and not is_block_start(raw_lines, i) do
        table.insert(p_parts, vim.trim(raw_lines[i]))
        i = i + 1
      end
      emit_prose_with_inline_dd(table.concat(p_parts, " "), width, "", "", nil, nil, ctx)
    end
  end
end

return M
