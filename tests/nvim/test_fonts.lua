return function(T)
  local h = T.helpers
  local driver = require("pyo.driver")
  local fonts = require("pyo.fonts")

  T.describe("fonts", function(it)
    it("configures defaults, applies entries, and matches names cleanly", function()
      fonts.setup({ driver = { font_family = "STIX Two" }, latex = { mathtext_fontset = "stixsans" } })
      local act = fonts.get_active()
      h.assert_eq(act.name, "STIX Two")
      h.assert_eq(act.mathtext_fontset, "stixsans")

      local applied = fonts.apply_entry({
        name = "Latin Modern",
        regular = "/tmp/lm.otf",
        bold = "/tmp/lmb.otf",
        mathtext_fontset = "cm",
      })
      h.assert_eq(applied.name, "Latin Modern")
      h.assert_eq(applied.regular, "/tmp/lm.otf")

      -- Entry without mathtext_fontset preserves default math fontset
      local applied_no_math = fonts.apply_entry({ name = "Helvetica" })
      h.assert_eq(applied_no_math.mathtext_fontset, "stixsans")

      local sample_fonts = {
        { name = "Computer Modern", source = "bundled", mathtext_fontset = "cm" },
        { name = "DejaVu Sans", source = "system", mathtext_fontset = "dejavusans" },
        { name = "Fira Code", source = "system" },
      }
      h.patch(driver, "list_fonts", function(cb) cb(sample_fonts) end)
      h.patch(vim, "notify", function() end)

      local picked, picked_ok = nil, nil
      fonts.select_by_name("dejavu sans", function(ok, a) picked_ok, picked = ok, a end)
      h.assert_true(picked_ok)
      h.assert_eq(picked.name, "DejaVu Sans")

      fonts.select_by_name("Fira", function(ok, a) picked_ok, picked = ok, a end)
      h.assert_true(picked_ok)
      h.assert_eq(picked.name, "Fira Code")

      local miss_ok, miss_err = nil, nil
      fonts.select_by_name("NoSuchFontXYZ", function(ok, err) miss_ok, miss_err = ok, err end)
      h.assert_false(miss_ok)
      h.assert_contains(miss_err, "NoSuchFontXYZ")

      local reset_ok = nil
      fonts.select_by_name("reset", function(ok, a) reset_ok, picked = ok, a end)
      h.assert_true(reset_ok)
      h.assert_eq(picked.name, "STIX Two")

      fonts.reset()
      h.assert_eq(fonts.get_active().name, "STIX Two")
    end)

    it("handles empty fonts and builtin floating fuzzy picker keymaps (<Down>, <Up>, <CR>, filter, <Esc>)", function()
      local errors = {}
      h.patch(vim, "notify", function(msg, lvl)
        if lvl == vim.log.levels.ERROR then table.insert(errors, tostring(msg)) end
      end)

      h.patch(driver, "list_fonts", function(cb) cb({}) end)
      fonts.open_picker(function() end)
      h.assert_eq(#errors, 1)
      h.assert_contains(errors[1], "no fonts discovered")

      -- Force builtin picker even if telescope is installed
      h.patch(package.loaded, "telescope.pickers", false)
      local sample_fonts = {
        { name = "AlphaFont", source = "bundled", mathtext_fontset = "cm" },
        { name = "BetaFont", source = "system", mathtext_fontset = "stix" },
        { name = "GammaFont", source = "system" },
      }
      h.patch(driver, "list_fonts", function(cb) cb(sample_fonts) end)

      local chosen = nil
      fonts.open_picker(function(a) chosen = a end)

      -- Current buffer must be the floating prompt buffer
      local pbuf = vim.api.nvim_get_current_buf()
      local map_by_lhs = {}
      for _, m in ipairs(vim.api.nvim_buf_get_keymap(pbuf, "i")) do
        map_by_lhs[m.lhs:upper()] = m.callback
        map_by_lhs[m.lhs] = m.callback
      end
      h.assert_true(type(map_by_lhs["<Down>"]) == "function")
      h.assert_true(type(map_by_lhs["<Up>"]) == "function")
      h.assert_true(type(map_by_lhs["<C-N>"]) == "function")
      h.assert_true(type(map_by_lhs["<C-P>"]) == "function")
      h.assert_true(type(map_by_lhs["<CR>"]) == "function")
      h.assert_true(type(map_by_lhs["<ESC>"]) == "function")
      h.assert_true(type(map_by_lhs["<C-C>"]) == "function")

      -- Move selection down -> BetaFont, then up -> AlphaFont, then down -> BetaFont, accept <CR>
      map_by_lhs["<Down>"]()
      map_by_lhs["<Up>"]()
      map_by_lhs["<C-N>"]()
      map_by_lhs["<CR>"]()
      h.assert_eq(chosen.name, "BetaFont")

      -- Re-open and test fuzzy filter + <Esc>
      local second = nil
      fonts.open_picker(function(a) second = a end)
      local pbuf2 = vim.api.nvim_get_current_buf()
      vim.api.nvim_buf_set_lines(pbuf2, 0, -1, false, { "Gam" })
      vim.api.nvim_exec_autocmds("TextChanged", { buffer = pbuf2 })
      local esc_cb = nil
      for _, m in ipairs(vim.api.nvim_buf_get_keymap(pbuf2, "n")) do
        if m.lhs:upper() == "<ESC>" then esc_cb = m.callback end
      end
      h.assert_true(type(esc_cb) == "function")
      esc_cb()
      h.assert_eq(second, nil)
    end)
  end)
end
