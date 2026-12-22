return function(T)
  local h = T.helpers
  local graphics = require("pyo.graphics")

  T.describe("graphics", function(it)
    it("parses png_dimensions, computes grid bounds, and exposes cell_size", function()
      local w, hg = graphics.png_dimensions(h.DUMMY_PNG_1X1_B64)
      h.assert_eq(w, 1)
      h.assert_eq(hg, 1)
      local cols, rows = graphics.compute_grid(400, 200, 40, 20)
      h.assert_true(cols >= 1 and cols <= 40)
      h.assert_true(rows >= 1 and rows <= 20)
      -- Text-proportional invariance: same image & cell aspect ratio yields identical grid
      -- dimensions across cell sizes (e.g. zoom / Retina), while shrinking under tight bounds.
      h.patch(graphics, "get_cell_size", function() return { cell_w = 16, cell_h = 32, detected = true } end)
      local cols_a, rows_a = graphics.compute_grid(800, 400, 120, 22)
      h.patch(graphics, "get_cell_size", function() return { cell_w = 10, cell_h = 20, detected = true } end)
      local cols_b, rows_b = graphics.compute_grid(800, 400, 120, 22)
      h.assert_eq(cols_a, 50)
      h.assert_eq(rows_a, 13)
      h.assert_eq(cols_b, cols_a)
      h.assert_eq(rows_b, rows_a)
      local cols_sm, rows_sm = graphics.compute_grid(800, 400, 30, 22)
      h.assert_true(cols_sm <= 30 and rows_sm < rows_a, "compute_grid should shrink proportionally when window narrows")
      local cs = graphics.refresh_cell_size()
      h.assert_true(type(cs.cell_w) == "number" and cs.cell_w > 0)
      h.assert_eq(graphics.get_cell_size().cell_h > 0, true)
    end)

    it("refcounts shared IDs, prunes >512 stale IDs, and captures/touches IDs", function()
      h.set_env("SSH_CONNECTION", nil)
      h.set_env("TMUX", nil)
      h.assert_eq(graphics.tmux_passthrough_status(), "n/a")

      h.with_kitty_transport(function(emitted)
        h.assert_true(graphics.is_supported())
        h.assert_false(graphics.is_remote())
        local b1 = vim.api.nvim_create_buf(false, true)
        local b2 = vim.api.nvim_create_buf(false, true)
        local g1 = graphics.transmit_png(b1, h.DUMMY_PNG_1X1_B64, 10, 5)
        local g2 = graphics.transmit_png(b2, h.DUMMY_PNG_1X1_B64, 10, 5)
        h.assert_true(g1.supported)
        h.assert_eq(g1.id, g2.id)
        h.assert_true(g1.tmp_path ~= nil and vim.fn.filereadable(g1.tmp_path) == 1)
        local all1 = h.lines_join(emitted)
        h.assert_contains(all1, "a=t,t=f")
        h.assert_contains(all1, "a=p,U=1")

        local pl = graphics.placeholder_lines(g1)
        h.assert_true(#pl >= 1 and pl[1]:find(vim.fn.nr2char(0x10EEEE), 1, true) ~= nil)
        -- Wide placeholder (>128 cols) degrades cleanly
        local wide_pl = graphics.placeholder_lines({ id = g1.id, cols = 135, rows = 1 })
        h.assert_eq(#wide_pl, 1)

        -- Shared refcount keeps b2's ID alive until last buffer clears
        for k in pairs(emitted) do emitted[k] = nil end
        graphics.clear_buffer(b1)
        h.assert_eq(#emitted, 0)
        h.assert_eq(vim.fn.filereadable(g1.tmp_path), 1)
        graphics.clear_buffer(b2)
        h.assert_contains(h.lines_join(emitted), string.format("a=d,d=I,i=%d", g1.id))
        h.assert_eq(vim.fn.filereadable(g1.tmp_path), 0)

        -- >512 pruning
        for k in pairs(emitted) do emitted[k] = nil end
        graphics.begin_render(b1)
        local gA = graphics.transmit_png_exact(b1, h.DUMMY_PNG_1X1_B64, 8, 4)
        local gB = graphics.transmit_png_exact(b1, h.DUMMY_PNG_1X1_B64, 14, 7)
        for k = 1, 511 do
          graphics.transmit_png_exact(b1, h.DUMMY_PNG_1X1_B64, k, 2)
        end
        graphics.end_render(b1)

        for k in pairs(emitted) do emitted[k] = nil end
        graphics.begin_render(b1)
        graphics.transmit_png_exact(b1, h.DUMMY_PNG_1X1_B64, 8, 4)
        graphics.end_render(b1)
        local pseq = h.lines_join(emitted)
        h.assert_contains(pseq, string.format("a=d,d=I,i=%d", gB.id))
        h.assert_false(pseq:find(string.format("a=d,d=I,i=%d", gA.id), 1, true) ~= nil)
        graphics.clear_buffer(b1)

        -- capture_ids + touch_id + is_id_alive
        local b3 = vim.api.nvim_create_buf(false, true)
        graphics.begin_render(b3)
        local caps = graphics.capture_ids(b3, function()
          graphics.transmit_png_exact(b3, h.DUMMY_PNG_1X1_B64, 4, 2, "0123456789abcdef")
        end)
        graphics.end_render(b3)
        h.assert_eq(#caps, 1)
        h.assert_true(graphics.is_id_alive(caps[1]))
        graphics.touch_id(b1, caps[1])
        graphics.clear_buffer(b3)
        h.assert_true(graphics.is_id_alive(caps[1]), "touch_id must retain image on b1")
        graphics.clear_buffer(b1)
        h.assert_false(graphics.is_id_alive(caps[1]))
      end)
    end)

    it("switches to remote t=d chunking on SSH or force_direct and rolls back on write error", function()
      h.set_env("SSH_CONNECTION", "127.0.0.1 1234 127.0.0.1 22")
      h.with_kitty_transport(function(emitted)
        h.assert_true(graphics.is_remote())
        local b = vim.api.nvim_create_buf(false, true)
        local g_rem = graphics.transmit_png(b, h.DUMMY_PNG_1X1_B64, 10, 5)
        h.assert_true(g_rem.supported and g_rem.tmp_path == nil)
        h.assert_contains(h.lines_join(emitted), "a=t,t=d")
        local chunks = graphics.build_direct_chunks(0x010101, string.rep("A", 9000))
        h.assert_eq(#chunks, 3)
        h.assert_contains(chunks[1], "t=d,f=100,i=65793,q=2,m=1;")
        h.assert_contains(chunks[3], "Gm=0;")
      end)

      -- force_direct works without SSH_CONNECTION
      h.set_env("SSH_CONNECTION", nil)
      graphics.setup({ graphics = "kitty", force_direct = true, tmux_auto_passthrough = false })
      h.assert_true(graphics.is_remote())

      -- Rollback on failing write_tty cleans up
      local seqs = {}
      graphics._set_test_transport(function(s)
        table.insert(seqs, s)
        return false
      end)
      local b_err = vim.api.nvim_create_buf(false, true)
      local g_fail = graphics.transmit_png(b_err, h.DUMMY_PNG_1X1_B64, 10, 5)
      h.assert_false(g_fail.supported)
    end)

    it("refreshes PyoImg highlights after :hi clear and avoids readonly tmux passthrough poisoning", function()
      h.set_env("TMUX", nil)
      h.with_kitty_transport(function()
        local b = vim.api.nvim_create_buf(false, true)
        local g = graphics.transmit_png(b, h.DUMMY_PNG_1X1_B64, 10, 5)
        h.assert_true(g.supported and g.hl ~= nil)
        vim.cmd("hi clear")
        local cleared_hl = vim.api.nvim_get_hl(0, { name = g.hl })
        h.assert_eq(cleared_hl.fg, nil)
        graphics.refresh_highlights()
        local restored_hl = vim.api.nvim_get_hl(0, { name = g.hl })
        h.assert_eq(restored_hl.fg, g.id)
      end)

      -- Readonly tmux pane with allow-passthrough off must NOT poison subsequent non-readonly auto-enable
      graphics.cleanup_all()
      graphics.setup({ graphics = "kitty", tmux_auto_passthrough = true })
      h.patch(vim.api, "nvim_list_uis", function() return { { width = 80, height = 24 } } end)
      local orig_io_open = io.open
      h.patch(io, "open", function(path, mode)
        if path == "/dev/tty" then
          return { close = function() end }
        end
        return orig_io_open(path, mode)
      end)
      h.set_env("TMUX", "/tmp/tmux-1000/default,99,0")
      h.set_env("TMUX_PANE", "%1")
      h.set_env("TERM", "tmux-256color")
      local set_calls = 0
      h.patch(vim, "system", function(cmd)
        local joined = table.concat(cmd, " ")
        if joined:find("display-message", 1, true) then
          return { wait = function() return { code = 0, stdout = "0\n", stderr = "" } end }
        elseif joined:find("allow-passthrough on", 1, true) then
          set_calls = set_calls + 1
          return { wait = function() return { code = 0, stdout = "", stderr = "" } end }
        elseif joined:find("show", 1, true) then
          return { wait = function() return { code = 0, stdout = "off\n", stderr = "" } end }
        end
        return { wait = function() return { code = 0, stdout = "", stderr = "" } end }
      end)

      h.assert_false(graphics.is_supported({ readonly = true }))
      h.assert_eq(set_calls, 0)
      h.assert_true(graphics.is_supported({ readonly = false }))
      h.assert_eq(set_calls, 1)
    end)
  end)
end
