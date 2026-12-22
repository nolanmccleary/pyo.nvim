-- Buffer lifecycle for .ipynb notebooks and .md/.markdown files:
-- Raw editable source buffer + dedicated live-synced view-only preview buffer,
-- responsive resize reflow, link opening, and rendered-mode widget interaction.

local driver = require("pyo.driver")
local graphics = require("pyo.graphics")
local lsp_bridge = require("pyo.lsp")
local markdown = require("pyo.markdown")
local notebook = require("pyo.notebook")
local render = require("pyo.render")
local server = require("pyo.server")
local util = require("pyo.util")
local widgets = require("pyo.widgets")

local M = {}

M.opts = {}

local install_toggle_keymap
local states = {} -- src_buf -> state
local preview_to_source = {} -- preview_buf -> src_buf
local last_editing_buf = nil
local prewarm_timer = nil
local latex_default_scale = 1.0
local latex_inline_scale = 1.0
local latex_min_scale = 0.5
local latex_max_scale = 3.0

local function narrowest_win_for_buf(bufnr)
  local best_win = -1
  local best_w = math.huge
  for _, w in ipairs(vim.fn.win_findbuf(bufnr)) do
    if vim.api.nvim_win_is_valid(w) then
      local ww = vim.api.nvim_win_get_width(w)
      if ww < best_w then
        best_w = ww
        best_win = w
      end
    end
  end
  return best_win
end

function M.setup(opts)
  M.opts = opts or {}
  local l = M.opts.latex or {}
  local min_s = util.finite_num(tonumber(l.min_scale)) or 0.5
  local max_s = util.finite_num(tonumber(l.max_scale)) or 3.0
  if min_s <= 0 then
    min_s = 0.1
  end
  if max_s < min_s then
    max_s = min_s
  end
  latex_min_scale = min_s
  latex_max_scale = max_s
  local def_s = util.finite_num(tonumber(l.default_scale)) or 1.0
  latex_default_scale = math.max(min_s, math.min(max_s, def_s))
  local def_is = util.finite_num(tonumber(l.inline_default_scale)) or 1.0
  latex_inline_scale = math.max(min_s, math.min(max_s, def_is))

  for src_buf, st in pairs(states) do
    if vim.api.nvim_buf_is_valid(src_buf) then
      install_toggle_keymap(src_buf)
    end
    if st.preview_buf and vim.api.nvim_buf_is_valid(st.preview_buf) then
      install_toggle_keymap(st.preview_buf)
    end
  end
end

function M.get_state(bufnr)
  local src = preview_to_source[bufnr] or bufnr
  return states[src]
end

local function preview_visible(state)
  local pbuf = state and state.preview_buf
  return pbuf ~= nil and vim.api.nvim_buf_is_valid(pbuf) and #vim.fn.win_findbuf(pbuf) > 0
end

local function stop_timer_field(tbl, key)
  if tbl and tbl[key] then
    tbl[key] = util.stop_timer(tbl[key])
  end
end

function M.stop_prewarm_timer()
  prewarm_timer = util.stop_timer(prewarm_timer)
end

local function schedule_driver_prewarm()
  if (M.opts.driver or {}).enabled == false then
    return
  end
  prewarm_timer = util.arm_timer(prewarm_timer, 80, vim.schedule_wrap(function()
    M.stop_prewarm_timer()
    driver.prewarm()
  end))
end

local function sync_or_mark_stubs(src_buf, st)
  if vim.fn.bufwinid(src_buf) ~= -1 then
    st.stubs_dirty = false
    render.render_plaintext_stubs(src_buf, st)
  else
    st.stubs_dirty = true
  end
end

function M.track_enter(bufnr)
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return
  end
  local src = preview_to_source[bufnr] or bufnr
  if states[src] ~= nil or vim.bo[bufnr].buftype == "" then
    last_editing_buf = src
  end
  local st = states[bufnr]
  if st and st.stubs_dirty and st.kind == "ipynb" then
    st.stubs_dirty = false
    render.render_plaintext_stubs(bufnr, st)
  end
end

local function resolve_target(req_kind, err_msg)
  local function matches(st)
    return st ~= nil and (not req_kind or st.kind == req_kind)
  end
  local cur = vim.api.nvim_get_current_buf()
  local src = preview_to_source[cur] or cur
  if matches(states[src]) then
    return src, states[src]
  end
  if vim.bo[cur].buftype ~= ""
    and last_editing_buf and vim.api.nvim_buf_is_valid(last_editing_buf)
    and matches(states[last_editing_buf]) then
    return last_editing_buf, states[last_editing_buf]
  end
  return nil, err_msg
end

--- Return (src_bufnr, state) for the current .ipynb notebook (errors if not .ipynb).
function M.get_target_notebook()
  return resolve_target("ipynb", "pyo: current file is not an .ipynb notebook")
end

--- Return (src_bufnr, state) for the current .ipynb or .md/.markdown buffer.
function M.get_target_viewable()
  return resolve_target(nil, "pyo: current file is not an .ipynb or markdown file")
end

local function find_cell_at_line(ranges, line_nr)
  local last_before = 1
  for idx, r in ipairs(ranges or {}) do
    if line_nr >= r.start_line and line_nr <= r.end_line then
      return idx
    end
    if line_nr >= r.start_line then
      last_before = idx
    end
  end
  return last_before
end

local function save_win_wrap(state, win)
  state.saved_wrap_by_win = state.saved_wrap_by_win or {}
  if state.saved_wrap_by_win[win] == nil and vim.api.nvim_win_is_valid(win) then
    state.saved_wrap_by_win[win] = vim.wo[win].wrap
  end
end

local function restore_win_wrap(state, win)
  if state and state.saved_wrap_by_win and state.saved_wrap_by_win[win] ~= nil then
    if vim.api.nvim_win_is_valid(win) then
      vim.wo[win].wrap = state.saved_wrap_by_win[win]
    end
    state.saved_wrap_by_win[win] = nil
  end
end

local function prepare_src_buf_for_switch(src_buf)
  if not vim.o.hidden and vim.bo[src_buf].bufhidden == "" then
    vim.bo[src_buf].bufhidden = "hide"
  end
end

local function safe_win_set_buf(win, target_buf)
  if not vim.api.nvim_win_is_valid(win) or not vim.api.nvim_buf_is_valid(target_buf) then
    return false, "pyo: invalid window or buffer"
  end
  if vim.wo[win].winfixbuf then
    return false, "pyo: window has winfixbuf enabled"
  end
  local ok, err = pcall(vim.api.nvim_win_set_buf, win, target_buf)
  if not ok then
    return false, "pyo: failed to switch window buffer: " .. tostring(err)
  end
  return true, nil
end

local function split_url_fragment(raw_url)
  local s = vim.trim(tostring(raw_url or ""))
  if s:sub(1, 1) == "<" and s:sub(-1) == ">" then
    s = vim.trim(s:sub(2, -2))
  end
  local path, frag = s:match("^([^#]*)#(.*)$")
  if path then
    return path, frag
  end
  return s, nil
end

local function resolve_anchor_line(state, frag)
  if not state or not state.anchors or not frag or frag == "" then
    return nil
  end
  local dec = util.url_decode(frag)
  local candidates = {
    frag,
    dec,
    frag:lower(),
    dec:lower(),
    markdown.slugify(dec),
  }
  for _, key in ipairs(candidates) do
    local ln = key ~= "" and state.anchors[key] or nil
    if ln then
      return ln
    end
  end
  return nil
end

local function jump_to_anchor(win, state, frag)
  local target_line = resolve_anchor_line(state, frag)
  if not target_line or not win or not vim.api.nvim_win_is_valid(win) then
    return false
  end
  local pbuf = state.preview_buf
  if not pbuf or not vim.api.nvim_buf_is_valid(pbuf) then
    return false
  end
  local total = math.max(1, vim.api.nvim_buf_line_count(pbuf))
  local clamped = math.max(1, math.min(total, target_line))
  vim.api.nvim_win_call(win, function()
    if vim.api.nvim_win_get_buf(win) ~= pbuf then
      return
    end
    vim.api.nvim_win_set_cursor(win, { clamped, 0 })
    pcall(vim.cmd, "normal! zz")
  end)
  return true
end

local function find_link_at(state, line_nr, col0, exact_only)
  if not state or not line_nr then
    return nil, false
  end
  local spans = (state.link_spans or {})[line_nr]
  if spans and #spans > 0 then
    if col0 ~= nil then
      for _, sp in ipairs(spans) do
        if col0 >= sp.col and col0 < sp.end_col then
          return sp.url, true
        end
      end
    end
    if exact_only then
      return nil, false
    end
    if #spans == 1 or col0 == nil then
      return spans[1].url, false
    end
    local best_url = spans[1].url
    local best_dist = math.huge
    for _, sp in ipairs(spans) do
      local d
      if col0 < sp.col then
        d = sp.col - col0
      elseif col0 >= sp.end_col then
        d = col0 - sp.end_col + 1
      else
        d = 0
      end
      if d < best_dist then
        best_dist = d
        best_url = sp.url
      end
    end
    return best_url, false
  end

  if exact_only then
    return nil, false
  end
  local line_url = (state.link_lines or {})[line_nr]
  return line_url, false
end

local EXTERNAL_MEDIA_EXTS = {
  pdf = true, png = true, jpg = true, jpeg = true, gif = true,
  webp = true, svg = true, mp4 = true, mov = true, mp3 = true,
  wav = true, zip = true, tar = true, gz = true, docx = true,
  xlsx = true, pptx = true,
}

local function open_link(state, raw_url)
  local url = vim.trim(tostring(raw_url or ""))
  if url == "" then
    return
  end
  if url:sub(1, 1) == "<" and url:sub(-1) == ">" then
    url = vim.trim(url:sub(2, -2))
  end

  local scheme = url:match("^([a-zA-Z][a-zA-Z0-9+.-]*)://")
  if (scheme and scheme:lower() ~= "file") or url:lower():match("^mailto:") then
    vim.ui.open(url)
    return
  end

  if url:sub(1, 1) == "#" then
    local frag = url:sub(2)
    local win = vim.api.nvim_get_current_win()
    if resolve_anchor_line(state, frag) and state and state.preview_buf then
      vim.cmd.normal({ "m'", bang = true })
      jump_to_anchor(win, state, frag)
    else
      vim.notify("pyo: anchor not found: #" .. frag, vim.log.levels.WARN)
    end
    return
  end

  local path_part, frag = split_url_fragment(url)
  if scheme and scheme:lower() == "file" then
    if path_part:match("^[fF][iI][lL][eE]:///[%a]:") then
      path_part = path_part:gsub("^[fF][iI][lL][eE]:///", "", 1)
    elseif path_part:lower():match("^file://localhost/") then
      path_part = path_part:gsub("^[fF][iI][lL][eE]://[^/]+", "", 1)
    else
      path_part = path_part:gsub("^[fF][iI][lL][eE]://", "", 1)
    end
  end
  path_part = util.url_decode(path_part)
  if path_part == "" then
    return
  end

  local base_dir = (state and state.filepath and state.filepath ~= "")
    and vim.fn.fnamemodify(state.filepath, ":p:h") or vim.fn.getcwd()
  local abs_path = vim.fn.fnamemodify(util.resolve_rel_path(base_dir, path_part), ":p")

  local stat = vim.uv.fs_stat(abs_path)
  if not stat or stat.type == "directory" then
    vim.notify("pyo: link target not found: " .. abs_path, vim.log.levels.WARN)
    return
  end

  local ext = (abs_path:match("%.([^./\\]+)$") or ""):lower()
  if EXTERNAL_MEDIA_EXTS[ext] then
    vim.ui.open(abs_path)
    return
  end

  local cur_win = vim.api.nvim_get_current_win()
  if vim.wo[cur_win].winfixbuf then
    vim.notify("pyo: current window has winfixbuf enabled", vim.log.levels.ERROR)
    return
  end
  restore_win_wrap(state, cur_win)
  vim.cmd.normal({ "m'", bang = true })

  if ext == "ipynb" or ext == "md" or ext == "markdown" then
    local target_src = vim.fn.bufadd(abs_path)
    vim.bo[target_src].buflisted = true
    pcall(vim.fn.bufload, target_src)
    if not states[target_src] then
      if ext == "ipynb" then
        if not vim.b[target_src].pyo_read_failed then
          M.on_buf_read(target_src, abs_path)
        end
      else
        M.attach_markdown(target_src, abs_path)
      end
    end
    if states[target_src] then
      M.open_preview_in_win(target_src, cur_win, frag)
    end
    return
  end

  vim.cmd.edit(vim.fn.fnameescape(abs_path))
end

local function apply_pending_header_rewrite(bufnr, state)
  if not state or not state.needs_header_rewrite or states[bufnr] ~= state then
    return false
  end
  state.needs_header_rewrite = nil
  if not (state.kind == "ipynb" and state.nb and vim.api.nvim_buf_is_valid(bufnr) and vim.api.nvim_buf_is_loaded(bufnr)) then
    return false
  end
  local pt, pt_ranges = notebook.to_plaintext(state.nb)
  if vim.bo[bufnr].modifiable then
    local cur = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
    if not vim.deep_equal(cur, pt) then
      local was_mod = vim.bo[bufnr].modified
      vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, pt)
      vim.bo[bufnr].modified = was_mod
    end
  end
  state.plaintext_ranges = pt_ranges
  lsp_bridge.sync(bufnr, false)
  render.render_plaintext_stubs(bufnr, state)
  return true
end

function M.sync_from_plaintext(src_buf)
  local state = states[src_buf]
  if state and state.needs_header_rewrite then
    apply_pending_header_rewrite(src_buf, state)
    return
  end
  if state and state.kind == "ipynb" and vim.api.nvim_buf_is_valid(src_buf) and vim.api.nvim_buf_is_loaded(src_buf) then
    state.plaintext_ranges = notebook.from_plaintext(state.nb, vim.api.nvim_buf_get_lines(src_buf, 0, -1, false))
  end
end

local function stop_widget_timer(state, comm_id)
  local entry = state and state.widget_timers and state.widget_timers[comm_id]
  if entry then
    util.stop_timer(entry.timer)
    state.widget_timers[comm_id] = nil
  end
end

local function stop_widget_timers(state)
  for cid, _ in pairs((state and state.widget_timers) or {}) do
    stop_widget_timer(state, cid)
  end
end

local schedule_preview_render

local function interp_span(q, a_s, a_e, b_s, b_e)
  if a_e <= a_s or b_e <= b_s then
    return b_s
  end
  local t = math.max(0, math.min(1, (q - a_s) / (a_e - a_s)))
  return math.floor(b_s + t * (b_e - b_s) + 0.5)
end

local function lookup_line_span(spans, q, to_preview)
  if not spans or #spans == 0 then
    return nil
  end
  local a_s = to_preview and "src_start" or "prev_start"
  local a_e = to_preview and "src_end" or "prev_end"
  local b_s = to_preview and "prev_start" or "src_start"
  local b_e = to_preview and "prev_end" or "src_end"
  for i = 1, #spans do
    local sp = spans[i]
    local as, ae, bs, be = sp[a_s], sp[a_e], sp[b_s], sp[b_e]
    if q < as then
      if i == 1 then
        return bs
      end
      local prev_sp = spans[i - 1]
      local prev_ae, prev_be = prev_sp[a_e], prev_sp[b_e]
      if bs - prev_be > 1 then
        return interp_span(q, prev_ae + 1, as - 1, prev_be + 1, bs - 1)
      end
      return ((q - prev_ae) <= (as - q)) and prev_be or bs
    elseif q <= ae then
      return interp_span(q, as, ae, bs, be)
    end
  end
  return spans[#spans][b_e]
end

local function clamp_line(l, max_line)
  return math.max(1, math.min(max_line, l))
end

local function map_src_to_preview(state, src_line, src_col0, max_line, fallback_cell_idx, fallback_ratio)
  local target_s0 = src_line - 1
  local best, first, last = nil, nil, nil
  for pl0, m in pairs(state.code_line_map or {}) do
    if m.src_line0 == target_s0 then
      if not first or pl0 < first.pl0 then
        first = { pl0 = pl0, m = m }
      end
      if not last or pl0 > last.pl0 then
        last = { pl0 = pl0, m = m }
      end
      if src_col0 >= m.src_col_start and src_col0 < m.src_col_end then
        if not best or pl0 < best.pl0 then
          best = { pl0 = pl0, m = m }
        end
      end
    end
  end
  local picked = best or (first and ((src_col0 < first.m.src_col_start) and first or last))
  if picked then
    local pl = clamp_line(picked.pl0 + 1, max_line)
    local col = picked.m.prefix_bytes + math.max(0, math.min(src_col0, picked.m.src_col_end) - picked.m.src_col_start)
    return pl, col
  end
  local mapped = lookup_line_span(state.line_spans, src_line, true)
  if mapped then
    return clamp_line(mapped, max_line), 0
  end
  if state.kind == "ipynb" and fallback_cell_idx and state.preview_ranges and state.preview_ranges[fallback_cell_idx] then
    return math.min(state.preview_ranges[fallback_cell_idx].start_line, max_line), 0
  end
  return clamp_line(math.floor(fallback_ratio * (max_line - 1) + 0.5) + 1, max_line), 0
end

local function map_preview_to_src(state, prev_line, prev_col0, max_line, fallback_cell_idx, fallback_ratio)
  local m = state.code_line_map and state.code_line_map[prev_line - 1]
  if m then
    local sl = clamp_line(m.src_line0 + 1, max_line)
    local col = math.min(m.src_col_end, m.src_col_start + math.max(0, prev_col0 - m.prefix_bytes))
    return sl, col
  end
  local mapped = lookup_line_span(state.line_spans, prev_line, false)
  if mapped then
    return clamp_line(mapped, max_line), 0
  end
  if state.kind == "ipynb" and fallback_cell_idx and state.plaintext_ranges and state.plaintext_ranges[fallback_cell_idx] then
    return math.min(state.plaintext_ranges[fallback_cell_idx].start_line, max_line), 0
  end
  return clamp_line(math.floor(fallback_ratio * (max_line - 1) + 0.5) + 1, max_line), 0
end

local function apply_switch_cursor(win, buf, target_line, target_col0, screen_off)
  if not vim.api.nvim_win_is_valid(win) or not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  local max_line = math.max(1, vim.api.nvim_buf_line_count(buf))
  local lnum = clamp_line(target_line or 1, max_line)
  local line_text = vim.api.nvim_buf_get_lines(buf, lnum - 1, lnum, false)[1] or ""
  local col = math.max(0, math.min(math.max(0, #line_text - 1), target_col0 or 0))
  local topline = math.max(1, lnum - math.max(0, screen_off or 0))
  vim.api.nvim_win_call(win, function()
    pcall(vim.fn.winrestview, { lnum = lnum, col = col, topline = topline, leftcol = 0 })
  end)
end

local function restore_preview_view(pwin, pbuf, state, view, dispatched)
  if pwin == -1 or not vim.api.nvim_win_is_valid(pwin) then
    if not dispatched then
      state.pending_anchor = nil
      state.pending_anchor_view = nil
      state.pending_cursor = nil
    end
    return
  end
  if state.pending_anchor then
    local av = state.pending_anchor_view
    local user_moved = av and view and (view.lnum ~= av.lnum or view.topline ~= av.topline)
    if user_moved then
      state.pending_anchor = nil
      state.pending_anchor_view = nil
    else
      jump_to_anchor(pwin, state, state.pending_anchor)
      if dispatched then
        state.pending_anchor_view = vim.api.nvim_win_call(pwin, vim.fn.winsaveview)
      else
        state.pending_anchor = nil
        state.pending_anchor_view = nil
      end
      return
    end
  end
  if state.pending_cursor then
    local pc = state.pending_cursor
    local pv = pc.view
    local user_moved = pv and view and (view.lnum ~= pv.lnum or view.topline ~= pv.topline)
    if user_moved then
      state.pending_cursor = nil
    else
      local max_line = math.max(1, vim.api.nvim_buf_line_count(pbuf))
      local tline, tcol = map_src_to_preview(state, pc.src_line, pc.src_col0, max_line, nil, 0)
      apply_switch_cursor(pwin, pbuf, tline, tcol, pc.screen_off)
      if dispatched then
        pc.view = vim.api.nvim_win_call(pwin, vim.fn.winsaveview)
      else
        state.pending_cursor = nil
      end
      return
    end
  end
  if view then
    local new_total = math.max(1, vim.api.nvim_buf_line_count(pbuf))
    view.lnum = math.max(1, math.min(new_total, view.lnum))
    view.topline = math.max(1, math.min(new_total, view.topline))
    vim.api.nvim_win_call(pwin, function()
      vim.fn.winrestview(view)
    end)
  end
end

--- Re-render the dedicated preview buffer for src_buf and dispatch async driver blocks if needed.
---@param src_buf integer
---@param state table
---@param target_win? integer
---@param opts? table { sync_plaintext?: boolean }
local function render_preview(src_buf, state, target_win, opts)
  if not vim.api.nvim_buf_is_valid(src_buf) then
    return
  end
  local pbuf = state.preview_buf
  if not pbuf or not vim.api.nvim_buf_is_valid(pbuf) then
    return
  end
  opts = opts or {}

  local pwin = (target_win and vim.api.nvim_win_is_valid(target_win) and vim.api.nvim_win_get_buf(target_win) == pbuf)
    and target_win
    or narrowest_win_for_buf(pbuf)

  local view, viewport = nil, nil
  if pwin ~= -1 and vim.api.nvim_win_is_valid(pwin) then
    view = vim.api.nvim_win_call(pwin, vim.fn.winsaveview)
    local top_l = (view and view.topline) or 1
    viewport = {
      top_line = top_l,
      bot_line = top_l + vim.api.nvim_win_get_height(pwin),
    }
  end

  if state.kind == "markdown" then
    state.raw_lines = vim.api.nvim_buf_get_lines(src_buf, 0, -1, false)
  elseif opts.sync_plaintext ~= false then
    M.sync_from_plaintext(src_buf)
  end

  local pending_blocks
  state.graphics_cleared = false
  if state.kind == "markdown" then
    pending_blocks = render.render_markdown_buffer(pbuf, state, M.opts, pwin, latex_default_scale, latex_inline_scale)
  else
    pending_blocks = render.render_buffer(pbuf, state, M.opts, pwin, latex_default_scale, latex_inline_scale)
    lsp_bridge.attach_preview(src_buf, pbuf, state.code_line_map)
  end
  vim.bo[pbuf].modified = false

  local dispatched = false
  if pending_blocks and #pending_blocks > 0 then
    dispatched = driver.request_blocks(pending_blocks, state.rendered_cell_w, state.rendered_cell_h, function()
      if not vim.api.nvim_buf_is_valid(src_buf) or states[src_buf] ~= state or state.preview_buf ~= pbuf then
        return
      end
      if not preview_visible(state) then
        return
      end
      schedule_preview_render(src_buf, state, { sync_plaintext = false })
    end, viewport)
  end

  restore_preview_view(pwin, pbuf, state, view, dispatched)
  return dispatched
end

schedule_preview_render = function(src_buf, state, opts)
  if not vim.api.nvim_buf_is_valid(src_buf) or states[src_buf] ~= state then
    return
  end
  if opts and opts.sync_plaintext == true then
    state.pending_sync_plaintext = true
  end
  if state.preview_timer then
    return
  end
  state.preview_timer = util.arm_timer(nil, 16, vim.schedule_wrap(function()
    stop_timer_field(state, "preview_timer")
    local sync_pt = state.pending_sync_plaintext == true
    state.pending_sync_plaintext = false
    if vim.api.nvim_buf_is_valid(src_buf) and states[src_buf] == state and preview_visible(state) then
      render_preview(src_buf, state, nil, { sync_plaintext = sync_pt })
    end
  end))
end

local function flush_widget_timer(src_buf, state, comm_id)
  local slot = state and state.widget_timers and state.widget_timers[comm_id]
  if not slot then
    return
  end
  local payload = slot.payload
  stop_widget_timer(state, comm_id)
  if states[src_buf] == state and payload ~= nil then
    server.send_comm_update(state.filepath, comm_id, payload)
  end
end

local function trigger_widget_action(preview_buf, action, vcol, target_line)
  local src_buf = preview_to_source[preview_buf]
  local state = src_buf and states[src_buf]
  if not state then
    return false
  end
  local line_nr = target_line or vim.api.nvim_win_get_cursor(0)[1]
  local winfo = (state.widget_lines or {})[line_nr]
  if not winfo then
    return false
  end
  local method, payload = widgets.interact(state.filepath, winfo, action, vcol)
  if not method then
    return true
  end
  if not render.patch_widget_lines(state.preview_buf, state, winfo.comm_id) then
    render_preview(src_buf, state, nil, { sync_plaintext = false })
  end
  if method == "update" then
    local is_debounced_slider = (winfo.kind == "slider")
      and (action == "inc" or action == "dec" or action == "inc_big" or action == "dec_big" or action == "drag")
    if is_debounced_slider then
      state.widget_timers = state.widget_timers or {}
      local slot = state.widget_timers[winfo.comm_id]
      if slot then
        slot.payload = payload
      else
        slot = { payload = payload }
        state.widget_timers[winfo.comm_id] = slot
        slot.timer = util.arm_timer(nil, 30, vim.schedule_wrap(function()
          local cur_slot = state.widget_timers and state.widget_timers[winfo.comm_id]
          local final_payload = cur_slot and cur_slot.payload or payload
          stop_widget_timer(state, winfo.comm_id)
          if states[src_buf] == state then
            server.send_comm_update(state.filepath, winfo.comm_id, final_payload)
          end
        end))
      end
    else
      stop_widget_timer(state, winfo.comm_id)
      server.send_comm_update(state.filepath, winfo.comm_id, payload)
    end
  elseif method == "custom" then
    stop_widget_timer(state, winfo.comm_id)
    server.send_comm_custom(state.filepath, winfo.comm_id, payload)
  end
  return true
end

local function compute_win_text_vcol(winid, pos)
  local info = vim.fn.getwininfo(winid)[1]
  local view_win = vim.api.nvim_win_call(winid, vim.fn.winsaveview)
  local leftcol = view_win and view_win.leftcol or 0
  local rel_wincol = pos.wincol or 1
  if pos.screencol and pos.screencol > 0 then
    local sp = vim.fn.win_screenpos(winid)
    if type(sp) == "table" and sp[2] and sp[2] > 0 then
      rel_wincol = pos.screencol - sp[2] + 1
    end
  end
  return rel_wincol - (info and info.textoff or 0) + leftcol
end

local function open_cursor_link(preview_buf, exact_only)
  if vim.fn.pumvisible() == 1 then
    return false
  end
  local src_buf = preview_to_source[preview_buf]
  local state = src_buf and states[src_buf]
  if not state then
    return false
  end
  local cursor = vim.api.nvim_win_get_cursor(0)
  local url = find_link_at(state, cursor[1], cursor[2], exact_only)
  if not url then
    return false
  end
  vim.schedule(function()
    open_link(state, url)
  end)
  return true
end

local function attach_link_keymaps(preview_buf)
  for _, lhs in ipairs({ "gx", "gf" }) do
    vim.keymap.set("n", lhs, function()
      return open_cursor_link(preview_buf, false) and "" or lhs
    end, { buffer = preview_buf, expr = true, silent = true, desc = "Pyo follow link (" .. lhs .. ")" })
  end
end

local function attach_mouse_keymaps(preview_buf, kind)
  vim.keymap.set("n", "<LeftMouse>", function()
    local src_buf = preview_to_source[preview_buf]
    local state = src_buf and states[src_buf]
    if state then
      state.active_drag = nil
    end
    if vim.fn.pumvisible() == 1 then
      return "<LeftMouse>"
    end
    local pos = vim.fn.getmousepos()
    if state and pos.winid == vim.api.nvim_get_current_win() and pos.line >= 1 then
      local winfo = (kind == "ipynb") and (state.widget_lines or {})[pos.line] or nil
      if winfo then
        local text_vcol = compute_win_text_vcol(pos.winid, pos)
        if winfo.kind == "slider" and (text_vcol < winfo.track_start_vcol - 1 or text_vcol > winfo.track_end_vcol + 1) then
          return "<LeftMouse>"
        end
        if winfo.kind == "slider" then
          state.active_drag = { winid = pos.winid, line = pos.line, comm_id = winfo.comm_id }
        end
        local col0 = math.max(0, (pos.column or 1) - 1)
        pcall(vim.api.nvim_win_set_cursor, pos.winid, { pos.line, col0 })
        vim.schedule(function()
          trigger_widget_action(preview_buf, "click", text_vcol, pos.line)
        end)
        return ""
      end
      if pos.column and pos.column >= 1 then
        local col0 = pos.column - 1
        local url = find_link_at(state, pos.line, col0, true)
        if url then
          pcall(vim.api.nvim_win_set_cursor, pos.winid, { pos.line, col0 })
          vim.schedule(function() open_link(state, url) end)
          return ""
        end
      end
    end
    return "<LeftMouse>"
  end, { buffer = preview_buf, expr = true, silent = true, desc = "Pyo widget/link mouse click" })

  if kind == "ipynb" then
    vim.keymap.set({ "n", "v", "x" }, "<LeftDrag>", function()
      local src_buf = preview_to_source[preview_buf]
      local state = src_buf and states[src_buf]
      if vim.fn.pumvisible() == 1 then
        if state then state.active_drag = nil end
        return "<LeftDrag>"
      end
      local drag = state and state.active_drag
      if drag and vim.api.nvim_win_is_valid(drag.winid) then
        local winfo = (state.widget_lines or {})[drag.line]
        if not winfo or winfo.comm_id ~= drag.comm_id then
          state.active_drag = nil
          return "<LeftDrag>"
        end
        local text_vcol = compute_win_text_vcol(drag.winid, vim.fn.getmousepos())
        vim.schedule(function() trigger_widget_action(preview_buf, "drag", text_vcol, drag.line) end)
        return ""
      end
      return "<LeftDrag>"
    end, { buffer = preview_buf, expr = true, silent = true, desc = "Pyo slider drag" })

    vim.keymap.set({ "n", "v", "x" }, "<LeftRelease>", function()
      local src_buf = preview_to_source[preview_buf]
      local state = src_buf and states[src_buf]
      if vim.fn.pumvisible() == 1 then
        if state then state.active_drag = nil end
        return "<LeftRelease>"
      end
      local drag = state and state.active_drag
      if drag then
        state.active_drag = nil
        vim.schedule(function() flush_widget_timer(src_buf, state, drag.comm_id) end)
        return ""
      end
      return "<LeftRelease>"
    end, { buffer = preview_buf, expr = true, silent = true, desc = "Pyo slider drag release" })
  else
    pcall(vim.keymap.del, { "n", "v", "x" }, "<LeftDrag>", { buffer = preview_buf })
    pcall(vim.keymap.del, { "n", "v", "x" }, "<LeftRelease>", { buffer = preview_buf })
  end
end

local function attach_widget_keymaps(preview_buf)
  for lhs, spec in pairs({
    h = { "dec", "h" },
    l = { "inc", "l" },
    ["<Left>"] = { "dec", "<Left>" },
    ["<Right>"] = { "inc", "<Right>" },
    ["-"] = { "dec", "-" },
    ["+"] = { "inc", "+" },
    H = { "dec_big", "H" },
    L = { "inc_big", "L" },
    ["<CR>"] = { "toggle", "<CR>" },
    ["<Space>"] = { "toggle", " " },
  }) do
    local action, fallback = spec[1], spec[2]
    vim.keymap.set("n", lhs, function()
      if vim.fn.pumvisible() == 1 then
        return fallback
      end
      local src_buf = preview_to_source[preview_buf]
      local state = src_buf and states[src_buf]
      if not state then
        return fallback
      end
      local cursor = vim.api.nvim_win_get_cursor(0)
      local line_nr = cursor[1]
      if (state.widget_lines or {})[line_nr] then
        vim.schedule(function() trigger_widget_action(preview_buf, action) end)
        return ""
      end
      if lhs == "<CR>" then
        local url = find_link_at(state, line_nr, cursor[2], false)
        if url then
          vim.schedule(function() open_link(state, url) end)
          return ""
        end
      end
      return fallback
    end, { buffer = preview_buf, expr = true, silent = true, desc = "Pyo widget / link / motion" })
  end
end

local function attach_rendered_keymaps(preview_buf, kind)
  attach_link_keymaps(preview_buf)
  attach_mouse_keymaps(preview_buf, kind)
  if kind == "markdown" then
    for _, lhs in ipairs({ "h", "l", "<Left>", "<Right>", "-", "+", "H", "L", "<Space>" }) do
      pcall(vim.keymap.del, "n", lhs, { buffer = preview_buf })
    end
    vim.keymap.set("n", "<CR>", function()
      return open_cursor_link(preview_buf, false) and "" or "<CR>"
    end, { buffer = preview_buf, expr = true, silent = true, desc = "Pyo open link" })
    return
  end
  attach_widget_keymaps(preview_buf)
end

install_toggle_keymap = function(bufnr)
  vim.keymap.set("n", "<Plug>(PyoToggleView)", function()
    M.toggle_view(bufnr)
  end, { buffer = bufnr, silent = true, desc = "Pyo: toggle plaintext/rendered view" })

  local toggle_lhs = M.opts.keymaps and M.opts.keymaps.toggle_view
  if type(toggle_lhs) == "string" and toggle_lhs ~= "" then
    vim.keymap.set("n", toggle_lhs, "<Plug>(PyoToggleView)", {
      buffer = bufnr,
      silent = true,
      desc = "Pyo: toggle plaintext/rendered view",
    })
  end
end

local function clear_preview_resources(pbuf)
  local src_buf = preview_to_source[pbuf]
  lsp_bridge.detach_preview(src_buf, pbuf)
  pcall(vim.api.nvim_del_augroup_by_name, "PyoPreview_" .. pbuf)
  graphics.clear_buffer(pbuf)
  render.clear_all(pbuf)
  preview_to_source[pbuf] = nil
end

local function ensure_preview_buf(src_buf, state)
  if state.preview_buf and vim.api.nvim_buf_is_valid(state.preview_buf) then
    return state.preview_buf
  end

  local pbuf = vim.api.nvim_create_buf(false, true)
  vim.bo[pbuf].buftype, vim.bo[pbuf].bufhidden, vim.bo[pbuf].swapfile = "nofile", "hide", false
  vim.bo[pbuf].buflisted, vim.bo[pbuf].modifiable, vim.bo[pbuf].readonly = false, false, true
  vim.bo[pbuf].filetype = "pyo_preview"

  local pname = string.format("pyo://preview/%d/%s", src_buf, vim.fn.fnamemodify(state.filepath or "doc", ":t"))
  pcall(vim.api.nvim_buf_set_name, pbuf, pname)

  preview_to_source[pbuf] = src_buf
  state.preview_buf = pbuf
  install_toggle_keymap(pbuf)
  attach_rendered_keymaps(pbuf, state.kind)
  if state.kind == "ipynb" then
    lsp_bridge.attach_preview(src_buf, pbuf, state.code_line_map)
  end

  local paug = vim.api.nvim_create_augroup("PyoPreview_" .. pbuf, { clear = true })
  vim.api.nvim_create_autocmd("BufHidden", {
    group = paug,
    buffer = pbuf,
    callback = function()
      if #vim.fn.win_findbuf(pbuf) == 0 then
        state.graphics_cleared = true
        graphics.clear_buffer(pbuf)
      end
    end,
  })
  vim.api.nvim_create_autocmd("BufWinEnter", {
    group = paug,
    buffer = pbuf,
    callback = function()
      if state.graphics_cleared then
        state.graphics_cleared = false
        local win = narrowest_win_for_buf(pbuf)
        vim.schedule(function()
          if vim.api.nvim_buf_is_valid(src_buf) and states[src_buf] == state and preview_visible(state) then
            render_preview(src_buf, state, win)
          end
        end)
      end
    end,
  })
  vim.api.nvim_create_autocmd("BufWipeout", {
    group = paug,
    buffer = pbuf,
    callback = function()
      clear_preview_resources(pbuf)
      if state.preview_buf == pbuf then
        state.preview_buf = nil
      end
    end,
  })

  return pbuf
end

local function undofile_path_for(filepath)
  if type(filepath) ~= "string" or filepath == "" then
    return ""
  end
  local ok, uf = pcall(vim.fn.undofile, vim.fn.fnamemodify(filepath, ":p"))
  return (ok and type(uf) == "string") and uf or ""
end

local function read_undofile(bufnr, filepath)
  if not vim.bo[bufnr].undofile then
    return
  end
  local uf = undofile_path_for(filepath)
  if uf == "" or vim.fn.filereadable(uf) ~= 1 then
    return
  end
  vim.api.nvim_buf_call(bufnr, function()
    pcall(vim.cmd, "silent! rundo " .. vim.fn.fnameescape(uf))
  end)
end

local function write_undofile(bufnr, filepath)
  if not vim.bo[bufnr].undofile then
    return
  end
  local uf = undofile_path_for(filepath)
  if uf == "" then
    return
  end
  vim.api.nvim_buf_call(bufnr, function()
    local ut = vim.fn.undotree()
    if not ut or (ut.seq_last or 0) == 0 then
      return
    end
    local dir = vim.fn.fnamemodify(uf, ":h")
    if dir ~= "" and vim.fn.isdirectory(dir) == 0 then
      pcall(vim.fn.mkdir, dir, "p")
    end
    pcall(vim.cmd, "silent! wundo! " .. vim.fn.fnameescape(uf))
  end)
end

local function flush_pending_undofile(bufnr, state)
  if state and state.kind == "ipynb" and state.undofile_pending_sync
    and vim.api.nvim_buf_is_valid(bufnr) and not vim.bo[bufnr].modified then
    state.undofile_pending_sync = false
    write_undofile(bufnr, state.filepath)
  end
end

local function attach_sync_autocmds(src_buf, state)
  local aug = vim.api.nvim_create_augroup("PyoSync_" .. src_buf, { clear = true })

  local function flush_sync()
    if not vim.api.nvim_buf_is_valid(src_buf) or states[src_buf] ~= state then
      return
    end
    if state.kind == "ipynb" then
      M.sync_from_plaintext(src_buf)
      lsp_bridge.sync(src_buf, false)
      render.render_plaintext_stubs(src_buf, state)
    end
    if preview_visible(state) then
      render_preview(src_buf, state, nil, { sync_plaintext = state.kind ~= "ipynb" })
    end
  end

  vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, {
    group = aug,
    buffer = src_buf,
    callback = function()
      if states[src_buf] ~= state then
        return
      end
      if state.kind == "ipynb" then
        lsp_bridge.schedule_sync(src_buf)
      end
      if state.kind ~= "ipynb" and not preview_visible(state) then
        return
      end
      state.sync_timer = util.arm_timer(state.sync_timer, 120, vim.schedule_wrap(function()
        stop_timer_field(state, "sync_timer")
        flush_sync()
      end))
    end,
  })

  vim.api.nvim_create_autocmd({ "InsertLeave", "BufWritePost" }, {
    group = aug,
    buffer = src_buf,
    callback = function()
      if states[src_buf] == state then
        stop_timer_field(state, "sync_timer")
        flush_sync()
      end
    end,
  })

  vim.api.nvim_create_autocmd("BufUnload", {
    group = aug,
    buffer = src_buf,
    callback = function()
      if states[src_buf] == state then
        flush_pending_undofile(src_buf, state)
      end
    end,
  })
end

local function canonical_path(path)
  if type(path) ~= "string" or path == "" then
    return ""
  end
  local abs = vim.fn.fnamemodify(path, ":p")
  local real = vim.uv.fs_realpath(abs)
  if real and real ~= "" then
    return vim.fs.normalize(real)
  end
  local dir = vim.fn.fnamemodify(abs, ":h")
  local tail = vim.fn.fnamemodify(abs, ":t")
  local real_dir = (dir ~= "") and vim.uv.fs_realpath(dir) or nil
  if real_dir and real_dir ~= "" then
    return vim.fs.normalize(real_dir .. "/" .. tail)
  end
  return vim.fs.normalize(abs)
end

local function new_state(kind, bufnr, filepath, extra)
  local st = {
    kind = kind,
    bufnr = bufnr,
    filepath = filepath,
    norm_path = canonical_path(filepath),
    link_lines = {},
    link_spans = {},
    anchors = {},
    graphics_cleared = false,
    pending_anchor = nil,
    latex_sizes = {},
    math_count = 0,
    preview_buf = nil,
  }
  return vim.tbl_extend("force", st, extra or {})
end

function M.attach_markdown(bufnr, filepath)
  if not vim.api.nvim_buf_is_valid(bufnr) or preview_to_source[bufnr] then
    return
  end
  if not states[bufnr] then
    states[bufnr] = new_state("markdown", bufnr, filepath, {
      raw_lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false),
    })
  else
    states[bufnr].filepath = filepath
    states[bufnr].norm_path = canonical_path(filepath)
  end
  last_editing_buf = bufnr
  install_toggle_keymap(bufnr)
  attach_sync_autocmds(bufnr, states[bufnr])
  schedule_driver_prewarm()
end

local function lock_failed_read_buf(bufnr)
  M.on_buf_unload(bufnr)
  vim.b[bufnr].pyo_read_failed = true
  vim.bo[bufnr].modifiable = false
  vim.bo[bufnr].readonly = true
  vim.bo[bufnr].modified = false
end

local function stat_disk_sig(path)
  local st = type(path) == "string" and path ~= "" and vim.uv.fs_stat(path) or nil
  if not st or not st.mtime then
    return nil
  end
  return { sec = st.mtime.sec, nsec = st.mtime.nsec, size = st.size }
end

local function is_file_readonly(path)
  if vim.fn.has("win32") == 1 or type(path) ~= "string" or path == "" then
    return false
  end
  local ok, writable = pcall(vim.uv.fs_access, path, "W")
  return ok and writable == false
end

local function convert_markdown_lines_to_nb(lines)
  local nb = notebook.new()
  local has_headers = false
  for _, l in ipairs(lines or {}) do
    if notebook.match_cell_header(l) ~= nil then
      has_headers = true
      break
    end
  end
  if has_headers then
    return nb, notebook.from_plaintext(nb, lines)
  end
  local md_src = table.concat(lines or {}, "\n")
  if md_src ~= "" then
    nb.cells = {{ cell_type = "markdown", metadata = vim.empty_dict(), source = md_src, outputs = {}, status = "idle", extra = {} }}
    return nb, notebook.from_plaintext(nb, notebook.to_plaintext(nb))
  end
  local ranges = { { start_line = 1, end_line = math.max(1, #(lines or {})), cell_idx = 1, code_num = nil } }
  return nb, ranges
end

function M.on_partial_write(_bufnr, filepath)
  vim.notify(
    "pyo: refusing partial/append write to .ipynb (use :w for full notebook save): " .. tostring(filepath or ""),
    vim.log.levels.ERROR
  )
end

function M.on_buf_read(bufnr, filepath)
  local prev = states[bufnr]
  local raw = ""
  local norm_path = canonical_path(filepath)
  local fstat = vim.uv.fs_stat(filepath)
  local exists = (fstat ~= nil) or (vim.fn.filereadable(filepath) == 1)
  local prev_ro = (vim.bo[bufnr].readonly and (vim.b[bufnr].pyo_read_failed ~= true))
    or (exists and is_file_readonly(norm_path))
  vim.b[bufnr].pyo_read_failed = nil

  local function fail_read(msg)
    if prev == nil then
      lock_failed_read_buf(bufnr)
    else
      vim.b[bufnr].pyo_read_failed = true
    end
    vim.notify(msg, vim.log.levels.ERROR)
  end

  if fstat and fstat.type == "directory" then
    fail_read("pyo: cannot open directory as notebook: " .. filepath)
    return
  end
  if exists then
    local f, err = io.open(filepath, "rb")
    if not f then
      fail_read("pyo: failed to read " .. filepath .. ": " .. tostring(err))
      return
    end
    raw = f:read("*a") or ""
    f:close()
  end

  local nb, perr = notebook.parse_ipynb(raw)
  if not nb then
    fail_read("pyo: " .. tostring(perr))
    return
  end

  local prev_entries = vim.api.nvim_buf_call(bufnr, function()
    return #((vim.fn.undotree() or {}).entries or {})
  end)
  local is_initial_load = (prev == nil) or (prev_entries == 0)
  if prev then
    stop_timer_field(prev, "sync_timer")
  end
  if not is_initial_load and prev and prev.nb then
    local archived = {}
    for _, c in ipairs(prev.nb._deleted_cells or {}) do
      table.insert(archived, c)
    end
    for _, c in ipairs(prev.nb.cells or {}) do
      table.insert(archived, c)
    end
    local cap = math.max(256, #(prev.nb.cells or {}) + 64)
    while #archived > cap do
      table.remove(archived, 1)
    end
    nb._deleted_cells = archived
  end

  local state = prev or new_state("ipynb", bufnr, filepath, {
    widget_lines = {},
    pending_clear = {},
    active_cell_ids = {},
    saved_wrap_by_win = {},
  })
  state.kind, state.bufnr, state.filepath = "ipynb", bufnr, filepath
  state.norm_path, state.nb, state.preview_ranges, state.pending_clear = norm_path, nb, {}, {}
  state.active_cell_ids = state.active_cell_ids or {}
  state.disk_sig = exists and stat_disk_sig(norm_path) or nil
  states[bufnr] = state
  last_editing_buf = bufnr

  local lines, ranges = notebook.to_plaintext(nb)
  state.plaintext_ranges = ranges

  if is_initial_load then
    local ul = vim.bo[bufnr].undolevels
    vim.bo[bufnr].undolevels = -1
    vim.bo[bufnr].modifiable = true
    vim.bo[bufnr].readonly = false
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
    vim.bo[bufnr].undolevels = ul
    vim.bo[bufnr].modified = false
    if exists then
      read_undofile(bufnr, filepath)
    end
    vim.bo[bufnr].readonly = prev_ro
    vim.bo[bufnr].modified = false
  else
    local saved_marks = {}
    for code = 97, 122 do
      local ch = string.char(code)
      local pos = vim.api.nvim_buf_get_mark(bufnr, ch)
      if type(pos) == "table" and (pos[1] or 0) > 0 then
        saved_marks[ch] = pos
      end
    end
    local cur_lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
    vim.bo[bufnr].modifiable = true
    vim.bo[bufnr].readonly = false
    if not vim.deep_equal(cur_lines, lines) then
      vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
    end
    for ch, pos in pairs(saved_marks) do
      local row = math.max(1, math.min(pos[1], #lines))
      pcall(vim.api.nvim_buf_set_mark, bufnr, ch, row, pos[2] or 0, {})
    end
    vim.bo[bufnr].readonly = prev_ro
    vim.bo[bufnr].modified = false
  end
  lsp_bridge.attach(bufnr, filepath, lines)
  vim.bo[bufnr].filetype = "python"

  render.render_plaintext_stubs(bufnr, state)
  install_toggle_keymap(bufnr)
  attach_sync_autocmds(bufnr, state)
  if preview_visible(state) then
    render_preview(bufnr, state, nil)
  end
  vim.api.nvim_exec_autocmds("BufReadPost", { buffer = bufnr, modeline = false })
  if (M.opts or {}).auto_start == "on_open" then
    server.start(vim.tbl_extend("force", M.opts or {}, { target_path = filepath, silent = server.running }))
  end
  schedule_driver_prewarm()
end

function M.on_buf_rename(bufnr, new_path)
  local state = states[bufnr]
  if not state or not new_path or new_path == "" then
    return
  end
  local ext = (new_path:match("%.([^./\\]+)$") or ""):lower()
  if ext ~= "ipynb" and ext ~= "md" and ext ~= "markdown" then
    M.on_buf_unload(bufnr)
    return
  end

  local old_path = state.filepath
  state.filepath = new_path
  state.norm_path = canonical_path(new_path)
  if ext == "ipynb" then
    if state.kind ~= "ipynb" then
      local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
      local nb, ranges = convert_markdown_lines_to_nb(lines)
      local pt = notebook.to_plaintext(nb)
      state.kind = "ipynb"
      state.nb = nb
      state.plaintext_ranges = ranges
      state.pending_clear = state.pending_clear or {}
      state.active_cell_ids = state.active_cell_ids or {}
      state.pending_cursor = nil
      state.line_spans = nil
      state.code_line_map = nil
      lsp_bridge.attach(bufnr, new_path, lines)
      vim.bo[bufnr].filetype = "python"
      if not vim.deep_equal(lines, pt) then
        state.needs_header_rewrite = true
        vim.schedule(function()
          apply_pending_header_rewrite(bufnr, state)
        end)
      end
    else
      lsp_bridge.rename(bufnr, new_path)
    end
  else
    if state.kind == "ipynb" then
      lsp_bridge.detach(bufnr)
      if old_path and old_path ~= "" then
        widgets.clear_notebook(old_path)
      end
      state.nb = nil
      state.plaintext_ranges = nil
      state.preview_ranges = {}
      state.widget_lines = {}
      state.line_spans = nil
      state.code_line_map = nil
      state.pending_cursor = nil
      state.prev_lines = nil
      state.prev_hl_by_line = nil
      state.active_drag = nil
      stop_widget_timers(state)
      state.kind = "markdown"
      state.raw_lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
      render.clear_all(bufnr)
    end
  end

  local pbuf = state.preview_buf
  if pbuf and vim.api.nvim_buf_is_valid(pbuf) then
    local pname = string.format("pyo://preview/%d/%s", bufnr, vim.fn.fnamemodify(new_path, ":t"))
    pcall(vim.api.nvim_buf_set_name, pbuf, pname)
    attach_rendered_keymaps(pbuf, state.kind)
  end
end

function M.on_buf_write(bufnr, filepath)
  local state = states[bufnr]
  local buf_name = vim.api.nvim_buf_get_name(bufnr)
  local buf_norm = (buf_name ~= "") and canonical_path(buf_name) or ""
  local write_norm = canonical_path(filepath)
  local is_copy_write = (buf_norm ~= "" and write_norm ~= buf_norm)
  local force = (vim.v.cmdbang == 1)

  if vim.b[bufnr].pyo_read_failed and not is_copy_write then
    vim.notify("pyo: refusing to overwrite file after failed .ipynb read/parse", vim.log.levels.ERROR)
    return
  end

  if is_copy_write then
    if not force and write_norm ~= "" and vim.uv.fs_stat(write_norm) ~= nil and is_file_readonly(write_norm) then
      vim.notify("pyo: target file is readonly (add ! to override): " .. filepath, vim.log.levels.ERROR)
      return
    end
    local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
    local snap_nb
    if state and state.kind == "ipynb" and state.nb then
      snap_nb = vim.deepcopy(state.nb)
      notebook.from_plaintext(snap_nb, lines)
    elseif state and state.kind == "markdown" then
      snap_nb = convert_markdown_lines_to_nb(lines)
    else
      snap_nb = notebook.new()
      notebook.from_plaintext(snap_nb, lines)
    end
    local json_text = notebook.serialize_ipynb(snap_nb)
    local wok, werr = util.atomic_write(write_norm, json_text)
    if not wok then
      vim.notify("pyo: failed writing " .. filepath .. ": " .. tostring(werr), vim.log.levels.ERROR)
      return
    end
    vim.notify("pyo: wrote " .. vim.fn.fnamemodify(filepath, ":~:."), vim.log.levels.INFO)
    return
  end

  if not force and (vim.bo[bufnr].readonly or (write_norm ~= "" and vim.uv.fs_stat(write_norm) ~= nil and is_file_readonly(write_norm))) then
    vim.notify("pyo: 'readonly' option is set (add ! to override): " .. filepath, vim.log.levels.ERROR)
    return
  end

  if not force and state and state.disk_sig and write_norm == state.norm_path then
    local cur_sig = stat_disk_sig(write_norm)
    if cur_sig and (cur_sig.sec ~= state.disk_sig.sec or cur_sig.nsec ~= state.disk_sig.nsec or cur_sig.size ~= state.disk_sig.size) then
      vim.notify(
        "pyo: file changed on disk since reading (use :w! to overwrite or :e! to reload): " .. filepath,
        vim.log.levels.ERROR
      )
      return
    end
  end

  if not state then
    local nb = nil
    if write_norm ~= "" and vim.uv.fs_stat(write_norm) ~= nil then
      local f = io.open(write_norm, "rb")
      if f then
        local disk_raw = f:read("*a") or ""
        f:close()
        nb = notebook.parse_ipynb(disk_raw)
      end
    end
    nb = nb or notebook.new()
    local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
    local ranges = notebook.from_plaintext(nb, lines)
    state = new_state("ipynb", bufnr, filepath, {
      norm_path = write_norm,
      nb = nb,
      plaintext_ranges = ranges,
      preview_ranges = {},
      widget_lines = {},
      pending_clear = {},
      active_cell_ids = {},
      disk_sig = stat_disk_sig(write_norm),
      saved_wrap_by_win = {},
    })
    states[bufnr] = state
    last_editing_buf = bufnr
    install_toggle_keymap(bufnr)
    attach_sync_autocmds(bufnr, state)
    lsp_bridge.attach(bufnr, filepath, lines)
    if vim.bo[bufnr].filetype == "" then
      vim.bo[bufnr].filetype = "python"
    end
  elseif state.kind ~= "ipynb" then
    M.on_buf_rename(bufnr, filepath)
    state = states[bufnr]
    if not state or state.kind ~= "ipynb" then
      return
    end
    if state.needs_header_rewrite then
      apply_pending_header_rewrite(bufnr, state)
    end
  else
    if write_norm ~= "" and write_norm ~= state.norm_path then
      M.on_buf_rename(bufnr, filepath)
    end
    if state.needs_header_rewrite then
      apply_pending_header_rewrite(bufnr, state)
    else
      M.sync_from_plaintext(bufnr)
    end
  end

  if state.kind == "ipynb" and vim.bo[bufnr].modifiable and state.nb then
    local canon_lines, canon_ranges = notebook.to_plaintext(state.nb)
    vim.api.nvim_buf_call(bufnr, function()
      local ut = vim.fn.undotree()
      local cur_lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
      if ut and (ut.seq_last or 0) > 0 and ut.seq_cur == ut.seq_last and not vim.deep_equal(cur_lines, canon_lines) then
        local view = (vim.api.nvim_get_current_buf() == bufnr) and vim.fn.winsaveview() or nil
        pcall(vim.cmd, "undojoin")
        vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, canon_lines)
        state.plaintext_ranges = canon_ranges
        if view then
          pcall(vim.fn.winrestview, view)
        end
      end
    end)
  end

  local json_text = notebook.serialize_ipynb(state.nb)
  local wok, werr = util.atomic_write(write_norm, json_text)
  if not wok then
    vim.notify("pyo: failed writing " .. filepath .. ": " .. tostring(werr), vim.log.levels.ERROR)
    return
  end
  state.disk_sig = stat_disk_sig(write_norm)
  vim.bo[bufnr].modified = false
  write_undofile(bufnr, filepath)
  state.undofile_pending_sync = true
  vim.schedule(function()
    if states[bufnr] == state then
      flush_pending_undofile(bufnr, state)
    end
  end)
  vim.api.nvim_exec_autocmds("BufWritePost", { buffer = bufnr, modeline = false })
  vim.notify("pyo: wrote " .. vim.fn.fnamemodify(filepath, ":~:."), vim.log.levels.INFO)
end

local function switch_win_to_preview(src_buf, state, win, on_error)
  prepare_src_buf_for_switch(src_buf)
  local pbuf = ensure_preview_buf(src_buf, state)
  save_win_wrap(state, win)
  state.graphics_cleared = false
  local ok, serr = safe_win_set_buf(win, pbuf)
  if not ok then
    if on_error then
      on_error()
    end
    vim.notify(serr, vim.log.levels.ERROR)
    return nil
  end
  vim.wo[win].wrap = false
  local dispatched = render_preview(src_buf, state, win)
  return pbuf, dispatched
end

--- Open src_buf directly in its view-only rendered preview buffer inside win (with optional #frag jump).
---@param src_buf integer
---@param win? integer
---@param frag? string
function M.open_preview_in_win(src_buf, win, frag)
  local state = states[src_buf]
  if not state or not vim.api.nvim_buf_is_valid(src_buf) then
    return false
  end
  win = (win and vim.api.nvim_win_is_valid(win)) and win or vim.api.nvim_get_current_win()
  state.pending_cursor = nil
  state.pending_anchor = (frag and frag ~= "") and frag or nil
  if not switch_win_to_preview(src_buf, state, win) then
    return false
  end
  if frag and frag ~= "" then
    jump_to_anchor(win, state, frag)
  else
    vim.api.nvim_win_set_cursor(win, { 1, 0 })
  end
  return true
end

--- Window-scoped toggle between raw source buffer and dedicated live-synced preview buffer.
function M.toggle_view(bufnr)
  local win = vim.api.nvim_get_current_win()
  local cur = vim.api.nvim_win_get_buf(win)

  if not preview_to_source[cur] and not states[cur] then
    if bufnr and (preview_to_source[bufnr] or states[bufnr]) then
      local bwin = vim.fn.bufwinid(bufnr)
      if bwin ~= -1 then
        cur, win = bufnr, bwin
      elseif vim.bo[cur].buftype == "" and not vim.wo[win].winfixbuf then
        cur = bufnr
      else
        vim.notify("pyo: focus a normal window to toggle view", vim.log.levels.ERROR)
        return
      end
    end
  end

  local is_preview = preview_to_source[cur] ~= nil
  local src_buf = is_preview and preview_to_source[cur] or cur
  local state = states[src_buf]
  if not state or not vim.api.nvim_buf_is_valid(src_buf) then
    if not is_preview then
      vim.notify("pyo: current file is not an .ipynb or markdown file", vim.log.levels.ERROR)
    end
    return
  end

  if not is_preview and state.kind == "ipynb" then
    M.sync_from_plaintext(src_buf)
  end

  local old_total = math.max(1, vim.api.nvim_buf_line_count(cur))
  local cur_pos = vim.api.nvim_win_get_cursor(win)
  local cur_line, cur_col0 = cur_pos[1], cur_pos[2]
  local screen_off = vim.api.nvim_win_call(win, function()
    return math.max(0, vim.fn.winline() - 1)
  end)
  local ratio = (cur_line - 1) / math.max(1, old_total - 1)
  local from_ranges = is_preview and state.preview_ranges or state.plaintext_ranges
  local target_cell_idx = (state.kind == "ipynb") and find_cell_at_line(from_ranges, cur_line) or nil

  if is_preview then
    local max_src = math.max(1, vim.api.nvim_buf_line_count(src_buf))
    local target_line, target_col0 = map_preview_to_src(state, cur_line, cur_col0, max_src, target_cell_idx, ratio)
    state.pending_cursor = nil
    local ok, serr = safe_win_set_buf(win, src_buf)
    if not ok then
      vim.notify(serr, vim.log.levels.ERROR)
      return
    end
    restore_win_wrap(state, win)
    state.active_drag = nil
    if #vim.fn.win_findbuf(cur) == 0 then
      state.graphics_cleared = true
      graphics.clear_buffer(cur)
    end
    if state.stubs_dirty and state.kind == "ipynb" then
      state.stubs_dirty = false
      render.render_plaintext_stubs(src_buf, state)
    end
    apply_switch_cursor(win, src_buf, target_line, target_col0, screen_off)
  else
    state.pending_anchor = nil
    state.pending_anchor_view = nil
    state.pending_cursor = nil
    local pbuf, dispatched = switch_win_to_preview(src_buf, state, win, function()
      restore_win_wrap(state, win)
      state.active_drag = nil
    end)
    if pbuf then
      local max_prev = math.max(1, vim.api.nvim_buf_line_count(pbuf))
      local target_line, target_col0 = map_src_to_preview(state, cur_line, cur_col0, max_prev, target_cell_idx, ratio)
      apply_switch_cursor(win, pbuf, target_line, target_col0, screen_off)
      if dispatched then
        state.pending_cursor = {
          src_line = cur_line,
          src_col0 = cur_col0,
          screen_off = screen_off,
          view = vim.api.nvim_win_call(win, vim.fn.winsaveview),
        }
      end
    end
  end
end

--- Reflow all visible preview buffers whose window width or terminal cell size changed.
function M.reflow_visible()
  local targets = {}
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_is_valid(win) then
      local pbuf = vim.api.nvim_win_get_buf(win)
      local src_buf = preview_to_source[pbuf]
      local state = src_buf and states[src_buf]
      if state then
        local w = markdown.compute_width(win, M.opts)
        local cur = targets[src_buf]
        if not cur then
          targets[src_buf] = { win = win, width = w, state = state }
        elseif w < cur.width then
          cur.width = w
          cur.win = win
        end
      end
    end
  end
  if next(targets) == nil then
    return
  end
  local cs = graphics.refresh_cell_size()
  for src_buf, t in pairs(targets) do
    if t.width ~= t.state.rendered_width
      or cs.cell_w ~= t.state.rendered_cell_w
      or cs.cell_h ~= t.state.rendered_cell_h then
      render_preview(src_buf, t.state, t.win)
    end
  end
end

local function rerender_visible_previews()
  local rendered_srcs = {}
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_is_valid(win) then
      local pbuf = vim.api.nvim_win_get_buf(win)
      local src_buf = preview_to_source[pbuf]
      local state = src_buf and states[src_buf]
      if state and not rendered_srcs[src_buf] then
        rendered_srcs[src_buf] = true
        render_preview(src_buf, state, nil)
      end
    end
  end
end

local function count_buffer_math(src_buf, state)
  if state.kind == "markdown" then
    local raw = vim.api.nvim_buf_get_lines(src_buf, 0, -1, false)
    local total = markdown.count_math_blocks(raw)
    state.math_count = total
    return total
  end
  M.sync_from_plaintext(src_buf)
  local total = 0
  for _, cell in ipairs((state.nb and state.nb.cells) or {}) do
    if cell.cell_type == "markdown" then
      local src = cell.source or ""
      if src:sub(-1) == "\n" then
        src = src:sub(1, -2)
      end
      local lines = (src == "") and {} or vim.split(src, "\n", { plain = true })
      total = total + markdown.count_math_blocks(lines)
    end
  end
  state.math_count = total
  return total
end

function M.get_latex_scale()
  return latex_default_scale
end

function M.get_inline_latex_scale()
  return latex_inline_scale
end

function M.get_latex_bounds()
  return latex_min_scale, latex_max_scale
end

function M.rerender_visible()
  rerender_visible_previews()
end

local function clamp_latex_scale(size)
  local clean = util.finite_num(tonumber(size))
  return clean and math.max(latex_min_scale, math.min(latex_max_scale, clean)) or nil
end

--- Set session-wide default LaTeX scale and refresh visible previews.
function M.set_latex_scale(size)
  local clamped = clamp_latex_scale(size)
  if not clamped then
    return
  end
  latex_default_scale = clamped
  for _, st in pairs(states) do
    st.latex_sizes = {}
  end
  rerender_visible_previews()
end

--- Set session-wide inline ($...$) LaTeX scale and refresh visible previews.
function M.set_inline_latex_scale(size)
  local clamped = clamp_latex_scale(size)
  if not clamped then
    return
  end
  latex_inline_scale = clamped
  rerender_visible_previews()
end

--- Set per-block LaTeX scale override for numbered math block idx in src_buf.
---@return boolean, string|nil
function M.set_latex_block_scale(src_buf, idx, size)
  local clean = util.finite_num(tonumber(size))
  if not clean then
    return false, "pyo: invalid LaTeX scale"
  end
  local state = states[src_buf]
  if not state then
    return false, "pyo: current file is not an .ipynb or markdown file"
  end
  local total = count_buffer_math(src_buf, state)
  if total == 0 then
    return false, "pyo: current file has no LaTeX blocks"
  end
  if idx < 1 or idx > total then
    return false, string.format("pyo: LaTeX block %d out of range (1..%d)", idx, total)
  end
  state.latex_sizes[idx] = math.max(latex_min_scale, math.min(latex_max_scale, clean))
  if preview_visible(state) then
    render_preview(src_buf, state, nil)
  end
  return true, nil
end

--- Clear cached rendered headings/math and re-render visible previews on theme change.
function M.on_colorscheme()
  graphics.refresh_highlights()
  render.clear_render_caches()
  driver.clear_cache(false)
  rerender_visible_previews()
end

function M.on_buf_unload(bufnr)
  local state = states[bufnr]
  if not state then
    return
  end
  flush_pending_undofile(bufnr, state)
  stop_timer_field(state, "sync_timer")
  stop_timer_field(state, "preview_timer")
  stop_widget_timers(state)
  state.active_drag = nil
  if state.kind == "ipynb" then
    lsp_bridge.detach(bufnr)
  end
  pcall(vim.api.nvim_del_augroup_by_name, "PyoSync_" .. bufnr)
  if state.filepath and state.filepath ~= "" then
    widgets.clear_notebook(state.filepath)
  end

  local pbuf = state.preview_buf
  if pbuf and vim.api.nvim_buf_is_valid(pbuf) then
    clear_preview_resources(pbuf)
    pcall(vim.api.nvim_buf_delete, pbuf, { force = true })
  elseif pbuf then
    preview_to_source[pbuf] = nil
  end

  render.clear_all(bufnr)
  states[bufnr] = nil
end

local function find_buffers_for_notebook(notebook_path)
  local norm = canonical_path(notebook_path)
  local out = {}
  for bufnr, st in pairs(states) do
    if st.kind == "ipynb" and st.norm_path == norm and vim.api.nvim_buf_is_valid(bufnr) then
      table.insert(out, { bufnr = bufnr, state = st })
    end
  end
  return out
end

local function find_cell_by_id(nb, cell_id)
  if not nb or not cell_id then
    return nil
  end
  for _, c in ipairs(nb.cells or {}) do
    if c.id == cell_id then
      return c
    end
  end
  return nil
end

--- Mark queued code cells pending batch execution and refresh stubs/preview.
---@param src_buf integer
---@param cell_nums integer[]
function M.mark_cells_queued(src_buf, cell_nums)
  local st = states[src_buf]
  if not st or st.kind ~= "ipynb" or not st.nb or type(cell_nums) ~= "table" or #cell_nums == 0 then
    return
  end
  local changed = false
  for _, cn in ipairs(cell_nums) do
    local cell = notebook.get_code_cell(st.nb, cn)
    if cell and cell.status ~= "running" and cell.status ~= "queued" then
      cell.status = "queued"
      changed = true
    end
  end
  st.batch_stats = (#cell_nums > 1) and { total = #cell_nums, ok = 0, err = 0 } or nil
  if changed then
    sync_or_mark_stubs(src_buf, st)
    if preview_visible(st) then
      schedule_preview_render(src_buf, st, { sync_plaintext = false })
    end
  end
end

local function reset_running_cells(notebook_path, force_refresh)
  local list
  if notebook_path then
    list = find_buffers_for_notebook(notebook_path)
  else
    list = {}
    for bufnr, st in pairs(states) do
      if st.kind == "ipynb" and vim.api.nvim_buf_is_valid(bufnr) then
        table.insert(list, { bufnr = bufnr, state = st })
      end
    end
  end
  for _, entry in ipairs(list) do
    local st = entry.state
    local changed = (force_refresh == true)
    st.batch_stats = nil
    if force_refresh then
      st.pending_clear = {}
      st.active_cell_ids = {}
    end
    for _, cell in ipairs((st.nb and st.nb.cells) or {}) do
      if cell.status == "running" or cell.status == "queued" then
        cell.status = "idle"
        changed = true
      end
    end
    if changed then
      st.active_cell_ids = {}
      render.render_plaintext_stubs(entry.bufnr, st)
      if preview_visible(st) then
        render_preview(entry.bufnr, st, nil)
      end
    end
  end
end

local function handle_cell_event(ev, kind)
  for _, entry in ipairs(find_buffers_for_notebook(ev.notebook)) do
    local st, src_buf = entry.state, entry.bufnr
    st.active_cell_ids = st.active_cell_ids or {}
    local cell = nil
    if kind == "cell_status" and ev.status == "running" then
      cell = ev.cell_num and notebook.get_code_cell(st.nb, ev.cell_num) or nil
      if cell and cell.id and ev.cell_num then
        st.active_cell_ids[ev.cell_num] = cell.id
      end
    else
      local cid = ev.cell_num and st.active_cell_ids[ev.cell_num] or nil
      cell = (cid and find_cell_by_id(st.nb, cid))
        or (ev.cell_num and notebook.get_code_cell(st.nb, ev.cell_num) or nil)
    end
    if cell then
      local updated, dirtied = false, false
      if kind == "cell_status" then
        cell.status = ev.status or "idle"
        if ev.status == "running" then
          cell.elapsed_ms = nil
          st.pending_clear[ev.cell_num] = true
        else
          st.active_cell_ids[ev.cell_num] = nil
          if st.pending_clear[ev.cell_num] then
            cell.outputs, st.pending_clear[ev.cell_num] = {}, nil
          end
          if type(ev.execution_count) == "number" then
            cell.execution_count = ev.execution_count
          end
          cell.elapsed_ms = type(ev.elapsed_ms) == "number" and ev.elapsed_ms or nil
          if st.batch_stats then
            if ev.status == "ok" then
              st.batch_stats.ok = st.batch_stats.ok + 1
            else
              st.batch_stats.err = st.batch_stats.err + 1
            end
          end
          dirtied = true
        end
        updated = true
      elseif kind == "cell_clear_output" then
        if ev.wait then
          st.pending_clear[ev.cell_num] = true
        else
          cell.outputs, st.pending_clear[ev.cell_num], updated, dirtied = {}, nil, true, true
        end
      elseif kind == "cell_output" and ev.output then
        if st.pending_clear[ev.cell_num] then
          cell.outputs, st.pending_clear[ev.cell_num] = {}, nil
        end
        local outs = cell.outputs
        local last = outs[#outs]
        if ev.output.output_type == "stream"
          and last and last.output_type == "stream"
          and last.name == ev.output.name
          and type(last.text) == "string"
          and type(ev.output.text) == "string" then
          last.text = last.text .. ev.output.text
        else
          table.insert(outs, ev.output)
        end
        updated, dirtied = true, true
      end

      if dirtied and (M.opts or {}).dirty_on_execute == true and vim.api.nvim_buf_is_valid(src_buf) then
        vim.bo[src_buf].modified = true
      end
      if updated then
        sync_or_mark_stubs(src_buf, st)
        if preview_visible(st) then
          schedule_preview_render(src_buf, st, { sync_plaintext = false })
        end
      end
    end
  end
end

local input_handler = nil

function M._set_input_handler(fn)
  input_handler = fn
end

function M.on_server_event(ev)
  local kind = ev.event
  if kind == "server_exited" or kind == "server_stopped" then
    widgets.clear_all()
    reset_running_cells(nil, false)
    return
  elseif kind == "input_request" and type(ev.notebook) == "string" and ev.notebook ~= "" then
    vim.schedule(function()
      local prompt = tostring(ev.prompt or "")
      if prompt == "" then
        prompt = "Input: "
      end
      local val, cancelled = "", false
      if type(input_handler) == "function" then
        local ok_h, res_h = pcall(input_handler, prompt, ev.password == true, ev)
        if not ok_h then
          cancelled = true
        elseif res_h ~= nil then
          val = tostring(res_h)
        end
      elseif #vim.api.nvim_list_uis() > 0 then
        if ev.password then
          local ok_in, res_in = pcall(vim.fn.inputsecret, prompt)
          if not ok_in then
            cancelled = true
          elseif res_in ~= nil then
            val = tostring(res_in)
          end
        else
          local sentinel = "\0PYO_INPUT_CANCELLED\0"
          local ok_in, res_in = pcall(vim.fn.input, { prompt = prompt, cancelreturn = sentinel })
          if not ok_in or res_in == sentinel then
            cancelled = true
          elseif res_in ~= nil then
            val = tostring(res_in)
          end
        end
      end
      if cancelled then
        server.interrupt(ev.notebook)
      else
        server.send_input_reply(ev.notebook, ev.input_id or "", val)
      end
    end)
    return
  elseif kind == "kernel_started" and ev.notebook then
    vim.notify("pyo: kernel ready (" .. tostring(ev.python or "python") .. ")", vim.log.levels.INFO)
    return
  elseif (kind == "kernel_interrupted" or kind == "kernel_restarted") and ev.notebook then
    local restarted = (kind == "kernel_restarted")
    if restarted then
      widgets.clear_notebook(ev.notebook)
    end
    reset_running_cells(ev.notebook, restarted)
    vim.notify(restarted and "pyo: kernel restarted" or "pyo: kernel interrupted", vim.log.levels.INFO)
    return
  elseif kind == "ephemeral_venv_ready" and ev.notebook then
    lsp_bridge.refresh_python_env(ev.repo_root or ev.notebook, ev.python, true)
    vim.notify("pyo: ephemeral venv ready (" .. vim.fn.fnamemodify(ev.repo_root or "", ":t") .. ")", vim.log.levels.INFO)
    return
  elseif kind == "install_done" and ev.ok == true then
    lsp_bridge.refresh_python_env(ev.notebook or ev.repo_root, nil, true)
    return
  elseif kind == "batch_done" and ev.notebook then
    for _, entry in ipairs(find_buffers_for_notebook(ev.notebook)) do
      local st = entry.state
      local cleared = false
      for _, cell in ipairs((st.nb and st.nb.cells) or {}) do
        if cell.status == "queued" then
          cell.status = "idle"
          cleared = true
        end
      end
      if cleared then
        sync_or_mark_stubs(entry.bufnr, st)
        if preview_visible(st) then
          schedule_preview_render(entry.bufnr, st, { sync_plaintext = false })
        end
      end
      local bs = st.batch_stats
      st.batch_stats = nil
      if bs and bs.total > 1 then
        if bs.err > 0 then
          vim.notify(string.format("pyo: finished %d cells (%d ok, %d error)", bs.total, bs.ok, bs.err), vim.log.levels.WARN)
        else
          vim.notify(string.format("pyo: finished %d cells (%d ok)", bs.total, bs.ok), vim.log.levels.INFO)
        end
      end
    end
    return
  elseif kind == "deps_resolved" and ev.notebook then
    vim.notify(string.format("pyo: auto-running deps [%s] before [%s]", table.concat(ev.deps or {}, ", "), table.concat(ev.targets or {}, ", ")), vim.log.levels.INFO)
    return
  elseif kind == "status_info" or kind == "server_warn" or kind == "install_done" or kind == "root_prepared" or not ev.notebook then
    return
  elseif kind == "comm_open" then
    widgets.handle_comm_open(ev.notebook, ev.comm_id, ev.target_name, ev.state)
    return
  elseif kind == "comm_close" then
    widgets.handle_comm_close(ev.notebook, ev.comm_id)
    return
  elseif kind == "comm_msg" then
    local model = widgets.handle_comm_msg(ev.notebook, ev.comm_id, ev.method, ev.state, ev.content)
    if model then
      for _, entry in ipairs(find_buffers_for_notebook(ev.notebook)) do
        sync_or_mark_stubs(entry.bufnr, entry.state)
        if preview_visible(entry.state) then
          if model.model_name == "OutputModel" or not render.patch_widget_lines(entry.state.preview_buf, entry.state, ev.comm_id) then
            schedule_preview_render(entry.bufnr, entry.state, { sync_plaintext = false })
          end
        end
      end
    end
    return
  end

  handle_cell_event(ev, kind)
end

return M
