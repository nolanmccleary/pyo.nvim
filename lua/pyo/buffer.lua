-- Buffer lifecycle (BufReadCmd / BufWriteCmd), target .ipynb tracking,
-- <leader>jv plaintext/rendered toggle, and rendered-mode widget interactions.

local graphics = require("pyo.graphics")
local notebook = require("pyo.notebook")
local render = require("pyo.render")
local server = require("pyo.server")
local widgets = require("pyo.widgets")

local M = {}

M.opts = {}

local states = {} -- bufnr -> state
local last_editing_buf = nil

local RENDERED_WIDGET_KEYS = {
  "h", "l", "<Left>", "<Right>", "-", "+", "H", "L", "<CR>", "<Space>", "<LeftMouse>",
}

function M.setup(opts)
  M.opts = opts or {}
end

function M.get_state(bufnr)
  return states[bufnr]
end

function M.all_states()
  return states
end

function M.track_enter(bufnr)
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return
  end
  if states[bufnr] ~= nil or vim.bo[bufnr].buftype == "" then
    last_editing_buf = bufnr
  end
end

--- Return (bufnr, state) for the file the user was editing before calling :jr / :ja.
--- Errors if the current file is not an .ipynb notebook.
function M.get_target_notebook()
  local cur = vim.api.nvim_get_current_buf()
  if states[cur] then
    return cur, states[cur]
  end
  if vim.bo[cur].buftype == "" then
    return nil, "pyo: current file is not an .ipynb notebook"
  end
  if last_editing_buf and vim.api.nvim_buf_is_valid(last_editing_buf) and states[last_editing_buf] then
    return last_editing_buf, states[last_editing_buf]
  end
  return nil, "pyo: current file is not an .ipynb notebook"
end

local function find_cell_at_line(state, line_nr)
  for idx, r in ipairs(state.cell_ranges or {}) do
    if line_nr >= r.start_line and line_nr <= r.end_line then
      return idx
    end
  end
  return 1
end

local function refresh_view(bufnr, state)
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return
  end
  local was_modified = vim.bo[bufnr].modified
  if state.mode == "rendered" then
    local win = vim.fn.bufwinid(bufnr)
    local view = nil
    if win ~= -1 then
      view = vim.api.nvim_win_call(win, vim.fn.winsaveview)
    end
    render.render_buffer(bufnr, state, M.opts)
    vim.bo[bufnr].modified = was_modified
    if win ~= -1 and view then
      local max_line = vim.api.nvim_buf_line_count(bufnr)
      view.lnum = math.min(view.lnum, max_line)
      view.topline = math.min(view.topline, max_line)
      vim.api.nvim_win_call(win, function()
        vim.fn.winrestview(view)
      end)
    end
  else
    render.render_plaintext_stubs(bufnr, state)
  end
end

local function trigger_widget_action(bufnr, action, vcol)
  local state = states[bufnr]
  if not state or state.mode ~= "rendered" then
    return false
  end
  local line_nr = vim.api.nvim_win_get_cursor(0)[1]
  local winfo = (state.widget_lines or {})[line_nr]
  if not winfo then
    return false
  end
  local method, payload = widgets.interact(state.filepath, winfo, action, vcol)
  if not method then
    return true
  end
  refresh_view(bufnr, state)
  if method == "update" then
    server.send_comm_update(state.filepath, winfo.comm_id, payload)
  elseif method == "custom" then
    server.send_comm_custom(state.filepath, winfo.comm_id, payload)
  end
  return true
end

local function attach_rendered_keymaps(bufnr)
  local function map_motion(lhs, action, fallback)
    vim.keymap.set("n", lhs, function()
      local state = states[bufnr]
      if not state or state.mode ~= "rendered" then
        return fallback
      end
      local line_nr = vim.api.nvim_win_get_cursor(0)[1]
      if (state.widget_lines or {})[line_nr] then
        vim.schedule(function()
          trigger_widget_action(bufnr, action)
        end)
        return ""
      end
      return fallback
    end, { buffer = bufnr, expr = true, silent = true, desc = "Pyo widget / motion" })
  end

  map_motion("h", "dec", "h")
  map_motion("l", "inc", "l")
  map_motion("<Left>", "dec", vim.api.nvim_replace_termcodes("<Left>", true, false, true))
  map_motion("<Right>", "inc", vim.api.nvim_replace_termcodes("<Right>", true, false, true))
  map_motion("-", "dec", "-")
  map_motion("+", "inc", "+")
  map_motion("H", "dec_big", "H")
  map_motion("L", "inc_big", "L")
  map_motion("<CR>", "toggle", vim.api.nvim_replace_termcodes("<CR>", true, false, true))
  map_motion("<Space>", "toggle", " ")

  vim.keymap.set("n", "<LeftMouse>", function()
    local state = states[bufnr]
    local pos = vim.fn.getmousepos()
    if state and state.mode == "rendered" and pos.winid == vim.api.nvim_get_current_win() then
      local winfo = (state.widget_lines or {})[pos.line]
      if winfo then
        local info = vim.fn.getwininfo(pos.winid)[1]
        local text_vcol = pos.wincol - (info and info.textoff or 0)
        vim.api.nvim_win_set_cursor(pos.winid, { pos.line, math.max(0, text_vcol - 1) })
        vim.schedule(function()
          trigger_widget_action(bufnr, "click", text_vcol)
        end)
        return ""
      end
    end
    return vim.api.nvim_replace_termcodes("<LeftMouse>", true, false, true)
  end, { buffer = bufnr, expr = true, silent = true, desc = "Pyo widget mouse click" })
end

local function detach_rendered_keymaps(bufnr)
  for _, lhs in ipairs(RENDERED_WIDGET_KEYS) do
    pcall(vim.keymap.del, "n", lhs, { buffer = bufnr })
  end
end

function M.sync_from_plaintext(bufnr)
  local state = states[bufnr]
  if not state or state.mode ~= "plaintext" then
    return
  end
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  notebook.from_plaintext(state.nb, lines)
  -- Recompute cell_ranges without rewriting buffer text
  local _, ranges = notebook.to_plaintext(state.nb)
  state.cell_ranges = ranges
end

function M.on_buf_read(bufnr, filepath)
  local raw = ""
  if vim.fn.filereadable(filepath) == 1 then
    local f, err = io.open(filepath, "rb")
    if not f then
      vim.notify("pyo: failed to read " .. filepath .. ": " .. tostring(err), vim.log.levels.ERROR)
      return
    end
    raw = f:read("*a") or ""
    f:close()
  end

  local nb, perr = notebook.parse_ipynb(raw)
  if not nb then
    vim.notify("pyo: " .. tostring(perr), vim.log.levels.ERROR)
    return
  end

  local state = {
    bufnr = bufnr,
    filepath = filepath,
    norm_path = vim.fs.normalize(filepath),
    nb = nb,
    mode = "plaintext",
    cell_ranges = {},
    widget_lines = {},
    pending_clear = {},
  }
  states[bufnr] = state
  last_editing_buf = bufnr

  local lines, ranges = notebook.to_plaintext(nb)
  state.cell_ranges = ranges

  local ul = vim.bo[bufnr].undolevels
  vim.bo[bufnr].undolevels = -1
  vim.bo[bufnr].modifiable = true
  vim.bo[bufnr].readonly = false
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
  vim.bo[bufnr].undolevels = ul
  vim.bo[bufnr].modified = false
  vim.bo[bufnr].filetype = "python"

  render.render_plaintext_stubs(bufnr, state)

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

  local aug = vim.api.nvim_create_augroup("PyoBuf_" .. bufnr, { clear = true })
  vim.api.nvim_create_autocmd({ "InsertLeave", "TextChanged" }, {
    group = aug,
    buffer = bufnr,
    callback = function()
      local st = states[bufnr]
      if st and st.mode == "plaintext" then
        M.sync_from_plaintext(bufnr)
        render.render_plaintext_stubs(bufnr, st)
      end
    end,
  })
end

function M.on_buf_write(bufnr, filepath)
  local state = states[bufnr]
  if not state then
    return
  end
  if state.mode == "plaintext" then
    M.sync_from_plaintext(bufnr)
  end

  local json_text = notebook.serialize_ipynb(state.nb)
  local f, err = io.open(filepath, "wb")
  if not f then
    vim.notify("pyo: failed to write " .. filepath .. ": " .. tostring(err), vim.log.levels.ERROR)
    return
  end
  f:write(json_text)
  f:close()
  vim.bo[bufnr].modified = false
  vim.notify("pyo: wrote " .. vim.fn.fnamemodify(filepath, ":~:."), vim.log.levels.INFO)
end

function M.toggle_view(bufnr)
  local state = states[bufnr]
  if not state then
    vim.notify("pyo: current file is not an .ipynb notebook", vim.log.levels.ERROR)
    return
  end

  local was_modified = vim.bo[bufnr].modified
  local win = vim.fn.bufwinid(bufnr)
  local cur_line = (win ~= -1) and vim.api.nvim_win_get_cursor(win)[1] or 1
  local target_cell_idx = find_cell_at_line(state, cur_line)

  if state.mode == "plaintext" then
    M.sync_from_plaintext(bufnr)
    state.mode = "rendered"
    pcall(vim.treesitter.stop, bufnr)
    pcall(vim.diagnostic.enable, false, { bufnr = bufnr })
    if win ~= -1 then
      vim.wo[win].wrap = false
    end
    render.render_buffer(bufnr, state, M.opts)
    attach_rendered_keymaps(bufnr)
  else
    detach_rendered_keymaps(bufnr)
    state.mode = "plaintext"
    local lines, ranges = notebook.to_plaintext(state.nb)
    state.cell_ranges = ranges
    state.widget_lines = {}
    local ul = vim.bo[bufnr].undolevels
    vim.bo[bufnr].undolevels = -1
    vim.bo[bufnr].modifiable = true
    vim.bo[bufnr].readonly = false
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
    vim.bo[bufnr].undolevels = ul
    render.render_plaintext_stubs(bufnr, state)
    pcall(vim.treesitter.start, bufnr, "python")
    pcall(vim.diagnostic.enable, true, { bufnr = bufnr })
  end

  vim.bo[bufnr].modified = was_modified
  local r = state.cell_ranges[target_cell_idx]
  if win ~= -1 and r then
    local max_line = vim.api.nvim_buf_line_count(bufnr)
    vim.api.nvim_win_set_cursor(win, { math.min(r.start_line, max_line), 0 })
  end
end

function M.on_buf_unload(bufnr)
  local state = states[bufnr]
  if not state then
    return
  end
  graphics.clear_buffer(bufnr)
  render.clear_all(bufnr)
  pcall(vim.api.nvim_del_augroup_by_name, "PyoBuf_" .. bufnr)
  states[bufnr] = nil
end

local function find_buffers_for_notebook(notebook_path)
  local norm = vim.fs.normalize(notebook_path)
  local out = {}
  for bufnr, st in pairs(states) do
    if st.norm_path == norm and vim.api.nvim_buf_is_valid(bufnr) then
      table.insert(out, { bufnr = bufnr, state = st })
    end
  end
  return out
end

function M.on_server_event(ev)
  local kind = ev.event
  if kind == "server_exited" or kind == "server_stopped" then
    for bufnr, st in pairs(states) do
      local changed = false
      for _, cell in ipairs(st.nb.cells or {}) do
        if cell.status == "running" then
          cell.status = "idle"
          changed = true
        end
      end
      if changed then
        refresh_view(bufnr, st)
      end
    end
    return
  end

  if kind == "kernel_started" and ev.notebook then
    vim.notify("pyo: kernel ready (" .. tostring(ev.python or "python") .. ")", vim.log.levels.INFO)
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
  elseif kind == "batch_done" or kind == "status_info" or kind == "server_warn" then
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
        refresh_view(entry.bufnr, entry.state)
      end
    end
    return
  elseif kind == "comm_close" then
    widgets.handle_comm_close(ev.notebook, ev.comm_id)
    return
  end

  for _, entry in ipairs(find_buffers_for_notebook(ev.notebook)) do
    local st = entry.state
    local cell = ev.cell_num and notebook.get_code_cell(st.nb, ev.cell_num) or nil
    if cell then
      if kind == "cell_status" then
        cell.status = ev.status or "idle"
        if ev.status == "running" then
          cell.elapsed_ms = nil
          st.pending_clear[ev.cell_num] = true
        else
          if st.pending_clear[ev.cell_num] and ev.status == "ok" and #(cell.outputs or {}) > 0 then
            -- Cell finished with no new outputs; keep empty if cleared on start
          end
          if st.pending_clear[ev.cell_num] then
            cell.outputs = {}
            st.pending_clear[ev.cell_num] = nil
          end
          if ev.execution_count ~= nil then
            cell.execution_count = ev.execution_count
          end
          cell.elapsed_ms = ev.elapsed_ms
        end
        refresh_view(entry.bufnr, st)
      elseif kind == "cell_clear_output" then
        if ev.wait then
          st.pending_clear[ev.cell_num] = true
        else
          cell.outputs = {}
          st.pending_clear[ev.cell_num] = nil
          refresh_view(entry.bufnr, st)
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
        refresh_view(entry.bufnr, st)
      end
    end
  end
end

return M
