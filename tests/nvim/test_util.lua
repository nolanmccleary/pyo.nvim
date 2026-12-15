return function(T)
  local h = T.helpers
  local util = require("pyo.util")

  T.describe("util", function(it)
    it("handles finite_num, url_decode, resolve_rel_path, canon_path, and strwidth", function()
      h.assert_eq(util.finite_num(1.5), 1.5)
      h.assert_eq(util.finite_num(0 / 0), nil)
      h.assert_eq(util.finite_num(1 / 0), nil)
      h.assert_eq(util.finite_num(-1 / 0), nil)
      h.assert_eq(util.finite_num("1.5"), nil)

      h.assert_eq(util.url_decode("a%20b%2Fc%2B1"), "a b/c+1")
      h.assert_eq(util.resolve_rel_path("/base", "sub/a.ipynb"), "/base/sub/a.ipynb")
      h.assert_eq(util.resolve_rel_path("/base", "/abs/a.ipynb"), "/abs/a.ipynb")
      h.assert_eq(util.resolve_rel_path("/base", ""), "")

      local tmp = h.mk_tmp_dir("util")
      h.assert_neq(util.canon_path(tmp .. "/"), "")
      h.assert_eq(util.canon_path(nil), "")

      h.assert_eq(util.strwidth("hello"), 5)
      h.assert_true(util.strwidth("日本語") >= 6)
    end)

    it("provides bounded FIFO cache eviction, timers, and notify_err", function()
      local c = util.new_fifo_cache(2)
      c.put("a", 1)
      c.put("b", 2)
      c.put("c", 3)
      h.assert_eq(c.get("a"), nil)
      h.assert_eq(c.get("b"), 2)
      h.assert_eq(c.size(), 2)
      c.put(nil, 99)
      h.assert_eq(c.size(), 2)
      c.clear()
      h.assert_eq(c.size(), 0)

      local fired = false
      local t = util.arm_timer(nil, 5, function() fired = true end)
      h.wait_for(500, function() return fired end, "arm_timer callback must fire")
      h.assert_eq(util.stop_timer(t), nil)

      local notes = {}
      h.patch(vim, "notify", function(msg, lvl)
        table.insert(notes, { msg = msg, lvl = lvl })
      end)
      util.notify_err("ctx", "boom")
      h.wait_for(500, function() return #notes == 1 end, "notify_err must schedule vim.notify")
      h.assert_contains(notes[1].msg, "pyo: ctx: boom")
      h.assert_eq(notes[1].lvl, vim.log.levels.ERROR)
    end)

    it("computes NUL-safe sha256 without Vim E976 Blob error", function()
      local h1 = util.sha256("hello")
      local h2 = util.sha256("a\0b")
      local h3 = util.sha256("a\0c")
      h.assert_eq(#h1, 64)
      h.assert_eq(#h2, 64)
      h.assert_neq(h2, h3)
    end)

    it("writes atomically and cleans up temp files on error", function()
      local aw_dir = h.mk_tmp_dir("aw")
      local target = aw_dir .. "/sub/ok.txt"
      local ok1, err1 = util.atomic_write(target, "data\n")
      h.assert_true(ok1, tostring(err1))
      h.assert_eq(h.read_file(target), "data\n")

      local blocking = h.write_file(aw_dir .. "/blocking_file", "x")
      local ok_m, err_m = util.atomic_write(blocking .. "/file.txt", "abc")
      h.assert_eq(ok_m, false)
      h.assert_true(type(err_m) == "string")

      local sub_dir = aw_dir .. "/existing_sub"
      vim.fn.mkdir(sub_dir, "p")
      local ok_r, err_r = util.atomic_write(sub_dir, "abc")
      h.assert_eq(ok_r, false)
      h.assert_true(type(err_r) == "string")
      h.assert_eq(#vim.fn.glob(aw_dir .. "/.tmp.*", false, true), 0)

      -- Preserves existing file permissions (0600 -> 384)
      local priv = aw_dir .. "/private.ipynb"
      h.assert_true(util.atomic_write(priv, "v1", tonumber("600", 8)))
      h.assert_eq(vim.uv.fs_stat(priv).mode % 512, tonumber("600", 8))
      h.assert_true(util.atomic_write(priv, "v2"))
      h.assert_eq(vim.uv.fs_stat(priv).mode % 512, tonumber("600", 8))
      h.assert_eq(h.read_file(priv), "v2")
    end)
  end)
end
