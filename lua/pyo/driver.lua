-- Persistent real-time Kitty render driver manager for pyo.nvim.
-- Drives python/pyo_driver.py over NDJSON stdin/stdout to render transparent,
-- theme-matched big headings and LaTeX math ($$...$$) without temp files.

local graphics = require("pyo.graphics")
local server = require("pyo.server")

local M = {}

local driver_opts = {
  enabled = true,
  headings = "auto", -- "auto" | "graphics" | "text"
  math = true,
  inline_math = true,
  font = nil,
  font_bold = nil,
}
local python_override = nil

local job_id = nil
local running = false
local unavailable = false
local crash_count = 0
local MAX_CRASHES = 3
local resolved_python = nil
local next_req_id = 0

local MAX_CACHE = 2048
local cache = {} -- key -> result table
local cache_order = {} -- list of keys
local in_flight = {} -- key -> true
local pending_reqs = {} -- req_id -> { keys = {...}, callbacks = { fn... } }
local key_waiters = {} -- key -> { fn... }
local cached_fonts = nil
local fonts_waiters = {} -- req_id -> { fn... }

--- Configure render driver options.
---@param opts? table
function M.setup(opts)
  opts = opts or {}
  python_override = opts.python_path
  unavailable = false
  crash_count = 0
  resolved_python = nil
  local d = opts.driver or {}
  driver_opts = {
    enabled = (d.enabled ~= false),
    headings = d.headings or "auto",
    math = (d.math ~= false),
    inline_math = (d.inline_math ~= false),
    font = d.font,
    font_bold = d.font_bold,
  }
end

function M.should_use_headings(opts)
  local d = (opts and opts.driver) or driver_opts
  if d.enabled == false or d.headings == "text" or unavailable then
    return false
  end
  return graphics.is_supported()
end

function M.should_use_math(opts)
  local d = (opts and opts.driver) or driver_opts
  if d.enabled == false or d.math == false or unavailable then
    return false
  end
  return graphics.is_supported()
end

function M.should_use_inline_math(opts)
  local d = (opts and opts.driver) or driver_opts
  if d.enabled == false or d.math == false or d.inline_math == false or unavailable then
    return false
  end
  return graphics.is_supported()
end

function M.should_use_images(opts)
  local d = (opts and opts.driver) or driver_opts
  if d.enabled == false or unavailable then
    return false
  end
  return graphics.is_supported()
end

function M.reset()
  M.stop()
  cache = {}
  cache_order = {}
  cached_fonts = nil
  resolved_python = nil
  unavailable = false
  crash_count = 0
end

--- Build deterministic content-addressable cache key for a heading, math, or image block.
function M.make_key(block, cell_w, cell_h)
  local cw = math.floor((cell_w or 10) * 10 + 0.5)
  local ch = math.floor((cell_h or 20) * 10 + 0.5)
  local parts = {
    tostring(block.kind or ""),
    tostring(block.level or ""),
    tostring(block.text or block.tex or block.path or ""),
    tostring(block.mtime or ""),
    tostring(block.size or ""),
    tostring(block.max_cols or ""),
    tostring(block.max_rows or ""),
    string.format("%.3f", tonumber(block.scale) or 1.0),
    string.format("%.3f", tonumber(block.base_factor) or 1.46),
    tostring(cw),
    tostring(ch),
    tostring(block.fg or ""),
    tostring(block.accent or ""),
    tostring(block.font_family or ""),
    tostring(block.font_bold or ""),
    tostring(block.font_regular or ""),
    tostring(block.mathtext_fontset or ""),
  }
  return vim.fn.sha256(table.concat(parts, "\31"))
end

function M.get_cached(key)
  return cache[key]
end

local function put_cache(key, val)
  if not key or key == "" then
    return
  end
  if cache[key] == nil then
    table.insert(cache_order, key)
  end
  cache[key] = val
  while #cache_order > MAX_CACHE do
    local oldest = table.remove(cache_order, 1)
    cache[oldest] = nil
  end
end

local function send_json(tbl)
  if not running or not job_id then
    return false
  end
  local ok, line = pcall(vim.json.encode, tbl)
  if not ok then
    return false
  end
  local sent_ok, sent = pcall(vim.fn.chansend, job_id, line .. "\n")
  return sent_ok and (sent or 0) > 0
end

local function handle_line(line)
  if not line or line == "" then
    return
  end
  local ok, ev = pcall(vim.json.decode, line, { luanil = { object = true } })
  if not ok or type(ev) ~= "table" then
    return
  end

  if ev.event == "shutdown_ok" then
    running = false
    return
  end

  if ev.event == "fonts_list" then
    crash_count = 0
    cached_fonts = ev.fonts or {}
    local waiters = fonts_waiters[ev.id]
    fonts_waiters[ev.id] = nil
    if waiters then
      for _, fn in ipairs(waiters) do
        pcall(fn, cached_fonts)
      end
    end
    return
  end

  if ev.event == "rendered_blocks" then
    crash_count = 0
    local cbs_to_run = {}
    local seen_cb = {}

    for _, res in ipairs(ev.results or {}) do
      if type(res) == "table" and res.key then
        put_cache(res.key, res)
        in_flight[res.key] = nil
        local waiters = key_waiters[res.key]
        key_waiters[res.key] = nil
        if waiters then
          for _, fn in ipairs(waiters) do
            if not seen_cb[fn] then
              seen_cb[fn] = true
              table.insert(cbs_to_run, fn)
            end
          end
        end
      end
    end

    if ev.id and pending_reqs[ev.id] then
      local pr = pending_reqs[ev.id]
      pending_reqs[ev.id] = nil
      for _, k in ipairs(pr.keys or {}) do
        in_flight[k] = nil
        local waiters = key_waiters[k]
        key_waiters[k] = nil
        if waiters then
          for _, fn in ipairs(waiters) do
            if not seen_cb[fn] then
              seen_cb[fn] = true
              table.insert(cbs_to_run, fn)
            end
          end
        end
      end
      for _, fn in ipairs(pr.callbacks or {}) do
        if not seen_cb[fn] then
          seen_cb[fn] = true
          table.insert(cbs_to_run, fn)
        end
      end
    end

    for _, fn in ipairs(cbs_to_run) do
      pcall(fn)
    end
  end
end

local function ensure_started()
  if unavailable then
    return false
  end
  if running and job_id then
    return true
  end

  local py = server.resolve_python({ python_path = python_override })
  if not py or py == "" or vim.fn.executable(py) ~= 1 then
    unavailable = true
    return false
  end

  local driver_py = server.plugin_root() .. "/python/pyo_driver.py"
  if vim.fn.filereadable(driver_py) ~= 1 then
    unavailable = true
    return false
  end

  resolved_python = py
  local job_stdout = ""
  local jid = vim.fn.jobstart({ py, driver_py }, {
    detach = true,
    stdout_buffered = false,
    stderr_buffered = false,
    on_stdout = function(cb_jid, data, _)
      if not data or (job_id ~= nil and cb_jid ~= job_id) then
        return
      end
      for i, chunk in ipairs(data) do
        if i == 1 then
          job_stdout = job_stdout .. chunk
        else
          local completed = job_stdout
          job_stdout = chunk
          if completed ~= "" then
            vim.schedule(function()
              if running and job_id == cb_jid then
                handle_line(completed)
              end
            end)
          end
        end
      end
    end,
    on_exit = function(cb_jid, code, _)
      vim.schedule(function()
        if job_id ~= cb_jid then
          return
        end
        local was_running = running
        running = false
        job_id = nil
        in_flight = {}
        local old_pending = pending_reqs
        pending_reqs = {}
        local old_key_waiters = key_waiters
        key_waiters = {}
        local pending_fonts = fonts_waiters
        fonts_waiters = {}
        local cbs_to_run = {}
        local seen_cb = {}
        for _, pr in pairs(old_pending) do
          for _, fn in ipairs(pr.callbacks or {}) do
            if not seen_cb[fn] then
              seen_cb[fn] = true
              table.insert(cbs_to_run, fn)
            end
          end
        end
        for _, waiters in pairs(old_key_waiters) do
          for _, fn in ipairs(waiters) do
            if not seen_cb[fn] then
              seen_cb[fn] = true
              table.insert(cbs_to_run, fn)
            end
          end
        end
        for _, fn in ipairs(cbs_to_run) do
          pcall(fn)
        end
        for _, waiters in pairs(pending_fonts) do
          for _, fn in ipairs(waiters) do
            pcall(fn, {})
          end
        end
        if was_running and code ~= 0 then
          crash_count = crash_count + 1
          if crash_count >= MAX_CRASHES then
            unavailable = true
          end
        end
      end)
    end,
  })

  if jid <= 0 then
    unavailable = true
    return false
  end

  job_id = jid
  running = true
  return true
end

--- Request asynchronous rendering for uncached heading/math blocks.
---@param blocks table[]
---@param cell_w number
---@param cell_h number
---@param on_ready? function
function M.request_blocks(blocks, cell_w, cell_h, on_ready)
  if not blocks or #blocks == 0 or unavailable then
    return false
  end

  local to_send = {}
  local keys = {}
  local has_in_flight = false
  local seen = {}

  for _, b in ipairs(blocks) do
    local k = b.key
    if k and not seen[k] then
      seen[k] = true
      if cache[k] == nil then
        if in_flight[k] then
          has_in_flight = true
          if on_ready then
            key_waiters[k] = key_waiters[k] or {}
            table.insert(key_waiters[k], on_ready)
          end
        else
          in_flight[k] = true
          table.insert(to_send, b)
          table.insert(keys, k)
          if on_ready then
            key_waiters[k] = key_waiters[k] or {}
            table.insert(key_waiters[k], on_ready)
          end
        end
      end
    end
  end

  if #to_send == 0 then
    return has_in_flight
  end

  if not ensure_started() then
    for _, k in ipairs(keys) do
      in_flight[k] = nil
      key_waiters[k] = nil
    end
    return false
  end

  next_req_id = next_req_id + 1
  local req_id = next_req_id
  pending_reqs[req_id] = {
    keys = keys,
    callbacks = on_ready and { on_ready } or {},
  }

  local ok = send_json({
    id = req_id,
    cmd = "render_blocks",
    cell_w = cell_w,
    cell_h = cell_h,
    blocks = to_send,
  })
  if not ok then
    pending_reqs[req_id] = nil
    for _, k in ipairs(keys) do
      in_flight[k] = nil
      key_waiters[k] = nil
    end
    return false
  end
  return true
end

--- Discover available bundled and system fonts via pyo_driver.py (cached in Lua).
---@param on_ready function(fonts: table[])
function M.list_fonts(on_ready)
  if cached_fonts ~= nil then
    vim.schedule(function()
      pcall(on_ready, cached_fonts)
    end)
    return true
  end
  if unavailable or not ensure_started() then
    vim.schedule(function()
      pcall(on_ready, {})
    end)
    return false
  end

  next_req_id = next_req_id + 1
  local req_id = next_req_id
  fonts_waiters[req_id] = { on_ready }
  local ok = send_json({ id = req_id, cmd = "list_fonts" })
  if not ok then
    fonts_waiters[req_id] = nil
    vim.schedule(function()
      pcall(on_ready, {})
    end)
    return false
  end
  return true
end

function M.clear_cache()
  cache = {}
  cache_order = {}
  if running and job_id then
    send_json({ cmd = "clear_cache" })
  end
end

function M.stop()
  if not running or not job_id then
    return false
  end
  local jid = job_id
  send_json({ cmd = "shutdown" })
  pcall(vim.fn.chanclose, jid, "stdin")
  pcall(vim.fn.jobstop, jid)
  running = false
  job_id = nil
  in_flight = {}
  pending_reqs = {}
  key_waiters = {}
  local pending_fonts = fonts_waiters
  fonts_waiters = {}
  for _, waiters in pairs(pending_fonts) do
    for _, fn in ipairs(waiters) do
      pcall(fn, {})
    end
  end
  return true
end

function M.status()
  return {
    running = running,
    available = not unavailable,
    cache_size = #cache_order,
    python_path = resolved_python or server.resolve_python({ python_path = python_override }),
  }
end

return M