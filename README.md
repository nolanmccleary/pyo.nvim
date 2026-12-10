# pyo.nvim

Native `.ipynb` notebook editing, session-bound Jupyter kernel execution, and a unified VS Code-style view-only rendered mode for both `.ipynb` notebooks and `.md`/`.markdown` files — with side-by-side live-synced preview, responsive resize/zoom reflow, portable Kitty graphics, theme-matched scaled headings & LaTeX math, and interactive `ipywidgets`.

## Commands

| Command | Action |
|---|---|
| `:Jstart` | Start the session-bound Jupyter server for this Neovim instance |
| `:Jstop` | Stop the session-bound Jupyter server, all kernels, and delete ephemeral session venvs |
| `:Jr <N>` | Run code cell `N` in the current `.ipynb` file (auto-running unexecuted/edited prerequisite cells) |
| `:Jr! <N>` | Run code cell `N` directly without prerequisite dependency resolution |
| `:Jr <A>-<B>` | Run code cells `A` through `B` (supports reverse order like `:Jr 3-1`; fails if any cell is out of range) |
| `:Ja` | Run all code cells in the current `.ipynb` file |
| `:Jview` | Toggle the current window between editable source and its dedicated live-synced preview buffer |
| `:Jsl <size>` | Set session-wide default LaTeX render scale (`0.5`–`3.0` default, configurable) |
| `:Jsl <index> <size>` | Override LaTeX scale for numbered LaTeX block `<index>` in the current file |
| `:Jf [name]` | Open Telescope / fuzzy font picker to switch renderer font (or pass family name / `reset`) |

## Side-by-Side Live Preview

`:Jview` (and `<Plug>(PyoToggleView)`) is window-scoped and backed by a separate read-only `nofile` preview buffer (`pyo://preview/...`):

- **Single window**: `:Jview` switches the window to the rendered preview and back cleanly.
- **Split screen**: Run `:vsplit` on a `.md` or `.ipynb` file and call `:Jview` in the second split. As you type in the left raw buffer, `pyo.nvim` automatically re-renders the right preview window in real time — including Kitty figures, LaTeX math, and scaled headings — without ever mutating the raw buffer or disk file.

## Configuration & Personal Keymaps

`pyo.nvim` provides a buffer-local `<Plug>(PyoToggleView)` mapping on `.ipynb`, `.md`, and `.markdown` buffers (and their preview buffers) and does not bind any `<leader>` keymaps or lowercase command abbreviations by default.

Example `lazy.nvim` spec:

```lua
{
  "your-user/pyo.nvim",
  lazy = false,
  opts = {
    graphics = "auto", -- "auto" | "kitty" | "off"
    latex = {
      default_scale = 1.0,
      min_scale = 0.5,
      max_scale = 3.0,
      base_factor = 1.46,
      mathtext_fontset = "cm", -- "cm" | "stix" | "stixsans" | "dejavusans" | "dejavuserif"
    },
    driver = {
      enabled = true,
      headings = "auto", -- "auto" | "graphics" | "text"
      math = true,
      font_family = "Computer Modern",
      font = nil,        -- optional path to regular TTF/OTF font
      font_bold = nil,   -- optional path to bold TTF/OTF font
    },
    keymaps = {
      toggle_view = "<leader>mr",
    },
  },
  config = function(_, opts)
    require("pyo").setup(opts)
    for lhs, rhs in pairs({
      jstart  = "Jstart",
      jstop   = "Jstop",
      jr      = "Jr",
      ["jr!"] = "Jr!",
      ja      = "Ja",
      jview   = "Jview",
      jsl     = "Jsl",
      jf      = "Jf",
    }) do
      vim.cmd(string.format(
        "cnoreabbrev <expr> %s (getcmdtype() == ':' && getcmdline() ==# '%s') ? '%s' : '%s'",
        lhs, lhs, rhs, lhs
      ))
    end
  end,
}
```

## Features

- **Unified VS Code-style Markdown + Notebook Rendering**:
  - Dynamically wraps paragraphs, headings, lists, blockquotes, tables, and boxed code blocks to the current window width and automatically reflows on `WinResized` / `VimResized` (e.g. zooming in/out).
  - Terminal-agnostic persistent render driver (`python/pyo_driver.py`) renders theme-matched, transparent-background scaled `H1`–`H3` headings (defaulting to bundled **Computer Modern** `cmb10` with per-glyph Unicode fallback, overridable via `opts.driver.font*`) and numbered `$$...$$` / standalone `$ ... $` LaTeX math blocks (`[1]`, `[2]`, … via lazy `matplotlib.mathtext` Computer Modern, respecting internal LaTeX size commands like `\small`/`\Large`/`\huge` relative to `:Jsl`), using real terminal cell pixel dimensions (`TIOCGWINSZ` / tmux) and degrading seamlessly to crisp styled text on non-graphics terminals.
  - Strips raw markdown delimiters (`**bold**`, `*italic*`, `` `code` ``, `~~strike~~`, `[label](url)`), renders Unicode box tables with alignment, renders local `.png` images inline in `.md` files via Kitty Unicode placeholders, and opens links under cursor with `<CR>`.
- **Portable Graphics Transport**:
  - Uses `vim.uv.os_tmpdir()` for session-scoped temp PNGs locally (`t=f`), and automatically switches to chunked direct base64 streaming (`t=d`) with zero temp files over `SSH_CONNECTION` / `SSH_TTY` / `SSH_CLIENT`.
  - Verifies outer terminal capability inside `tmux` (`KITTY_*`, `GHOSTTY_*`, `WEZTERM_*`, `#{client_termname}`) instead of assuming passthrough everywhere.
- **Code cells only**: Only `.ipynb` code cells are numbered (`1..N`); markdown and raw cells are unnumbered.
- **Automatic repo imports (`PYTHONPATH`)**: Launching a kernel prepends `<repo_root>`, `<repo_root>/src`, and `<notebook_dir>` to `PYTHONPATH`.
- **Strictly ephemeral `requirements.txt` venvs**: If `<repo_root>/requirements.txt` exists, `pyo` builds an isolated temporary venv outside the repo for this session and deletes it on `:Jstop`, `VimLeavePre`, `SIGHUP`, or parent exit.
- **AST cell dependency resolution**: `:Jr <N>` analyzes earlier cells via Python's `ast` module and executes only unexecuted/modified prerequisites in order (`:Jr! <N>` and reverse ranges skip dep resolution).
- **tmux + Kitty inline figures**: `pyo.nvim` enables `allow-passthrough` on the active tmux pane automatically when possible; you can also add `set -gq allow-passthrough on` to `~/.tmux.conf`.
