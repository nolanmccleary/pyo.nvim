-- Kitty Graphics Protocol via Unicode Placeholders (U+10EEEE) + tmux passthrough.
-- Supports local temp-file transmission (t=f), SSH-portable direct chunked transmission (t=d),
-- dynamic terminal cell geometry via TIOCGWINSZ, and accurate outer-terminal detection.

local M = {}

local PLACEHOLDER = vim.fn.nr2char(0x10EEEE)

-- Exact first 128 non-normalizing Mn;230 combining codepoints from Kitty's
-- rowcolumn-diacritics.txt (0-indexed: DIACRITICS[0] .. DIACRITICS[127]).
local DIACRITIC_CODEPOINTS = {
  0x0305, 0x030D, 0x030E, 0x0310, 0x0312, 0x033D, 0x033E, 0x033F,
  0x0346, 0x034A, 0x034B, 0x034C, 0x0350, 0x0351, 0x0352, 0x0357,
  0x035B, 0x0363, 0x0364, 0x0365, 0x0366, 0x0367, 0x0368, 0x0369,
  0x036A, 0x036B, 0x036C, 0x036D, 0x036E, 0x036F, 0x0483, 0x0484,
  0x0485, 0x0486, 0x0487, 0x0592, 0x0593, 0x0594, 0x0595, 0x0597,
  0x0598, 0x0599, 0x059C, 0x059D, 0x059E, 0x059F, 0x05A0, 0x05A1,
  0x05A8, 0x05A9, 0x05AB, 0x05AC, 0x05AF, 0x05C4, 0x0610, 0x0611,
  0x0612, 0x0613, 0x0614, 0x0615, 0x0616, 0x0617, 0x0657, 0x0658,
  0x0659, 0x065A, 0x065B, 0x065D, 0x065E, 0x06D6, 0x06D7, 0x06D8,
  0x06D9, 0x06DA, 0x06DB, 0x06DC, 0x06DF, 0x06E0, 0x06E1, 0x06E2,
  0x06E4, 0x06E7, 0x06E8, 0x06EB, 0x06EC, 0x0730, 0x0732, 0x0733,
  0x0735, 0x0736, 0x073A, 0x073D, 0x073F, 0x0740, 0x0741, 0x0743,
  0x0745, 0x0747, 0x0749, 0x074A, 0x07EB, 0x07EC, 0x07ED, 0x07EE,
  0x07EF, 0x07F0, 0x07F1, 0x07F3, 0x0816, 0x0817, 0x0818, 0x0819,
  0x081B, 0x081C, 0x081D, 0x081E, 0x081F, 0x0820, 0x0821, 0x0822,
  0x0823, 0x0825, 0x0826, 0x0827, 0x0829, 0x082A, 0x082B, 0x082C,
}

local DIACRITICS = {}
for idx, cp in ipairs(DIACRITIC_CODEPOINTS) do
  DIACRITICS[idx - 1] = vim.fn.nr2char(cp)
end

-- State
local graphics_mode = "auto" -- "auto" | "kitty" | "off"
local force_direct = false
local tmux_auto_passthrough = true
local test_transport = nil

function M._set_test_transport(fn)
  test_transport = fn
end
local next_img_id = 0x010101
local hash_cache = {} -- key -> entry
local b64_meta_cache = setmetatable({}, { __mode = "k" }) -- raw b64 str -> { clean, w, h, base_hash? }
local buf_images = {} -- bufnr -> { img_id = true }
local active_render_ids = {} -- bufnr -> { img_id = true }
local capture_stack = {} -- bufnr -> { img_id = true }
local img_hl_defined = {} -- img_id -> hl_name
local temp_files = {} -- tmp_path -> true
local session_tmp_dir = nil

local tmux_passthrough_checked = false
local tmux_passthrough_ok = false
local warned_passthrough = false
local tmux_outer_checked = false
local tmux_outer_ok = false
local cached_cell_size = nil

local ffi_ok, ffi = pcall(require, "ffi")
if ffi_ok then
  pcall(ffi.cdef, [[
    struct pyo_winsize {
      unsigned short ws_row;
      unsigned short ws_col;
      unsigned short ws_xpixel;
      unsigned short ws_ypixel;
    };
    int ioctl(int fd, unsigned long request, ...);
  ]])
end

--- Configure graphics options.
---@param opts? table { graphics?: string, force_direct?: boolean, tmux_auto_passthrough?: boolean }
function M.setup(opts)
  opts = opts or {}
  graphics_mode = opts.graphics or "auto"
  force_direct = opts.force_direct == true
  tmux_auto_passthrough = (opts.tmux_auto_passthrough ~= false)
end

--- Reset cached terminal/tmux detection and cell geometry (primarily for tests).
function M.reset_detection_cache()
  tmux_passthrough_checked = false
  tmux_passthrough_ok = false
  warned_passthrough = false
  tmux_outer_checked = false
  tmux_outer_ok = false
  cached_cell_size = nil
end

local function in_tmux()
  return vim.env.TMUX ~= nil and vim.env.TMUX ~= ""
end

local function is_nonempty(val)
  return val ~= nil and val ~= ""
end

--- Check whether direct remote base64 streaming (t=d) should be used instead of temp files.
function M.is_remote()
  if force_direct then
    return true
  end
  return is_nonempty(vim.env.SSH_CONNECTION)
    or is_nonempty(vim.env.SSH_TTY)
    or is_nonempty(vim.env.SSH_CLIENT)
end

local function direct_env_kitty_capable()
  if is_nonempty(vim.env.KITTY_WINDOW_ID)
    or is_nonempty(vim.env.KITTY_PID)
    or is_nonempty(vim.env.GHOSTTY_RESOURCES_DIR)
    or is_nonempty(vim.env.WEZTERM_PANE) then
    return true
  end
  local term = (vim.env.TERM or ""):lower()
  if term:find("kitty", 1, true) or term:find("ghostty", 1, true) then
    return true
  end
  local tp = vim.env.TERM_PROGRAM
  if tp == "kitty" or tp == "ghostty" or tp == "WezTerm" then
    return true
  end
  return false
end

local function tmux_outer_kitty_capable()
  if tmux_outer_checked then
    return tmux_outer_ok
  end
  tmux_outer_checked = true

  local pane = vim.env.TMUX_PANE
  local msg_cmd = (pane and pane ~= "")
    and { "tmux", "display-message", "-p", "-t", pane, "#{client_termname}|#{client_termtype}" }
    or { "tmux", "display-message", "-p", "#{client_termname}|#{client_termtype}" }
  local client_info = vim.fn.system(msg_cmd)
  if vim.v.shell_error == 0 and client_info then
    local lower = client_info:lower()
    if lower:find("kitty", 1, true) or lower:find("ghostty", 1, true) or lower:find("wezterm", 1, true) then
      tmux_outer_ok = true
      return true
    end
  end

  local env_out = vim.fn.system({ "tmux", "show-environment" })
  if vim.v.shell_error == 0 and env_out then
    for _, line in ipairs(vim.split(env_out, "\n", { plain = true })) do
      if line ~= "" and line:sub(1, 1) ~= "-" then
        if line:match("^KITTY_WINDOW_ID=.+")
          or line:match("^KITTY_PID=.+")
          or line:match("^GHOSTTY_RESOURCES_DIR=.+")
          or line:match("^WEZTERM_PANE=.+") then
          tmux_outer_ok = true
          return true
        end
        local tp = line:match("^TERM_PROGRAM=(.+)$")
        if tp == "kitty" or tp == "ghostty" or tp == "WezTerm" then
          tmux_outer_ok = true
          return true
        end
      end
    end
  end

  tmux_outer_ok = false
  return false
end

local function ensure_tmux_passthrough(readonly)
  if not in_tmux() then
    return true
  end
  if tmux_passthrough_checked then
    return tmux_passthrough_ok
  end

  local pane = vim.env.TMUX_PANE
  if not readonly and tmux_auto_passthrough then
    local cmd = (pane and pane ~= "")
      and { "tmux", "set", "-p", "-t", pane, "allow-passthrough", "on" }
      or { "tmux", "set", "-p", "allow-passthrough", "on" }
    vim.fn.system(cmd)
    if vim.v.shell_error == 0 then
      tmux_passthrough_checked = true
      tmux_passthrough_ok = true
      return true
    end
  end

  local check_cmd = (pane and pane ~= "")
    and { "tmux", "show-options", "-pv", "-t", pane, "allow-passthrough" }
    or { "tmux", "show-options", "-pv", "allow-passthrough" }
  local val = vim.trim(vim.fn.system(check_cmd) or "")
  if vim.v.shell_error == 0 and val ~= "" then
    if val == "on" or val == "all" then
      tmux_passthrough_checked = true
      tmux_passthrough_ok = true
      return true
    elseif val == "off" then
      tmux_passthrough_checked = true
      tmux_passthrough_ok = false
      if not readonly and not warned_passthrough then
        warned_passthrough = true
        vim.notify(
          "pyo: tmux pane allow-passthrough is off; figures will render as stubs",
          vim.log.levels.WARN
        )
      end
      return false
    end
  end
  local gval = vim.trim(vim.fn.system({ "tmux", "show-options", "-gv", "allow-passthrough" }) or "")
  if vim.v.shell_error == 0 and (gval == "on" or gval == "all") then
    tmux_passthrough_checked = true
    tmux_passthrough_ok = true
    return true
  end

  if not readonly then
    tmux_passthrough_checked = true
    tmux_passthrough_ok = false
    if not warned_passthrough then
      warned_passthrough = true
      vim.notify(
        "pyo: tmux allow-passthrough is off and could not be enabled; figures will render as stubs",
        vim.log.levels.WARN
      )
    end
  end
  return false
end

local function stderr_is_tty()
  if vim.v.stderr and vim.v.stderr > 0 and vim.uv and vim.uv.guess_handle then
    local ok, h = pcall(vim.uv.guess_handle, 2)
    return ok and h == "tty"
  end
  return false
end

local function can_write_tty()
  if vim.fn.has("win32") == 1 then
    return false
  end
  if stderr_is_tty() then
    return true
  end
  local f = io.open("/dev/tty", "wb")
  if f then
    f:close()
    return true
  end
  return false
end

local function has_tty_and_kitty(opts)
  if graphics_mode == "off" then
    return false
  end
  if test_transport ~= nil then
    return true
  end
  if #vim.api.nvim_list_uis() == 0 then
    return false
  end
  if graphics_mode ~= "kitty" then
    local capable = direct_env_kitty_capable()
    if not capable and in_tmux() then
      capable = tmux_outer_kitty_capable()
    end
    if not capable then
      return false
    end
  end
  if not can_write_tty() then
    return false
  end
  if in_tmux() and not ensure_tmux_passthrough(opts and opts.readonly) then
    return false
  end
  return true
end

function M.is_supported(opts)
  return has_tty_and_kitty(opts)
end

function M.tmux_passthrough_status()
  if not in_tmux() then
    return "n/a"
  end
  local pane = vim.env.TMUX_PANE
  local pval = vim.trim(vim.fn.system(
    (pane and pane ~= "")
      and { "tmux", "show-options", "-pv", "-t", pane, "allow-passthrough" }
      or { "tmux", "show-options", "-pv", "allow-passthrough" }
  ) or "")
  if vim.v.shell_error == 0 and (pval == "on" or pval == "all" or pval == "off") then
    return pval
  end
  local gval = vim.trim(vim.fn.system({ "tmux", "show-options", "-gv", "allow-passthrough" }) or "")
  if vim.v.shell_error == 0 and gval ~= "" then
    return gval
  end
  return "off"
end

local function tiocgwinsz_request()
  if not ffi_ok or ffi.os == "Windows" then
    return nil
  end
  if ffi.os == "OSX" or ffi.os == "BSD" then
    return 0x40087468
  elseif ffi.os == "Linux" then
    if ffi.arch == "x64" or ffi.arch == "x86" or ffi.arch == "arm" or ffi.arch == "arm64" then
      return 0x5413
    elseif ffi.arch == "ppc" or ffi.arch == "mips" or ffi.arch == "mips64" or ffi.arch == "mipsel" or ffi.arch == "mips64el" then
      return 0x40087468
    end
  end
  return nil
end

--- Probe terminal pixel cell dimensions via TIOCGWINSZ ioctl, then tmux fallback.
---@return table { cell_w = number, cell_h = number, detected = boolean }
function M.refresh_cell_size()
  local req = tiocgwinsz_request()
  if req then
    for _, fd in ipairs({ 2, 1, 0 }) do
      local ws = ffi.new("struct pyo_winsize")
      local ok, rc = pcall(ffi.C.ioctl, fd, req, ws)
      if ok and rc == 0 and ws.ws_col > 0 and ws.ws_row > 0 and ws.ws_xpixel > 0 and ws.ws_ypixel > 0 then
        cached_cell_size = {
          cell_w = ws.ws_xpixel / ws.ws_col,
          cell_h = ws.ws_ypixel / ws.ws_row,
          detected = true,
        }
        return cached_cell_size
      end
    end
  end

  if in_tmux() then
    local pane = vim.env.TMUX_PANE
    local msg_cmd = (pane and pane ~= "")
      and { "tmux", "display-message", "-p", "-t", pane, "#{client_cell_width} #{client_cell_height}" }
      or { "tmux", "display-message", "-p", "#{client_cell_width} #{client_cell_height}" }
    local out = vim.trim(vim.fn.system(msg_cmd) or "")
    if vim.v.shell_error == 0 then
      local cw, ch = out:match("^(%d+)%s+(%d+)$")
      cw = tonumber(cw)
      ch = tonumber(ch)
      if cw and ch and cw > 0 and ch > 0 then
        cached_cell_size = {
          cell_w = cw,
          cell_h = ch,
          detected = true,
        }
        return cached_cell_size
      end
    end
  end

  cached_cell_size = {
    cell_w = 10,
    cell_h = 20,
    detected = false,
  }
  return cached_cell_size
end

function M.get_cell_size()
  if not cached_cell_size then
    return M.refresh_cell_size()
  end
  return cached_cell_size
end

--- Extract pixel width & height from base64-encoded PNG IHDR chunk.
---@param b64_data string
---@return integer|nil, integer|nil
function M.png_dimensions(b64_data)
  if type(b64_data) ~= "string" or b64_data == "" then
    return nil, nil
  end
  local trimmed = b64_data:gsub("^%s+", "")
  local prefix = trimmed:sub(1, 128):gsub("%s+", ""):sub(1, 48)
  local rem = #prefix % 4
  if rem ~= 0 then
    prefix = prefix:sub(1, #prefix - rem)
  end
  if #prefix < 32 then
    return nil, nil
  end
  local ok, raw = pcall(vim.base64.decode, prefix)
  if not ok or not raw or #raw < 24 then
    return nil, nil
  end
  if raw:sub(1, 8) ~= "\137PNG\r\n\26\n" or raw:sub(13, 16) ~= "IHDR" then
    return nil, nil
  end
  local b1, b2, b3, b4 = raw:byte(17, 20)
  local h1, h2, h3, h4 = raw:byte(21, 24)
  local w = ((b1 * 256 + b2) * 256 + b3) * 256 + b4
  local h = ((h1 * 256 + h2) * 256 + h3) * 256 + h4
  if w <= 0 or h <= 0 then
    return nil, nil
  end
  return w, h
end

--- Compute terminal cell dimensions preserving image aspect ratio using real cell geometry.
---@param width integer|nil
---@param height integer|nil
---@param max_cols integer
---@param max_rows integer
---@return integer, integer
function M.compute_grid(width, height, max_cols, max_rows)
  max_cols = math.max(4, math.min(math.floor(max_cols or 120), 512))
  max_rows = math.max(1, math.min(math.floor(max_rows or 22), 127))
  if not width or not height or width <= 0 or height <= 0 then
    return math.min(60, max_cols), math.min(16, max_rows)
  end

  local cs = M.get_cell_size()
  local cell_w = cs.cell_w
  local cell_h = cs.cell_h
  local cell_aspect = cell_w / cell_h

  local desired_cols = math.min(max_cols, math.max(12, math.floor(width / cell_w + 0.5)))
  local desired_rows = math.max(2, math.floor(desired_cols * (height / width) * cell_aspect + 0.5))

  if desired_rows > max_rows then
    desired_rows = max_rows
    desired_cols = math.min(
      max_cols,
      math.max(4, math.floor(desired_rows * (width / height) / cell_aspect + 0.5))
    )
  end

  return desired_cols, desired_rows
end

local function write_tty(seq)
  if test_transport ~= nil then
    local ok = test_transport(seq)
    return ok ~= false
  end
  if vim.fn.has("win32") == 1 then
    return false
  end
  local payload = seq
  if in_tmux() then
    payload = "\027Ptmux;" .. seq:gsub("\027", "\027\027") .. "\027\\"
  end
  if stderr_is_tty() then
    local ok = pcall(vim.api.nvim_chan_send, vim.v.stderr, payload)
    if ok then
      return true
    end
  end
  local f = io.open("/dev/tty", "wb")
  if not f then
    return false
  end
  f:write(payload)
  f:flush()
  f:close()
  return true
end

local function ensure_img_hl(img_id)
  local existing = img_hl_defined[img_id]
  if existing then
    return existing
  end
  local hl = string.format("PyoImg_%06x", img_id)
  vim.api.nvim_set_hl(0, hl, { fg = string.format("#%06x", img_id) })
  img_hl_defined[img_id] = hl
  return hl
end

local function ensure_session_tmp_dir()
  if session_tmp_dir and vim.fn.isdirectory(session_tmp_dir) == 1 then
    return session_tmp_dir
  end
  local base = (vim.uv and vim.uv.os_tmpdir and vim.uv.os_tmpdir())
    or vim.fn.fnamemodify(vim.fn.tempname(), ":h")
  local cand = string.format("%s/pyo.nvim-img-%d", base:gsub("/+$", ""), vim.fn.getpid())
  local ok = pcall(vim.fn.mkdir, cand, "p", 448) -- 0700 owner-only permissions
  if not ok or vim.fn.isdirectory(cand) ~= 1 then
    return nil
  end
  session_tmp_dir = cand
  return session_tmp_dir
end

--- Expose current session image temp directory (for health/testing).
function M.get_session_tmp_dir()
  return ensure_session_tmp_dir()
end

local function write_temp_png(file_tag, clean_b64)
  local ok, raw = pcall(vim.base64.decode, clean_b64)
  if not ok or not raw or raw == "" then
    return nil
  end
  local dir = ensure_session_tmp_dir()
  if not dir then
    return nil
  end
  local path = string.format("%s/%s.png", dir, file_tag:sub(1, 16))
  local f = io.open(path, "wb")
  if not f then
    return nil
  end
  local wok = f:write(raw)
  local cok = f:close()
  if not wok or not cok then
    pcall(os.remove, path)
    return nil
  end
  temp_files[path] = true
  return path
end

--- Split base64 payload into <=4096-byte direct Kitty graphics chunks (t=d).
---@param img_id integer
---@param clean_b64 string
---@return string[]
function M.build_direct_chunks(img_id, clean_b64)
  local chunks = {}
  local chunk_size = 4096
  local n = #clean_b64
  if n <= chunk_size then
    chunks[1] = string.format("\027_Ga=t,t=d,f=100,i=%d,q=2;%s\027\\", img_id, clean_b64)
    return chunks
  end
  local idx = 1
  local pos = 1
  while pos <= n do
    local next_pos = math.min(n, pos + chunk_size - 1)
    local part = clean_b64:sub(pos, next_pos)
    local more = (next_pos < n) and 1 or 0
    if idx == 1 then
      chunks[idx] = string.format("\027_Ga=t,t=d,f=100,i=%d,q=2,m=%d;%s\027\\", img_id, more, part)
    else
      chunks[idx] = string.format("\027_Gm=%d;%s\027\\", more, part)
    end
    idx = idx + 1
    pos = next_pos + 1
  end
  return chunks
end

local function get_b64_meta(b64_data, need_hash)
  local meta = b64_meta_cache[b64_data]
  if not meta then
    local clean = (b64_data:find("[%s%z]") ~= nil) and b64_data:gsub("[%s%z]+", "") or b64_data
    local w, h = M.png_dimensions(clean)
    meta = { clean = clean, w = w, h = h }
    b64_meta_cache[b64_data] = meta
  end
  if need_hash and meta.base_hash == nil and meta.w and meta.h and meta.clean ~= "" then
    meta.base_hash = vim.fn.sha256(meta.clean)
  end
  return meta
end

local function transmit_with_grid(bufnr, clean, w, h, cols, rows, base_key)
  if not has_tty_and_kitty() or not w or not h or clean == "" then
    return {
      supported = false,
      width = w,
      height = h,
      cols = cols,
      rows = rows,
    }
  end

  local remote = M.is_remote()
  local key = string.format("%s:%dx%d:%s", base_key or vim.fn.sha256(clean), cols, rows, remote and "d" or "f")
  local cached = hash_cache[key]
  if cached then
    buf_images[bufnr] = buf_images[bufnr] or {}
    buf_images[bufnr][cached.id] = true
    if active_render_ids[bufnr] then
      active_render_ids[bufnr][cached.id] = true
    end
    if capture_stack[bufnr] then
      capture_stack[bufnr][cached.id] = true
    end
    ensure_img_hl(cached.id)
    return cached
  end

  local img_id = next_img_id
  next_img_id = next_img_id + 1
  if next_img_id > 0xFFFFFF then
    next_img_id = 0x010101
  end

  local function rollback_upload(tmp_path)
    pcall(write_tty, string.format("\027_Ga=d,d=I,i=%d,q=2;\027\\", img_id))
    if tmp_path then
      temp_files[tmp_path] = nil
      pcall(os.remove, tmp_path)
    end
    return {
      supported = false,
      width = w,
      height = h,
      cols = cols,
      rows = rows,
    }
  end

  local tmp_path = nil
  local place_seq = string.format("\027_Ga=p,U=1,i=%d,c=%d,r=%d,q=2;\027\\", img_id, cols, rows)
  if remote then
    for _, seq in ipairs(M.build_direct_chunks(img_id, clean)) do
      if not write_tty(seq) then
        return rollback_upload(nil)
      end
    end
    if not write_tty(place_seq) then
      return rollback_upload(nil)
    end
  else
    local file_tag = vim.fn.sha256(key):sub(1, 16)
    tmp_path = write_temp_png(file_tag, clean)
    if not tmp_path then
      return {
        supported = false,
        width = w,
        height = h,
        cols = cols,
        rows = rows,
      }
    end
    local b64_path = vim.base64.encode(tmp_path)
    local transmit_seq = string.format("\027_Ga=t,t=f,f=100,i=%d,q=2;%s\027\\", img_id, b64_path)
    if not write_tty(transmit_seq .. place_seq) then
      return rollback_upload(tmp_path)
    end
  end

  local hl = ensure_img_hl(img_id)
  local entry = {
    supported = true,
    id = img_id,
    hl = hl,
    cols = cols,
    rows = rows,
    width = w,
    height = h,
    tmp_path = tmp_path,
  }
  hash_cache[key] = entry
  buf_images[bufnr] = buf_images[bufnr] or {}
  buf_images[bufnr][img_id] = true
  if active_render_ids[bufnr] then
    active_render_ids[bufnr][img_id] = true
  end
  if capture_stack[bufnr] then
    capture_stack[bufnr][img_id] = true
  end
  return entry
end

--- Transmit base64 PNG to Kitty as a virtual placement sized to fit max_cols x max_rows.
---@param bufnr integer
---@param b64_data string
---@param max_cols integer
---@param max_rows integer
---@return table
function M.transmit_png(bufnr, b64_data, max_cols, max_rows)
  if type(b64_data) ~= "string" then
    return { supported = false, cols = 4, rows = 1 }
  end
  local meta = get_b64_meta(b64_data, true)
  local cols, rows = M.compute_grid(meta.w, meta.h, max_cols, max_rows)
  return transmit_with_grid(bufnr, meta.clean, meta.w, meta.h, cols, rows, meta.base_hash)
end

--- Transmit base64 PNG pre-rendered at exact terminal cell dimensions (cols x rows).
---@param bufnr integer
---@param b64_data string
---@param exact_cols integer
---@param exact_rows integer
---@param stable_key? string Optional pre-hashed content key (avoids sha256 on base64 PNGs)
---@return table
function M.transmit_png_exact(bufnr, b64_data, exact_cols, exact_rows, stable_key)
  if type(b64_data) ~= "string" then
    return { supported = false, cols = 1, rows = 1 }
  end
  local use_stable = (type(stable_key) == "string" and stable_key ~= "")
  local meta = get_b64_meta(b64_data, not use_stable)
  local cols = math.max(1, math.min(512, math.floor(exact_cols or 1)))
  local rows = math.max(1, math.min(127, math.floor(exact_rows or 1)))
  return transmit_with_grid(bufnr, meta.clean, meta.w, meta.h, cols, rows, use_stable and stable_key or meta.base_hash)
end

local function id_used_by_other_buf(img_id, exclude_bufnr)
  for obuf, oids in pairs(buf_images) do
    if obuf ~= exclude_bufnr and oids[img_id] then
      return true
    end
  end
  return false
end

local function evict_unused_ids(evict)
  if not evict or next(evict) == nil then
    return
  end
  if has_tty_and_kitty() then
    local seqs = {}
    for img_id, _ in pairs(evict) do
      table.insert(seqs, string.format("\027_Ga=d,d=I,i=%d,q=2\027\\", img_id))
    end
    if #seqs > 0 then
      write_tty(table.concat(seqs))
    end
  end
  for img_id, _ in pairs(evict) do
    img_hl_defined[img_id] = nil
  end
  for k, v in pairs(hash_cache) do
    if evict[v.id] then
      if v.tmp_path then
        pcall(os.remove, v.tmp_path)
        temp_files[v.tmp_path] = nil
      end
      hash_cache[k] = nil
    end
  end
end
M._evict_unused_ids = evict_unused_ids

function M.is_id_alive(img_id)
  return type(img_id) == "number" and img_hl_defined[img_id] ~= nil
end

--- Keep an image ID marked active during cached-cell render passes.
---@param bufnr integer
---@param img_id integer
function M.touch_id(bufnr, img_id)
  if not bufnr or type(img_id) ~= "number" then
    return
  end
  buf_images[bufnr] = buf_images[bufnr] or {}
  buf_images[bufnr][img_id] = true
  if active_render_ids[bufnr] then
    active_render_ids[bufnr][img_id] = true
  end
  if capture_stack[bufnr] then
    capture_stack[bufnr][img_id] = true
  end
  ensure_img_hl(img_id)
end

--- Run fn() and return an array of image IDs transmitted or touched for bufnr.
---@param bufnr integer
---@param fn function
---@return integer[]
function M.capture_ids(bufnr, fn)
  local prev = capture_stack[bufnr]
  local bucket = {}
  capture_stack[bufnr] = bucket
  local ok, err = pcall(fn)
  capture_stack[bufnr] = prev
  if not ok then
    error(err)
  end
  local ids = {}
  for id, _ in pairs(bucket) do
    if prev then
      prev[id] = true
    end
    table.insert(ids, id)
  end
  return ids
end

--- Begin tracking image IDs used during the current render pass for flicker-free pruning.
function M.begin_render(bufnr)
  active_render_ids[bufnr] = {}
end

--- Prune unused buffer image IDs once a buffer accumulates > 512 cached IDs.
function M.end_render(bufnr)
  local active = active_render_ids[bufnr]
  active_render_ids[bufnr] = nil
  local ids = buf_images[bufnr]
  if not ids or not active then
    return
  end

  local count = 0
  for _ in pairs(ids) do
    count = count + 1
  end
  if count <= 512 then
    return
  end

  local evict = {}
  for img_id, _ in pairs(ids) do
    if not active[img_id] then
      ids[img_id] = nil
      if not id_used_by_other_buf(img_id, bufnr) then
        evict[img_id] = true
      end
    end
  end

  evict_unused_ids(evict)
end

--- Build placeholder lines for a transmitted image (row/col diacritics).
---@param img table
---@return string[]
function M.placeholder_lines(img)
  local lines = {}
  local max_r = math.min(img.rows or 1, 127)
  local max_c = math.min(img.cols or 1, 512)
  for r = 0, max_r - 1 do
    local row_d = DIACRITICS[r]
    local cells = {}
    for c = 0, max_c - 1 do
      local col_d = DIACRITICS[c]
      if col_d then
        cells[c + 1] = PLACEHOLDER .. row_d .. col_d
      else
        -- Kitty spec: bare placeholder inherits same row and increments col by 1
        cells[c + 1] = PLACEHOLDER
      end
    end
    lines[r + 1] = table.concat(cells)
  end
  return lines
end

--- Delete all Kitty images and temp PNGs associated exclusively with a buffer.
---@param bufnr integer
function M.clear_buffer(bufnr)
  active_render_ids[bufnr] = nil
  local ids = buf_images[bufnr]
  if not ids then
    return
  end
  buf_images[bufnr] = nil

  local evict = {}
  for img_id, _ in pairs(ids) do
    if not id_used_by_other_buf(img_id, bufnr) then
      evict[img_id] = true
    end
  end

  evict_unused_ids(evict)
end

--- Remove all temp PNG files and session temp directory created during this Neovim session.
function M.cleanup_all()
  local all_ids = {}
  for _, ids in pairs(buf_images) do
    for img_id, _ in pairs(ids) do
      all_ids[img_id] = true
    end
  end
  evict_unused_ids(all_ids)
  for path, _ in pairs(temp_files) do
    pcall(os.remove, path)
  end
  if session_tmp_dir then
    pcall(vim.fn.delete, session_tmp_dir, "rf")
    session_tmp_dir = nil
  end
  temp_files = {}
  hash_cache = {}
  buf_images = {}
  active_render_ids = {}
end

return M