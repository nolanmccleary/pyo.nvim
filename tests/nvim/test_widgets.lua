return function(T)
  local h = T.helpers
  local widgets = require("pyo.widgets")

  T.describe("widgets", function(it)
    it("supports all 12 declared models, actions, scientific notation, and DAG VBoxes", function()
      local nb = h.mk_tmp_dir("wid") .. "/w.ipynb"

      local model_states = {
        IntSliderModel = { _model_name = "IntSliderModel", description = "a\nb", min = 0, max = 10, step = 0, value = 1 },
        FloatSliderModel = { _model_name = "FloatSliderModel", description = "Cavity", min = 1e-7, max = 1e-5, step = 1e-7, value = 1e-6 },
        CheckboxModel = { _model_name = "CheckboxModel", description = "Flag", value = false },
        DropdownModel = { _model_name = "DropdownModel", description = vim.NIL, index = vim.NIL, _options_labels = { "a", "b" } },
        ToggleButtonsModel = { _model_name = "ToggleButtonsModel", description = "Mode", index = 0, _options_labels = { "m1", "m2" } },
        ButtonModel = { _model_name = "ButtonModel", description = "Go" },
        LabelModel = { _model_name = "LabelModel", value = "hi\r\nworld\0!" },
        HTMLModel = { _model_name = "HTMLModel", value = "<b>Bold</b> text" },
        HTMLMathModel = { _model_name = "HTMLMathModel", value = "<span>x</span>" },
        OutputModel = { _model_name = "OutputModel", outputs = { { output_type = "stream", name = "stdout", text = "out\n" } } },
        VBoxModel = { _model_name = "VBoxModel", children = { "IPY_MODEL_IntSliderModel", "IPY_MODEL_IntSliderModel" } },
        HBoxModel = { _model_name = "HBoxModel", children = { "IPY_MODEL_CheckboxModel" } },
      }

      for _, mn in ipairs(widgets._SUPPORTED_MODELS) do
        local st = assert(model_states[mn], "Missing widget test fixture for " .. mn)
        widgets.handle_comm_open(nb, mn, "jupyter.widget", st)
      end

      h.assert_eq(widgets.summarize(nb, "VBoxModel"), "IntSlider(a b=1), IntSlider(a b=1)")
      h.assert_contains(widgets.summarize(nb, "DropdownModel"), "Dropdown")

      local nested_seen = 0
      local ctx = {
        lines = {},
        hl_ops = {},
        widget_lines = {},
        max_width = 80,
        render_outputs = function(outs) nested_seen = nested_seen + #(outs or {}) end,
      }
      for _, mn in ipairs(widgets._SUPPORTED_MODELS) do
        widgets.render_widget(nb, mn, ctx)
      end
      h.assert_eq(nested_seen, 1)

      for _, l in ipairs(ctx.lines) do
        h.assert_true(l:find("[\r\n%z]") == nil)
      end
      for _, op in ipairs(ctx.hl_ops) do
        h.assert_true(op.line >= 0 and op.line < #ctx.lines)
        h.assert_true(op.col >= 0 and op.end_col >= op.col and op.end_col <= #ctx.lines[op.line + 1])
      end
      h.assert_contains(h.lines_join(ctx.lines), "1e-06")

      -- Exercise all 7 interact actions + drag/click clamping
      local slider_info
      for _, info in pairs(ctx.widget_lines) do
        if info.comm_id == "FloatSliderModel" then
          slider_info = info
        end
        for _, act in ipairs(widgets._ACTIONS) do
          local _, payload = widgets.interact(nb, info, act, info.track_end_vcol)
          if type(payload) == "table" and type(payload.value) == "number" then
            h.assert_true(payload.value == payload.value and math.abs(payload.value) ~= math.huge)
          end
        end
      end
      h.assert_true(slider_info ~= nil)
      local _, p_l = widgets.interact(nb, slider_info, "drag", slider_info.track_start_vcol - 10)
      h.assert_eq(p_l.value, 1e-7)
      h.assert_eq(widgets.interact(nb, slider_info, "click", 1), nil)

      -- Unavailable model fallback + comm update/close
      widgets.render_widget(nb, "missing-comm", ctx)
      h.assert_contains(h.lines_join(ctx.lines), "[widget unavailable:")
      widgets.handle_comm_msg(nb, "CheckboxModel", "update", { value = true }, nil)
      h.assert_eq(widgets.get_model(nb, "CheckboxModel").state.value, true)
      widgets.handle_comm_close(nb, "CheckboxModel")
      h.assert_eq(widgets.get_model(nb, "CheckboxModel"), nil)
      widgets.clear_notebook(nb)
      h.assert_eq(widgets.get_model(nb, "IntSliderModel"), nil)
      widgets.handle_comm_open(nb, "Tmp", "jupyter.widget", { _model_name = "LabelModel", value = "x" })
      widgets.clear_all()
      h.assert_eq(widgets.get_model(nb, "Tmp"), nil)
    end)
  end)
end
