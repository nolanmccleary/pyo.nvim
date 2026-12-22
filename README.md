<p align="center">
  <img src="assets/pyo.png" alt="pyo.nvim" width="500" />
</p>


Pyo is a tool for `ipynb` files that lets you easily run code, display figures, and render LaTeX directly inside your Neovim session. By binding the Jupyter runtime to the session, Pyo also ensures that no waste is left over when the session is terminated. It also works great for `.md` files.


## Showcase

Here is an example:

<p align="center">
  <img src="assets/showcase_preview.png" alt="pyo.nvim rendered notebook preview" width="840" />
</p>


See a video example [here](https://www.youtube.com/watch?v=jmZM9oOxMDk)


## Features

- **Native `.ipynb` Editing & Ephemeral Session Execution**:
  - Edits `.ipynb` files directly with zero shadow files (including a virtual `.py` LSP bridge so `pyright`, `pylsp`, or `ruff` work seamlessly without shadow files on disk); only code cells are numbered (`1..N`).
  - Plaintext `.ipynb` highlighting combines native Python highlighting in code cells with portable, colorscheme-aware Markdown and LaTeX (`$...$`, `$$...$$`, `\begin{...}`) highlighting in markdown cells.
  - `:Jstart` spawns a hermetically sealed session-bound kernel manager (`python/pyo_server.py`) with a temporary ephemeral session virtualenv outside the repo (never touching project `.venv` folders), prepending `<repo_root>`, `<repo_root>/src`, and `<notebook_dir>` to `PYTHONPATH`.
  - Automatically installs `<repo_root>/pyoreqs.txt` (configurable via `requirements_file`, or `false` to disable) into the ephemeral session venv, supports live `:Jinstall <pkg>` and `:Jinstall -<file.txt>` installs into the session venv, and removes all temporary venvs on `:Jstop`, `VimLeavePre`, `SIGHUP`, or Neovim exit.
  - `:Jr <N>` analyzes preceding cells via Python AST and auto-executes unexecuted/edited prerequisites (`:Jr! <N>` and reverse ranges like `:Jr 3-1` skip prerequisite resolution).
- **VS Code-Style Live-Synced Preview (`:Jview` / `<Plug>(PyoToggleView)`)**:
  - Opens a window-scoped, read-only `nofile` preview buffer (`pyo://preview/...`) that updates in real time as you type in a side-by-side raw split and reflows automatically on `WinResized` / `VimResized`.
  - **Real-time Kitty graphics driver** (`python/pyo_driver.py`) renders transparent, theme-matched scaled `H1`–`H3` headings (bundled **Computer Modern** by default), numbered display LaTeX (`[1]`, `[2]`, … including matrices and aligned environments), and local/cell-output `.png`/`.jpg`/`.webp`/`.gif` images (`input()`/`getpass()` prompts work interactively inside Neovim).
  - Degrades cleanly to styled Unicode headings, tables, code boxes, and math text in non-Kitty terminals or headless sessions.
- **Hot Links & `<C-o>` Navigation**:
  - `<CR>`, `gx`, `gf`, and `<LeftMouse>` follow relative `.ipynb` / `.md` links (plus `#anchor` fragments and `<a id="...">` HTML anchors) straight into their rendered preview, open external URLs via `vim.ui.open`, and restore graphics cleanly when navigating back with `<C-o>` / `<C-i>`.
- **Font Picker & Per-Block LaTeX Scaling**:
  - `:Jf` opens a Telescope picker (or built-in floating fuzzy picker) across bundled + OS system fonts.
  - `:Jsl <size>` sets session-wide LaTeX scale; `:Jsl <index> <size>` scales individual numbered equations.

## Dependencies

| Category | Dependency | Version | Required? | Purpose & Graceful Fallback |
|---|---|---|---|---|
| **Editor** | **Neovim** | `>= 0.10.0` (tested `0.11.5`) | **Required** | `vim.uv`, `vim.system`, `vim.base64`, `vim.json`, `vim.ui.open`, `vim.lsp.get_clients`, `nvim_get_hl`, Treesitter string parser |
| **Runtime** | **Python** | `>= 3.10` | **Required** | Runs `pyo_server.py` (Jupyter server) and `pyo_driver.py` (typography & math driver) |
| **Jupyter Execution** | `jupyter_client`, `ipykernel` | `>= 8.0`, `>= 6.20` | **Required for `:Jstart`/`:Jr`/`:Ja`** | Per-notebook Jupyter kernels over ZMQ (not needed if using `.md` preview only) |
| **Widgets** | `ipywidgets` | `>= 8.0` | Optional | Interactive sliders/checkboxes/dropdowns inside rendered notebooks |
| **Typography & Math** | `Pillow`, `matplotlib` | `>= 10.1`, `>= 3.7` | Optional (Recommended) | Scaled headings, bundled Computer Modern / STIX / DejaVu fonts, LaTeX math (with `numpy`), non-PNG images; degrades to styled text |
| **Terminal Graphics** | **Kitty** (`>= 0.28`), **Ghostty**, or **WezTerm** | Kitty Graphics + Unicode Placeholders (`U+10EEEE`) | Optional (Recommended) | Inline figures, headings, and LaTeX math; other terminals show styled text stubs |
| **Multiplexer** | `tmux` | `>= 3.3a` (`allow-passthrough on`) | Optional | Inline graphics inside `tmux` |
| **Fast Venvs** | `uv` | any recent | Optional | Fast `:Jinstall` and ephemeral `pyoreqs.txt` installs; falls back to `python -m venv` + `pip` (requires `python3-venv` on Debian/Ubuntu) |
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

`:Jinstall` automatically creates `stdpath("data")/pyo-venv` (via `uv` if installed, or `python3 -m venv` + `pip` — on Debian/Ubuntu without `uv`, install `python3-venv`) and installs [`python/requirements.txt`](python/requirements.txt):

```txt
jupyter_client>=8.0
ipykernel>=6.20
ipywidgets>=8.0
matplotlib>=3.7
Pillow>=10.1
```

Run `:Jinstall!` to delete and recreate the virtualenv cleanly. If you already manage your own environment, point `opts.python_path` to it (or activate `$VIRTUAL_ENV` / `$CONDA_PREFIX`).

## Commands

| Command | Action |
|---|---|
| `:Jstart` | Start the session-bound Jupyter server for this Neovim session |
| `:Jstop` | Stop the Jupyter server, all active kernels, and remove ephemeral session venvs (preserves cached venvs when `cache = true`) |
| `:Jclear` | Stop server and wipe the persistent cached venv entry for the current root (`cache = true` only) |
| `:Jinterrupt` | Interrupt the running Jupyter kernel for the current `.ipynb` file |
| `:Jrestart` | Restart the Jupyter kernel for the current `.ipynb` (preserves session venv) |
| `:Jr [-auto] <N>` | Run code cell `N` (auto-runs prerequisites; `-auto` auto-installs missing modules on `ModuleNotFoundError`) |
| `:Jr! [-auto] <N>` | Run code cell `N` directly without prerequisite resolution |
| `:Jr [-auto] <A>-<B>` | Run code cells `A..B` (supports reverse order like `:Jr 3-1`; errors if out of range) |
| `:Ja [-auto]` | Run all code cells (`-auto` installs missing modules on the fly and retries) |
| `:Jview` | Toggle current window between editable source and dedicated live-synced preview buffer |
| `:Jsl [size]` | Show or set session-wide LaTeX render scale (default bounds `0.5`–`3.0`) |
| `:Jsl <index> <size>` | Override LaTeX scale for numbered LaTeX block `<index>` in the current file |
| `:Jsi [size]` | Show or set session-wide inline `$...$` LaTeX render scale (default bounds `0.5`–`3.0`) |
| `:Jf [name\|reset]` | Open Telescope / fuzzy font picker, select by family name, or `reset` to default |
| `:Jinstall[!] [--sync]` | Bootstrap or recreate `pyo.nvim`'s own plugin runtime in `stdpath("data")/pyo-venv` (`--sync` blocks until finished) |
| `:Jinstall <pkg> [...]` | Install pip packages into the active hermetic ephemeral session venv |
| `:Jinstall -<file.txt>` | Run `pip install -r <file.txt>` into the active hermetic ephemeral session venv (also accepts `-r <file.txt>`) |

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
  auto_start = "manual",        -- "manual" | "on_open" | "on_command"
  requirements_file = "pyoreqs.txt", -- repo-root file auto-installed in session venv (false to disable)
  cache = false,                -- persist per-repo session venvs across sessions
  cache_dir = nil,              -- optional cache root (defaults to stdpath("cache")/pyo)
  dirty_on_execute = false,     -- mark .ipynb buffer modified on cell execution
  cell_width = nil,             -- legacy alias for max_width
  max_width = nil,              -- nil = fill full window width
  max_image_rows = 22,          -- max terminal rows per rendered image
  graphics = "auto",            -- "auto" | "kitty" | "off"
  force_direct = false,         -- force chunked direct base64 (t=d) graphics even off SSH
  tmux_auto_passthrough = true, -- automatically run `tmux set -p allow-passthrough on`
  lsp = {
    enabled = true,             -- virtual .py LSP bridge for .ipynb buffers
    clients = nil,              -- optional list of client names to force-bridge
    ignore_clients = nil,       -- optional list of client names to never bridge/detach
  },
  latex = {
    default_scale = 1.0,
    inline_default_scale = 1.0, -- session multiplier for inline $...$ LaTeX (:Jsi)
    min_scale = 0.5,
    max_scale = 3.0,
    base_factor = 1.46,
    inline_base_factor = 1.32,  -- baseline inline $...$ scale relative to cell height
    mathtext_fontset = "cm",    -- "cm" | "stix" | "stixsans" | "dejavusans" | "dejavuserif"
  },
  driver = {
    enabled = true,
    headings = "auto",          -- "auto" | "graphics" | "text"
    math = true,
    inline_math = true,         -- render inline $...$ as 1-row transparent Kitty PNGs + Unicode fallback
    disk_cache = true,          -- cache rendered headings/math on disk across sessions
    font_family = "Computer Modern",
    font = nil,                 -- optional path to regular TTF/OTF/TTC
    font_bold = nil,            -- optional path to bold TTF/OTF/TTC
  },
  keymaps = {
    toggle_view = false,        -- e.g. "<leader>mr"
  },
})
```

### Buffer Modified State on Execution (`dirty_on_execute`)

- **`dirty_on_execute = false` (default)**: Keeps the `.ipynb` buffer clean on run-only execution when you have not edited any cell text, so `:q` exits without prompting (and `:x`/`ZZ` only write when you actually edited text). Explicit `:w` still writes the latest in-memory `outputs` and `execution_count` to the `.ipynb` file on disk.
- **`dirty_on_execute = true`**: Mirrors VS Code Jupyter behavior—running `:Jr` or `:Ja` marks the underlying `.ipynb` buffer as `modified` whenever cell `outputs` or `execution_count` update, so exiting prompts you to save (`:w`) or discard (`:q!`) the newly generated outputs.

## Environment Interfaces & Integration

`pyo.nvim` intentionally avoids bundling duplicate language servers, grammars, or LaTeX toolchains. Instead, it relies on standard Neovim and OS interfaces with explicit expectations:

### 1. Python Syntax & Treesitter Highlighting
- **Editable `.ipynb` buffers**: `pyo.nvim` sets `vim.bo[bufnr].filetype = "python"` on plaintext notebook buffers so Neovim's built-in Python syntax (`syntax/python.vim`) or your own `nvim-treesitter` `FileType python` autocmds highlight code cells automatically.
- **Rendered previews (`pyo://preview/...`)**: fenced code blocks (`` ```python ``, `` ```bash ``, etc.) query Neovim's `vim.treesitter.get_string_parser(src, lang)` and `vim.treesitter.query.get(lang, "highlights")` when that parser is installed, falling back to plain monospace styling otherwise. Install parsers via your own `nvim-treesitter` config or Neovim parser manager.

### 2. Markdown & LaTeX Highlighting (Self-Contained)
- Plaintext `.ipynb` markdown cells and embedded LaTeX (`$...$`, `$$...$$`, `\begin{...}`) are highlighted directly by `pyo.nvim` extmarks (`priorities 150–205`, overriding Treesitter's `100` and semantic tokens' `125` inside markdown cells).
- **No LaTeX LSP (`texlab`, `ltex`) or `vimtex` is required or assumed.** All `Pyo*` highlight groups use `default = true` linked to standard Neovim groups (`Normal`, `Comment`, `Title`, `Special`, `Delimiter`, `Keyword`, `Operator`, etc.), so any colorscheme works cleanly and can override any `Pyo*` group.

### 3. Python LSP Bridge Interface
- `pyo.nvim` does **not** install, spawn, or hardcode any Python LSP server name.
- For each open `.ipynb`, `pyo.nvim` maintains an unlisted in-memory buffer (`buftype = ""`, `buflisted = false`, virtual `.py` path next to the notebook, **never written to disk**) and sets `vim.bo[vbuf].filetype = "python"`.
- **Expected user Neovim config (`init.lua` / `lsp/`)**: configure and enable your Python LSP(s) (e.g. `pyright`, `basedpyright`, `pylsp`, `ruff`, `jedi_language_server`) using Neovim `0.11+`'s native `vim.lsp.config` / `vim.lsp.enable` (or `nvim-lspconfig` on Neovim `0.10`) so they attach on `FileType python` for buffers with `buftype == ""` without requiring the virtual `.py` file to exist on disk. Example (`~/.config/nvim/init.lua`, Neovim `0.11+`):

```lua
vim.lsp.config("pyright", {
  cmd = { "pyright-langserver", "--stdio" },
  filetypes = { "python" },
  root_markers = { "pyproject.toml", "setup.py", "requirements.txt", ".git" },
})
vim.lsp.enable("pyright")
```

- **How clients are filtered & ranked**:
  - Only LSP clients whose `config.filetypes` is Python-scoped (contains `"python"` and only Python-family filetypes such as `python`, `pyi`, `cython`, `jupyter`, `sage`) are bridged through the virtual `.py` buffer as `pyo_lsp` and detached from the raw `.ipynb` buffer.
  - Multi-language LSPs (e.g. spellcheckers, AI assistants, or servers listing `"markdown"`, `"text"`, `"*"`, or omitting `filetypes`) stay directly attached to `.ipynb` and are detached from the hidden virtual `.py` buffer.
  - When multiple Python servers attach (for example a typechecker + a linter), requests route by advertised `server_capabilities` rather than hardcoded client names (code actions match any supporting client; semantic queries prefer servers advertising more navigation/completion capabilities).
  - Override defaults per client name with `opts.lsp.clients = { ... }` (force-bridge) or `opts.lsp.ignore_clients = { ... }` (never bridge/detach).

### 4. Hermetic Session Virtualenvs, `auto_start` & Python Runtime
- **Server & driver Python resolution order**: `opts.python_path` -> `stdpath("data")/pyo-venv` -> `$VIRTUAL_ENV` -> `$CONDA_PREFIX` -> `python3` -> `python` on `$PATH`.
- **Hermetic notebook kernels (zero folder `.venv` coupling)**: `pyo.nvim` never executes or modifies project `.venv`/`venv` folders or global Jupyter kernelspecs. Instead, `:Jstart` manages isolated session virtualenvs (seeded with `ipykernel`) under the system temp directory (wiped on `:Jstop`/exit) or under `stdpath("cache")/pyo/` (`venv_cache.json` + `venvs/`) when `cache = true`. Use `:Jclear` to stop the server and clear the cached venv for the current repo root.
- **Runtime `-auto` install (`:Ja -auto` / `:Jr -auto`)**: catches `ModuleNotFoundError` at runtime, maps common import names to PyPI distributions (e.g. `PIL` -> `Pillow`, `sklearn` -> `scikit-learn`), installs the package into the active session venv, invalidates import caches, and retries the cell.
- **Repo dependencies (`requirements_file`)**: by default, `pyo.nvim` checks for `<repo_root>/pyoreqs.txt` (does **not** install `requirements.txt` automatically unless you set `requirements_file = "requirements.txt"` in `setup()`).
- **Live session package installs**: `:Jinstall <pkg>` and `:Jinstall -<file.txt>` install directly into the active ephemeral session venv and invalidate Python's import caches in live kernels immediately. Bare `:Jinstall[!]` bootstraps/recreates `stdpath("data")/pyo-venv`.
- **Server lifecycle (`auto_start`)**: `"manual"` (default; require `:Jstart`), `"on_open"` (auto-start on opening the first `.ipynb`), or `"on_command"` (auto-start on `:Jr`, `:Ja`, or `:Jinstall <pkg>`).

### 5. Terminal, `tmux`, SSH & OS Helpers
- **Terminal graphics (`graphics = "auto"`)**: checks `KITTY_WINDOW_ID`, `KITTY_PID`, `GHOSTTY_RESOURCES_DIR`, `WEZTERM_PANE`, `TERM`, and `TERM_PROGRAM`, writing Kitty graphics escape sequences to `/dev/tty` (with `TIOCGWINSZ` pixel geometry probing).
- **`tmux`**: checks `$TMUX` / `$TMUX_PANE` and outer terminal env via `tmux show-environment`. Either allow pane auto-passthrough (`tmux_auto_passthrough = true`) or add `set -gq allow-passthrough on` to `~/.tmux.conf`.
- **SSH**: checks `SSH_CONNECTION`, `SSH_TTY`, or `SSH_CLIENT` to switch from `vim.uv.os_tmpdir()` temp files (`t=f`) to chunked base64 streaming (`t=d`).
- **OS & UI helpers**: opens external URLs via `vim.ui.open`; uses `fc-list` on Linux/BSD if installed for `:Jf`; uses `nvim-telescope/telescope.nvim` if installed or falls back to a built-in floating fuzzy picker.

## Terminal, SSH, `tmux` & Diagnostics

- **Local vs. SSH**: Uses `vim.uv.os_tmpdir()` temp PNGs locally (`t=f`), and automatically switches to chunked base64 streaming (`t=d`, `<=4096B` chunks) when `SSH_CONNECTION`, `SSH_TTY`, or `SSH_CLIENT` is set.
- **`tmux`**: Probes outer terminal capabilities (`KITTY_*`, `GHOSTTY_*`, `WEZTERM_*`, `#{client_termname}`) and enables `allow-passthrough on` on the active pane when `tmux_auto_passthrough = true` (or configure `set -gq allow-passthrough on` in `~/.tmux.conf` and set `tmux_auto_passthrough = false`).
- **Health check**: Run `:checkhealth pyo` (or `:help pyo`) to diagnose Python packages, fonts, cell geometry, and terminal graphics support.

## Known Limitations

- **Python-first by design**: Notebook execution targets `ipykernel`, with Python AST dependency resolution, hermetic Python session venvs, and a virtual `.py` LSP bridge. Non-Python Jupyter kernelspecs (e.g. Julia, R) are out of scope.
- **Terminal-native outputs only**: Cell execution renders text streams, ANSI errors, `ipywidgets` controls, `text/html` tables & markup, `image/png`, `image/jpeg`, `image/webp`, and `image/gif` outputs. Interactive JavaScript/WebGL widgets (Plotly, Bokeh, Altair) require a webview and fall back to `text/html` or `text/plain`.
- **Remote execution model**: Running Neovim directly over SSH works end-to-end with chunked Kitty graphics (`t=d`), whereas attaching local Neovim to a remote or external Jupyter server URL is not yet supported.
- **macOS & Linux** are officially supported; Windows support is experimental (POSIX process groups, `fcntl` cache-map file locking / `0o700` directory permissions, and `/dev/tty` Kitty graphics passthrough are skipped on Windows, while notebook editing, kernel execution, and styled text preview still function).
- **Same preview in multiple splits**: Viewing the *exact same* preview buffer simultaneously in two windows of different widths renders at the narrowest visible window width to avoid reflow oscillation.
