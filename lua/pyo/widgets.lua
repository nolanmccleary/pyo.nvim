-- ipywidgets comm state store and terminal-native interactive renderer.
-- Supports IntSlider, FloatSlider, Checkbox, Dropdown, ToggleButtons, Button,
-- Label/HTML, OutputModel (live @interact plots), and VBox/HBox containers.

local M = {}

-- notebook_path (norm) -> { [comm_id] = { model_name = str, state = table } }
local stores = {}

local function one_line(s)
  if type(s) ~= "string" then
    return ""
  end
  return (s:gsub("[%z\r\n]+", " "))
end

local function get_store(notebook_path)
  if type(notebook_path) ~= "string" or notebook_path == "" then
    return {}
  end
  local key = vim.fs.normalize(notebook_path)
  stores[key] = stores[key] or {}
  return stores[key]
end

function M.clear_notebook(notebook_path)
  if type(notebook_path) ~= "string" or notebook_path == "" then
    return
  end
  stores[vim.fs.normalize(notebook_path)] = nil
end

function M.clear_all()
  stores = {}
end

function M.get_model(notebook_path, comm_id)
  local store = get_store(notebook_path)
  return store[comm_id]
end

function M.handle_comm_open(notebook_path, comm_id, target_name, state)
  if target_name ~= "jupyter.widget" or not comm_id or comm_id == "" then
    return nil
  end
  local store = get_store(notebook_path)
  state = type(state) == "table" and state or {}
  local model = {
    comm_id = comm_id,
    model_name = state._model_name or "WidgetModel",
    state = state,
  }
  store[comm_id] = model
  return model
end

function M.handle_comm_msg(notebook_path, comm_id, method, state, _content)
  local store = get_store(notebook_path)
  local model = store[comm_id]
  if not model then
    return nil
  end
  if (method == "update" or method == nil) and type(state) == "table" then
    for k, v in pairs(state) do
      model.state[k] = v
    end
  end
  return model
end

function M.handle_comm_close(notebook_path, comm_id)
  local store = get_store(notebook_path)
  store[comm_id] = nil
end

local function parse_model_ref(ref)
  if type(ref) == "string" then
    return ref:match("^IPY_MODEL_(.+)$")
  end
  return nil
end

local function strip_html(s)
  if type(s) ~= "string" then
    return ""
  end
  return (s:gsub("[%z\r]+", ""):gsub("<[^>]+>", ""):gsub("&nbsp;", " "):gsub("&lt;", "<"):gsub("&gt;", ">"):gsub("&amp;", "&"))
end

local function finite_num(v, default)
  local n = tonumber(v)
  if n == nil or n ~= n or math.abs(n) == math.huge then
    return default
  end
  return n
end

local function format_num(val, is_float)
  local n = finite_num(val, nil)
  if n == nil then
    return (type(val) == "number") and tostring(finite_num(val, 0)) or tostring(val or 0)
  end
  if not is_float then
    return string.format("%d", math.floor(n + 0.5))
  end
  if math.abs(n) >= 1e5 or (n ~= 0 and math.abs(n) < 1e-3) then
    return string.format("%.4g", n)
  end
  local s = string.format("%.4f", n)
  s = s:gsub("0+$", ""):gsub("%.$", ".0")
  return s
end

local function round_step(val, min_v, max_v, step, is_float)
  min_v = finite_num(min_v, 0)
  max_v = finite_num(max_v, min_v + 1)
  if max_v <= min_v then
    max_v = min_v + 1
  end
  val = finite_num(val, min_v)
  val = math.max(min_v, math.min(max_v, val))
  step = finite_num(step, nil)
  if step and step > 0 then
    val = min_v + math.floor((val - min_v) / step + 0.5) * step
    val = finite_num(val, min_v)
    val = math.max(min_v, math.min(max_v, val))
  end
  if not is_float then
    val = math.floor(val + 0.5)
  end
  return val
end

--- Summarize a widget tree concisely for plaintext virtual-line stubs.
---@param notebook_path string
---@param comm_id string
---@return string
function M.summarize(notebook_path, comm_id, seen)
  seen = seen or {}
  if seen[comm_id] then
    return ""
  end
  seen[comm_id] = true

  local model = M.get_model(notebook_path, comm_id)
  if not model then
    return "widget(" .. tostring(comm_id):sub(1, 8) .. ")"
  end
  local mn = model.model_name
  local st = model.state or {}
  local desc_s = type(st.description) == "string" and one_line(st.description) or ""

  if mn == "VBoxModel" or mn == "HBoxModel" then
    local parts = {}
    for _, ref in ipairs(st.children or {}) do
      local cid = parse_model_ref(ref)
      if cid then
        local sub = M.summarize(notebook_path, cid, seen)
        if sub ~= "" then
          table.insert(parts, sub)
        end
      end
    end
    seen[comm_id] = nil
    return table.concat(parts, ", ")
  elseif mn == "IntSliderModel" or mn == "FloatSliderModel" then
    local desc = (desc_s ~= "") and (desc_s .. "=") or ""
    return string.format("%s(%s%s)", mn:gsub("Model$", ""), desc, format_num(st.value, mn == "FloatSliderModel"))
  elseif mn == "CheckboxModel" then
    return string.format("Checkbox(%s=%s)", desc_s, tostring(st.value == true))
  elseif mn == "DropdownModel" or mn == "ToggleButtonsModel" then
    local labels = type(st._options_labels) == "table" and st._options_labels or {}
    local idx = (tonumber(st.index) or 0) + 1
    return string.format("%s(%s)", mn:gsub("Model$", ""), one_line(tostring(labels[idx] or "")))
  elseif mn == "ButtonModel" then
    return string.format("Button(%s)", desc_s ~= "" and desc_s or "Click")
  elseif mn == "OutputModel" then
    local n = #(st.outputs or {})
    return n > 0 and string.format("Output(%d)", n) or ""
  end
  seen[comm_id] = nil
  return mn:gsub("Model$", "")
end

--- Format a single-line interactive widget without appending to any buffer ctx.
--- Returns (full_line, rel_hl_ops, widget_info) or nil for container/multi-line widgets.
---@param notebook_path string
---@param comm_id string
---@param max_width? integer
---@return string|nil, table[]|nil, table|nil
function M.format_widget_line(notebook_path, comm_id, max_width)
  local model = M.get_model(notebook_path, comm_id)
  if not model then
    return nil, nil, nil
  end
  local mn = model.model_name
  local st = model.state or {}

  if mn == "IntSliderModel" or mn == "FloatSliderModel" then
    local is_float = (mn == "FloatSliderModel")
    local min_v = finite_num(st.min, 0)
    local max_v = finite_num(st.max, 100)
    if max_v <= min_v then
      max_v = min_v + 1
    end
    local raw_step = finite_num(st.step, nil)
    local step = (raw_step and raw_step > 0)
      and raw_step
      or (is_float and 0.1 or 1)
    local val = finite_num(st.value, min_v)
    local raw_desc = (type(st.description) == "string") and one_line(st.description) or ""
    local desc = (raw_desc ~= "") and raw_desc or "value"

    local track_cells = math.max(16, math.min(48, (max_width or 72) - vim.fn.strdisplaywidth(desc) - 26))
    local ratio = math.max(0, math.min(1, (val - min_v) / (max_v - min_v)))
    local thumb_pos = math.floor(ratio * (track_cells - 1) + 0.5)

    local prefix = "  " .. desc .. "  ["
    local fill_str = string.rep("━", thumb_pos)
    local thumb_str = "●"
    local rest_str = string.rep("─", track_cells - 1 - thumb_pos)
    local val_str = format_num(val, is_float)
    local suffix = "]  " .. val_str .. "  (h/l, drag)"
    local full_line = prefix .. fill_str .. thumb_str .. rest_str .. suffix

    local b_prefix = #prefix
    local b_fill_end = b_prefix + #fill_str
    local b_thumb_end = b_fill_end + #thumb_str
    local b_track_end = b_thumb_end + #rest_str
    local b_val_start = b_track_end + 3
    local b_val_end = b_val_start + #val_str

    local hl_ops = {
      { col = 2, end_col = 2 + #desc, hl = "PyoWidgetLabel" },
    }
    if b_fill_end > b_prefix then
      table.insert(hl_ops, { col = b_prefix, end_col = b_fill_end, hl = "PyoWidgetFill" })
    end
    table.insert(hl_ops, { col = b_fill_end, end_col = b_thumb_end, hl = "PyoWidgetThumb" })
    if b_track_end > b_thumb_end then
      table.insert(hl_ops, { col = b_thumb_end, end_col = b_track_end, hl = "PyoWidgetTrack" })
    end
    table.insert(hl_ops, { col = b_val_start, end_col = b_val_end, hl = "PyoWidgetValue" })
    table.insert(hl_ops, { col = b_val_end, end_col = #full_line, hl = "PyoStub" })

    local v_track_start = vim.fn.strdisplaywidth(prefix) + 1
    local v_track_end = v_track_start + track_cells - 1
    local winfo = {
      comm_id = comm_id,
      kind = "slider",
      min = min_v,
      max = max_v,
      step = step,
      is_float = is_float,
      track_start_vcol = v_track_start,
      track_end_vcol = v_track_end,
    }
    return full_line, hl_ops, winfo
  elseif mn == "CheckboxModel" then
    local checked = (st.value == true)
    local raw_desc = (type(st.description) == "string") and one_line(st.description) or ""
    local desc = (raw_desc ~= "") and raw_desc or "checkbox"
    local box = checked and "[x]" or "[ ]"
    local full_line = string.format("  %s %s  (<CR>/<Space> toggle)", box, desc)
    local hl_ops = {
      { col = 2, end_col = 5, hl = checked and "PyoWidgetThumb" or "PyoWidgetTrack" },
      { col = 6, end_col = 6 + #desc, hl = "PyoWidgetLabel" },
      { col = 6 + #desc, end_col = #full_line, hl = "PyoStub" },
    }
    return full_line, hl_ops, { comm_id = comm_id, kind = "checkbox" }
  elseif mn == "DropdownModel" or mn == "ToggleButtonsModel" then
    local labels = type(st._options_labels) == "table" and st._options_labels or {}
    local idx0 = tonumber(st.index) or 0
    local cur_label = one_line(tostring(labels[idx0 + 1] or ""))
    local raw_desc = (type(st.description) == "string") and one_line(st.description) or ""
    local desc = (raw_desc ~= "") and (raw_desc .. "  ") or ""
    local full_line = string.format("  %s◂ %s ▸  (h/l cycle)", desc, cur_label)
    local b_val = 2 + #desc
    local val_end = b_val + #"◂ " + #cur_label + #" ▸"
    local hl_ops = {
      { col = 2, end_col = b_val, hl = "PyoWidgetLabel" },
      { col = b_val, end_col = val_end, hl = "PyoWidgetValue" },
      { col = val_end, end_col = #full_line, hl = "PyoStub" },
    }
    return full_line, hl_ops, {
      comm_id = comm_id,
      kind = "choice",
      count = #labels,
    }
  elseif mn == "ButtonModel" then
    local raw_desc = (type(st.description) == "string") and one_line(st.description) or ""
    local desc = (raw_desc ~= "") and raw_desc or "Button"
    local full_line = string.format("  [ %s ]  (<CR>/<Space> click)", desc)
    local hl_ops = {
      { col = 2, end_col = 6 + #desc, hl = "PyoWidgetValue" },
      { col = 6 + #desc, end_col = #full_line, hl = "PyoStub" },
    }
    return full_line, hl_ops, { comm_id = comm_id, kind = "button" }
  end

  return nil, nil, nil
end

--- Render a widget (and its children) into rendered-buffer lines.
---@param notebook_path string
---@param comm_id string
---@param ctx table { lines, hl_ops, widget_lines, render_outputs, max_width }
---@param seen? table
function M.render_widget(notebook_path, comm_id, ctx, seen)
  seen = seen or {}
  if seen[comm_id] then
    return
  end
  seen[comm_id] = true

  local model = M.get_model(notebook_path, comm_id)
  if not model then
    seen[comm_id] = nil
    local line_idx = #ctx.lines + 1
    local text = "  [widget unavailable: " .. tostring(comm_id):sub(1, 8) .. "]"
    table.insert(ctx.lines, text)
    table.insert(ctx.hl_ops, { line = line_idx - 1, col = 0, end_col = #text, hl = "PyoStub" })
    return
  end

  local mn = model.model_name
  local st = model.state or {}

  if mn == "VBoxModel" or mn == "HBoxModel" then
    for _, ref in ipairs(st.children or {}) do
      local cid = parse_model_ref(ref)
      if cid then
        M.render_widget(notebook_path, cid, ctx, seen)
      end
    end
    seen[comm_id] = nil
    return
  end

  if mn == "OutputModel" then
    seen[comm_id] = nil
    if type(ctx.render_outputs) == "function" then
      ctx.render_outputs(st.outputs or {})
    end
    return
  end

  local full_line, line_hl_ops, winfo = M.format_widget_line(notebook_path, comm_id, ctx.max_width)
  if full_line then
    local line_idx = #ctx.lines + 1
    table.insert(ctx.lines, full_line)
    for _, op in ipairs(line_hl_ops or {}) do
      table.insert(ctx.hl_ops, { line = line_idx - 1, col = op.col, end_col = op.end_col, hl = op.hl })
    end
    ctx.widget_lines[line_idx] = winfo
    seen[comm_id] = nil
    return
  end

  if mn == "LabelModel" or mn == "HTMLModel" or mn == "HTMLMathModel" then
    local text = strip_html(type(st.value) == "string" and st.value or "")
    for _, l in ipairs(vim.split(text, "\n", { plain = true })) do
      local line_idx = #ctx.lines + 1
      local fl = "  " .. l
      table.insert(ctx.lines, fl)
      table.insert(ctx.hl_ops, { line = line_idx - 1, col = 2, end_col = #fl, hl = "PyoWidgetLabel" })
    end
    seen[comm_id] = nil
    return
  end
  seen[comm_id] = nil
end

--- Handle a user interaction on a rendered widget line.
--- Returns (method, payload) or nil if nothing changed.
---@param notebook_path string
---@param widget_info table
---@param action string "inc"|"dec"|"inc_big"|"dec_big"|"toggle"|"click"|"drag"
---@param vcol? integer 1-indexed screen column inside window (for slider click/drag)
---@return string|nil, table|nil
function M.interact(notebook_path, widget_info, action, vcol)
  local model = M.get_model(notebook_path, widget_info.comm_id)
  if not model then
    return nil, nil
  end
  local st = model.state or {}
  local kind = widget_info.kind

  if kind == "slider" then
    local min_v = widget_info.min
    local max_v = widget_info.max
    local step = widget_info.step
    local is_float = widget_info.is_float
    local cur = finite_num(st.value, min_v)
    local next_val = cur

    if action == "inc" then
      next_val = cur + step
    elseif action == "dec" then
      next_val = cur - step
    elseif action == "inc_big" then
      next_val = cur + step * 10
    elseif action == "dec_big" then
      next_val = cur - step * 10
    elseif action == "click" and vcol then
      local s = widget_info.track_start_vcol
      local e = widget_info.track_end_vcol
      if vcol < s - 1 or vcol > e + 1 then
        return nil, nil
      end
      local clamped = math.max(s, math.min(e, vcol))
      local ratio = (e > s) and ((clamped - s) / (e - s)) or 0
      next_val = min_v + ratio * (max_v - min_v)
    elseif action == "drag" and vcol then
      local s = widget_info.track_start_vcol
      local e = widget_info.track_end_vcol
      local clamped = math.max(s, math.min(e, vcol))
      local ratio = (e > s) and ((clamped - s) / (e - s)) or 0
      next_val = min_v + ratio * (max_v - min_v)
    else
      return nil, nil
    end

    next_val = finite_num(round_step(next_val, min_v, max_v, step, is_float), cur)
    if next_val == cur then
      return nil, nil
    end
    st.value = next_val
    return "update", { value = next_val }
  elseif kind == "checkbox" then
    if action == "toggle" or action == "click" or action == "inc" or action == "dec" then
      local nv = not (st.value == true)
      st.value = nv
      return "update", { value = nv }
    end
  elseif kind == "choice" then
    local n = widget_info.count or 0
    if n <= 0 then
      return nil, nil
    end
    if n == 1 then
      if st.index == nil then
        st.index = 0
        return "update", { index = 0 }
      end
      return nil, nil
    end
    local idx0 = tonumber(st.index) or 0
    local next_idx = idx0
    if action == "inc" or action == "inc_big" or action == "toggle" or action == "click" then
      next_idx = (idx0 + 1) % n
    elseif action == "dec" or action == "dec_big" then
      next_idx = (idx0 - 1 + n) % n
    end
    if next_idx == idx0 then
      return nil, nil
    end
    st.index = next_idx
    return "update", { index = next_idx }
  elseif kind == "button" then
    if action == "toggle" or action == "click" then
      return "custom", { event = "click" }
    end
  end

  return nil, nil
end

return M
