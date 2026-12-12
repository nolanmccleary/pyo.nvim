return function(T)
  local h = T.helpers
  local pyo = require("pyo")
  local render = require("pyo.render")
  local widgets = require("pyo.widgets")

  local EXPECTED_USER_CMDS = {
    Ja = true,
    Jclear = true,
    Jf = true,
    Jinstall = true,
    Jinterrupt = true,
    Jr = true,
    Jrestart = true,
    Jsi = true,
    Jsl = true,
    Jstart = true,
    Jstop = true,
    Jview = true,
  }

  local EXPECTED_CONFIG_LEAVES = {
    ["auto_start"] = true,
    ["cache"] = true,
    ["cache_dir"] = true,
    ["cell_width"] = true,
    ["dirty_on_execute"] = true,
    ["driver.disk_cache"] = true,
    ["driver.enabled"] = true,
    ["driver.font"] = true,
    ["driver.font_bold"] = true,
    ["driver.font_family"] = true,
    ["driver.headings"] = true,
    ["driver.inline_math"] = true,
    ["driver.math"] = true,
    ["force_direct"] = true,
    ["graphics"] = true,
    ["keymaps.toggle_view"] = true,
    ["latex.base_factor"] = true,
    ["latex.default_scale"] = true,
    ["latex.inline_base_factor"] = true,
    ["latex.inline_default_scale"] = true,
    ["latex.mathtext_fontset"] = true,
    ["latex.max_scale"] = true,
    ["latex.min_scale"] = true,
    ["lsp.clients"] = true,
    ["lsp.enabled"] = true,
    ["lsp.ignore_clients"] = true,
    ["max_image_rows"] = true,
    ["max_width"] = true,
    ["python_path"] = true,
    ["requirements_file"] = true,
    ["tmux_auto_passthrough"] = true,
    ["uv_path"] = true,
  }

  local EXPECTED_MIMES = {
    ["application/vnd.jupyter.widget-view+json"] = true,
    ["image/png"] = true,
    ["image/jpeg"] = true,
    ["image/webp"] = true,
    ["image/gif"] = true,
    ["text/html"] = true,
    ["text/plain"] = true,
  }

  -- Truly unexecutable headless public exports (strictly capped at <= 5 entries).
  local UNEXECUTABLE_HEADLESS = {
    ["pyo.driver.mark_exiting"] = "One-way VimLeavePre latch that permanently blocks driver restart in same Neovim process",
  }

  local function collect_leaves(tbl, prefix, out)
    for k, v in pairs(tbl) do
      local path = prefix ~= "" and (prefix .. "." .. tostring(k)) or tostring(k)
      if type(v) == "table" and not vim.islist(v) and next(v) ~= nil then
        collect_leaves(v, path, out)
      else
        out[path] = true
      end
    end
  end

  T.describe("contract", function(it)
    it("enforces live :J* user command parity and zero lowercase :j* command leaks", function()
      local cmds = vim.api.nvim_get_commands({ builtin = false })
      local actual = {}
      for name, _ in pairs(cmds) do
        if name:match("^J") then
          actual[name] = true
        elseif name:match("^j") then
          error(string.format(
            "Lowercase user command leak ':%s' detected! pyo.nvim must never define lowercase :j* commands.",
            name
          ))
        end
      end

      for name, _ in pairs(EXPECTED_USER_CMDS) do
        if not actual[name] then
          error(string.format(
            "Missing live user command ':%s'. Register it in lua/pyo/commands.lua or update tests/nvim/test_contract.lua.",
            name
          ))
        end
      end
      for name, _ in pairs(actual) do
        if not EXPECTED_USER_CMDS[name] then
          error(string.format(
            "New live user command ':%s' is missing from EXPECTED_USER_CMDS in tests/nvim/test_contract.lua (and command tests/docs).",
            name
          ))
        end
      end
    end)

    it("enforces config leaf-key parity against pyo.defaults()", function()
      local defs = pyo.defaults()
      local runtime_leaves = {}
      collect_leaves(defs, "", runtime_leaves)

      -- Parse every key (including `= nil` fields that Lua pairs() omits) from `local defaults = { ... }`
      local init_src = h.read_file("lua/pyo/init.lua")
      local def_block = assert(init_src:match("local defaults = %b{}"), "Failed to parse `local defaults = {...}` from lua/pyo/init.lua")
      local inner = def_block:sub(#"local defaults = {" + 1, -2)
      local source_leaves = {}
      local stack = {}
      for line in inner:gmatch("[^\r\n]+") do
        local stripped = line:gsub("%-%-.*$", "")
        local tbl_key = stripped:match("^%s*([%w_]+)%s*=%s*{%s*$")
        if tbl_key then
          table.insert(stack, tbl_key)
        elseif stripped:match("^%s*},?%s*$") then
          table.remove(stack)
        else
          local leaf_key = stripped:match("^%s*([%w_]+)%s*=")
          if leaf_key then
            local path = (#stack > 0) and (table.concat(stack, ".") .. "." .. leaf_key) or leaf_key
            source_leaves[path] = true
          end
        end
      end

      for k, _ in pairs(runtime_leaves) do
        h.assert_true(source_leaves[k] == true, "Runtime leaf '" .. k .. "' missing from source scan of defaults")
      end
      for k, _ in pairs(source_leaves) do
        h.assert_true(EXPECTED_CONFIG_LEAVES[k] ~= nil,
          "New config leaf key '" .. k .. "' missing from EXPECTED_CONFIG_LEAVES in tests/nvim/test_contract.lua (and docs)")
      end
      for k, _ in pairs(EXPECTED_CONFIG_LEAVES) do
        h.assert_true(source_leaves[k] ~= nil,
          "Documented config leaf key '" .. k .. "' no longer present in lua/pyo/init.lua defaults")
      end
    end)

    it("enforces <Plug>(PyoToggleView) mapping parity on notebook buffers", function()
      local tmp = h.mk_tmp_dir("contract_plug")
      local nb = h.write_nb(tmp .. "/plug.ipynb", {
        { cell_type = "code", metadata = {}, source = "x = 1", outputs = {}, execution_count = 1 },
      })
      vim.cmd("edit " .. vim.fn.fnameescape(nb))
      local bufnr = vim.api.nvim_get_current_buf()
      local maps = vim.api.nvim_buf_get_keymap(bufnr, "n")
      local has_plug = vim.iter(maps):any(function(m) return m.lhs == "<Plug>(PyoToggleView)" end)
      h.assert_true(has_plug, "Buffer missing <Plug>(PyoToggleView) mapping")

      -- Custom keymaps.toggle_view wires LHS -> <Plug>(PyoToggleView)
      pyo.setup({ graphics = "off", keymaps = { toggle_view = "<localleader>pv" } })
      local nb2 = h.write_nb(tmp .. "/plug2.ipynb", {
        { cell_type = "code", metadata = {}, source = "x = 2", outputs = {}, execution_count = 1 },
      })
      vim.cmd("edit " .. vim.fn.fnameescape(nb2))
      local bufnr2 = vim.api.nvim_get_current_buf()
      local maps2 = vim.api.nvim_buf_get_keymap(bufnr2, "n")
      local has_rhs = vim.iter(maps2):any(function(m) return m.rhs == "<Plug>(PyoToggleView)" end)
      h.assert_true(has_rhs, "Configured keymaps.toggle_view did not map to <Plug>(PyoToggleView)")
    end)

    it("exercises every widget model, widget action, and output MIME type cleanly", function()
      local nb = "/tmp/contract_widgets.ipynb"
      widgets.handle_comm_open(nb, "contract-leaf", "jupyter.widget", { _model_name = "LabelModel", value = "child" })
      for i, model_name in ipairs(widgets._SUPPORTED_MODELS) do
        local cid = "contract-" .. i
        local state = {
          _model_name = model_name,
          value = (model_name == "CheckboxModel") and true or 1,
          min = 0,
          max = 10,
          step = 1,
          options = { "a", "b" },
          description = "item",
          children = (model_name == "VBoxModel" or model_name == "HBoxModel") and { "IPY_MODEL_contract-leaf" } or {},
          outputs = { { output_type = "stream", name = "stdout", text = { "ok\n" } } },
        }
        if model_name == "DropdownModel" or model_name == "ToggleButtonsModel" then
          state.value = "a"
        end
        widgets.handle_comm_open(nb, cid, "jupyter.widget", state)
        local rendered_out = nil
        local ctx = {
          lines = {},
          hl_ops = {},
          widget_lines = {},
          max_width = 60,
          render_outputs = function(outs) rendered_out = outs end,
        }
        widgets.render_widget(nb, cid, ctx)
        if model_name == "OutputModel" then
          h.assert_true(type(rendered_out) == "table" and #rendered_out == 1, "OutputModel did not call render_outputs")
        else
          h.assert_true(#ctx.lines >= 1, "Widget model rendered zero lines: " .. model_name)
        end
        for _, info in pairs(ctx.widget_lines) do
          for _, act in ipairs(widgets._ACTIONS) do
            widgets.interact(nb, info, act, 5)
          end
        end
      end

      h.assert_eq(#render._OUTPUT_MIMES, vim.tbl_count(EXPECTED_MIMES),
        "Update EXPECTED_MIMES and tests when changing render._OUTPUT_MIMES")
      for _, mime in ipairs(render._OUTPUT_MIMES) do
        h.assert_true(EXPECTED_MIMES[mime], "Untested output MIME in render._OUTPUT_MIMES: " .. mime)
      end
    end)

    it("verifies Lua public export call-witnessing gate (anti-checkbox-gaming)", function()
      if T.is_filtered then
        return
      end

      local allow_count = vim.tbl_count(UNEXECUTABLE_HEADLESS)
      h.assert_true(allow_count <= 5,
        string.format("UNEXECUTABLE_HEADLESS exceeded strict cap of 5 (%d entries)", allow_count))

      local pub = T.get_public_exports()
      local called = T.get_called_exports()
      local uncalled = {}
      for fq, _ in pairs(pub) do
        if not called[fq] and not UNEXECUTABLE_HEADLESS[fq] then
          table.insert(uncalled, fq)
        end
      end
      table.sort(uncalled)
      h.assert_eq(#uncalled, 0,
        "Untested public Lua module export(s) detected by call-witnessing:\n  - "
        .. table.concat(uncalled, "\n  - ")
        .. "\nAdd real headless tests calling them or justify in UNEXECUTABLE_HEADLESS (max 5).")
    end)
  end)
end
