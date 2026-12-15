return function(T)
  local h = T.helpers
  local driver = require("pyo.driver")
  local server = require("pyo.server")

  T.describe("driver", function(it)
    it("computes deterministic make_key across spec attributes", function()
      local s1 = { kind = "math", latex = "x^2", max_cols = 40, fg = "#ffffff", scale = 1.0 }
      local s2 = { kind = "inline_math", latex = "x^2", max_cols = 40, fg = "#ffffff", scale = 1.0 }
      local k1 = driver.make_key(s1, 10, 20)
      local k2 = driver.make_key(s1, 10, 20)
      local k3 = driver.make_key(s2, 10, 20)
      h.assert_eq(k1, k2)
      h.assert_neq(k1, k3)
      h.assert_neq(k1, driver.make_key(s1, 11, 20))

      local mp1 = {
        kind = "math_prose",
        runs = { { t = "text", s = "Let " }, { t = "math", s = "x" } },
        scale = 1.0,
        code_fg = "#e49b5d",
      }
      local mp2 = {
        kind = "math_prose",
        runs = { { t = "text", s = "Let " }, { t = "math", s = "y" } },
        scale = 1.0,
        code_fg = "#e49b5d",
      }
      local mk1 = driver.make_key(mp1, 10, 20)
      h.assert_eq(mk1, driver.make_key(mp1, 10, 20))
      h.assert_neq(mk1, driver.make_key(mp2, 10, 20))
      h.assert_neq(mk1, driver.make_key(vim.tbl_extend("force", mp1, { scale = 1.5 }), 10, 20))
      h.assert_neq(mk1, driver.make_key(vim.tbl_extend("force", mp1, { code_fg = "#111111" }), 10, 20))
    end)

    it("handles request_blocks, prewarm, list_fonts, status, and stop with mocked daemon", function()
      local tmp = h.mk_tmp_dir("drv_mock")
      local fake_py = h.write_file(tmp .. "/fake_py", "#!/bin/sh\nexit 0\n")
      vim.fn.setfperm(fake_py, "rwxr-xr-x")
      driver.setup({
        python_path = fake_py,
        cache_dir = tmp .. "/cache",
        driver = { enabled = true, disk_cache = true },
      })

      local job_cbs = nil
      local sent = {}
      h.patch(vim.fn, "jobstart", function(_cmd, opts)
        job_cbs = opts
        return 888
      end)
      h.patch(vim.fn, "jobstop", function() return 1 end)
      h.patch(vim.fn, "chanclose", function() return 1 end)
      h.patch(vim.api, "nvim_chan_send", function(jid, payload)
        local obj = vim.json.decode(vim.trim(payload))
        table.insert(sent, { jid = jid, obj = obj })
        return #payload
      end)

      local spec = { kind = "heading", level = 1, text = "Hello", max_cols = 40, fg = "#ffffff", line = 1 }
      spec.key = driver.make_key(spec, 10, 20)

      local cb_calls = 0
      h.assert_true(driver.request_blocks({ spec }, 10, 20, function() cb_calls = cb_calls + 1 end, { top_line = 1, bot_line = 10 }))
      -- In-flight dedup: identical uncached request does not dispatch a second daemon cmd while pending
      h.assert_true(driver.request_blocks({ spec }, 10, 20, function() cb_calls = cb_calls + 1 end))
      h.assert_eq(#sent, 1)
      h.assert_eq(sent[1].obj.cmd, "render_blocks")

      -- Deliver rendered_blocks response (newline-split array) -> wakes both scheduled callbacks
      job_cbs.on_stdout(888, {
        vim.json.encode({
          event = "rendered_blocks",
          id = sent[1].obj.id,
          results = {
            { key = spec.key, ok = true, cols = 10, rows = 2, px_w = 100, px_h = 40, png_b64 = h.DUMMY_PNG_1X1_B64 },
          },
        }),
        "",
      }, "stdout")
      h.wait_for(500, function() return cb_calls == 2 end, "rendered_blocks did not wake both waiters")
      h.assert_true(driver.get_cached(spec.key).ok)

      -- prewarm skips already cached specs
      h.assert_false(driver.prewarm({ spec }, 10, 20))
      -- list_fonts returns cached font list via daemon
      local got_fonts = nil
      driver.list_fonts(function(fonts) got_fonts = fonts end)
      local lf_req = sent[#sent].obj
      h.assert_eq(lf_req.cmd, "list_fonts")
      job_cbs.on_stdout(888, {
        vim.json.encode({
          event = "fonts_list",
          id = lf_req.id,
          fonts = { { name = "MockFont", source = "bundled", mathtext_fontset = "cm" } },
        }),
        "",
      }, "stdout")
      h.wait_for(500, function() return got_fonts ~= nil end, "fonts_list callback did not fire")
      h.assert_eq(#got_fonts, 1)
      h.assert_eq(got_fonts[1].name, "MockFont")

      local st = driver.status()
      h.assert_true(st.running)
      h.assert_true(st.cache_size >= 1)

      driver.clear_cache(false)
      h.assert_eq(driver.get_cached(spec.key).ok, true) -- hits disk cache

      -- Regression: driver.reset() preserves custom cache_dir
      driver.reset()
      h.assert_false(driver.status().running)
      h.assert_eq(driver.get_cached(spec.key).ok, true)

      -- Regression: driver_error releases in_flight & wakes render_blocks + list_fonts waiters
      local err_spec = { kind = "math", tex = "z^3", max_cols = 20, fg = "#ffffff", line = 2 }
      err_spec.key = driver.make_key(err_spec, 10, 20)
      local err_cb_calls = 0
      h.assert_true(driver.request_blocks({ err_spec }, 10, 20, function() err_cb_calls = err_cb_calls + 1 end))
      local err_req = sent[#sent].obj
      job_cbs.on_stdout(888, {
        vim.json.encode({ event = "driver_error", id = err_req.id, error = "boom" }),
        "",
      }, "stdout")
      h.wait_for(500, function() return err_cb_calls == 1 end, "driver_error did not wake render_blocks waiter")
      -- Key is no longer stuck in_flight, so re-requesting dispatches cleanly
      local n_before = #sent
      h.assert_true(driver.request_blocks({ err_spec }, 10, 20, function() end))
      h.assert_eq(#sent, n_before + 1)

      driver.reset()
      local lf_err_fonts = nil
      driver.list_fonts(function(f) lf_err_fonts = f end)
      local lf_err_id = sent[#sent].obj.id
      job_cbs.on_stdout(888, {
        vim.json.encode({ event = "driver_error", id = lf_err_id, error = "fonts failed" }),
        "",
      }, "stdout")
      h.wait_for(500, function() return lf_err_fonts ~= nil end, "driver_error did not wake list_fonts waiter")
      h.assert_tbl_eq(lf_err_fonts, {})

      driver.clear_disk_cache()
      driver.clear_cache(false)
      h.assert_eq(driver.get_cached(spec.key), nil)

      driver.stop()
      h.assert_false(driver.status().running)
    end)

    it("reports disabled/unavailable driver capabilities and resets state cleanly", function()
      driver.setup({ driver = { enabled = false } })
      h.assert_false(driver.should_use_headings())
      h.assert_false(driver.should_use_math())
      h.assert_false(driver.should_use_inline_math())
      h.assert_false(driver.should_use_images())

      -- Unavailable python marks driver unavailable and returns empty fonts / false cleanly
      driver.setup({ python_path = "/nonexistent/pyo_missing_python", driver = { enabled = true } })
      h.patch(vim.fn, "executable", function() return 0 end)
      local fonts_out = nil
      h.assert_false(driver.list_fonts(function(f) fonts_out = f end))
      h.wait_for(500, function() return fonts_out ~= nil end, "unavailable driver list_fonts did not invoke callback")
      h.assert_tbl_eq(fonts_out, {})
      h.assert_false(driver.request_blocks({ { kind = "math", latex = "x", key = "deadbeef1234" } }, 10, 20, function() end))
      h.assert_false(driver.status().available)

      driver.reset()
      h.assert_false(driver.status().running)
    end)

    it("persists rendered blocks to disk_cache via real pyo_driver process", function()
      if vim.env.PYO_SKIP_INTEGRATION == "1" then
        return
      end
      local py = server.resolve_python({})
      if not py or py == "" or vim.fn.executable(py) ~= 1 then
        return
      end
      local probe = vim.system({ py, "-c", "import PIL, matplotlib" }, { text = true }):wait()
      if probe.code ~= 0 then
        return
      end

      local tmp = h.mk_tmp_dir("drv_real")
      driver.reset()
      driver.setup({
        cache_dir = tmp .. "/drv_cache_test",
        driver = { enabled = true, disk_cache = true },
      })
      local spec = {
        kind = "heading",
        level = 1,
        text = "Disk Cache Test",
        max_cols = 40,
        fg = "#e6e6e6",
        accent = "#888888",
        font_family = "Computer Modern",
        line = 1,
      }
      spec.key = driver.make_key(spec, 10, 20)
      local ready = false
      h.assert_true(driver.request_blocks({ spec }, 10, 20, function() ready = true end, { top_line = 1, bot_line = 20 }))
      h.wait_for(8000, function() return ready end, "real pyo_driver did not respond in time")

      local cached_mem = driver.get_cached(spec.key)
      h.assert_true(cached_mem ~= nil and cached_mem.ok == true)

      -- Wipe memory cache without deleting disk cache -> get_cached must hit disk
      driver.clear_cache(false)
      local from_disk = driver.get_cached(spec.key)
      h.assert_true(from_disk ~= nil and from_disk.ok and type(from_disk.png_b64) == "string")

      -- Already on disk -> request_blocks returns false (0 Python IPC calls)
      h.assert_false(driver.request_blocks({ spec }, 10, 20, function() end))

      driver.clear_disk_cache()
      driver.clear_cache(false)
      h.assert_eq(driver.get_cached(spec.key), nil)
    end)
  end)
end
