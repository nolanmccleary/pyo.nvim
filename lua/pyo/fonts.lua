-- Font catalog state, programmatic selector, and Telescope-backed (with
-- built-in floating fuzzy fallback) font picker for pyo.nvim.

local driver = require("pyo.driver")

local M = {}

local default_cfg = {
  name = "Computer Modern",
  regular = nil,
  bold = nil,
  mathtext_fontset = "cm",
  source = "bundled",
}

local active = vim.deepcopy(default_cfg)

function M.setup(opts)
  opts = opts or {}
  local d = opts.driver or {}
  local l = opts.latex or {}
  default_cfg = {
    name = d.font_family or "Computer Modern",
    regular = d.font,
    bold = d.font_bold,
    mathtext_fontset = l.mathtext_fontset or "cm",
    source = (d.font or d.font_bold) and "custom" or "bundled",
  }
  active = vim.deepcopy(default_cfg)
end

function M.get_active()
  return active
end

function M.reset()
  active = vim.deepcopy(default_cfg)
  return active
end

function M.apply_entry(entry)
  local math_fs = (type(entry.mathtext_fontset) == "string" and entry.mathtext_fontset ~= "")
    and entry.mathtext_fontset
    or default_cfg.mathtext_fontset
    or "cm"
  active = {
    name = (type(entry.name) == "string" and entry.name ~= "") and entry.name or "Computer Modern",
    regular = type(entry.regular) == "string" and entry.regular or nil,
    bold = type(entry.bold) == "string" and entry.bold or nil,
    mathtext_fontset = math_fs,
    source = type(entry.source) == "string" and entry.source or "system",
  }
  return active
end

--- Select a font by exact or fuzzy/substring family name (or "reset"/"default").
---@param query string
---@param on_done? function(ok: boolean, res_or_err: table|string)
function M.select_by_name(query, on_done)
  local function done(ok, res)
    if type(on_done) == "function" then
      on_done(ok, res)
    end
  end
  local q = vim.trim(tostring(query or ""))
  local ql = q:lower()
  if ql == "" then
    done(false, "pyo: font query cannot be empty")
    return
  end
  if ql == "reset" or ql == "default" then
    M.reset()
    done(true, active)
    return
  end

  driver.list_fonts(function(fonts)
    if #fonts == 0 then
      done(false, "pyo: no fonts discovered (check :checkhealth pyo)")
      return
    end

    local exact = nil
    local prefix = nil
    local substr = nil
    for _, entry in ipairs(fonts) do
      local nl = (type(entry.name) == "string") and entry.name:lower() or ""
      if nl == ql then
        exact = entry
        break
      elseif nl ~= "" and not prefix and nl:sub(1, #ql) == ql then
        prefix = entry
      elseif nl ~= "" and not substr and nl:find(ql, 1, true) then
        substr = entry
      end
    end

    local chosen = exact or prefix or substr
    if not chosen then
      done(false, "pyo: font not found: " .. q)
      return
    end
    M.apply_entry(chosen)
    done(true, active)
  end)
end

local function format_display(entry)
  local is_act = (entry.name == active.name)
  local mark = is_act and "* " or "  "
  local src = entry.source == "bundled" and "[bundled]" or "[system]"
  local has_math = type(entry.mathtext_fontset) == "string" and entry.mathtext_fontset ~= ""
  local scope = has_math and "(headings + math)" or "(headings)"
  return string.format("%s%-28s %-10s %s", mark, tostring(entry.name or ""), src, scope)
end

local function open_telescope_picker(fonts, on_selected)
  local ok_p, pickers = pcall(require, "telescope.pickers")
  local ok_f, finders = pcall(require, "telescope.finders")
  local ok_c, conf_mod = pcall(require, "telescope.config")
  local ok_a, actions = pcall(require, "telescope.actions")
  local ok_s, action_state = pcall(require, "telescope.actions.state")
  local ok_v, previewers = pcall(require, "telescope.previewers")
  if not (ok_p and ok_f and ok_c and ok_a and ok_s and ok_v) then
    return false
  end

  local conf = conf_mod.values
  local previewer = previewers.new_buffer_previewer({
    title = "Font Details",
    define_preview = function(self, entry)
      if not self.state or not self.state.bufnr or not vim.api.nvim_buf_is_valid(self.state.bufnr) then
        return
      end
      local e = entry and entry.value
      if not e then
        return
      end
      local status = (e.name == active.name) and "Active" or "Available"
      local math_fs_str = type(e.mathtext_fontset) == "string" and e.mathtext_fontset ~= "" and e.mathtext_fontset or nil
      local math_fs = math_fs_str
        and string.format("%s (updates headings + LaTeX math)", math_fs_str)
        or string.format("keeps '%s' for math; updates headings", default_cfg.mathtext_fontset or "cm")
      local reg_str = type(e.regular) == "string" and e.regular ~= "" and e.regular or "(fallback)"
      local bold_str = type(e.bold) == "string" and e.bold ~= "" and e.bold or "(fallback)"
      local lines = {
        "Family:   " .. tostring(e.name or ""),
        "Status:   " .. status,
        "Source:   " .. (type(e.source) == "string" and e.source or "system"),
        "Math:     " .. math_fs,
        "Regular:  " .. reg_str,
        "Bold:     " .. bold_str,
      }
      vim.api.nvim_buf_set_lines(self.state.bufnr, 0, -1, false, lines)
    end,
  })

  pickers.new({}, {
    prompt_title = "Pyo Renderer Fonts",
    initial_mode = "insert",
    sorting_strategy = "ascending",
    scroll_strategy = "cycle",
    layout_config = {
      prompt_position = "top",
    },
    finder = finders.new_table({
      results = fonts,
      entry_maker = function(entry)
        return {
          value = entry,
          display = format_display(entry),
          ordinal = string.format("%s %s", entry.name or "", entry.source or ""),
        }
      end,
    }),
    sorter = conf.generic_sorter({}),
    previewer = previewer,
    attach_mappings = function(prompt_bufnr, map)
      actions.select_default:replace(function()
        local selection = action_state.get_selected_entry()
        actions.close(prompt_bufnr)
        if selection and selection.value then
          M.apply_entry(selection.value)
          if on_selected then
            on_selected(active)
          end
        end
      end)
      for _, mode in ipairs({ "i", "n" }) do
        map(mode, "<Down>", actions.move_selection_next)
        map(mode, "<C-n>", actions.move_selection_next)
        map(mode, "<Up>", actions.move_selection_previous)
        map(mode, "<C-p>", actions.move_selection_previous)
      end
      return true
    end,
  }):find()
  return true
end

local function open_builtin_fuzzy_picker(fonts, on_selected)
  local ui_w = math.max(20, vim.o.columns)
  local ui_h = math.max(1, vim.o.lines)
  local max_w = math.max(16, ui_w - 4)
  local win_w = math.min(max_w, math.max(math.min(46, max_w), math.floor(ui_w * 0.6)))
  local max_h = math.max(1, ui_h - 6)
  local list_h = math.min(max_h, math.max(math.min(6, max_h), math.floor(ui_h * 0.45)))
  local total_h = math.min(ui_h, list_h + 5)
  local start_row = math.max(0, math.floor((ui_h - total_h) / 2))
  local start_col = math.max(0, math.floor((ui_w - win_w) / 2))

  local pbuf = vim.api.nvim_create_buf(false, true)
  local lbuf = vim.api.nvim_create_buf(false, true)
  for _, b in ipairs({ pbuf, lbuf }) do
    vim.bo[b].buftype = "nofile"
    vim.bo[b].bufhidden = "wipe"
    vim.bo[b].swapfile = false
  end
  vim.b[pbuf].completion = false
  vim.b[pbuf].cmp_enabled = false

  local pwin = vim.api.nvim_open_win(pbuf, true, {
    relative = "editor",
    width = win_w,
    height = 1,
    row = start_row,
    col = start_col,
    style = "minimal",
    border = "rounded",
    title = " Pyo Fonts (type to filter) ",
    title_pos = "center",
  })
  local lwin = vim.api.nvim_open_win(lbuf, false, {
    relative = "editor",
    width = win_w,
    height = list_h,
    row = start_row + 3,
    col = start_col,
    style = "minimal",
    border = "rounded",
  })

  local ns = vim.api.nvim_create_namespace("pyo_font_picker")
  local filtered = vim.list_extend({}, fonts)
  local sel_idx = 1
  local closed = false

  local function close_picker()
    if closed then
      return
    end
    closed = true
    pcall(vim.cmd, "stopinsert")
    if vim.api.nvim_win_is_valid(lwin) then
      pcall(vim.api.nvim_win_close, lwin, true)
    end
    if vim.api.nvim_win_is_valid(pwin) then
      pcall(vim.api.nvim_win_close, pwin, true)
    end
  end

  local function render_list()
    if closed or not vim.api.nvim_buf_is_valid(lbuf) then
      return
    end
    if #filtered > 0 then
      sel_idx = math.max(1, math.min(#filtered, sel_idx))
    end
    local names = {}
    for i, entry in ipairs(filtered) do
      local prefix = (i == sel_idx) and "> " or "  "
      names[i] = prefix .. format_display(entry)
    end
    if #names == 0 then
      names = { "  (no matching fonts)" }
    end
    vim.bo[lbuf].modifiable = true
    vim.api.nvim_buf_set_lines(lbuf, 0, -1, false, names)
    vim.bo[lbuf].modifiable = false
    vim.api.nvim_buf_clear_namespace(lbuf, ns, 0, -1)
    if #filtered > 0 then
      vim.api.nvim_buf_set_extmark(lbuf, ns, sel_idx - 1, 0, {
        line_hl_group = "CursorLine",
      })
      if vim.api.nvim_win_is_valid(lwin) then
        vim.api.nvim_win_set_cursor(lwin, { sel_idx, 0 })
      end
    end
  end

  local by_name = {}
  local all_names = {}
  for _, e in ipairs(fonts) do
    if type(e.name) == "string" and e.name ~= "" and not by_name[e.name] then
      table.insert(all_names, e.name)
      by_name[e.name] = e
    end
  end

  local function update_filter()
    if closed or not vim.api.nvim_buf_is_valid(pbuf) then
      return
    end
    local q = vim.trim(vim.api.nvim_buf_get_lines(pbuf, 0, 1, false)[1] or "")
    if q == "" then
      filtered = vim.list_extend({}, fonts)
    else
      local matched = vim.fn.matchfuzzy(all_names, q)
      filtered = {}
      for _, name in ipairs(matched) do
        if by_name[name] then
          table.insert(filtered, by_name[name])
        end
      end
    end
    sel_idx = 1
    render_list()
  end

  local function move_sel(delta)
    if #filtered == 0 then
      return
    end
    sel_idx = ((sel_idx - 1 + delta) % #filtered) + 1
    render_list()
  end

  local function accept_sel()
    local chosen = filtered[sel_idx]
    close_picker()
    if chosen then
      M.apply_entry(chosen)
      if on_selected then
        on_selected(active)
      end
    end
  end

  vim.api.nvim_create_autocmd({ "TextChangedI", "TextChanged" }, {
    buffer = pbuf,
    callback = update_filter,
  })
  vim.api.nvim_create_autocmd({ "BufLeave", "WinClosed" }, {
    buffer = pbuf,
    callback = close_picker,
  })

  for _, mode in ipairs({ "i", "n" }) do
    vim.keymap.set(mode, "<C-n>", function() move_sel(1) end, { buffer = pbuf, silent = true, nowait = true })
    vim.keymap.set(mode, "<Down>", function() move_sel(1) end, { buffer = pbuf, silent = true, nowait = true })
    vim.keymap.set(mode, "<C-p>", function() move_sel(-1) end, { buffer = pbuf, silent = true, nowait = true })
    vim.keymap.set(mode, "<Up>", function() move_sel(-1) end, { buffer = pbuf, silent = true, nowait = true })
    vim.keymap.set(mode, "<CR>", accept_sel, { buffer = pbuf, silent = true, nowait = true })
    vim.keymap.set(mode, "<Esc>", close_picker, { buffer = pbuf, silent = true, nowait = true })
    vim.keymap.set(mode, "<C-c>", close_picker, { buffer = pbuf, silent = true, nowait = true })
  end

  render_list()
  vim.cmd("startinsert")
end

--- Open interactive Telescope font picker (falling back to built-in floating fuzzy picker).
---@param on_selected? function(active: table)
function M.open_picker(on_selected)
  driver.list_fonts(function(fonts)
    if #fonts == 0 then
      vim.notify("pyo: no fonts discovered (check :checkhealth pyo)", vim.log.levels.ERROR)
      return
    end
    if not open_telescope_picker(fonts, on_selected) then
      open_builtin_fuzzy_picker(fonts, on_selected)
    end
  end)
end

return M