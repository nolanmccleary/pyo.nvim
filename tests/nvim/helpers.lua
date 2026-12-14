-- Shared test helpers, assertions, fixtures, tracked monkey-patching, and isolation teardown.

local M = {}

local uv = vim.uv

M.DUMMY_PNG_1X1_B64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="

local case_patches = {}
local case_envs = {}
local case_tmp_dirs = {}
local active_fake_lsp_names = {}
local fake_lsp_cfgs = {}

function M.assert_true(cond, msg)
  if not cond then
    error(msg or "Assertion failed (expected truthy)", 2)
  end
end

function M.assert_false(cond, msg)
  if cond then
    error(msg or ("Assertion failed (expected falsy, got " .. vim.inspect(cond) .. ")"), 2)
  end
end

function M.assert_eq(got, exp, msg)
  if got ~= exp then
    error(string.format("%s: expected %s, got %s", msg or "assert_eq", vim.inspect(exp), vim.inspect(got)), 2)
  end
end

function M.assert_neq(got, unexpected, msg)
  if got == unexpected then
    error(string.format("%s: did not expect %s", msg or "assert_neq", vim.inspect(unexpected)), 2)
  end
end

function M.assert_match(got, pattern, msg)
  local s = tostring(got or "")
  if not s:match(pattern) then
    error(string.format("%s: %s did not match %s", msg or "assert_match", vim.inspect(s), vim.inspect(pattern)), 2)
  end
end

function M.assert_contains(got, substr, msg)
  local s = tostring(got or "")
  if not s:find(substr, 1, true) then
    error(string.format("%s: %s did not contain %s", msg or "assert_contains", vim.inspect(s), vim.inspect(substr)), 2)
  end
end

function M.assert_tbl_eq(got, exp, msg)
  if not vim.deep_equal(got, exp) then
    error(string.format("%s: expected %s, got %s", msg or "assert_tbl_eq", vim.inspect(exp), vim.inspect(got)), 2)
  end
end

function M.wait_for(ms, pred, msg, interval)
  local ok = vim.wait(ms, pred, interval or 10)
  if not ok then
    error(msg or string.format("Timed out after %dms waiting for condition", ms), 2)
  end
  return true
end

function M.patch(tbl, key, val)
  table.insert(case_patches, { tbl = tbl, key = key, orig = tbl[key] })
  tbl[key] = val
end

function M.set_env(name, val)
  table.insert(case_envs, { name = name, orig = vim.env[name] })
  vim.env[name] = val
end

function M.mk_tmp_dir(prefix)
  local d = vim.fn.tempname() .. (prefix and ("_" .. prefix) or "")
  vim.fn.mkdir(d, "p")
  table.insert(case_tmp_dirs, d)
  return d
end

function M.write_file(path, text)
  local parent = vim.fn.fnamemodify(path, ":h")
  if parent and parent ~= "" then
    vim.fn.mkdir(parent, "p")
  end
  local f = assert(io.open(path, "wb"))
  f:write(text)
  f:close()
  return path
end

function M.read_file(path)
  local f = assert(io.open(path, "rb"))
  local s = f:read("*a")
  f:close()
  return s
end

function M.write_nb(path, cells, extra)
  local nb = vim.tbl_extend("force", {
    cells = cells or {},
    metadata = {},
    nbformat = 4,
    nbformat_minor = 5,
  }, extra or {})
  M.write_file(path, vim.json.encode(nb) .. "\n")
  return path
end

function M.md_ctx(overrides)
  return vim.tbl_extend("force", {
    lines = {},
    hl_ops = {},
    link_lines = {},
    link_spans = {},
    anchors = {},
    width = 80,
  }, overrides or {})
end

function M.lines_join(lines)
  return table.concat(lines or {}, "\n")
end

function M.with_kitty_transport(fn)
  local graphics = require("pyo.graphics")
  local pyo = require("pyo")
  local sent = {}
  local ok, res = pcall(function()
    graphics.setup({ graphics = "kitty", tmux_auto_passthrough = false })
    graphics._set_test_transport(function(data)
      table.insert(sent, data)
      return true
    end)
    return fn(sent)
  end)
  graphics._set_test_transport(nil)
  pcall(graphics.cleanup_all)
  pyo.setup({ graphics = "off" })
  if not ok then
    error(res, 2)
  end
  return sent, res
end

function M.register_fake_lsp(name, cfg)
  fake_lsp_cfgs[name] = cfg
  active_fake_lsp_names[name] = true
  if vim.lsp.config ~= nil and type(vim.lsp.enable) == "function" then
    vim.lsp.config(name, cfg)
  end
end

local HAS_NVIM_011 = vim.fn.has("nvim-0.11") == 1

function M.client_request(c, method, params, handler, bufnr)
  if HAS_NVIM_011 then
    return c.request(c, method, params, handler, bufnr)
  end
  return c.request(method, params, handler, bufnr)
end

function M.client_stop(c, force)
  if HAS_NVIM_011 then
    return pcall(c.stop, c, force)
  end
  return pcall(c.stop, force)
end

function M.enable_fake_lsp(name, enabled)
  if vim.lsp.config ~= nil and type(vim.lsp.enable) == "function" then
    vim.lsp.enable(name, enabled)
    return
  end
  local aug = vim.api.nvim_create_augroup("PyoTestLsp_" .. name, { clear = true })
  if enabled == false then
    for _, c in ipairs(vim.lsp.get_clients({ name = name })) do
      M.client_stop(c, true)
    end
    vim.wait(200, function()
      return #vim.lsp.get_clients({ name = name }) == 0
    end, 10)
    return
  end
  local cfg = assert(fake_lsp_cfgs[name], "Unknown fake lsp: " .. tostring(name))
  vim.api.nvim_create_autocmd("FileType", {
    group = aug,
    pattern = cfg.filetypes,
    callback = function(ev)
      local bufnr = ev.buf
      if vim.api.nvim_buf_is_valid(bufnr) and vim.bo[bufnr].buftype == "" then
        cfg.root_dir(bufnr, function(root_dir)
          if not root_dir or not vim.api.nvim_buf_is_valid(bufnr) then
            return
          end
          vim.lsp.start({
            name = name,
            cmd = cfg.cmd,
            root_dir = root_dir,
            filetypes = cfg.filetypes,
          }, { bufnr = bufnr })
        end)
      end
    end,
  })
end

function M.has_client(bufnr, name)
  for _, c in ipairs(vim.lsp.get_clients({ bufnr = bufnr })) do
    if c.name == name then
      return true
    end
  end
  return false
end

function M.make_stub_lsp(name, fts, caps, on_hover, extra_handlers)
  local closed_flag = false
  M.register_fake_lsp(name, {
    filetypes = fts,
    root_dir = function(bufnr, on_dir)
      on_dir(vim.fn.fnamemodify(vim.api.nvim_buf_get_name(bufnr), ":p:h"))
    end,
    cmd = function(dispatchers)
      local nid = 0
      return {
        request = function(method, params, cb, notify_reply)
          nid = nid + 1
          local mid = nid
          vim.schedule(function()
            if method == "initialize" then
              cb(nil, { capabilities = caps })
            elseif method == "textDocument/hover" then
              local msg = on_hover and on_hover(params) or "stub hover"
              cb(nil, { contents = { kind = "markdown", value = msg } })
            elseif extra_handlers and extra_handlers[method] then
              cb(nil, extra_handlers[method](params))
            else
              cb(nil, vim.NIL)
            end
            if notify_reply then
              notify_reply(mid)
            end
          end)
          return true, mid
        end,
        notify = function() return true end,
        is_closing = function() return closed_flag end,
        terminate = function()
          closed_flag = true
          if dispatchers and dispatchers.on_exit then
            dispatchers.on_exit(0, 0)
          end
        end,
      }
    end,
  })
  return name
end

function M.cleanup_case()
  for i = #case_patches, 1, -1 do
    local p = case_patches[i]
    p.tbl[p.key] = p.orig
  end
  case_patches = {}

  for i = #case_envs, 1, -1 do
    local e = case_envs[i]
    vim.env[e.name] = e.orig
  end
  case_envs = {}

  for name, _ in pairs(active_fake_lsp_names) do
    pcall(M.enable_fake_lsp, name, false)
  end
  active_fake_lsp_names = {}
  fake_lsp_cfgs = {}

  local pyo = require("pyo")
  local buf_mod = require("pyo.buffer")
  local drv_mod = require("pyo.driver")
  local fonts_mod = require("pyo.fonts")
  local gfx_mod = require("pyo.graphics")
  local lsp_mod = require("pyo.lsp")
  local ren_mod = require("pyo.render")
  local wid_mod = require("pyo.widgets")

  pcall(buf_mod.stop_prewarm_timer)
  pcall(buf_mod._set_input_handler, nil)
  pcall(lsp_mod.cleanup_all)
  pcall(gfx_mod._set_test_transport, nil)
  pcall(gfx_mod.cleanup_all)
  pcall(wid_mod.clear_all)
  pcall(ren_mod.clear_render_caches)
  pcall(fonts_mod.reset)
  pcall(drv_mod.stop)
  pcall(drv_mod.reset)
  pcall(pyo.setup, { graphics = "off" })
  vim.o.hidden = true

  pcall(vim.cmd, "silent! only!")
  local scratch = vim.api.nvim_create_buf(false, true)
  pcall(vim.api.nvim_win_set_buf, 0, scratch)
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if b ~= scratch and vim.api.nvim_buf_is_valid(b) then
      pcall(vim.api.nvim_buf_delete, b, { force = true })
    end
  end

  for _, d in ipairs(case_tmp_dirs) do
    pcall(vim.fn.delete, d, "rf")
  end
  case_tmp_dirs = {}
end

function M.ns_extmarks(bufnr, ns_name)
  local ns = vim.api.nvim_get_namespaces()[ns_name]
  if not ns then
    return {}
  end
  return vim.api.nvim_buf_get_extmarks(bufnr, ns, 0, -1, { details = true })
end

return M
