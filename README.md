<p align="center">
  <img src="assets/pyo.png" alt="pyo.nvim" width="500" />
</p>


Pyo is a tool for `ipynb` files that lets you easily run code, display figures, and render LaTeX directly inside your Neovim session. By binding the Jupyter runtime to the session, Pyo also ensures that no waste is left over when the session is terminated. It also works great for `.md` files.


## Showcase

Here is an example:

<p align="center">
  <img src="assets/showcase_preview.png" alt="pyo.nvim rendered notebook preview" width="840" />
</p>


## Features

- **Native `.ipynb` Editing & Ephemeral Session Execution**:
  - Edits `.ipynb` files directly with zero shadow files (including a virtual `.py` LSP bridge so `pyright`, `pylsp`, or `ruff` work seamlessly without shadow files on disk); only code cells are numbered (`1..N`).
  - Plaintext `.ipynb` highlighting combines native Python highlighting in code cells with portable, colorscheme-aware Markdown and LaTeX (`$...$`, `$$...$$`, `\begin{...}`) highlighting in markdown cells.
  - `:Jstart` spawns a session-bound kernel manager (`python/pyo_server.py`) that prepends `<repo_root>`, `<repo_root>/src`, and `<notebook_dir>` to `PYTHONPATH`.
  - If `<repo_root>/requirements.txt` exists, creates a strictly ephemeral temporary virtualenv outside the repo for the session and removes it on `:Jstop`, `VimLeavePre`, `SIGHUP`, or Neovim exit.
  - `:Jr <N>` analyzes preceding cells via Python AST and auto-executes unexecuted/edited prerequisites (`:Jr! <N>` and reverse ranges like `:Jr 3-1` skip prerequisite resolution).
- **VS Code-Style Live-Synced Preview (`:Jview` / `<Plug>(PyoToggleView)`)**:
  - Opens a window-scoped, read-only `nofile` preview buffer (`pyo://preview/...`) that updates in real time as you type in a side-by-side raw split and reflows automatically on `WinResized` / `VimResized`.
  - Real-time Kitty graphics driver (`python/pyo_driver.py`) renders transparent, theme-matched scaled `H1`–`H3` headings (bundled **Computer Modern** by default), numbered display LaTeX (`[1]`, `[2]`, … including matrices and aligned environments), and local `.png`/`.jpg`/`.webp`/`.gif` images.
  - Degrades cleanly to styled Unicode headings, tables, code boxes, and math text in non-Kitty terminals or headless sessions.
- **Hot Links & `<C-o>` Navigation**:
  - `<CR>`, `gx`, `gf`, and `<LeftMouse>` follow relative `.ipynb` / `.md` links (plus `#anchor` fragments and `<a id="...">` HTML anchors) straight into their rendered preview, open external URLs via `vim.ui.open`, and restore graphics cleanly when navigating back with `<C-o>` / `<C-i>`.
- **Font Picker & Per-Block LaTeX Scaling**:
  - `:Jf` opens a Telescope picker (or built-in floating fuzzy picker) across bundled + OS system fonts.
  - `:Jsl <size>` sets session-wide LaTeX scale; `:Jsl <index> <size>` scales individual numbered equations.

## Dependencies

| Category | Dependency | Version | Required? | Purpose & Graceful Fallback |
|---|---|---|---|---|
| **Editor** | **Neovim** | `>= 0.10.0` (tested `0.11.5`) | **Required** | `vim.uv`, `vim.base64`, `vim.json`, `vim.ui.open`, `nvim_get_hl`, Treesitter string parser |
| **Runtime** | **Python** | `>= 3.10` | **Required** | Runs `pyo_server.py` (Jupyter server) and `pyo_driver.py` (typography & math driver) |
| **Jupyter Execution** | `jupyter_client`, `ipykernel` | `>= 8.0`, `>= 6.20` | **Required for `:Jstart`/`:Jr`/`:Ja`** | Per-notebook Jupyter kernels over ZMQ (not needed if using `.md` preview only) |
| **Widgets** | `ipywidgets` | `>= 8.0` | Optional | Interactive sliders/checkboxes/dropdowns inside rendered notebooks |
| **Typography & Math** | `Pillow`, `matplotlib` | `>= 10.0`, `>= 3.7` | Optional (Recommended) | Scaled headings, bundled Computer Modern / STIX / DejaVu fonts, LaTeX math, non-PNG images; degrades to styled text |
| **Terminal Graphics** | **Kitty** (`>= 0.28`), **Ghostty**, or **WezTerm** | Kitty Graphics + Unicode Placeholders (`U+10EEEE`) | Optional (Recommended) | Inline figures, headings, and LaTeX math; other terminals show styled text stubs |
| **Multiplexer** | `tmux` | `>= 3.3a` (`allow-passthrough on`) | Optional | Inline graphics inside `tmux` |
| **Fast Venvs** | `uv` | any recent | Optional | Fast `:Jinstall` and ephemeral `requirements.txt` installs; falls back to `python -m venv` + `pip` |
| **Font Picker UI** | `nvim-telescope/telescope.nvim` + `plenary.nvim` | any recent | Optional | Telescope `:Jf` picker with preview; falls back to built-in floating fuzzy picker |
| **Syntax Highlighting** | `nvim-treesitter` (`python` parser, etc.) | any recent | Optional | Code-box syntax highlighting in rendered previews |
| **Linux Fonts** | `fontconfig` (`fc-list`) | any | Optional (Linux/BSD) | Fast system font discovery for `:Jf` (falls back to directory scan) |

## Installation

### `lazy.nvim`

```lua
{
  "nolanmccleary/pyo.nvim",
  lazy = false,
  build = ":Jinstall",
  opts = {
    keymaps = {
      toggle_view = "<leader>mr", -- optional convenience mapping
    },
  },
}
```

### `vim.pack` (Neovim 0.12+)

```lua
vim.pack.add({ "https://github.com/nolanmccleary/pyo.nvim" })
require("pyo").setup({ keymaps = { toggle_view = "<leader>mr" } })
```

### `mini.deps`

```lua
MiniDeps.add({ source = "nolanmccleary/pyo.nvim" })
require("pyo").setup()
```

### `packer.nvim` / `vim-plug`

```lua
-- packer.nvim
use({ "nolanmccleary/pyo.nvim", run = ":Jinstall", config = function() require("pyo").setup() end })

-- vim-plug
Plug "nolanmccleary/pyo.nvim", { ["do"] = ":Jinstall" }
```

### Bootstrapping Python Dependencies

`:Jinstall` automatically creates `stdpath("data")/pyo-venv` (via `uv` if installed, or `python3 -m venv` + `pip`) and installs [`python/requirements.txt`](python/requirements.txt):

```txt
jupyter_client>=8.0
ipykernel>=6.20
ipywidgets>=8.0
matplotlib>=3.7
Pillow>=10.0
```

Run `:Jinstall!` to delete and recreate the virtualenv cleanly. If you already manage your own environment, point `opts.python_path` to it (or activate `$VIRTUAL_ENV` / `$CONDA_PREFIX`).

## Commands

| Command | Action |
|---|---|
| `:Jstart` | Start the session-bound Jupyter server for this Neovim session |
| `:Jstop` | Stop the Jupyter server, all active kernels, and remove ephemeral session venvs |
| `:Jinterrupt` | Interrupt the running Jupyter kernel for the current `.ipynb` file |
| `:Jrestart` | Restart the Jupyter kernel for the current `.ipynb` (preserves session venv) |
| `:Jr <N>` | Run code cell `N` in the current `.ipynb` (auto-runs unexecuted/edited prerequisites) |
| `:Jr! <N>` | Run code cell `N` directly without prerequisite resolution |
| `:Jr <A>-<B>` | Run code cells `A..B` (supports reverse order like `:Jr 3-1`; errors if out of range) |
| `:Ja` | Run all code cells in the current `.ipynb` file |
| `:Jview` | Toggle current window between editable source and dedicated live-synced preview buffer |
| `:Jsl <size>` | Set session-wide LaTeX render scale (default bounds `0.5`–`3.0`) |
| `:Jsl <index> <size>` | Override LaTeX scale for numbered LaTeX block `<index>` in the current file |
| `:Jf [name\|reset]` | Open Telescope / fuzzy font picker, select by family name, or `reset` to default |
| `:Jinstall[!]` | Install (or `!` recreate) Python dependencies into `stdpath("data")/pyo-venv` |

## Preview Keymaps & Hot Links

Official `pyo.nvim` exposes a buffer-local `<Plug>(PyoToggleView)` mapping and binds no `<leader>` keys or lowercase command abbreviations unless configured.

Inside view-only rendered preview buffers (`pyo://preview/...`):

| Key | Action |
|---|---|
| `<CR>` | Toggle widget on a widget line; otherwise follow link on current line / under cursor |
| `gx` / `gf` | Follow link on current line / under cursor |
| `<LeftMouse>` | Click widget control or click directly on a rendered link |
| `<C-o>` / `<C-i>` | Navigate Neovim jumplist back/forward (automatically restores Kitty graphics) |
| `h` / `l` / `<Left>` / `<Right>` / `-` / `+` / `H` / `L` / `<Space>` | Adjust slider/checkbox/dropdown widgets when on a widget line; normal motion elsewhere |

## Configuration

All options with defaults:

```lua
require("pyo").setup({
  python_path = nil,            -- explicit Python executable override
  uv_path = nil,                -- explicit uv binary override
  cell_width = nil,             -- legacy alias for max_width
  max_width = nil,              -- nil = fill full window width
  max_image_rows = 22,          -- max terminal rows per rendered image
  graphics = "auto",            -- "auto" | "kitty" | "off"
  tmux_auto_passthrough = true, -- automatically run `tmux set -p allow-passthrough on`
  lsp = {
    enabled = true,             -- virtual .py LSP bridge for .ipynb buffers
  },
  latex = {
    default_scale = 1.0,
    min_scale = 0.5,
    max_scale = 3.0,
    base_factor = 1.46,
    mathtext_fontset = "cm",    -- "cm" | "stix" | "stixsans" | "dejavusans" | "dejavuserif"
  },
  driver = {
    enabled = true,
    headings = "auto",          -- "auto" | "graphics" | "text"
    math = true,
    inline_math = true,         -- render inline $...$ as 1-row transparent Kitty PNGs + Unicode fallback
    font_family = "Computer Modern",
    font = nil,                 -- optional path to regular TTF/OTF/TTC
    font_bold = nil,            -- optional path to bold TTF/OTF/TTC
  },
  keymaps = {
    toggle_view = false,        -- e.g. "<leader>mr"
  },
})
```

## Terminal, SSH, `tmux` & Diagnostics

- **Local vs. SSH**: Uses `vim.uv.os_tmpdir()` temp PNGs locally (`t=f`), and automatically switches to chunked base64 streaming (`t=d`, `<=4096B` chunks) when `SSH_CONNECTION`, `SSH_TTY`, or `SSH_CLIENT` is set.
- **`tmux`**: Probes outer terminal capabilities (`KITTY_*`, `GHOSTTY_*`, `WEZTERM_*`, `#{client_termname}`) and enables `allow-passthrough on` on the active pane when `tmux_auto_passthrough = true` (or configure `set -gq allow-passthrough on` in `~/.tmux.conf` and set `tmux_auto_passthrough = false`).
- **Health check**: Run `:checkhealth pyo` (or `:help pyo`) to diagnose Python packages, fonts, cell geometry, and terminal graphics support.

## Known Limitations

- **macOS & Linux** are officially supported; Windows support is experimental (POSIX process groups and `/dev/tty` Kitty graphics passthrough are skipped on Windows, while notebook editing, kernel execution, and styled text preview still function).
- **Same preview in multiple splits**: Viewing the *exact same* preview buffer simultaneously in two windows of different widths renders at the narrowest visible window width to avoid reflow oscillation.
