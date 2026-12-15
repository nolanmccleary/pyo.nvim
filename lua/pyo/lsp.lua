-- Virtual .py LSP bridge for .ipynb plaintext buffers:
-- Maintains a hidden unlisted buffer with a virtual .py URI per open notebook
-- (never written to disk) so standard Python LSPs (pyright, basedpyright, pylsp, ruff)
-- provide goto-def, hover, references, completions, and diagnostics cleanly.

local notebook = require("pyo.notebook")
local util = require("pyo.util")

local M = {}
local HAS_NVIM_011 = vim.fn.has("nvim-0.11") == 1

local function client_supports_method(c, method, bufnr)
  if HAS_NVIM_011 then
    return c.supports_method(c, method, bufnr)
  end
  return c.supports_method(method, { bufnr = bufnr })
end

local function client_request(c, method, params, handler, bufnr)
  if HAS_NVIM_011 then
    return c.request(c, method, params, handler, bufnr)
  end
  return c.request(method, params, handler, bufnr)
end

local function client_cancel_request(c, id)
  if HAS_NVIM_011 then
    return pcall(c.cancel_request, c, id)
  end
  return pcall(c.cancel_request, id)
end

local function client_is_stopped(c)
  if HAS_NVIM_011 then
    return c.is_stopped(c)
  end
  return c.is_stopped()
end

local function client_stop(c, force)
  if HAS_NVIM_011 then
    return pcall(c.stop, c, force)
  end
  return pcall(c.stop, force)
end

local enabled = true
local entries = {} -- src_buf -> entry
local vbuf_to_src = {} -- vbuf -> src_buf
local global_augroup_ready = false

local NON_PYTHON_CELL_MAGICS = {
  bash = true,
  sh = true,
  zsh = true,
  html = true,
  latex = true,
  markdown = true,
  javascript = true,
  js = true,
  svg = true,
  writefile = true,
  file = true,
  perl = true,
  ruby = true,
  script = true,
  cmd = true,
  powershell = true,
}

local CAPABILITY_KEYS = {
  "hoverProvider",
  "definitionProvider",
  "declarationProvider",
  "typeDefinitionProvider",
  "implementationProvider",
  "referencesProvider",
  "documentHighlightProvider",
  "documentSymbolProvider",
  "signatureHelpProvider",
  "completionProvider",
  "renameProvider",
  "codeActionProvider",
}

--- Transform .ipynb percent-plaintext buffer lines into 1-to-1 Python lines
--- plus a boolean code_mask indicating which 1-indexed lines are live Python code.
---@param lines string[]
---@return string[], boolean[]
function M.plaintext_to_python(lines)
  local py_lines, code_mask = {}, {}
  local scanner = notebook.new_line_scanner()
  local cell_seen_nonblank, skip_rest_of_cell = false, false

  for i, raw in ipairs(lines or {}) do
    local line = tostring(raw or "")
    local h_type = scanner.header_or_triple(line)

    if h_type ~= nil then
      cell_seen_nonblank, skip_rest_of_cell = false, false
      py_lines[i], code_mask[i] = "", false
    elseif scanner.cell_type ~= "code" then
      scanner.step_md(line)
      py_lines[i], code_mask[i] = "", false
    elseif skip_rest_of_cell then
      py_lines[i], code_mask[i] = "", false
    elseif scanner.py_triple ~= nil then
      scanner.step_py(line)
      py_lines[i], code_mask[i] = line, true
    else
      local is_cell_magic = false
      if not cell_seen_nonblank and line:match("^%s*$") == nil then
        cell_seen_nonblank = true
        local cmagic = line:match("^%s*%%%%([%w_]+)")
        if cmagic then
          is_cell_magic = true
          if NON_PYTHON_CELL_MAGICS[cmagic:lower()] then
            skip_rest_of_cell = true
          end
        end
      end

      if is_cell_magic then
        py_lines[i], code_mask[i] = "", false
      else
        local indent = line:match("^(%s*)") or ""
        local trimmed = line:sub(#indent + 1)
        local is_magic = trimmed:match("^%%[%a_]") or trimmed == "!" or trimmed:match("^![^=]")
          or trimmed:match("^%?") or trimmed:match("^[%w_.]+%?+%s*$")
        if is_magic then
          py_lines[i] = (indent ~= "") and (indent .. "pass  # pyo:magic") or ""
          code_mask[i] = false
        else
          scanner.step_py(line)
          py_lines[i], code_mask[i] = line, true
        end
      end
    end
  end

  return py_lines, code_mask
end

local explicit_clients = {}
local ignored_clients = {}

local PYTHON_FAMILY_FILETYPES = {
  python = true,
  pyi = true,
  cython = true,
  jupyter = true,
  sage = true,
}

local SEMANTIC_CAP_KEYS = {
  "definitionProvider",
  "typeDefinitionProvider",
  "declarationProvider",
  "implementationProvider",
  "referencesProvider",
  "completionProvider",
  "signatureHelpProvider",
  "renameProvider",
}

local function is_python_lsp_client(client)
  if not client or client.name == "pyo_lsp" then
    return false
  end
  if ignored_clients[client.name] then
    return false
  end
  if explicit_clients[client.name] then
    return true
  end
  local fts = client.config and client.config.filetypes
  if type(fts) ~= "table" or #fts == 0 or not vim.tbl_contains(fts, "python") then
    return false
  end
  for _, ft in ipairs(fts) do
    if type(ft) ~= "string" or not PYTHON_FAMILY_FILETYPES[ft] then
      return false
    end
  end
  return true
end

local function client_semantic_score(client)
  local sc = client and client.server_capabilities
  if type(sc) ~= "table" then
    return 0
  end
  local score = 0
  for _, key in ipairs(SEMANTIC_CAP_KEYS) do
    if sc[key] then
      score = score + 1
    end
  end
  return score
end

local function norm_file_uri(uri)
  if type(uri) ~= "string" or uri:sub(1, 7) ~= "file://" then
    return nil
  end
  local ok, fn = pcall(vim.uri_to_fname, uri)
  if not ok or type(fn) ~= "string" or fn == "" then
    return nil
  end
  return vim.fs.normalize(util.canon_path(fn))
end

--- Recursively rewrite matching URIs (exact or normalized realpath file://) in LSP payloads.
---@param val any
---@param from_uri string
---@param to_uri string
---@return any
function M._rewrite_uris(val, from_uri, to_uri)
  local norm_from = norm_file_uri(from_uri)
  local seen = {}
  local function rewrite_str(s)
    if s == from_uri or (norm_from and s:sub(1, 7) == "file://" and norm_file_uri(s) == norm_from) then
      return to_uri
    end
    return s
  end
  local function walk(v)
    if v == nil or v == vim.NIL then
      return v
    elseif type(v) == "string" then
      return rewrite_str(v)
    elseif type(v) ~= "table" or next(v) == nil then
      return v
    elseif seen[v] then
      return seen[v]
    end
    local out = {}
    seen[v] = out
    for k, sub in pairs(v) do
      out[type(k) == "string" and rewrite_str(k) or k] = walk(sub)
    end
    return out
  end
  return walk(val)
end

local function buf_name_exists(path)
  local norm = vim.fs.normalize(path)
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(b) then
      local bname = vim.api.nvim_buf_get_name(b)
      if bname ~= "" and vim.fs.normalize(bname) == norm then
        return true
      end
    end
  end
  return false
end

local function virtual_path_for(filepath, src_buf)
  local abs = vim.fn.fnamemodify(filepath, ":p")
  local dir = vim.fn.fnamemodify(abs, ":h")
  local stem = vim.fn.fnamemodify(abs, ":t:r")
  local cand = dir .. "/.pyo_lsp_" .. stem .. ".py"
  if buf_name_exists(cand) then
    cand = string.format("%s/.pyo_lsp_%s_%d.py", dir, stem, src_buf)
  end
  return cand
end

local function stop_sync_timer(entry)
  if entry then
    entry.sync_timer = util.stop_timer(entry.sync_timer)
  end
end

local function get_proxy_encoding(entry)
  if entry and entry.proxy_client_id then
    local proxy = vim.lsp.get_client_by_id(entry.proxy_client_id)
    if proxy and proxy.offset_encoding then
      return proxy.offset_encoding
    end
  end
  if entry and vim.api.nvim_buf_is_valid(entry.vbuf) then
    for _, c in ipairs(vim.lsp.get_clients({ bufnr = entry.vbuf })) do
      if is_python_lsp_client(c) and c.offset_encoding then
        return c.offset_encoding
      end
    end
  end
  return "utf-16"
end

local function byte_col_to_lsp(vbuf_lines, lnum, byte_col, enc)
  local line = vbuf_lines[lnum + 1] or ""
  local col = math.max(0, math.min(tonumber(byte_col) or 0, #line))
  if enc == "utf-8" then
    return col
  end
  if HAS_NVIM_011 then
    local ok11, idx = pcall(vim.str_utfindex, line, enc, col)
    if ok11 and type(idx) == "number" then
      return idx
    end
  end
  local ok10, u32, u16 = pcall(vim.str_utfindex, line, col)
  if ok10 then
    return (enc == "utf-32") and u32 or u16
  end
  return col
end

local function publish_diagnostics(entry)
  if not entry or not entry.proxy_dispatchers then
    return
  end
  if not vim.api.nvim_buf_is_valid(entry.vbuf) or not vim.api.nvim_buf_is_valid(entry.src_buf) then
    return
  end

  local raw = vim.diagnostic.get(entry.vbuf)
  local vbuf_lines = vim.api.nvim_buf_get_lines(entry.vbuf, 0, -1, false)
  local enc = get_proxy_encoding(entry)
  local lsp_diags = {}
  for _, d in ipairs(raw) do
    local lnum = d.lnum or 0
    if entry.code_mask[lnum + 1] == true then
      local end_lnum = d.end_lnum or lnum
      local extra = (type(d.user_data) == "table" and type(d.user_data.lsp) == "table") and d.user_data.lsp or {}
      table.insert(lsp_diags, {
        range = {
          start = { line = lnum, character = byte_col_to_lsp(vbuf_lines, lnum, d.col, enc) },
          ["end"] = {
            line = end_lnum,
            character = byte_col_to_lsp(vbuf_lines, end_lnum, d.end_col or d.col, enc),
          },
        },
        severity = d.severity,
        message = d.message or "",
        source = d.source,
        code = d.code,
        tags = extra.tags,
        codeDescription = extra.codeDescription,
        relatedInformation = extra.relatedInformation,
        data = extra.data,
      })
    end
  end

  pcall(entry.proxy_dispatchers.notification, "textDocument/publishDiagnostics", {
    uri = entry.src_uri,
    diagnostics = lsp_diags,
  })
end

local function build_merged_caps(vbuf)
  local caps = { textDocumentSync = 1 }
  if not vbuf or not vim.api.nvim_buf_is_valid(vbuf) then
    return caps
  end
  local primary_enc = nil
  local best_enc_score = -1
  for _, client in ipairs(vim.lsp.get_clients({ bufnr = vbuf })) do
    if is_python_lsp_client(client) then
      local sc = client.server_capabilities or {}
      local score = client_semantic_score(client)
      local enc = (type(sc.positionEncoding) == "string" and sc.positionEncoding) or client.offset_encoding
      if enc and score > best_enc_score then
        best_enc_score = score
        primary_enc = enc
      end
      for _, key in ipairs(CAPABILITY_KEYS) do
        if sc[key] and not caps[key] then
          caps[key] = vim.deepcopy(sc[key])
        end
      end
    end
  end
  if primary_enc then
    caps.positionEncoding = primary_enc
  end
  return caps
end

local function find_backend_client(entry, method)
  if not entry or not vim.api.nvim_buf_is_valid(entry.vbuf) then
    return nil
  end
  local clients = vim.lsp.get_clients({ bufnr = entry.vbuf })
  if method == "completionItem/resolve" and entry.last_completion_client_id then
    for _, c in ipairs(clients) do
      if is_python_lsp_client(c)
        and c.id == entry.last_completion_client_id
        and client_supports_method(c, method, entry.vbuf) then
        return c
      end
    end
  end
  if method == "textDocument/codeAction" or method == "codeAction/resolve" then
    for _, c in ipairs(clients) do
      if is_python_lsp_client(c) and client_supports_method(c, method, entry.vbuf) then
        return c
      end
    end
    return nil
  end
  local best_client = nil
  local best_score = -1
  for _, c in ipairs(clients) do
    if is_python_lsp_client(c) and client_supports_method(c, method, entry.vbuf) then
      local score = client_semantic_score(c)
      if score > best_score then
        best_score = score
        best_client = c
      end
    end
  end
  return best_client
end

local function edits_touch_noncode(mask, edits)
  if type(mask) ~= "table" or type(edits) ~= "table" then
    return false
  end
  for _, te in ipairs(edits) do
    if type(te) == "table" and type(te.range) == "table" then
      local s = tonumber((te.range.start or {}).line) or 0
      local e_tbl = te.range["end"] or {}
      local e = tonumber(e_tbl.line) or s
      local e_ch = tonumber(e_tbl.character) or 0
      local last = (e > s and e_ch == 0) and (e - 1) or e
      for ln = s, last do
        if mask[ln + 1] ~= true then
          return true
        end
      end
      if e > s and e_ch == 0 and mask[e + 1] ~= true
        and type(te.newText) == "string" and te.newText ~= "" and te.newText:sub(-1) ~= "\n" then
        return true
      end
    end
  end
  return false
end

local function edit_touches_noncode(entry, edit)
  if type(edit) ~= "table" or not entry or not entry.code_mask then
    return false
  end
  local mask = entry.code_mask
  if type(edit.changes) == "table" then
    for uri, edits in pairs(edit.changes) do
      if (uri == entry.src_uri or uri == entry.virt_uri) and edits_touch_noncode(mask, edits) then
        return true
      end
    end
  end
  if type(edit.documentChanges) == "table" then
    for _, dc in ipairs(edit.documentChanges) do
      if type(dc) == "table" and type(dc.textDocument) == "table" then
        local uri = dc.textDocument.uri
        if (uri == entry.src_uri or uri == entry.virt_uri) and edits_touch_noncode(mask, dc.edits) then
          return true
        end
      end
    end
  end
  return false
end

local function sanitize_completion_item(mask, item)
  if type(item) ~= "table" then
    return
  end
  if type(item.additionalTextEdits) == "table" and edits_touch_noncode(mask, item.additionalTextEdits) then
    item.additionalTextEdits = nil
  end
  if type(item.textEdit) == "table" and edits_touch_noncode(mask, { item.textEdit }) then
    item.textEdit = nil
  end
end

local function filter_safe_result(entry, method, mapped)
  if mapped == nil or mapped == vim.NIL then
    return nil, mapped
  end
  if method == "textDocument/codeAction"
    or method == "codeAction/resolve"
    or method == "textDocument/rename"
    or method == "textDocument/completion"
    or method == "completionItem/resolve" then
    if entry and entry.src_buf and vim.api.nvim_buf_is_valid(entry.src_buf) then
      M.sync(entry.src_buf, false)
    end
  end
  if (method == "textDocument/codeAction" or method == "codeAction/resolve") and type(mapped) == "table" then
    if mapped[1] ~= nil or vim.islist(mapped) then
      local out = {}
      for _, item in ipairs(mapped) do
        if type(item) ~= "table" or not edit_touches_noncode(entry, item.edit) then
          table.insert(out, item)
        end
      end
      return nil, out
    elseif edit_touches_noncode(entry, mapped.edit) then
      return nil, nil
    end
  elseif method == "textDocument/rename" and type(mapped) == "table" then
    if edit_touches_noncode(entry, mapped) then
      return { code = -32602, message = "pyo: rename blocked across notebook cell header or markdown line" }, nil
    end
  elseif method == "textDocument/completion" and type(mapped) == "table" and entry and entry.code_mask then
    local items = type(mapped.items) == "table" and mapped.items or (vim.islist(mapped) and mapped or nil)
    if items then
      for _, item in ipairs(items) do
        sanitize_completion_item(entry.code_mask, item)
      end
    end
  elseif method == "completionItem/resolve" and type(mapped) == "table" and entry and entry.code_mask then
    sanitize_completion_item(entry.code_mask, mapped)
  end
  return nil, mapped
end

local function make_proxy_cmd(entry)
  return function(dispatchers, _config)
    entry.proxy_dispatchers = dispatchers
    local closing, next_id, pending_cancels = false, 0, {}
    local function do_close()
      if not closing then
        closing = true
        dispatchers.on_exit(0, 0)
      end
    end
    local function reply_async(msg_id, callback, notify_reply_callback, res_fn)
      vim.schedule(function()
        callback(nil, res_fn and res_fn() or nil)
        if notify_reply_callback then
          notify_reply_callback(msg_id)
        end
      end)
      return true, msg_id
    end

    return {
      request = function(method, params, callback, notify_reply_callback)
        next_id = next_id + 1
        local msg_id = next_id
        if method == "initialize" then
          return reply_async(msg_id, callback, notify_reply_callback, function()
            vim.schedule(function() publish_diagnostics(entry) end)
            return { capabilities = build_merged_caps(entry.vbuf), serverInfo = { name = "pyo_lsp" } }
          end)
        end
        if method == "shutdown" then
          return reply_async(msg_id, callback, notify_reply_callback, function() return vim.NIL end)
        end

        local ok_sync, sync_err = pcall(M.sync, entry.src_buf, false)
        if not ok_sync then
          util.notify_err("LSP sync", sync_err)
        end
        local backend = find_backend_client(entry, method)
        if not backend then
          return reply_async(msg_id, callback, notify_reply_callback)
        end
        if method == "textDocument/completion" then
          entry.last_completion_client_id = backend.id
        end

        local fwd_params = M._rewrite_uris(params, entry.src_uri, entry.virt_uri)
        local ok, breq_id = client_request(backend, method, fwd_params, function(err, res)
          pending_cancels[msg_id] = nil
          if closing then
            return
          end
          local mapped = (res ~= nil) and M._rewrite_uris(res, entry.virt_uri, entry.src_uri) or res
          local guard_err, safe_mapped = filter_safe_result(entry, method, mapped)
          callback((guard_err and not err) and guard_err or err, safe_mapped)
          if notify_reply_callback then
            notify_reply_callback(msg_id)
          end
        end, entry.vbuf)

        if ok and breq_id then
          pending_cancels[msg_id] = { backend = backend, breq_id = breq_id }
        elseif not ok then
          reply_async(msg_id, callback, notify_reply_callback)
        end
        return true, msg_id
      end,
      notify = function(method, params)
        if method == "exit" then
          do_close()
        elseif method == "$/cancelRequest" and params and params.id then
          local item = pending_cancels[params.id]
          pending_cancels[params.id] = nil
          if item and item.backend then
            client_cancel_request(item.backend, item.breq_id)
          end
        elseif method == "textDocument/didChange" then
          M.schedule_sync(entry.src_buf)
        end
        return true
      end,
      is_closing = function() return closing end,
      terminate = do_close,
    }
  end
end

local function refresh_proxy(entry, merge)
  if not entry or not entry.proxy_client_id or not vim.api.nvim_buf_is_valid(entry.vbuf) then
    return false
  end
  local proxy = vim.lsp.get_client_by_id(entry.proxy_client_id)
  if proxy and not client_is_stopped(proxy) then
    local merged = build_merged_caps(entry.vbuf)
    proxy.server_capabilities = merge and vim.tbl_deep_extend("force", proxy.server_capabilities or {}, merged) or merged
    publish_diagnostics(entry)
    return true
  end
  entry.proxy_client_id = nil
  return false
end

local function ensure_proxy_client(src_buf, backend_client_id)
  local entry = entries[src_buf]
  if not entry or not enabled or not vim.api.nvim_buf_is_valid(src_buf) or not vim.api.nvim_buf_is_valid(entry.vbuf) then
    return
  end
  local backend = backend_client_id and vim.lsp.get_client_by_id(backend_client_id) or nil
  if (backend and backend.name == "pyo_lsp") or refresh_proxy(entry, true) then
    return
  end
  entry.proxy_client_id = vim.lsp.start({
    name = "pyo_lsp",
    cmd = make_proxy_cmd(entry),
    root_dir = (backend and backend.root_dir) or vim.fn.fnamemodify(entry.filepath, ":p:h"),
    capabilities = backend and backend.capabilities or nil,
  }, { bufnr = src_buf, reuse_client = function() return false end })
end

local function ensure_global_autocmds()
  if global_augroup_ready then
    return
  end
  global_augroup_ready = true
  local aug = vim.api.nvim_create_augroup("PyoLspBridge", { clear = true })
  local function schedule_detach(bufnr, cid)
    vim.schedule(function()
      if vim.api.nvim_buf_is_valid(bufnr) then
        pcall(vim.lsp.buf_detach_client, bufnr, cid)
      end
    end)
  end

  vim.api.nvim_create_autocmd("LspAttach", {
    group = aug,
    callback = function(args)
      local bufnr, cid = args.buf, args.data and args.data.client_id
      local client = cid and vim.lsp.get_client_by_id(cid) or nil
      if vbuf_to_src[bufnr] then
        if is_python_lsp_client(client) then
          ensure_proxy_client(vbuf_to_src[bufnr], cid)
        elseif client and client.name ~= "pyo_lsp" then
          schedule_detach(bufnr, cid)
        end
      elseif entries[bufnr] and cid and is_python_lsp_client(client) then
        schedule_detach(bufnr, cid)
      end
    end,
  })

  vim.api.nvim_create_autocmd("LspDetach", {
    group = aug,
    callback = function(args)
      local src_buf = vbuf_to_src[args.buf]
      if src_buf and entries[src_buf] then
        vim.schedule(function() refresh_proxy(entries[src_buf], false) end)
      end
    end,
  })

  vim.api.nvim_create_autocmd("DiagnosticChanged", {
    group = aug,
    callback = function(args)
      local src_buf = vbuf_to_src[args.buf]
      if src_buf and entries[src_buf] then
        publish_diagnostics(entries[src_buf])
      end
    end,
  })
end

--- Configure LSP bridge options.
---@param opts? table { lsp?: { enabled?: boolean, clients?: string[], ignore_clients?: string[] } }
function M.setup(opts)
  opts = opts or {}
  explicit_clients, ignored_clients = {}, {}
  local function fill_set(src, dst)
    for _, name in ipairs(type(src) == "table" and src or {}) do
      if type(name) == "string" and name ~= "" then
        dst[name] = true
      end
    end
  end
  if type(opts.lsp) == "table" then
    if opts.lsp.enabled ~= nil then
      enabled = (opts.lsp.enabled == true)
    end
    fill_set(opts.lsp.clients, explicit_clients)
    fill_set(opts.lsp.ignore_clients, ignored_clients)
  end
  if not enabled then
    M.cleanup_all()
  end
end

function M.is_enabled()
  return enabled
end

--- Return the hidden virtual .py buffer handle for src_buf, if attached.
---@param src_buf integer
---@return integer|nil
function M.get_virtual_buf(src_buf)
  local entry = entries[src_buf]
  if entry and vim.api.nvim_buf_is_valid(entry.vbuf) then
    return entry.vbuf
  end
  return nil
end

local function write_vbuf(src_buf, vbuf, entry, initial_lines)
  local py_lines, code_mask = M.plaintext_to_python(initial_lines or vim.api.nvim_buf_get_lines(src_buf, 0, -1, false))
  local tick = vim.api.nvim_buf_get_changedtick(src_buf)
  if entry then
    entry.code_mask, entry.last_tick = code_mask, tick
  end
  vim.api.nvim_buf_set_lines(vbuf, 0, -1, false, py_lines)
  vim.bo[vbuf].modified = false
  return code_mask, tick
end

--- Attach a hidden virtual .py LSP bridge buffer to a plaintext .ipynb buffer.
--- Must be called before setting vim.bo[src_buf].filetype = "python".
---@param src_buf integer
---@param filepath string
---@param initial_lines? string[]
function M.attach(src_buf, filepath, initial_lines)
  if not enabled or not src_buf or not vim.api.nvim_buf_is_valid(src_buf) then
    return
  end
  if type(filepath) ~= "string" or filepath == "" or filepath:match("^[%w+.-]+://") then
    return
  end

  if entries[src_buf] then
    if vim.api.nvim_buf_is_valid(entries[src_buf].vbuf) then
      M.sync(src_buf, true)
      return
    end
    M.detach(src_buf)
  end

  ensure_global_autocmds()

  local virt_path = virtual_path_for(filepath, src_buf)
  local vbuf = vim.api.nvim_create_buf(false, true)
  vim.bo[vbuf].buftype, vim.bo[vbuf].buflisted, vim.bo[vbuf].swapfile = "", false, false
  vim.bo[vbuf].bufhidden, vim.bo[vbuf].undofile = "hide", false
  if not pcall(vim.api.nvim_buf_set_name, vbuf, virt_path) then
    local abs = vim.fn.fnamemodify(filepath, ":p")
    virt_path = string.format("%s/.pyo_lsp_%s_%d_%d.py", vim.fn.fnamemodify(abs, ":h"), vim.fn.fnamemodify(abs, ":t:r"), src_buf, vbuf)
    pcall(vim.api.nvim_buf_set_name, vbuf, virt_path)
  end

  local vaug = vim.api.nvim_create_augroup("PyoLspVbuf_" .. vbuf, { clear = true })
  vim.api.nvim_create_autocmd("BufWriteCmd", {
    group = vaug,
    buffer = vbuf,
    callback = function()
      if vim.api.nvim_buf_is_valid(vbuf) then
        vim.bo[vbuf].modified = false
      end
    end,
  })
  vim.api.nvim_create_autocmd("BufWipeout", {
    group = vaug,
    buffer = vbuf,
    callback = function()
      local s = vbuf_to_src[vbuf]
      if s and entries[s] and entries[s].vbuf == vbuf then
        M.detach(s)
      end
      vbuf_to_src[vbuf] = nil
    end,
  })

  local code_mask, last_tick = write_vbuf(src_buf, vbuf, nil, initial_lines)
  entries[src_buf] = {
    src_buf = src_buf,
    vbuf = vbuf,
    filepath = vim.fn.fnamemodify(filepath, ":p"),
    virt_path = virt_path,
    src_uri = vim.uri_from_bufnr(src_buf),
    virt_uri = vim.uri_from_bufnr(vbuf),
    code_mask = code_mask,
    last_tick = last_tick,
    proxy_client_id = nil,
    proxy_dispatchers = nil,
    last_completion_client_id = nil,
    sync_timer = nil,
  }
  vbuf_to_src[vbuf] = src_buf

  -- Trigger user's Python LSP configs (e.g. pyright, pylsp, ruff) onto vbuf
  vim.bo[vbuf].filetype = "python"
end

--- Synchronously mirror src_buf lines to the virtual .py buffer when modified.
---@param src_buf integer
---@param force? boolean
function M.sync(src_buf, force)
  local entry = entries[src_buf]
  if not entry or not vim.api.nvim_buf_is_valid(src_buf) or not vim.api.nvim_buf_is_valid(entry.vbuf) then
    return
  end
  if not force and vim.api.nvim_buf_get_changedtick(src_buf) == entry.last_tick then
    return
  end
  write_vbuf(src_buf, entry.vbuf, entry)
end

--- Debounced sync for live typing diagnostics.
---@param src_buf integer
function M.schedule_sync(src_buf)
  local entry = entries[src_buf]
  if not entry then
    return
  end
  entry.sync_timer = util.arm_timer(entry.sync_timer, 80, vim.schedule_wrap(function()
    stop_sync_timer(entry)
    if entries[src_buf] == entry then
      M.sync(src_buf, false)
    end
  end))
end

--- Recreate the virtual .py buffer when a notebook file is renamed via :saveas.
---@param src_buf integer
---@param new_filepath string
function M.rename(src_buf, new_filepath)
  if not enabled or not vim.api.nvim_buf_is_valid(src_buf) then
    return
  end
  local was_attached = (entries[src_buf] ~= nil)
  M.detach(src_buf)
  if was_attached and type(new_filepath) == "string" and new_filepath ~= "" then
    M.attach(src_buf, new_filepath, vim.api.nvim_buf_get_lines(src_buf, 0, -1, false))
  end
end

--- Detach and clean up the virtual .py buffer and proxy LSP client for src_buf.
---@param src_buf integer
function M.detach(src_buf)
  local entry = entries[src_buf]
  if not entry then
    return
  end
  entries[src_buf] = nil
  stop_sync_timer(entry)

  if entry.proxy_client_id then
    local proxy = vim.lsp.get_client_by_id(entry.proxy_client_id)
    if proxy then
      client_stop(proxy, true)
    end
    entry.proxy_client_id = nil
  end
  entry.proxy_dispatchers = nil

  local vbuf = entry.vbuf
  vbuf_to_src[vbuf] = nil
  pcall(vim.api.nvim_del_augroup_by_name, "PyoLspVbuf_" .. vbuf)
  if vim.api.nvim_buf_is_valid(vbuf) then
    pcall(vim.api.nvim_buf_delete, vbuf, { force = true })
  end
end

--- Clean up all active virtual .py LSP bridges.
function M.cleanup_all()
  for _, src_buf in ipairs(vim.tbl_keys(entries)) do
    M.detach(src_buf)
  end
end

return M
