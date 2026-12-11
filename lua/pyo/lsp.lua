-- Virtual .py LSP bridge for .ipynb plaintext buffers:
-- Maintains a hidden unlisted buffer with a virtual .py URI per open notebook
-- (never written to disk) so standard Python LSPs (pyright, basedpyright, pylsp, ruff)
-- provide goto-def, hover, references, completions, and diagnostics cleanly.

local notebook = require("pyo.notebook")

local M = {}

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
  local py_lines = {}
  local code_mask = {}

  local cell_type = "code"
  local in_md_triple = nil
  local md_has_nonblank = false
  local cell_seen_nonblank = false
  local skip_rest_of_cell = false
  local py_triple = nil

  for i, raw in ipairs(lines or {}) do
    local line = tostring(raw or "")
    local inside_triple = ((cell_type ~= "code") and in_md_triple ~= nil)
      or ((cell_type == "code") and py_triple ~= nil)
    local rest = (not inside_triple) and notebook.match_cell_header(line) or nil

    if rest ~= nil then
      local lower = rest:lower()
      if lower:match("^%[markdown%]") or lower:match("^%[md%]") then
        cell_type = "markdown"
      elseif lower:match("^%[raw%]") then
        cell_type = "raw"
      else
        cell_type = "code"
      end
      in_md_triple = nil
      md_has_nonblank = false
      cell_seen_nonblank = false
      skip_rest_of_cell = false
      py_triple = nil
      py_lines[i] = ""
      code_mask[i] = false
    elseif cell_type ~= "code" then
      local q3 = line:match('^%s*(""")%s*$') or line:match("^%s*(''')%s*$")
      if q3 then
        if in_md_triple == q3 then
          in_md_triple = nil
        elseif not in_md_triple and not md_has_nonblank then
          in_md_triple = q3
        else
          md_has_nonblank = true
        end
      elseif not in_md_triple and not line:match("^%s*$") then
        md_has_nonblank = true
      end
      py_lines[i] = ""
      code_mask[i] = false
    elseif skip_rest_of_cell then
      py_lines[i] = ""
      code_mask[i] = false
    elseif py_triple ~= nil then
      py_triple = notebook.scan_python_triple(line, py_triple)
      py_lines[i] = line
      code_mask[i] = true
    else
      local is_blank = line:match("^%s*$") ~= nil
      local is_cell_magic = false
      if not cell_seen_nonblank and not is_blank then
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
        py_lines[i] = ""
        code_mask[i] = false
      else
        local indent = line:match("^(%s*)") or ""
        local trimmed = line:sub(#indent + 1)
        local is_magic = trimmed:match("^%%[%a_]")
          or trimmed == "!"
          or trimmed:match("^![^=]")
          or trimmed:match("^%?")
          or trimmed:match("^[%w_.]+%?+%s*$")

        if is_magic then
          py_lines[i] = (indent ~= "") and (indent .. "pass  # pyo:magic") or ""
          code_mask[i] = false
        else
          py_triple = notebook.scan_python_triple(line, nil)
          py_lines[i] = line
          code_mask[i] = true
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
  local uv = vim.uv or vim.loop
  local real = (uv and uv.fs_realpath and uv.fs_realpath(fn)) or fn
  return vim.fs.normalize(real)
end

--- Recursively rewrite matching URIs (exact or normalized realpath file://) in LSP payloads.
---@param val any
---@param from_uri string
---@param to_uri string
---@return any
function M._rewrite_uris(val, from_uri, to_uri, _norm_from, _seen)
  if val == nil or val == vim.NIL then
    return val
  end
  local norm_from = _norm_from
  if norm_from == nil then
    norm_from = norm_file_uri(from_uri) or false
  end
  local tv = type(val)
  if tv == "string" then
    if val == from_uri then
      return to_uri
    end
    if norm_from and val:sub(1, 7) == "file://" then
      local nv = norm_file_uri(val)
      if nv and nv == norm_from then
        return to_uri
      end
    end
    return val
  end
  if tv ~= "table" then
    return val
  end
  if next(val) == nil then
    return val
  end
  local seen = _seen or {}
  if seen[val] then
    return seen[val]
  end
  local out = {}
  seen[val] = out
  for k, v in pairs(val) do
    local nk = k
    if type(k) == "string" then
      if k == from_uri then
        nk = to_uri
      elseif norm_from and k:sub(1, 7) == "file://" and norm_file_uri(k) == norm_from then
        nk = to_uri
      end
    end
    out[nk] = M._rewrite_uris(v, from_uri, to_uri, norm_from, seen)
  end
  return out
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
  if entry and entry.sync_timer then
    pcall(function()
      entry.sync_timer:stop()
      entry.sync_timer:close()
    end)
    entry.sync_timer = nil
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
  local ok11, idx = pcall(vim.str_utfindex, line, enc, col)
  if ok11 and type(idx) == "number" then
    return idx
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
        and c:supports_method(method, entry.vbuf) then
        return c
      end
    end
  end
  if method == "textDocument/codeAction" or method == "codeAction/resolve" then
    for _, c in ipairs(clients) do
      if is_python_lsp_client(c) and c:supports_method(method, entry.vbuf) then
        return c
      end
    end
    return nil
  end
  local best_client = nil
  local best_score = -1
  for _, c in ipairs(clients) do
    if is_python_lsp_client(c) and c:supports_method(method, entry.vbuf) then
      local score = client_semantic_score(c)
      if score > best_score then
        best_score = score
        best_client = c
      end
    end
  end
  return best_client
end

local function edit_touches_noncode(entry, edit)
  if type(edit) ~= "table" or not entry or not entry.code_mask then
    return false
  end
  local mask = entry.code_mask
  local function bad_edits(edits)
    if type(edits) ~= "table" then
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
      end
    end
    return false
  end
  if type(edit.changes) == "table" then
    for uri, edits in pairs(edit.changes) do
      if (uri == entry.src_uri or uri == entry.virt_uri) and bad_edits(edits) then
        return true
      end
    end
  end
  if type(edit.documentChanges) == "table" then
    for _, dc in ipairs(edit.documentChanges) do
      if type(dc) == "table" and type(dc.textDocument) == "table" then
        local uri = dc.textDocument.uri
        if (uri == entry.src_uri or uri == entry.virt_uri) and bad_edits(dc.edits) then
          return true
        end
      end
    end
  end
  return false
end

local function filter_safe_result(entry, method, mapped)
  if mapped == nil or mapped == vim.NIL then
    return nil, mapped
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
  end
  return nil, mapped
end

local function make_proxy_cmd(entry)
  return function(dispatchers, _config)
    entry.proxy_dispatchers = dispatchers
    local closing = false
    local next_id = 0
    local pending_cancels = {}

    return {
      request = function(method, params, callback, notify_reply_callback)
        next_id = next_id + 1
        local msg_id = next_id

        if method == "initialize" then
          vim.schedule(function()
            callback(nil, {
              capabilities = build_merged_caps(entry.vbuf),
              serverInfo = { name = "pyo_lsp" },
            })
            if notify_reply_callback then
              notify_reply_callback(msg_id)
            end
            vim.schedule(function()
              publish_diagnostics(entry)
            end)
          end)
          return true, msg_id
        end

        if method == "shutdown" then
          vim.schedule(function()
            callback(nil, vim.NIL)
            if notify_reply_callback then
              notify_reply_callback(msg_id)
            end
          end)
          return true, msg_id
        end

        pcall(M.sync, entry.src_buf, false)

        local backend = find_backend_client(entry, method)
        if not backend then
          vim.schedule(function()
            callback(nil, nil)
            if notify_reply_callback then
              notify_reply_callback(msg_id)
            end
          end)
          return true, msg_id
        end

        if method == "textDocument/completion" then
          entry.last_completion_client_id = backend.id
        end

        local fwd_params = M._rewrite_uris(params, entry.src_uri, entry.virt_uri)
        local ok, breq_id = backend:request(method, fwd_params, function(err, res)
          pending_cancels[msg_id] = nil
          local mapped = (res ~= nil) and M._rewrite_uris(res, entry.virt_uri, entry.src_uri) or res
          local guard_err, safe_mapped = filter_safe_result(entry, method, mapped)
          if guard_err and not err then
            err = guard_err
          end
          callback(err, safe_mapped)
          if notify_reply_callback then
            notify_reply_callback(msg_id)
          end
        end, entry.vbuf)

        if ok and breq_id then
          pending_cancels[msg_id] = { backend = backend, breq_id = breq_id }
        elseif not ok then
          vim.schedule(function()
            callback(nil, nil)
            if notify_reply_callback then
              notify_reply_callback(msg_id)
            end
          end)
        end

        return true, msg_id
      end,

      notify = function(method, params)
        if method == "exit" then
          if not closing then
            closing = true
            dispatchers.on_exit(0, 0)
          end
          return true
        end
        if method == "$/cancelRequest" and params and params.id then
          local item = pending_cancels[params.id]
          pending_cancels[params.id] = nil
          if item and item.backend then
            pcall(item.backend.cancel_request, item.backend, item.breq_id)
          end
          return true
        end
        if method == "textDocument/didChange" then
          M.schedule_sync(entry.src_buf)
        end
        return true
      end,

      is_closing = function()
        return closing
      end,

      terminate = function()
        if not closing then
          closing = true
          dispatchers.on_exit(0, 0)
        end
      end,
    }
  end
end

local function ensure_proxy_client(src_buf, backend_client_id)
  local entry = entries[src_buf]
  if not entry or not enabled then
    return
  end
  if not vim.api.nvim_buf_is_valid(src_buf) or not vim.api.nvim_buf_is_valid(entry.vbuf) then
    return
  end

  local backend = backend_client_id and vim.lsp.get_client_by_id(backend_client_id) or nil
  if backend and backend.name == "pyo_lsp" then
    return
  end

  if entry.proxy_client_id then
    local existing = vim.lsp.get_client_by_id(entry.proxy_client_id)
    if existing and not existing:is_stopped() then
      existing.server_capabilities = vim.tbl_deep_extend(
        "force",
        existing.server_capabilities or {},
        build_merged_caps(entry.vbuf)
      )
      publish_diagnostics(entry)
      return
    end
    entry.proxy_client_id = nil
  end

  local root_dir = (backend and backend.root_dir)
    or vim.fn.fnamemodify(entry.filepath, ":p:h")

  local cid = vim.lsp.start({
    name = "pyo_lsp",
    cmd = make_proxy_cmd(entry),
    root_dir = root_dir,
    capabilities = backend and backend.capabilities or nil,
  }, {
    bufnr = src_buf,
    reuse_client = function()
      return false
    end,
  })
  entry.proxy_client_id = cid
end

local function ensure_global_autocmds()
  if global_augroup_ready then
    return
  end
  global_augroup_ready = true

  local aug = vim.api.nvim_create_augroup("PyoLspBridge", { clear = true })

  vim.api.nvim_create_autocmd("LspAttach", {
    group = aug,
    callback = function(args)
      local bufnr = args.buf
      local cid = args.data and args.data.client_id
      local client = cid and vim.lsp.get_client_by_id(cid) or nil
      if vbuf_to_src[bufnr] then
        if is_python_lsp_client(client) then
          ensure_proxy_client(vbuf_to_src[bufnr], cid)
        elseif client and client.name ~= "pyo_lsp" then
          vim.schedule(function()
            if vim.api.nvim_buf_is_valid(bufnr) then
              pcall(vim.lsp.buf_detach_client, bufnr, cid)
            end
          end)
        end
      elseif entries[bufnr] and cid then
        if is_python_lsp_client(client) then
          vim.schedule(function()
            if vim.api.nvim_buf_is_valid(bufnr) then
              pcall(vim.lsp.buf_detach_client, bufnr, cid)
            end
          end)
        end
      end
    end,
  })

  vim.api.nvim_create_autocmd("LspDetach", {
    group = aug,
    callback = function(args)
      local src_buf = vbuf_to_src[args.buf]
      if src_buf and entries[src_buf] then
        vim.schedule(function()
          local entry = entries[src_buf]
          if entry and entry.proxy_client_id and vim.api.nvim_buf_is_valid(entry.vbuf) then
            local proxy = vim.lsp.get_client_by_id(entry.proxy_client_id)
            if proxy and not proxy:is_stopped() then
              proxy.server_capabilities = build_merged_caps(entry.vbuf)
              publish_diagnostics(entry)
            end
          end
        end)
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
  explicit_clients = {}
  ignored_clients = {}
  if type(opts.lsp) == "table" then
    if opts.lsp.enabled ~= nil then
      enabled = (opts.lsp.enabled == true)
    end
    if type(opts.lsp.clients) == "table" then
      for _, name in ipairs(opts.lsp.clients) do
        if type(name) == "string" and name ~= "" then
          explicit_clients[name] = true
        end
      end
    end
    if type(opts.lsp.ignore_clients) == "table" then
      for _, name in ipairs(opts.lsp.ignore_clients) do
        if type(name) == "string" and name ~= "" then
          ignored_clients[name] = true
        end
      end
    end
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

--- Attach a hidden virtual .py LSP bridge buffer to a plaintext .ipynb buffer.
--- Must be called before setting vim.bo[src_buf].filetype = "python".
---@param src_buf integer
---@param filepath string
---@param initial_lines? string[]
function M.attach(src_buf, filepath, initial_lines)
  if not enabled then
    return
  end
  if not src_buf or not vim.api.nvim_buf_is_valid(src_buf) then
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
  vim.bo[vbuf].buftype = ""
  vim.bo[vbuf].buflisted = false
  vim.bo[vbuf].swapfile = false
  vim.bo[vbuf].bufhidden = "hide"
  vim.bo[vbuf].undofile = false
  local name_ok = pcall(vim.api.nvim_buf_set_name, vbuf, virt_path)
  if not name_ok then
    local abs = vim.fn.fnamemodify(filepath, ":p")
    virt_path = string.format(
      "%s/.pyo_lsp_%s_%d_%d.py",
      vim.fn.fnamemodify(abs, ":h"),
      vim.fn.fnamemodify(abs, ":t:r"),
      src_buf,
      vbuf
    )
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

  local src_lines = initial_lines or vim.api.nvim_buf_get_lines(src_buf, 0, -1, false)
  local py_lines, code_mask = M.plaintext_to_python(src_lines)
  vim.api.nvim_buf_set_lines(vbuf, 0, -1, false, py_lines)
  vim.bo[vbuf].modified = false

  local entry = {
    src_buf = src_buf,
    vbuf = vbuf,
    filepath = vim.fn.fnamemodify(filepath, ":p"),
    virt_path = virt_path,
    src_uri = vim.uri_from_bufnr(src_buf),
    virt_uri = vim.uri_from_bufnr(vbuf),
    code_mask = code_mask,
    last_tick = vim.api.nvim_buf_get_changedtick(src_buf),
    proxy_client_id = nil,
    proxy_dispatchers = nil,
    last_completion_client_id = nil,
    sync_timer = nil,
  }

  entries[src_buf] = entry
  vbuf_to_src[vbuf] = src_buf

  -- Trigger user's Python LSP configs (e.g. pyright, pylsp, ruff) onto vbuf
  vim.bo[vbuf].filetype = "python"
end

--- Synchronously mirror src_buf lines to the virtual .py buffer when modified.
---@param src_buf integer
---@param force? boolean
function M.sync(src_buf, force)
  local entry = entries[src_buf]
  if not entry then
    return
  end
  if not vim.api.nvim_buf_is_valid(src_buf) or not vim.api.nvim_buf_is_valid(entry.vbuf) then
    return
  end

  local tick = vim.api.nvim_buf_get_changedtick(src_buf)
  if not force and tick == entry.last_tick then
    return
  end

  local src_lines = vim.api.nvim_buf_get_lines(src_buf, 0, -1, false)
  local py_lines, code_mask = M.plaintext_to_python(src_lines)
  entry.code_mask = code_mask
  entry.last_tick = tick
  vim.api.nvim_buf_set_lines(entry.vbuf, 0, -1, false, py_lines)
  vim.bo[entry.vbuf].modified = false
end

--- Debounced sync for live typing diagnostics.
---@param src_buf integer
function M.schedule_sync(src_buf)
  local entry = entries[src_buf]
  if not entry then
    return
  end
  stop_sync_timer(entry)
  local uv = vim.uv or vim.loop
  local timer = uv and uv.new_timer()
  if not timer then
    return
  end
  entry.sync_timer = timer
  timer:start(80, 0, vim.schedule_wrap(function()
    if entry.sync_timer == timer then
      stop_sync_timer(entry)
    end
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
    pcall(vim.lsp.stop_client, entry.proxy_client_id, true)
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
