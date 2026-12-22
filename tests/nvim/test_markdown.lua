return function(T)
  local h = T.helpers
  local markdown = require("pyo.markdown")

  T.describe("markdown", function(it)
    it("parses HTML headings, bold/code/HTML/autolink/ref links, and anchors", function()
      local c = h.md_ctx({ width = 120 })
      markdown.render({
        "<center><h1>Kalman Book</h1></center>",
        "",
        "See [**Chapter 7: Kalman Math**](./07-math.ipynb) and [`API`](https://example.com/a_(b)) or <https://neovim.io>.",
        "",
        '<a id="custom-sec"></a>',
        '<a href="./appendix.md#sec-two">Appendix <b>Link</b></a> and [Ref][myref]',
        "",
        "## Sec Two",
        "",
        "[myref]: https://github.com/neovim/neovim",
      }, c)
      local joined = h.lines_join(c.lines)
      h.assert_contains(joined, "Kalman Book")
      h.assert_false(joined:find("<center>", 1, true) ~= nil)
      h.assert_false(joined:find("**Chapter 7", 1, true) ~= nil)
      h.assert_contains(joined, "Chapter 7: Kalman Math")
      h.assert_contains(joined, "Appendix Link")

      local found_multi = false
      for _, spans in pairs(c.link_spans) do
        if #spans >= 3 then
          found_multi = true
          h.assert_eq(spans[1].url, "./07-math.ipynb")
          h.assert_eq(spans[2].url, "https://example.com/a_(b)")
          h.assert_eq(spans[3].url, "https://neovim.io")
        end
      end
      h.assert_true(found_multi)
      h.assert_true(c.anchors["kalman-book"] ~= nil)
      h.assert_true(c.anchors["custom-sec"] ~= nil)
      h.assert_true(c.anchors["sec-two"] ~= nil)
    end)

    it("renders inline $...$, currency literals, escaped $$, multline, and NUL stripping", function()
      local im_ctx = h.md_ctx({ width = 100 })
      markdown.render({
        "Let $ x$ and $\\alpha_k + 1$ be variables, while $5 and $10 or $5 on sale and $y$ or \\$9 work.",
      }, im_ctx)
      local line = h.lines_join(im_ctx.lines)
      h.assert_contains(line, "αₖ")
      h.assert_contains(line, "Let x and")
      h.assert_contains(line, "$5 and $10")
      h.assert_contains(line, "$5 on sale and y or $9")
      local has_hl = false
      for _, op in ipairs(im_ctx.hl_ops) do
        if op.hl == "PyoMdMath" then
          has_hl = true
          break
        end
      end
      h.assert_true(has_hl)

      -- Escaped $$ advance + NUL/CR strip + multline environment
      local b6_ctx = h.md_ctx({ width = 72, math_counter = { count = 0 } })
      markdown.render({ "$$\\$$ $$", "$$\\$$$", "Hello\0world\r", "\\begin{multline}", "a + b \\\\", "+ c", "\\end{multline}" }, b6_ctx)
      h.assert_eq(b6_ctx.math_counter.count, 3)
      for _, l in ipairs(b6_ctx.lines) do
        h.assert_true(l:find("[\r\n%z]") == nil)
      end
      h.assert_eq(markdown.tex_to_unicode("\\sqrt{\0x}\r\n"), "√x")
      h.assert_eq(markdown.tex_to_unicode([[ \rightarrow \bigcup ]]), "→ ⋃")
    end)

    it("renders tables, callouts, lists, multi-image lines, code boxes, and wild fences", function()
      local dd_lines = { "$$x^2$$ and $$y^2$$", "After prose ![a](1.png) ![b](2.png)" }
      h.assert_eq(markdown.count_math_blocks(dd_lines), 2)
      local c = h.md_ctx({
        width = 80,
        use_driver_images = true,
        pending_driver_blocks = {},
        base_dir = h.mk_tmp_dir("md_imgs"),
      })
      h.write_file(c.base_dir .. "/1.jpg", "jpg")
      h.write_file(c.base_dir .. "/2.jpg", "jpg")
      markdown.render({
        "| A | B | C | D |",
        "|---|---|---|---|",
        "| a│b | w2 | w3 | w4 |",
        "",
        "> [!NOTE] Callout body",
        "- [x] Done item",
        "1. First",
        "---",
        "```*{[bad",
        "x = 1",
        "```",
        "Both $$a + b$$ and $$c + d$$ inline, plus **[BoldLink](https://x.test)** and **$x^2$**.",
        "$$x = 1$$.",
        "![a](1.jpg)",
        "![b](2.jpg)",
        "After prose ![a](1.jpg) ![b](2.jpg)",
      }, c)
      local j = h.lines_join(c.lines)
      h.assert_contains(j, "[!NOTE] Callout body")
      h.assert_contains(j, "Done item")
      h.assert_contains(j, "[1] ∑ a + b")
      h.assert_contains(j, "[2] ∑ c + d")
      h.assert_contains(j, "[3] ∑ x = 1")
      h.assert_false(j:match("\n%.%s*\n") ~= nil or j:match("\n%.%s*$") ~= nil)
      h.assert_contains(j, "BoldLink")
      h.assert_contains(j, "x²")
      h.assert_contains(j, "After prose")
      h.assert_eq(#c.pending_driver_blocks, 2)

      -- Helper utilities + dot-in-path image query/title
      h.assert_eq(markdown.slugify("Hello, World!"), "hello-world")
      h.assert_true(markdown.compute_width(-1, { max_width = 77 }) == 77)
      local box_out = { lines = {}, hl_ops = {} }
      markdown.render_code_box("print(1)", "python", "[1] python", "In [1]", "PyoStatusOk", 60, box_out)
      h.assert_contains(h.lines_join(box_out.lines), "print(1)")
      markdown.clear_caches()
    end)

    it("renders README.md logo cleanly without raw HTML leakage", function()
      local readme = vim.fn.getcwd() .. "/README.md"
      local rc = h.md_ctx({ base_dir = vim.fn.getcwd(), width = 100 })
      markdown.render(vim.fn.readfile(readme), rc)
      local rj = h.lines_join(rc.lines)
      h.assert_false(rj:find("<p align", 1, true) ~= nil)
      h.assert_false(rj:find("<img", 1, true) ~= nil)
      h.assert_true(rj:find("pyo.png", 1, true) ~= nil or rj:find("%[image: pyo%.nvim") ~= nil)
    end)

    it("renders HTML tables, captions, entities, lists, and ignores style/script blocks cleanly", function()
      local html_doc = [[
        <style>.df th { text-align: right; }</style>
        <script>console.log("ignored")</script>
        <p>Summary &amp; stats:</p>
        <table>
          <caption>Experiment A (n=2)</caption>
          <thead><tr><th>k</th><th><b>k^2</b></th></tr></thead>
          <tbody>
            <tr><td>1</td><td>1</td></tr>
            <tr><td>2</td><td>4 &lt; 5</td></tr>
          </tbody>
        </table>
        <ul><li>Done &ndash; clean</li></ul>
      ]]
      local hctx = { lines = {}, hl_ops = {} }
      markdown.render_html(html_doc, 72, hctx)
      local joined = h.lines_join(hctx.lines)
      h.assert_false(joined:find("text-align", 1, true) ~= nil)
      h.assert_false(joined:find("console.log", 1, true) ~= nil)
      h.assert_contains(joined, "Summary & stats:")
      h.assert_contains(joined, "Experiment A (n=2)")
      h.assert_contains(joined, "┌")
      h.assert_contains(joined, "4 < 5")
      h.assert_contains(joined, "• Done – clean")
      for _, op in ipairs(hctx.hl_ops) do
        local ln = hctx.lines[op.line + 1]
        h.assert_true(ln ~= nil and op.col >= 0 and op.end_col <= #ln)
      end
    end)

    it("keeps markdown prose native, queues inline_math, preserves links/anchors, and computes responsive max_image_rows", function()
      local driver = require("pyo.driver")
      local mp_pending = {}
      markdown.render({
        "Plain paragraph with $5 and $10 currency only.",
        "",
        "See **$x$** in [Docs](#sec-id) and `code` <a id=\"anchor-x\"></a>.",
        "",
        "- Item $\\alpha_k$",
        "> Quote $\\beta$",
      }, h.md_ctx({
        width = 80,
        use_driver_inline_math = true,
        latex_inline_scale = 1.5,
        latex_inline_base_factor = 1.32,
        math_fg = "#ece1d7",
        link_fg = "#7f91b2",
        code_fg = "#e49b5d",
        quote_fg = "#85b695",
        pending_driver_blocks = mp_pending,
      }))

      h.assert_eq(#mp_pending, 3)
      h.assert_eq(mp_pending[1].kind, "inline_math")
      h.assert_eq(mp_pending[1].scale, 1.5)
      h.assert_eq(mp_pending[1].tex, "x")
      h.assert_eq(mp_pending[1].fg, "#ece1d7")
      h.assert_eq(mp_pending[2].kind, "inline_math")
      h.assert_eq(mp_pending[2].tex, "\\alpha_k")
      h.assert_eq(mp_pending[3].kind, "inline_math")
      h.assert_eq(mp_pending[3].tex, "\\beta")
      h.assert_eq(mp_pending[3].fg, "#85b695") -- blockquote uses quote_fg

      h.with_kitty_transport(function()
        h.patch(driver, "get_cached", function(_k)
          return { ok = true, png_b64 = h.DUMMY_PNG_1X1_B64, cols = 4, rows = 1, px_w = 40, px_h = 22 }
        end)
        local cctx = h.md_ctx({
          bufnr = vim.api.nvim_get_current_buf(),
          width = 80,
          cell_w = 10,
          cell_h = 22,
          use_driver_inline_math = true,
          latex_inline_scale = 1.5,
          pending_driver_blocks = {},
        })
        markdown.render({ '> Quoted $x$ with [Link](./a.md) <a id="q-anc"></a>' }, cctx)
        h.assert_eq(#cctx.pending_driver_blocks, 0)
        h.assert_eq(#cctx.lines, 1)
        h.assert_contains(cctx.lines[1], "Quoted ")
        h.assert_contains(cctx.lines[1], "with Link")
        h.assert_eq(cctx.link_spans[1][1].url, "./a.md")
        h.assert_eq(cctx.anchors["q-anc"], 1)
      end)
    end)

    it("parses multi-line single-dollar display math blocks without mistaking currency or wrapped prose, and strips limits", function()
      local uni = markdown.tex_to_unicode("\\int\\limits_{-\\infty}^\\infty f(x)\\,dx + \\sum\\nolimits_{i=1}^n i")
      h.assert_false(uni:find("limits", 1, true) ~= nil)
      h.assert_contains(uni, "∫")
      h.assert_contains(uni, "∑")

      local lines = {
        "$= \\int\\limits_{-\\infty}^\\infty",
        "\\frac{1}{\\sqrt{2\\pi}\\sigma_z}\\exp\\left[-\\frac{(x - z - \\mu_z)^2}{2\\sigma^2_z}\\right]",
        "\\frac{1}{\\sqrt{2\\pi}\\sigma_p}\\exp\\left[-\\frac{(x - \\mu_p)^2}{2\\sigma^2_p}\\right] \\, dx$",
        "",
        "$50 was spent",
        "and $30 on coffee.",
        "",
        "$x +",
        "y$ is the sum",
      }
      h.assert_eq(markdown.count_math_blocks(lines), 1)
      local cctx = h.md_ctx({
        width = 80,
        use_driver_math = true,
        use_driver_inline_math = true,
        pending_driver_blocks = {},
      })
      markdown.render(lines, cctx)
      h.assert_eq(#cctx.pending_driver_blocks, 2)
      h.assert_eq(cctx.pending_driver_blocks[1].kind, "math")
      h.assert_contains(cctx.pending_driver_blocks[1].tex, "\\int\\limits_{-\\infty}^\\infty")
      h.assert_eq(cctx.pending_driver_blocks[2].kind, "inline_math")
      h.assert_eq(cctx.pending_driver_blocks[2].tex, "x + y")
      local j = h.lines_join(cctx.lines)
      h.assert_contains(j, "$50 was spent")
      h.assert_contains(j, "is the sum")
    end)
  end)
end
