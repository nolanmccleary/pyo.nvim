-- Persistent real-time Kitty render driver manager for pyo.nvim.
-- Drives python/pyo_driver.py over persistent NDJSON stdin/stdout to render transparent,
-- theme-matched headings, LaTeX math, and converted images without per-block subprocesses.

local graphics = require("pyo.graphics")
local server = require("pyo.server")
local util = require("pyo.util")

local M = {}
local uv = vim.uv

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
local exiting = false
local crash_count = 0
local MAX_CRASHES = 3
local resolved_python = nil
local next_req_id = 0

local MAX_CACHE = 2048
local DISK_CACHE_VER = "v1"
local MAX_DISK_CACHE_FILES = 4096
local disk_cache_enabled = true
local configured_cache_dir = nil
local disk_cache_dir = nil
local disk_write_count = 0
local cache = util.new_fifo_cache(MAX_CACHE)
local in_flight = {} -- key -> true
local pending_reqs = {} -- req_id -> { keys = {...}, callbacks = { fn... } }
local key_waiters = {} -- key -> { fn... }
local cached_fonts = nil
local fonts_waiters = {} -- req_id -> { fn... }

local function resolve_disk_cache_dir(opts)
  return server.cache_dir(opts) .. "/driver_cache/" .. DISK_CACHE_VER
end

local function invoke_cb(fn, ...)
  local ok, err = pcall(fn, ...)
  if not ok then
    util.notify_err("driver callback", err)
  end
end

--- Configure render driver options.
---@param opts? table
function M.setup(opts)
  opts = opts or {}
  python_override = opts.python_path
  unavailable = false
  exiting = false
  crash_count = 0
  resolved_python = nil
  local d = opts.driver or {}
  driver_opts = {
    enabled = (d.enabled ~= false),
    headings = d.headings or "auto",
    math = (d.math ~= false),
    inline_math = (d.inline_math ~= false),
    disk_cache = (d.disk_cache ~= false),
    font = d.font,
    font_bold = d.font_bold,
  }
  disk_cache_enabled = (d.enabled ~= false) and (d.disk_cache ~= false)
  configured_cache_dir = opts.cache_dir
  disk_cache_dir = resolve_disk_cache_dir(opts)
end

local function get_disk_cache_dir()
  if not disk_cache_dir then
    disk_cache_dir = resolve_disk_cache_dir(nil)
  end
  return disk_cache_dir
end

local function driver_capable(opts, extra_ok)
  local d = (opts and opts.driver) or driver_opts
  return d.enabled ~= false and not unavailable and (not extra_ok or extra_ok(d)) and graphics.is_supported()
end

function M.should_use_headings(opts)
  return driver_capable(opts, function(d) return d.headings ~= "text" end)
end

function M.should_use_math(opts)
  return driver_capable(opts, function(d) return d.math ~= false end)
end

function M.should_use_inline_math(opts)
  return driver_capable(opts, function(d) return d.math ~= false and d.inline_math ~= false end)
end

function M.should_use_images(opts)
  return driver_capable(opts)
end

function M.reset()
  M.stop()
  cache.clear()
  cached_fonts = nil
  resolved_python = nil
  unavailable = false
  exiting = false
  crash_count = 0
  disk_cache_dir = resolve_disk_cache_dir({ cache_dir = configured_cache_dir })
end

function M.mark_exiting()
  exiting = true
end

--- Build deterministic content-addressable cache key for a heading, math, or image block.
function M.make_key(block, cell_w, cell_h)
  local cw = math.floor((cell_w or 10) * 10 + 0.5)
  local ch = math.floor((cell_h or 20) * 10 + 0.5)
  local def_bf = (block.kind == "inline_math" or block.kind == "math_prose") and 1.32 or 1.46
  local body_id
  if type(block.runs) == "table" then
    local rp = {}
    for _, r in ipairs(block.runs) do
      if type(r) == "table" then
        table.insert(rp, tostring(r.t or "") .. "\30" .. tostring(r.style or "") .. "\30" .. tostring(r.s or ""))
      end
    end
    body_id = table.concat(rp, "\29")
  else
    body_id = tostring(block.text or block.tex or block.data_hash or block.path or "")
  end
  local parts = {
    tostring(block.kind or ""),
    tostring(block.level or ""),
    body_id,
    tostring(block.mtime or ""),
    tostring(block.size or ""),
    tostring(block.max_cols or ""),
    tostring(block.max_rows or ""),
    string.format("%.3f", tonumber(block.scale) or 1.0),
    string.format("%.3f", tonumber(block.base_factor) or def_bf),
    tostring(cw),
    tostring(ch),
    tostring(block.fg or ""),
    tostring(block.accent or ""),
    tostring(block.code_fg or ""),
    tostring(block.font_family or ""),
    tostring(block.font_bold or ""),
    tostring(block.font_regular or ""),
    tostring(block.mathtext_fontset or ""),
  }
  return util.sha256(table.concat(parts, "\31"))
end

local function is_valid_hex_key(key)
  return type(key) == "string" and #key >= 8 and key:match("^[0-9a-fA-F]+$") ~= nil
end

local function disk_cache_path(key)
  if not disk_cache_enabled or not is_valid_hex_key(key) then
    return nil
  end
  local dir = get_disk_cache_dir()
  local shard = key:sub(1, 2):lower()
  return string.format("%s/%s/%s.cache", dir, shard, key:lower()), string.format("%s/%s", dir, shard)
end

local function prune_disk_cache_if_needed()
  local dir = get_disk_cache_dir()
  if vim.fn.isdirectory(dir) ~= 1 then
    return
  end
  local entries = {}
  for name, ftype in vim.fs.dir(dir, { depth = 2 }) do
    if ftype == "file" and name:sub(-6) == ".cache" then
      local fp = dir .. "/" .. name
      local st = uv.fs_stat(fp)
      table.insert(entries, { path = fp, mtime = (st and st.mtime and (st.mtime.sec or 0)) or 0 })
    end
  end
  if #entries <= MAX_DISK_CACHE_FILES then
    return
  end
  table.sort(entries, function(a, b) return a.mtime < b.mtime end)
  for i = 1, #entries - math.floor(MAX_DISK_CACHE_FILES * 0.85) do
    pcall(uv.fs_unlink, entries[i].path)
  end
end

local function read_disk_cache(key)
  local path = disk_cache_path(key)
  if not path then
    return nil
  end
  local f = io.open(path, "rb")
  if not f then
    return nil
  end
  local header = f:read("*l")
  local b64 = f:read("*a")
  f:close()
  if type(header) ~= "string" or type(b64) ~= "string" then
    return nil
  end
  local ver, cols_s, rows_s, px_w_s, px_h_s = header:match("^(%d+)%s+(%d+)%s+(%d+)%s+(%d+)%s+(%d+)$")
  if ver ~= "1" then
    return nil
  end
  local cols = tonumber(cols_s)
  local rows = tonumber(rows_s)
  local px_w = tonumber(px_w_s)
  local px_h = tonumber(px_h_s)
  b64 = b64:gsub("[%r\n]+$", "")
  if not cols or cols <= 0 or not rows or rows <= 0 or b64 == "" then
    return nil
  end
  local entry = {
    key = key,
    ok = true,
    cols = cols,
    rows = rows,
    px_w = px_w or 0,
    px_h = px_h or 0,
    png_b64 = b64,
  }
  cache.put(key, entry)
  return entry
end

local function write_disk_cache(key, res)
  if not disk_cache_enabled or type(res) ~= "table" or res.ok ~= true then
    return
  end
  if type(res.png_b64) ~= "string" or res.png_b64 == "" then
    return
  end
  local cols = tonumber(res.cols) or 0
  local rows = tonumber(res.rows) or 0
  if cols <= 0 or rows <= 0 then
    return
  end
  local path = disk_cache_path(key)
  if not path then
    return
  end
  local px_w = math.max(0, math.floor(tonumber(res.px_w) or 0))
  local px_h = math.max(0, math.floor(tonumber(res.px_h) or 0))
  local header = string.format("1 %d %d %d %d\n", math.floor(cols), math.floor(rows), px_w, px_h)
  if not util.atomic_write(path, header .. res.png_b64, 384) then
    return
  end
  disk_write_count = disk_write_count + 1
  if disk_write_count >= 256 then
    disk_write_count = 0
    prune_disk_cache_if_needed()
  end
end

function M.get_cached(key)
  local mem = cache.get(key)
  if mem ~= nil then
    return mem
  end
  if disk_cache_enabled then
    return read_disk_cache(key)
  end
  return nil
end

local function send_json(tbl)
  return running and server._send_json(job_id, tbl)
end

local function collect_callbacks(list, out, seen)
  if not list then
    return
  end
  for _, fn in ipairs(list) do
    if not seen[fn] then
      seen[fn] = true
      table.insert(out, fn)
    end
  end
end

local function clear_job_state(notify_block_waiters)
  running = false
  job_id = nil
  in_flight = {}
  local old_pending, old_key_waiters, old_fonts = pending_reqs, key_waiters, fonts_waiters
  pending_reqs = {}
  key_waiters = {}
  fonts_waiters = {}
  if notify_block_waiters then
    local cbs, seen = {}, {}
    for _, pr in pairs(old_pending) do
      collect_callbacks(pr.callbacks, cbs, seen)
    end
    for _, waiters in pairs(old_key_waiters) do
      collect_callbacks(waiters, cbs, seen)
    end
    for _, fn in ipairs(cbs) do
      invoke_cb(fn)
    end
  end
  for _, waiters in pairs(old_fonts) do
    for _, fn in ipairs(waiters) do
      invoke_cb(fn, {})
    end
  end
end

local function release_pending_request(req_id, cbs, seen)
  local pr = req_id and pending_reqs[req_id] or nil
  if not pr then
    return
  end
  pending_reqs[req_id] = nil
  for _, k in ipairs(pr.keys or {}) do
    in_flight[k] = nil
    local waiters = key_waiters[k]
    key_waiters[k] = nil
    collect_callbacks(waiters, cbs, seen)
  end
  collect_callbacks(pr.callbacks, cbs, seen)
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

  if ev.event == "driver_error" then
    if ev.id then
      local cbs, seen = {}, {}
      release_pending_request(ev.id, cbs, seen)
      for _, fn in ipairs(cbs) do
        invoke_cb(fn)
      end
      local fwaiters = fonts_waiters[ev.id]
      fonts_waiters[ev.id] = nil
      for _, fn in ipairs(fwaiters or {}) do
        invoke_cb(fn, {})
      end
    end
    return
  end

  if ev.event == "fonts_list" then
    crash_count = 0
    cached_fonts = ev.fonts or {}
    local waiters = fonts_waiters[ev.id]
    fonts_waiters[ev.id] = nil
    for _, fn in ipairs(waiters or {}) do
      invoke_cb(fn, cached_fonts)
    end
    return
  end

  if ev.event == "rendered_blocks" then
    crash_count = 0
    local cbs, seen = {}, {}
    for _, res in ipairs(ev.results or {}) do
      if type(res) == "table" and res.key then
        cache.put(res.key, res)
        write_disk_cache(res.key, res)
        in_flight[res.key] = nil
        local waiters = key_waiters[res.key]
        key_waiters[res.key] = nil
        collect_callbacks(waiters, cbs, seen)
      end
    end
    release_pending_request(ev.id, cbs, seen)
    for _, fn in ipairs(cbs) do
      invoke_cb(fn)
    end
  end
end

local function ensure_started()
  if exiting or vim.v.exiting ~= vim.NIL or unavailable then
    return false
  end
  if running and job_id then
    return true
  end

  local py = server.resolve_python({ python_path = python_override })
  local driver_py = server.plugin_root() .. "/python/pyo_driver.py"
  if not py or py == "" or vim.fn.executable(py) ~= 1 or vim.fn.filereadable(driver_py) ~= 1 then
    unavailable = true
    return false
  end

  resolved_python = py
  local on_stdout = server._make_line_reader(
    function() return job_id end,
    function(jid) return running and job_id == jid end,
    handle_line
  )
  local jid = vim.fn.jobstart({ py, driver_py }, {
    detach = true,
    stdout_buffered = false,
    stderr_buffered = false,
    on_stdout = on_stdout,
    on_exit = function(cb_jid, code, _)
      vim.schedule(function()
        if job_id ~= cb_jid then
          return
        end
        local was_running = running
        clear_job_state(true)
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

local function strip_wire_block(b)
  if b.line == nil and b.mime == nil and b.data_hash == nil then
    return b
  end
  local copy = {}
  for k, v in pairs(b) do
    if k ~= "line" and k ~= "mime" and k ~= "data_hash" then
      copy[k] = v
    end
  end
  return copy
end

--- Non-blocking warmup of pyo_driver + matplotlib/mathtext before preview is opened.
function M.prewarm()
  if exiting or vim.v.exiting ~= vim.NIL or unavailable or driver_opts.enabled == false then
    return false
  end
  if not graphics.is_supported({ readonly = true }) then
    return false
  end
  if running and job_id then
    return true
  end
  if not ensure_started() then
    return false
  end
  next_req_id = next_req_id + 1
  return send_json({ id = next_req_id, cmd = "warmup" })
end

local function sort_by_viewport(to_send, viewport)
  if type(viewport) ~= "table" or not tonumber(viewport.top_line) or not tonumber(viewport.bot_line) or #to_send <= 10 then
    return
  end
  local top_l = tonumber(viewport.top_line)
  local bot_l = tonumber(viewport.bot_line)
  local win_top = top_l - 5
  local win_bot = bot_l + 15
  local function dist(entry)
    local ln = tonumber(entry.block.line)
    if not ln then
      return 1e9 + entry.orig_idx
    end
    if ln >= win_top and ln <= win_bot then
      return 0
    end
    return math.min(math.abs(ln - top_l), math.abs(ln - bot_l))
  end
  table.sort(to_send, function(a, b)
    local da, db = dist(a), dist(b)
    if da ~= db then
      return da < db
    end
    return a.orig_idx < b.orig_idx
  end)
end

local function dispatch_chunks(to_send, cell_w, cell_h, on_ready)
  local total = #to_send
  local pos = 1
  local first_chunk = true
  local any_sent = false
  while pos <= total do
    local chunk_limit = first_chunk and 10 or 16
    first_chunk = false
    local chunk_end = math.min(total, pos + chunk_limit - 1)
    local chunk_blocks = {}
    local chunk_keys = {}
    for j = pos, chunk_end do
      local b = to_send[j].block
      table.insert(chunk_blocks, strip_wire_block(b))
      table.insert(chunk_keys, b.key)
    end

    next_req_id = next_req_id + 1
    local req_id = next_req_id
    pending_reqs[req_id] = {
      keys = chunk_keys,
      callbacks = on_ready and { on_ready } or {},
    }

    local ok = send_json({
      id = req_id,
      cmd = "render_blocks",
      cell_w = cell_w,
      cell_h = cell_h,
      blocks = chunk_blocks,
    })
    if not ok then
      pending_reqs[req_id] = nil
      for j = pos, total do
        local k = to_send[j].block.key
        in_flight[k] = nil
        key_waiters[k] = nil
      end
      return any_sent
    end
    any_sent = true
    pos = chunk_end + 1
  end
  return any_sent
end

--- Request asynchronous rendering for uncached heading/math blocks (viewport-first chunked streaming).
---@param blocks table[]
---@param cell_w number
---@param cell_h number
---@param on_ready? function
---@param viewport? table { top_line?: integer, bot_line?: integer }
function M.request_blocks(blocks, cell_w, cell_h, on_ready, viewport)
  if not blocks or #blocks == 0 or unavailable then
    return false
  end

  local to_send = {}
  local keys = {}
  local has_in_flight = false
  local seen = {}

  for idx, b in ipairs(blocks) do
    local k = b.key
    if k and not seen[k] then
      seen[k] = true
      if M.get_cached(k) == nil then
        if in_flight[k] then
          has_in_flight = true
          if on_ready then
            key_waiters[k] = key_waiters[k] or {}
            table.insert(key_waiters[k], on_ready)
          end
        else
          in_flight[k] = true
          table.insert(to_send, { block = b, orig_idx = idx })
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

  sort_by_viewport(to_send, viewport)
  return dispatch_chunks(to_send, cell_w, cell_h, on_ready)
end

--- Discover available bundled and system fonts via pyo_driver.py (cached in Lua).
---@param on_ready function(fonts: table[])
function M.list_fonts(on_ready)
  if cached_fonts ~= nil then
    vim.schedule(function()
      invoke_cb(on_ready, cached_fonts)
    end)
    return true
  end
  if unavailable or not ensure_started() then
    vim.schedule(function()
      invoke_cb(on_ready, {})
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
      invoke_cb(on_ready, {})
    end)
    return false
  end
  return true
end

function M.clear_disk_cache()
  local dir = get_disk_cache_dir()
  if dir and dir ~= "" and vim.fn.isdirectory(dir) == 1 then
    pcall(vim.fn.delete, dir, "rf")
  end
end

function M.clear_cache(clear_disk)
  cache.clear()
  if clear_disk == true then
    M.clear_disk_cache()
  end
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
  clear_job_state(false)
  return true
end

function M.status()
  return {
    running = running,
    available = not unavailable,
    cache_size = cache.size(),
    python_path = resolved_python or server.resolve_python({ python_path = python_override }),
  }
end

return M
