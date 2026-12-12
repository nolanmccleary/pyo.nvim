local M = {}

local uv = vim.uv

--- Stop and close a libuv timer handle safely; returns nil for easy field clearing.
---@param timer uv_timer_t|nil
---@return nil
function M.stop_timer(timer)
  if timer then
    pcall(timer.stop, timer)
    if not pcall(timer.is_closing, timer) or not timer:is_closing() then
      pcall(timer.close, timer)
    end
  end
  return nil
end

--- Replace any prior one-shot timer with a newly armed libuv timer.
---@param prev uv_timer_t|nil
---@param ms integer
---@param fn function
---@return uv_timer_t
function M.arm_timer(prev, ms, fn)
  M.stop_timer(prev)
  local timer = uv.new_timer()
  timer:start(math.max(0, ms or 0), 0, fn)
  return timer
end

--- Atomically write data to path using a temp file in the destination directory.
---@param path string
---@param data string
---@param mode? integer
---@return boolean ok
---@return string|nil err
function M.atomic_write(path, data, mode)
  local dir = vim.fn.fnamemodify(path, ":h")
  if dir and dir ~= "" then
    local ok_mk, mk_err = pcall(vim.fn.mkdir, dir, "p")
    if not ok_mk then
      return false, tostring(mk_err)
    end
  end
  local tmp_path = string.format("%s.tmp.%d.%d", path, uv.os_getpid(), uv.hrtime())
  local fd, open_err = uv.fs_open(tmp_path, "w", mode or 438)
  if not fd then
    return false, open_err
  end
  local ok_w, write_err = uv.fs_write(fd, data, 0)
  local ok_c, close_err = uv.fs_close(fd)
  if not ok_w or not ok_c then
    pcall(uv.fs_unlink, tmp_path)
    return false, write_err or close_err
  end
  local ok_r, ren_err = uv.fs_rename(tmp_path, path)
  if not ok_r then
    pcall(uv.fs_unlink, tmp_path)
    return false, ren_err
  end
  return true, nil
end

--- Create a bounded FIFO cache object.
---@param max_size integer
---@return table
function M.new_fifo_cache(max_size)
  local store = {}
  local order = {}
  return {
    get = function(key)
      return store[key]
    end,
    put = function(key, val)
      if key == nil then
        return
      end
      if store[key] == nil then
        table.insert(order, key)
      end
      store[key] = val
      while #order > max_size do
        local oldest = table.remove(order, 1)
        store[oldest] = nil
      end
    end,
    clear = function()
      store = {}
      order = {}
    end,
    size = function()
      return #order
    end,
  }
end

--- Return num if it is a finite number, otherwise nil.
---@param num any
---@return number|nil
function M.finite_num(num)
  if type(num) ~= "number" or num ~= num or num == math.huge or num == -math.huge then
    return nil
  end
  return num
end

--- Decode percent-encoded URL components.
---@param s string
---@return string
function M.url_decode(s)
  return (s:gsub("%%(%x%x)", function(hex)
    return string.char(tonumber(hex, 16))
  end))
end

--- Canonicalize a filesystem path cleanly without trailing separators.
---@param path string|nil
---@return string
function M.canon_path(path)
  if type(path) ~= "string" or path == "" then
    return ""
  end
  local real = uv.fs_realpath(path)
  if real and real ~= "" then
    return real
  end
  local norm = vim.fn.fnamemodify(path, ":p"):gsub("[/\\]+$", "")
  return norm ~= "" and norm or path
end

--- Resolve rel relative to base_dir unless rel is already rooted.
---@param base_dir string
---@param rel string
---@return string
function M.resolve_rel_path(base_dir, rel)
  if not rel or rel == "" or rel:match("^/") or rel:match("^%a:[/\\]") or rel:match("^\\\\") then
    return rel
  end
  return (base_dir and base_dir ~= "") and (base_dir .. "/" .. rel) or rel
end

--- Display cell width with printable-ASCII fast path.
---@param s string
---@return integer
function M.strwidth(s)
  local n = #s
  for i = 1, n do
    local b = s:byte(i)
    if b < 0x20 or b > 0x7E then
      return vim.api.nvim_strwidth(s)
    end
  end
  return n
end

--- NUL-safe SHA-256 hex digest (Neovim's vim.fn.sha256 rejects NUL-containing strings as Blobs).
---@param s string
---@return string
function M.sha256(s)
  if s:find("\0", 1, true) then
    return vim.fn.sha256("pyo_nul_b64:" .. vim.base64.encode(s))
  end
  return vim.fn.sha256(s)
end

--- Emit a scheduled error notification prefixed with context.
---@param ctx string
---@param err any
function M.notify_err(ctx, err)
  vim.schedule(function()
    vim.notify(string.format("pyo: %s: %s", ctx, tostring(err)), vim.log.levels.ERROR)
  end)
end

return M
