-- Kitty Graphics Protocol via Unicode Placeholders (U+10EEEE) + tmux passthrough.
-- Transmits PNGs via compact temp-file packets (t=f) + virtual placement (a=p,U=1)
-- and ensures tmux pane allow-passthrough is enabled automatically.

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

-- State: cache by sha256(b64 + dims) -> { id, hl, cols, rows, width, height, tmp_path }
local next_img_id = 0x010101
local hash_cache = {}
local buf_images = {} -- bufnr -> { img_id = true }
local temp_files = {} -- tmp_path -> true
local tmux_passthrough_checked = false
local tmux_passthrough_ok = false
local warned_passthrough = false

local function in_tmux()
  return vim.env.TMUX ~= nil and vim.env.TMUX ~= ""
end

local function ensure_tmux_passthrough()
  if not in_tmux() then
    return true
  end
  if tmux_passthrough_checked then
    return tmux_passthrough_ok
  end
  tmux_passthrough_checked = true

  local pane = vim.env.TMUX_PANE
  local cmd = (pane and pane ~= "")
    and { "tmux", "set", "-p", "-t", pane, "allow-passthrough", "on" }
    or { "tmux", "set", "-p", "allow-passthrough", "on" }
  vim.fn.system(cmd)
  if vim.v.shell_error == 0 then
    tmux_passthrough_ok = true
    return true
  end

  -- Fallback: check if already enabled globally/per-pane
  local check_cmd = (pane and pane ~= "")
    and { "tmux", "show-options", "-pv", "-t", pane, "allow-passthrough" }
    or { "tmux", "show-options", "-pv", "allow-passthrough" }
  local val = vim.trim(vim.fn.system(check_cmd) or "")
  if val == "on" or val == "all" then
    tmux_passthrough_ok = true
    return true
  end
  local gval = vim.trim(vim.fn.system({ "tmux", "show-options", "-gv", "allow-passthrough" }) or "")
  if gval == "on" or gval == "all" then
    tmux_passthrough_ok = true
    return true
  end

  tmux_passthrough_ok = false
  if not warned_passthrough then
    warned_passthrough = true
    vim.notify(
      "pyo: tmux allow-passthrough is off and could not be enabled; figures will render as stubs",
      vim.log.levels.WARN
    )
  end
  return false
end

local function can_write_tty()
  if vim.v.stderr and vim.v.stderr > 0 then
    local ok, h = pcall(vim.uv.guess_handle, 2)
    if ok and (h == "tty" or h == "pipe") then
      return true
    end
  end
  local f = io.open("/dev/tty", "wb")
  if f then
    f:close()
    return true
  end
  return false
end

local function has_tty_and_kitty()
  if #vim.api.nvim_list_uis() == 0 then
    return false
  end
  local is_kitty_term = (vim.env.KITTY_WINDOW_ID ~= nil and vim.env.KITTY_WINDOW_ID ~= "")
    or (vim.env.KITTY_PID ~= nil and vim.env.KITTY_PID ~= "")
    or (vim.env.TERM and vim.env.TERM:find("kitty", 1, true) ~= nil)
    or (vim.env.TERM_PROGRAM == "ghostty")
    or (vim.env.TERM_PROGRAM == "WezTerm")
    or in_tmux()
  if not is_kitty_term then
    return false
  end
  if not can_write_tty() then
    return false
  end
  if in_tmux() and not ensure_tmux_passthrough() then
    return false
  end
  return true
end

function M.is_supported()
  return has_tty_and_kitty()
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
  if pval == "on" or pval == "all" then
    return pval
  end
  local gval = vim.trim(vim.fn.system({ "tmux", "show-options", "-gv", "allow-passthrough" }) or "")
  return gval ~= "" and gval or "off"
end

--- Extract pixel width & height from base64-encoded PNG IHDR chunk.
---@param b64_data string
---@return integer|nil, integer|nil
function M.png_dimensions(b64_data)
  if type(b64_data) ~= "string" or b64_data == "" then
    return nil, nil
  end
  local clean = b64_data:gsub("%s+", "")
  local prefix = clean:sub(1, 48)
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
  if raw:sub(1, 4) ~= "\137PNG" then
    return nil, nil
  end
  local b1, b2, b3, b4 = raw:byte(17, 20)
  local h1, h2, h3, h4 = raw:byte(21, 24)
  local w = ((b1 * 256 + b2) * 256 + b3) * 256 + b4
  local h = ((h1 * 256 + h2) * 256 + h3) * 256 + h4
  return w, h
end

--- Compute terminal cell dimensions preserving image aspect ratio (~0.5 cell ratio).
---@param width integer|nil
---@param height integer|nil
---@param max_cols integer
---@param max_rows integer
---@return integer, integer
function M.compute_grid(width, height, max_cols, max_rows)
  max_cols = math.min(max_cols or 72, 120)
  max_rows = math.min(max_rows or 22, 120)
  if not width or not height or width <= 0 or height <= 0 then
    return math.min(60, max_cols), math.min(16, max_rows)
  end

  local desired_cols = math.min(max_cols, math.max(12, math.floor(width / 10)))
  local desired_rows = math.max(2, math.floor(desired_cols * (height / width) * 0.5 + 0.5))

  if desired_rows > max_rows then
    desired_rows = max_rows
    desired_cols = math.max(4, math.floor(desired_rows * (width / height) * 2.0 + 0.5))
    desired_cols = math.min(desired_cols, max_cols)
  end

  return desired_cols, desired_rows
end

local function write_tty(seq)
  local payload = seq
  if in_tmux() then
    payload = "\027Ptmux;" .. seq:gsub("\027", "\027\027") .. "\027\\"
  end
  if vim.v.stderr and vim.v.stderr > 0 then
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
  local hl = string.format("PyoImg_%06x", img_id)
  vim.api.nvim_set_hl(0, hl, { fg = string.format("#%06x", img_id) })
  return hl
end

local function write_temp_png(key, clean_b64)
  local ok, raw = pcall(vim.base64.decode, clean_b64)
  if not ok or not raw or raw == "" then
    return nil
  end
  local path = string.format("/tmp/pyo-img-%s.png", key:sub(1, 16))
  local f = io.open(path, "wb")
  if not f then
    return nil
  end
  f:write(raw)
  f:flush()
  f:close()
  temp_files[path] = true
  return path
end

--- Transmit base64 PNG to Kitty as a virtual placement for Unicode placeholders
--- using compact two-step t=f file transmission + a=p,U=1 virtual placement.
---@param bufnr integer
---@param b64_data string
---@param max_cols integer
---@param max_rows integer
---@return table
function M.transmit_png(bufnr, b64_data, max_cols, max_rows)
  local clean = (b64_data or ""):gsub("%s+", "")
  local w, h = M.png_dimensions(clean)
  local cols, rows = M.compute_grid(w, h, max_cols, max_rows)

  if not has_tty_and_kitty() then
    return {
      supported = false,
      width = w,
      height = h,
      cols = cols,
      rows = rows,
    }
  end

  local key = vim.fn.sha256(clean .. ":" .. cols .. "x" .. rows)
  local cached = hash_cache[key]
  if cached then
    buf_images[bufnr] = buf_images[bufnr] or {}
    buf_images[bufnr][cached.id] = true
    ensure_img_hl(cached.id)
    return cached
  end

  local tmp_path = write_temp_png(key, clean)
  if not tmp_path then
    return {
      supported = false,
      width = w,
      height = h,
      cols = cols,
      rows = rows,
    }
  end

  local img_id = next_img_id
  next_img_id = next_img_id + 1
  if next_img_id > 0xFFFFFF then
    next_img_id = 0x010101
  end

  local b64_path = vim.base64.encode(tmp_path)
  local transmit_seq = string.format("\027_Ga=t,t=f,f=100,i=%d,q=2;%s\027\\", img_id, b64_path)
  local place_seq = string.format("\027_Ga=p,U=1,i=%d,c=%d,r=%d,q=2;\027\\", img_id, cols, rows)

  if not write_tty(transmit_seq) or not write_tty(place_seq) then
    return {
      supported = false,
      width = w,
      height = h,
      cols = cols,
      rows = rows,
    }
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
  return entry
end

--- Build placeholder lines for a transmitted image (row/col diacritics).
---@param img table
---@return string[]
function M.placeholder_lines(img)
  local lines = {}
  local max_r = math.min(img.rows or 1, 127)
  local max_c = math.min(img.cols or 1, 127)
  for r = 0, max_r - 1 do
    local row_d = DIACRITICS[r]
    local cells = {}
    for c = 0, max_c - 1 do
      cells[c + 1] = PLACEHOLDER .. row_d .. DIACRITICS[c]
    end
    lines[r + 1] = table.concat(cells)
  end
  return lines
end

--- Delete all Kitty images and temp PNGs associated with a buffer.
---@param bufnr integer
function M.clear_buffer(bufnr)
  local ids = buf_images[bufnr]
  if not ids then
    return
  end
  if has_tty_and_kitty() then
    for img_id, _ in pairs(ids) do
      write_tty(string.format("\027_Ga=d,d=I,i=%d,q=2\027\\", img_id))
    end
  end
  for k, v in pairs(hash_cache) do
    if ids[v.id] then
      if v.tmp_path then
        pcall(os.remove, v.tmp_path)
        temp_files[v.tmp_path] = nil
      end
      hash_cache[k] = nil
    end
  end
  buf_images[bufnr] = nil
end

--- Remove all temp PNG files created during this Neovim session.
function M.cleanup_all()
  for path, _ in pairs(temp_files) do
    pcall(os.remove, path)
  end
  temp_files = {}
  hash_cache = {}
  buf_images = {}
end

return M
