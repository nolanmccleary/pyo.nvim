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
local widgets = require("pyo.widgets")

local M = {}

M.opts = {}

local install_toggle_keymap
local states = {} -- src_buf -> state
local preview_to_source = {} -- preview_buf -> src_buf
local last_editing_buf = nil
local prewarm_timer = nil
local latex_default_scale = 1.0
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

local function finite_num(v, fallback)
  local n = tonumber(v)
  if not n or n ~= n or math.abs(n) == math.huge then
    return fallback
  end
  return n
end

function M.setup(opts)
  M.opts = opts or {}
  local l = M.opts.latex or {}
  local min_s = finite_num(l.min_scale, 0.5)
  local max_s = finite_num(l.max_scale, 3.0)
  if min_s <= 0 then
    min_s = 0.1
  end
  if max_s < min_s then
    max_s = min_s
  end
  latex_min_scale = min_s
  latex_max_scale = max_s
  local def_s = finite_num(l.default_scale, 1.0)
  latex_default_scale = math.max(min_s, math.min(max_s, def_s))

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

function M.all_states()
  return states
end

local function preview_visible(state)
  local pbuf = state and state.preview_buf
  return pbuf ~= nil
    and vim.api.nvim_buf_is_valid(pbuf)
    and #vim.fn.win_findbuf(pbuf) > 0
end

function M.stop_prewarm_timer()
  if prewarm_timer then
    pcall(function()
      prewarm_timer:stop()
      prewarm_timer:close()
    end)
    prewarm_timer = nil
  end
end

local function schedule_driver_prewarm()
  if (M.opts.driver or {}).enabled == false then
    return
  end
  M.stop_prewarm_timer()
  local uv = vim.uv or vim.loop
  local timer = uv and uv.new_timer()
  if timer then
    prewarm_timer = timer
    timer:start(80, 0, vim.schedule_wrap(function()
      if prewarm_timer == timer then
        M.stop_prewarm_timer()
      end
      driver.prewarm()
    end))
  else
    driver.prewarm()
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

--- Return (src_bufnr, state) for the current .ipynb notebook (errors if not .ipynb).
function M.get_target_notebook()
  local cur = vim.api.nvim_get_current_buf()
  local src = preview_to_source[cur] or cur
  if states[src] and states[src].kind == "ipynb" then
    return src, states[src]
  end
  if vim.bo[cur].buftype == "" then
    return nil, "pyo: current file is not an .ipynb notebook"
  end
  if last_editing_buf and vim.api.nvim_buf_is_valid(last_editing_buf)
    and states[last_editing_buf] and states[last_editing_buf].kind == "ipynb" then
    return last_editing_buf, states[last_editing_buf]
  end
  return nil, "pyo: current file is not an .ipynb notebook"
end

--- Return (src_bufnr, state) for the current .ipynb or .md/.markdown buffer.
function M.get_target_viewable()
  local cur = vim.api.nvim_get_current_buf()
  local src = preview_to_source[cur] or cur
  if states[src] then
    return src, states[src]
  end
  if vim.bo[cur].buftype == "" then
    return nil, "pyo: current file is not an .ipynb or markdown file"
  end
  if last_editing_buf and vim.api.nvim_buf_is_valid(last_editing_buf) and states[last_editing_buf] then
    return last_editing_buf, states[last_editing_buf]
  end
  return nil, "pyo: current file is not an .ipynb or markdown file"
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

local function atomic_write_file(filepath, content)
  local uv = vim.uv or vim.loop
  local target = (uv and uv.fs_realpath and uv.fs_realpath(filepath)) or filepath
  local dir = vim.fn.fnamemodify(target, ":h")
  if dir ~= "" and vim.fn.isdirectory(dir) ~= 1 then
    local mk_ok, mk_err = pcall(vim.fn.mkdir, dir, "p")
    if not mk_ok then
      return false, tostring(mk_err)
    end
  end
  local tmp_path = string.format("%s.pyo.tmp.%d.%d", target, vim.fn.getpid(), math.random(100000, 999999))
  local f, err = io.open(tmp_path, "wb")
  if not f then
    return false, tostring(err)
  end
  local wok, werr = f:write(content)
  local cok, cerr = f:close()
  if not wok or not cok then
    pcall(os.remove, tmp_path)
    return false, tostring(werr or cerr or "write/close failed")
  end
  local rok, rerr = os.rename(tmp_path, target)
  if not rok then
    pcall(os.remove, tmp_path)
    return false, tostring(rerr or "rename failed")
  end
  return true, nil
end

local function url_decode(s)
  return (tostring(s or ""):gsub("%%(%x%x)", function(hex)
    return string.char(tonumber(hex, 16))
  end))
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
  local dec = url_decode(frag)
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

local function open_external(target)
  if vim.ui and type(vim.ui.open) == "function" then
    vim.ui.open(target)
  elseif vim.fn.has("mac") == 1 then
    vim.fn.jobstart({ "open", target }, { detach = true })
  elseif vim.fn.has("win32") == 1 then
    vim.fn.jobstart({ "cmd.exe", "/c", "start", "", target }, { detach = true })
  else
    vim.fn.jobstart({ "xdg-open", target }, { detach = true })
  end
end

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
    open_external(url)
    return
  end

  if url:sub(1, 1) == "#" then
    local frag = url:sub(2)
    local win = vim.api.nvim_get_current_win()
    local target_line = resolve_anchor_line(state, frag)
    if target_line and state and state.preview_buf then
      vim.cmd("normal! m'")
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
  path_part = url_decode(path_part)
  if path_part == "" then
    return
  end

  local is_abs = path_part:sub(1, 1) == "/" or path_part:match("^%a:[/\\]") ~= nil
  local base_dir = (state and state.filepath and state.filepath ~= "")
    and vim.fn.fnamemodify(state.filepath, ":p:h")
    or vim.fn.getcwd()
  local joined = is_abs and path_part or (base_dir .. "/" .. path_part)
  local abs_path = vim.fn.fnamemodify(joined, ":p")

  local uv = vim.uv or vim.loop
  local stat = (uv and uv.fs_stat) and uv.fs_stat(abs_path) or nil
  if not stat or stat.type == "directory" then
    vim.notify("pyo: link target not found: " .. abs_path, vim.log.levels.WARN)
    return
  end

  local ext = (abs_path:match("%.([^./\\]+)$") or ""):lower()
  if ext == "ipynb" or ext == "md" or ext == "markdown" then
    vim.cmd("normal! m'")
    local cur_win = vim.api.nvim_get_current_win()
    if vim.wo[cur_win].winfixbuf then
      vim.notify("pyo: current window has winfixbuf enabled", vim.log.levels.ERROR)
      return
    end
    restore_win_wrap(state, cur_win)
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

  if EXTERNAL_MEDIA_EXTS[ext] then
    open_external(abs_path)
    return
  end

  local cur_win = vim.api.nvim_get_current_win()
  if vim.wo[cur_win].winfixbuf then
    vim.notify("pyo: current window has winfixbuf enabled", vim.log.levels.ERROR)
    return
  end
  restore_win_wrap(state, cur_win)
  vim.cmd("normal! m'")
  vim.cmd("edit " .. vim.fn.fnameescape(abs_path))
end

function M.sync_from_plaintext(src_buf)
  local state = states[src_buf]
  if not state or state.kind ~= "ipynb" or not vim.api.nvim_buf_is_valid(src_buf) then
    return
  end
  local lines = vim.api.nvim_buf_get_lines(src_buf, 0, -1, false)
  state.plaintext_ranges = notebook.from_plaintext(state.nb, lines)
end

local function stop_preview_timer(state)
  if state and state.preview_timer then
    pcall(function()
      state.preview_timer:stop()
      state.preview_timer:close()
    end)
    state.preview_timer = nil
  end
end

local function stop_widget_timer(state, comm_id)
  local entry = state and state.widget_timers and state.widget_timers[comm_id]
  if entry then
    pcall(function()
      if entry.timer then
        entry.timer:stop()
        entry.timer:close()
      end
    end)
    state.widget_timers[comm_id] = nil
  end
end

local function stop_widget_timers(state)
  if not state or not state.widget_timers then
    return
  end
  for cid, _ in pairs(state.widget_timers) do
    stop_widget_timer(state, cid)
  end
end

local schedule_preview_render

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

  local view = nil
  local viewport = nil
  if pwin ~= -1 and vim.api.nvim_win_is_valid(pwin) then
    view = vim.api.nvim_win_call(pwin, vim.fn.winsaveview)
    local top_l = (view and view.topline) or 1
    viewport = {
      top_line = top_l,
      bot_line = top_l + vim.api.nvim_win_get_height(pwin),
    }
  end

  state.render_gen = (state.render_gen or 0) + 1

  if state.kind == "markdown" then
    state.raw_lines = vim.api.nvim_buf_get_lines(src_buf, 0, -1, false)
  elseif opts.sync_plaintext ~= false then
    M.sync_from_plaintext(src_buf)
  end

  local pending_blocks
  state.graphics_cleared = false
  if state.kind == "markdown" then
    pending_blocks = render.render_markdown_buffer(pbuf, state, M.opts, pwin, latex_default_scale)
  else
    pending_blocks = render.render_buffer(pbuf, state, M.opts, pwin, latex_default_scale)
  end
  vim.bo[pbuf].modified = false

  local dispatched = false
  if pending_blocks and #pending_blocks > 0 then
    dispatched = driver.request_blocks(pending_blocks, state.rendered_cell_w, state.rendered_cell_h, function()
      if not vim.api.nvim_buf_is_valid(src_buf) then
        return
      end
      if states[src_buf] ~= state or state.preview_buf ~= pbuf then
        return
      end
      if not preview_visible(state) then
        return
      end
      schedule_preview_render(src_buf, state, { sync_plaintext = false })
    end, viewport)
  end

  if pwin ~= -1 and vim.api.nvim_win_is_valid(pwin) then
    if state.pending_anchor then
      jump_to_anchor(pwin, state, state.pending_anchor)
      if not dispatched then
        state.pending_anchor = nil
      end
    elseif view then
      local new_total = math.max(1, vim.api.nvim_buf_line_count(pbuf))
      view.lnum = math.max(1, math.min(new_total, view.lnum))
      view.topline = math.max(1, math.min(new_total, view.topline))
      vim.api.nvim_win_call(pwin, function()
        vim.fn.winrestview(view)
      end)
    end
  elseif not dispatched then
    state.pending_anchor = nil
  end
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
  local uv = vim.uv or vim.loop
  local timer = uv and uv.new_timer()
  if not timer then
    local sync_pt = state.pending_sync_plaintext == true
    state.pending_sync_plaintext = false
    vim.schedule(function()
      if vim.api.nvim_buf_is_valid(src_buf) and states[src_buf] == state and preview_visible(state) then
        render_preview(src_buf, state, nil, { sync_plaintext = sync_pt })
      end
    end)
    return
  end
  state.preview_timer = timer
  timer:start(16, 0, vim.schedule_wrap(function()
    if state.preview_timer == timer then
      stop_preview_timer(state)
    else
      pcall(function()
        timer:stop()
        timer:close()
      end)
      return
    end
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
        local uv = vim.uv or vim.loop
        local timer = uv and uv.new_timer()
        if not timer then
          server.send_comm_update(state.filepath, winfo.comm_id, payload)
        else
          slot = { timer = timer, payload = payload }
          state.widget_timers[winfo.comm_id] = slot
          timer:start(30, 0, vim.schedule_wrap(function()
            local cur_slot = state.widget_timers and state.widget_timers[winfo.comm_id]
            local final_payload = cur_slot and cur_slot.payload or payload
            stop_widget_timer(state, winfo.comm_id)
            if states[src_buf] == state then
              server.send_comm_update(state.filepath, winfo.comm_id, final_payload)
            end
          end))
        end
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

local function attach_rendered_keymaps(preview_buf, kind)
  local cr_fallback = vim.api.nvim_replace_termcodes("<CR>", true, false, true)
  local gx_fallback = vim.api.nvim_replace_termcodes("gx", true, false, true)
  local gf_fallback = vim.api.nvim_replace_termcodes("gf", true, false, true)
  local mouse_fallback = vim.api.nvim_replace_termcodes("<LeftMouse>", true, false, true)
  local drag_fallback = vim.api.nvim_replace_termcodes("<LeftDrag>", true, false, true)
  local release_fallback = vim.api.nvim_replace_termcodes("<LeftRelease>", true, false, true)

  local function open_cursor_link(exact_only)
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

  vim.keymap.set("n", "gx", function()
    if open_cursor_link(false) then
      return ""
    end
    return gx_fallback
  end, { buffer = preview_buf, expr = true, silent = true, desc = "Pyo follow link (gx)" })

  vim.keymap.set("n", "gf", function()
    if open_cursor_link(false) then
      return ""
    end
    return gf_fallback
  end, { buffer = preview_buf, expr = true, silent = true, desc = "Pyo follow link (gf)" })

  vim.keymap.set("n", "<LeftMouse>", function()
    local src_buf = preview_to_source[preview_buf]
    local state = src_buf and states[src_buf]
    if state then
      state.active_drag = nil
    end
    local pos = vim.fn.getmousepos()
    if state and pos.winid == vim.api.nvim_get_current_win() and pos.line >= 1 then
      if kind == "ipynb" then
        local winfo = (state.widget_lines or {})[pos.line]
        if winfo then
          local text_vcol = compute_win_text_vcol(pos.winid, pos)
          if winfo.kind == "slider" then
            if text_vcol >= winfo.track_start_vcol - 1 and text_vcol <= winfo.track_end_vcol + 1 then
              state.active_drag = {
                winid = pos.winid,
                line = pos.line,
                comm_id = winfo.comm_id,
              }
              pcall(vim.api.nvim_win_set_cursor, pos.winid, { pos.line, math.max(0, text_vcol - 1) })
              vim.schedule(function()
                trigger_widget_action(preview_buf, "click", text_vcol, pos.line)
              end)
              return ""
            end
            return mouse_fallback
          end
          pcall(vim.api.nvim_win_set_cursor, pos.winid, { pos.line, math.max(0, text_vcol - 1) })
          vim.schedule(function()
            trigger_widget_action(preview_buf, "click", text_vcol, pos.line)
          end)
          return ""
        end
      end
      if pos.column and pos.column >= 1 then
        local col0 = pos.column - 1
        local url = find_link_at(state, pos.line, col0, true)
        if url then
          pcall(vim.api.nvim_win_set_cursor, pos.winid, { pos.line, col0 })
          vim.schedule(function()
            open_link(state, url)
          end)
          return ""
        end
      end
    end
    return mouse_fallback
  end, { buffer = preview_buf, expr = true, silent = true, desc = "Pyo widget/link mouse click" })

  if kind == "ipynb" then
    vim.keymap.set({ "n", "v", "x" }, "<LeftDrag>", function()
      local src_buf = preview_to_source[preview_buf]
      local state = src_buf and states[src_buf]
      local drag = state and state.active_drag
      if drag and vim.api.nvim_win_is_valid(drag.winid) then
        local winfo = (state.widget_lines or {})[drag.line]
        if not winfo or winfo.comm_id ~= drag.comm_id then
          state.active_drag = nil
          return drag_fallback
        end
        local pos = vim.fn.getmousepos()
        local text_vcol = compute_win_text_vcol(drag.winid, pos)
        vim.schedule(function()
          trigger_widget_action(preview_buf, "drag", text_vcol, drag.line)
        end)
        return ""
      end
      return drag_fallback
    end, { buffer = preview_buf, expr = true, silent = true, desc = "Pyo slider drag" })

    vim.keymap.set({ "n", "v", "x" }, "<LeftRelease>", function()
      local src_buf = preview_to_source[preview_buf]
      local state = src_buf and states[src_buf]
      local drag = state and state.active_drag
      if drag then
        state.active_drag = nil
        vim.schedule(function()
          flush_widget_timer(src_buf, state, drag.comm_id)
        end)
        return ""
      end
      return release_fallback
    end, { buffer = preview_buf, expr = true, silent = true, desc = "Pyo slider drag release" })
  end

  if kind == "markdown" then
    vim.keymap.set("n", "<CR>", function()
      if open_cursor_link(false) then
        return ""
      end
      return cr_fallback
    end, { buffer = preview_buf, expr = true, silent = true, desc = "Pyo open link" })
    return
  end

  local function map_motion(lhs, action, fallback)
    vim.keymap.set("n", lhs, function()
      local src_buf = preview_to_source[preview_buf]
      local state = src_buf and states[src_buf]
      if not state then
        return fallback
      end
      local cursor = vim.api.nvim_win_get_cursor(0)
      local line_nr = cursor[1]
      if (state.widget_lines or {})[line_nr] then
        vim.schedule(function()
          trigger_widget_action(preview_buf, action)
        end)
        return ""
      end
      if lhs == "<CR>" then
        local url = find_link_at(state, line_nr, cursor[2], false)
        if url then
          vim.schedule(function()
            open_link(state, url)
          end)
          return ""
        end
      end
      return fallback
    end, { buffer = preview_buf, expr = true, silent = true, desc = "Pyo widget / link / motion" })
  end

  map_motion("h", "dec", "h")
  map_motion("l", "inc", "l")
  map_motion("<Left>", "dec", vim.api.nvim_replace_termcodes("<Left>", true, false, true))
  map_motion("<Right>", "inc", vim.api.nvim_replace_termcodes("<Right>", true, false, true))
  map_motion("-", "dec", "-")
  map_motion("+", "inc", "+")
  map_motion("H", "dec_big", "H")
  map_motion("L", "inc_big", "L")
  map_motion("<CR>", "toggle", cr_fallback)
  map_motion("<Space>", "toggle", " ")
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

local function ensure_preview_buf(src_buf, state)
  if state.preview_buf and vim.api.nvim_buf_is_valid(state.preview_buf) then
    return state.preview_buf
  end

  local pbuf = vim.api.nvim_create_buf(false, true)
  vim.bo[pbuf].buftype = "nofile"
  vim.bo[pbuf].bufhidden = "hide"
  vim.bo[pbuf].swapfile = false
  vim.bo[pbuf].buflisted = false
  vim.bo[pbuf].modifiable = false
  vim.bo[pbuf].readonly = true
  vim.bo[pbuf].filetype = "pyo_preview"

  local pname = string.format("pyo://preview/%d/%s", src_buf, vim.fn.fnamemodify(state.filepath or "doc", ":t"))
  pcall(vim.api.nvim_buf_set_name, pbuf, pname)

  preview_to_source[pbuf] = src_buf
  state.preview_buf = pbuf

  install_toggle_keymap(pbuf)
  attach_rendered_keymaps(pbuf, state.kind)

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
      pcall(vim.api.nvim_del_augroup_by_name, "PyoPreview_" .. pbuf)
      graphics.clear_buffer(pbuf)
      render.clear_all(pbuf)
      preview_to_source[pbuf] = nil
      if state.preview_buf == pbuf then
        state.preview_buf = nil
      end
    end,
  })

  return pbuf
end

local function stop_sync_timer(state)
  if state and state.sync_timer then
    pcall(function()
      state.sync_timer:stop()
      state.sync_timer:close()
    end)
    state.sync_timer = nil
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
      local need_work = (state.kind == "ipynb") or preview_visible(state)
      if not need_work then
        return
      end
      stop_sync_timer(state)
      local uv = vim.uv or vim.loop
      local timer = uv and uv.new_timer()
      if timer then
        state.sync_timer = timer
        timer:start(120, 0, vim.schedule_wrap(function()
          if state.sync_timer == timer then
            stop_sync_timer(state)
          end
          flush_sync()
        end))
      end
    end,
  })

  vim.api.nvim_create_autocmd({ "InsertLeave", "BufWritePost" }, {
    group = aug,
    buffer = src_buf,
    callback = function()
      if states[src_buf] ~= state then
        return
      end
      stop_sync_timer(state)
      flush_sync()
    end,
  })
end

function M.attach_markdown(bufnr, filepath)
  if not vim.api.nvim_buf_is_valid(bufnr) or preview_to_source[bufnr] then
    return
  end
  if not states[bufnr] then
    states[bufnr] = {
      kind = "markdown",
      bufnr = bufnr,
      filepath = filepath,
      norm_path = vim.fs.normalize(filepath),
      raw_lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false),
      link_lines = {},
      link_spans = {},
      anchors = {},
      graphics_cleared = false,
      pending_anchor = nil,
      latex_sizes = {},
      math_count = 0,
      preview_buf = nil,
      render_gen = 0,
      rendered_width = nil,
      rendered_cell_w = nil,
      rendered_cell_h = nil,
    }
  else
    states[bufnr].filepath = filepath
    states[bufnr].norm_path = vim.fs.normalize(filepath)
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

local function convert_markdown_lines_to_nb(lines)
  local nb = assert(notebook.parse_ipynb(""))
  local has_headers = false
  for _, l in ipairs(lines or {}) do
    if notebook.match_cell_header(l) ~= nil then
      has_headers = true
      break
    end
  end
  if has_headers then
    local ranges = notebook.from_plaintext(nb, lines)
    return nb, ranges
  end
  local md_src = table.concat(lines or {}, "\n")
  if md_src ~= "" then
    nb.cells = {
      {
        cell_type = "markdown",
        code_num = nil,
        metadata = vim.empty_dict(),
        source = md_src,
        outputs = {},
        status = "idle",
        extra = {},
      },
    }
  end
  local pt_lines, ranges = notebook.to_plaintext(nb)
  return nb, ranges, pt_lines
end

function M.on_buf_read(bufnr, filepath)
  local prev_ro = vim.bo[bufnr].readonly and (vim.b[bufnr].pyo_read_failed ~= true)
  vim.b[bufnr].pyo_read_failed = nil
  local raw = ""
  local uv = vim.uv or vim.loop
  local fstat = (uv and uv.fs_stat) and uv.fs_stat(filepath) or nil
  local exists = (fstat ~= nil) or (vim.fn.filereadable(filepath) == 1)
  if fstat and fstat.type == "directory" then
    lock_failed_read_buf(bufnr)
    vim.notify("pyo: cannot open directory as notebook: " .. filepath, vim.log.levels.ERROR)
    return
  end
  if exists then
    local f, err = io.open(filepath, "rb")
    if not f then
      lock_failed_read_buf(bufnr)
      vim.notify("pyo: failed to read " .. filepath .. ": " .. tostring(err), vim.log.levels.ERROR)
      return
    end
    raw = f:read("*a") or ""
    f:close()
  end

  local nb, perr = notebook.parse_ipynb(raw)
  if not nb then
    lock_failed_read_buf(bufnr)
    vim.notify("pyo: " .. tostring(perr), vim.log.levels.ERROR)
    return
  end

  local prev = states[bufnr]
  if prev then
    stop_sync_timer(prev)
  end

  local state = prev or {
    kind = "ipynb",
    bufnr = bufnr,
    widget_lines = {},
    link_lines = {},
    link_spans = {},
    anchors = {},
    graphics_cleared = false,
    pending_anchor = nil,
    pending_clear = {},
    latex_sizes = {},
    math_count = 0,
    preview_buf = nil,
    render_gen = 0,
    rendered_width = nil,
    rendered_cell_w = nil,
    rendered_cell_h = nil,
    saved_wrap_by_win = {},
  }
  state.kind = "ipynb"
  state.bufnr = bufnr
  state.filepath = filepath
  state.norm_path = vim.fs.normalize(filepath)
  state.nb = nb
  state.preview_ranges = {}
  state.pending_clear = {}
  states[bufnr] = state
  last_editing_buf = bufnr

  local lines, ranges = notebook.to_plaintext(nb)
  state.plaintext_ranges = ranges

  local ul = vim.bo[bufnr].undolevels
  vim.bo[bufnr].undolevels = -1
  vim.bo[bufnr].modifiable = true
  vim.bo[bufnr].readonly = false
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
  vim.bo[bufnr].undolevels = ul
  vim.bo[bufnr].readonly = prev_ro
  vim.bo[bufnr].modified = false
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
    server.start(vim.tbl_extend("force", M.opts or {}, {
      target_path = filepath,
      silent = server.running,
    }))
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

  state.filepath = new_path
  state.norm_path = vim.fs.normalize(new_path)
  if ext == "ipynb" then
    if state.kind ~= "ipynb" then
      local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
      local nb, ranges = convert_markdown_lines_to_nb(lines)
      state.kind = "ipynb"
      state.nb = nb
      state.plaintext_ranges = ranges
      state.pending_clear = state.pending_clear or {}
      lsp_bridge.attach(bufnr, new_path, lines)
      vim.bo[bufnr].filetype = "python"
    else
      lsp_bridge.rename(bufnr, new_path)
    end
  else
    if state.kind == "ipynb" then
      lsp_bridge.detach(bufnr)
      state.nb = nil
      state.plaintext_ranges = nil
      state.preview_ranges = {}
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

local function canonical_path(path)
  if type(path) ~= "string" or path == "" then
    return ""
  end
  local abs = vim.fn.fnamemodify(path, ":p")
  local uv = vim.uv or vim.loop
  if uv and uv.fs_realpath then
    local real = uv.fs_realpath(abs)
    if real and real ~= "" then
      return vim.fs.normalize(real)
    end
    local dir = vim.fn.fnamemodify(abs, ":h")
    local tail = vim.fn.fnamemodify(abs, ":t")
    local real_dir = (dir ~= "") and uv.fs_realpath(dir) or nil
    if real_dir and real_dir ~= "" then
      return vim.fs.normalize(real_dir .. "/" .. tail)
    end
  end
  return vim.fs.normalize(abs)
end

function M.on_buf_write(bufnr, filepath)
  if vim.b[bufnr].pyo_read_failed then
    vim.notify("pyo: refusing to overwrite file after failed .ipynb read/parse", vim.log.levels.ERROR)
    return
  end
  local state = states[bufnr]
  local buf_name = vim.api.nvim_buf_get_name(bufnr)
  local buf_norm = (buf_name ~= "") and canonical_path(buf_name) or ""
  local write_norm = canonical_path(filepath)
  local is_copy_write = (buf_norm ~= "" and write_norm ~= buf_norm)

  if is_copy_write then
    local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
    local snap_nb
    if state and state.kind == "ipynb" and state.nb then
      snap_nb = vim.deepcopy(state.nb)
      notebook.from_plaintext(snap_nb, lines)
    elseif state and state.kind == "markdown" then
      snap_nb = convert_markdown_lines_to_nb(lines)
    else
      snap_nb = assert(notebook.parse_ipynb(""))
      notebook.from_plaintext(snap_nb, lines)
    end
    local json_text = notebook.serialize_ipynb(snap_nb)
    local wok, werr = atomic_write_file(filepath, json_text)
    if not wok then
      vim.notify("pyo: failed writing " .. filepath .. ": " .. tostring(werr), vim.log.levels.ERROR)
      return
    end
    vim.notify("pyo: wrote " .. vim.fn.fnamemodify(filepath, ":~:."), vim.log.levels.INFO)
    return
  end

  if not state then
    local nb = assert(notebook.parse_ipynb(""))
    local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
    local ranges = notebook.from_plaintext(nb, lines)
    state = {
      kind = "ipynb",
      bufnr = bufnr,
      filepath = filepath,
      norm_path = write_norm,
      nb = nb,
      plaintext_ranges = ranges,
      preview_ranges = {},
      widget_lines = {},
      link_lines = {},
      link_spans = {},
      anchors = {},
      graphics_cleared = false,
      pending_anchor = nil,
      pending_clear = {},
      latex_sizes = {},
      math_count = 0,
      preview_buf = nil,
      render_gen = 0,
      saved_wrap_by_win = {},
    }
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
  else
    if filepath and filepath ~= "" and state.filepath ~= filepath then
      M.on_buf_rename(bufnr, filepath)
    end
    M.sync_from_plaintext(bufnr)
  end

  local json_text = notebook.serialize_ipynb(state.nb)
  local wok, werr = atomic_write_file(filepath, json_text)
  if not wok then
    vim.notify("pyo: failed writing " .. filepath .. ": " .. tostring(werr), vim.log.levels.ERROR)
    return
  end
  vim.bo[bufnr].modified = false
  vim.api.nvim_exec_autocmds("BufWritePost", { buffer = bufnr, modeline = false })
  vim.notify("pyo: wrote " .. vim.fn.fnamemodify(filepath, ":~:."), vim.log.levels.INFO)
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
  prepare_src_buf_for_switch(src_buf)
  state.pending_anchor = (frag and frag ~= "") and frag or nil
  local pbuf = ensure_preview_buf(src_buf, state)
  save_win_wrap(state, win)
  state.graphics_cleared = false
  local ok, serr = safe_win_set_buf(win, pbuf)
  if not ok then
    vim.notify(serr, vim.log.levels.ERROR)
    return false
  end
  vim.wo[win].wrap = false
  render_preview(src_buf, state, win)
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
        cur = bufnr
        win = bwin
      elseif vim.bo[cur].buftype == "" and not vim.wo[win].winfixbuf then
        cur = bufnr
      else
        vim.notify("pyo: focus a normal window to toggle view", vim.log.levels.ERROR)
        return
      end
    end
  end

  if preview_to_source[cur] then
    -- Current window is showing preview -> switch THIS window back to source buffer
    local src_buf = preview_to_source[cur]
    local state = states[src_buf]
    if not state or not vim.api.nvim_buf_is_valid(src_buf) then
      return
    end

    local old_total = math.max(1, vim.api.nvim_buf_line_count(cur))
    local cur_line = vim.api.nvim_win_get_cursor(win)[1]
    local ratio = (cur_line - 1) / math.max(1, old_total - 1)
    local target_cell_idx = (state.kind == "ipynb") and find_cell_at_line(state.preview_ranges, cur_line) or nil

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

    if state.kind == "ipynb" and target_cell_idx and state.plaintext_ranges[target_cell_idx] then
      local r = state.plaintext_ranges[target_cell_idx]
      local max_line = vim.api.nvim_buf_line_count(src_buf)
      vim.api.nvim_win_set_cursor(win, { math.min(r.start_line, max_line), 0 })
    else
      local new_total = math.max(1, vim.api.nvim_buf_line_count(src_buf))
      local target_line = math.max(1, math.min(new_total, math.floor(ratio * (new_total - 1) + 0.5) + 1))
      vim.api.nvim_win_set_cursor(win, { target_line, 0 })
    end
  elseif states[cur] then
    -- Current window is showing raw source -> switch THIS window to dedicated preview buffer
    local src_buf = cur
    local state = states[src_buf]
    prepare_src_buf_for_switch(src_buf)

    local old_total = math.max(1, vim.api.nvim_buf_line_count(src_buf))
    local cur_line = vim.api.nvim_win_get_cursor(win)[1]
    local ratio = (cur_line - 1) / math.max(1, old_total - 1)
    local target_cell_idx = (state.kind == "ipynb") and find_cell_at_line(state.plaintext_ranges, cur_line) or nil

    local pbuf = ensure_preview_buf(src_buf, state)
    save_win_wrap(state, win)
    state.graphics_cleared = false
    local ok, serr = safe_win_set_buf(win, pbuf)
    if not ok then
      restore_win_wrap(state, win)
    state.active_drag = nil
      vim.notify(serr, vim.log.levels.ERROR)
      return
    end
    vim.wo[win].wrap = false

    render_preview(src_buf, state, win)

    if state.kind == "ipynb" and target_cell_idx and state.preview_ranges[target_cell_idx] then
      local r = state.preview_ranges[target_cell_idx]
      local max_line = vim.api.nvim_buf_line_count(pbuf)
      vim.api.nvim_win_set_cursor(win, { math.min(r.start_line, max_line), 0 })
    else
      local new_total = math.max(1, vim.api.nvim_buf_line_count(pbuf))
      local target_line = math.max(1, math.min(new_total, math.floor(ratio * (new_total - 1) + 0.5) + 1))
      vim.api.nvim_win_set_cursor(win, { target_line, 0 })
    end
  else
    vim.notify("pyo: current file is not an .ipynb or markdown file", vim.log.levels.ERROR)
  end
end

--- Reflow all visible preview buffers whose window width or terminal cell size changed.
function M.reflow_visible()
  local cs = graphics.refresh_cell_size()
  local targets = {}
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_is_valid(win) then
      local pbuf = vim.api.nvim_win_get_buf(win)
      local src_buf = preview_to_source[pbuf]
      local state = src_buf and states[src_buf]
      if state then
        local w = markdown.compute_width(win, M.opts)
        local cur = targets[src_buf]
        if not cur or w < cur.width then
          targets[src_buf] = { win = win, width = w, state = state }
        end
      end
    end
  end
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

function M.get_latex_bounds()
  return latex_min_scale, latex_max_scale
end

function M.rerender_visible()
  rerender_visible_previews()
end

--- Set session-wide default LaTeX scale and refresh visible previews.
function M.set_latex_scale(size)
  local clean = finite_num(size, nil)
  if not clean then
    return
  end
  latex_default_scale = math.max(latex_min_scale, math.min(latex_max_scale, clean))
  rerender_visible_previews()
end

--- Set per-block LaTeX scale override for numbered math block idx in src_buf.
---@return boolean, string|nil
function M.set_latex_block_scale(src_buf, idx, size)
  local clean = finite_num(size, nil)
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
  render.clear_render_caches()
  driver.clear_cache(false)
  rerender_visible_previews()
end

function M.on_buf_unload(bufnr)
  local state = states[bufnr]
  if not state then
    return
  end
  stop_sync_timer(state)
  stop_preview_timer(state)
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
    pcall(vim.api.nvim_del_augroup_by_name, "PyoPreview_" .. pbuf)
    graphics.clear_buffer(pbuf)
    render.clear_all(pbuf)
    preview_to_source[pbuf] = nil
    pcall(vim.api.nvim_buf_delete, pbuf, { force = true })
  elseif pbuf then
    preview_to_source[pbuf] = nil
  end

  render.clear_all(bufnr)
  states[bufnr] = nil
end

local function find_buffers_for_notebook(notebook_path)
  local norm = vim.fs.normalize(notebook_path)
  local out = {}
  for bufnr, st in pairs(states) do
    if st.kind == "ipynb" and st.norm_path == norm and vim.api.nvim_buf_is_valid(bufnr) then
      table.insert(out, { bufnr = bufnr, state = st })
    end
  end
  return out
end

function M.on_server_event(ev)
  local kind = ev.event
  if kind == "server_exited" or kind == "server_stopped" then
    widgets.clear_all()
    for bufnr, st in pairs(states) do
      if st.kind == "ipynb" and vim.api.nvim_buf_is_valid(bufnr) then
        local changed = false
        for _, cell in ipairs(st.nb.cells or {}) do
          if cell.status == "running" then
            cell.status = "idle"
            changed = true
          end
        end
        if changed then
          render.render_plaintext_stubs(bufnr, st)
          if preview_visible(st) then
            render_preview(bufnr, st, nil)
          end
        end
      end
    end
    return
  end

  if kind == "kernel_started" and ev.notebook then
    vim.notify("pyo: kernel ready (" .. tostring(ev.python or "python") .. ")", vim.log.levels.INFO)
    return
  elseif (kind == "kernel_interrupted" or kind == "kernel_restarted") and ev.notebook then
    if kind == "kernel_restarted" then
      widgets.clear_notebook(ev.notebook)
    end
    for _, entry in ipairs(find_buffers_for_notebook(ev.notebook)) do
      local st = entry.state
      local changed = (kind == "kernel_restarted")
      if kind == "kernel_restarted" then
        st.pending_clear = {}
      end
      for _, cell in ipairs(st.nb.cells or {}) do
        if cell.status == "running" then
          cell.status = "idle"
          changed = true
        end
      end
      if changed then
        render.render_plaintext_stubs(entry.bufnr, st)
        if preview_visible(st) then
          render_preview(entry.bufnr, st, nil)
        end
      end
    end
    vim.notify(
      kind == "kernel_restarted" and "pyo: kernel restarted" or "pyo: kernel interrupted",
      vim.log.levels.INFO
    )
    return
  elseif kind == "ephemeral_venv_ready" and ev.notebook then
    vim.notify(
      "pyo: ephemeral venv ready (" .. vim.fn.fnamemodify(ev.repo_root or "", ":t") .. ")",
      vim.log.levels.INFO
    )
    return
  elseif kind == "deps_resolved" and ev.notebook then
    vim.notify(
      string.format(
        "pyo: auto-running deps [%s] before [%s]",
        table.concat(ev.deps or {}, ", "),
        table.concat(ev.targets or {}, ", ")
      ),
      vim.log.levels.INFO
    )
    return
  elseif kind == "batch_done" or kind == "status_info" or kind == "server_warn" or kind == "install_done" or kind == "root_prepared" then
    return
  end

  if not ev.notebook then
    return
  end

  if kind == "comm_open" then
    widgets.handle_comm_open(ev.notebook, ev.comm_id, ev.target_name, ev.state)
    return
  elseif kind == "comm_msg" then
    local model = widgets.handle_comm_msg(ev.notebook, ev.comm_id, ev.method, ev.state, ev.content)
    if model then
      for _, entry in ipairs(find_buffers_for_notebook(ev.notebook)) do
        if vim.fn.bufwinid(entry.bufnr) ~= -1 then
          entry.state.stubs_dirty = false
          render.render_plaintext_stubs(entry.bufnr, entry.state)
        else
          entry.state.stubs_dirty = true
        end
        if preview_visible(entry.state) then
          if model.model_name == "OutputModel" or not render.patch_widget_lines(entry.state.preview_buf, entry.state, ev.comm_id) then
            schedule_preview_render(entry.bufnr, entry.state, { sync_plaintext = false })
          end
        end
      end
    end
    return
  elseif kind == "comm_close" then
    widgets.handle_comm_close(ev.notebook, ev.comm_id)
    return
  end

  for _, entry in ipairs(find_buffers_for_notebook(ev.notebook)) do
    local st = entry.state
    local src_buf = entry.bufnr
    local cell = ev.cell_num and notebook.get_code_cell(st.nb, ev.cell_num) or nil
    if cell then
      local updated = false
      local dirtied = false
      if kind == "cell_status" then
        cell.status = ev.status or "idle"
        if ev.status == "running" then
          cell.elapsed_ms = nil
          st.pending_clear[ev.cell_num] = true
        else
          if st.pending_clear[ev.cell_num] then
            cell.outputs = {}
            st.pending_clear[ev.cell_num] = nil
          end
          if type(ev.execution_count) == "number" then
            cell.execution_count = ev.execution_count
          end
          cell.elapsed_ms = type(ev.elapsed_ms) == "number" and ev.elapsed_ms or nil
          dirtied = true
        end
        updated = true
      elseif kind == "cell_clear_output" then
        if ev.wait then
          st.pending_clear[ev.cell_num] = true
        else
          cell.outputs = {}
          st.pending_clear[ev.cell_num] = nil
          updated = true
          dirtied = true
        end
      elseif kind == "cell_output" and ev.output then
        if st.pending_clear[ev.cell_num] then
          cell.outputs = {}
          st.pending_clear[ev.cell_num] = nil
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
        updated = true
        dirtied = true
      end

      if dirtied and vim.api.nvim_buf_is_valid(src_buf) then
        vim.bo[src_buf].modified = true
      end

      if updated then
        if vim.fn.bufwinid(src_buf) ~= -1 then
          st.stubs_dirty = false
          render.render_plaintext_stubs(src_buf, st)
        else
          st.stubs_dirty = true
        end
        if preview_visible(st) then
          schedule_preview_render(src_buf, st, { sync_plaintext = false })
        end
      end
    end
  end
end

return M