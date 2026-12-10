# pyo.nvim

Native `.ipynb` notebook editing, session-bound Jupyter kernel execution, and a view-only rendered mode (with Kitty inline figures and interactive `ipywidgets`) directly inside Neovim — without shadow files or touching `.ipynb` files on disk unless you `:w`.

## Commands

| Command | Action |
|---|---|
| `:Jstart` | Start the session-bound Jupyter server for this Neovim instance |
| `:Jstop` | Stop the session-bound Jupyter server, all kernels, and delete ephemeral session venvs |
| `:Jr <N>` | Run code cell `N` in the current `.ipynb` file (auto-running unexecuted/edited prerequisite cells) |
| `:Jr! <N>` | Run code cell `N` directly without prerequisite dependency resolution |
| `:Jr <A>-<B>` | Run code cells `A` through `B` (supports reverse order like `:Jr 3-1`; fails if any cell is out of range) |
| `:Ja` | Run all code cells in the current `.ipynb` file |
| `:Jview` | Toggle between editable plaintext view and view-only rendered view |

## Keymaps & Personal Config Example

`pyo.nvim` provides a buffer-local `<Plug>(PyoToggleView)` mapping on `.ipynb` buffers and does not bind any `<leader>` keymaps or lowercase command abbreviations by default.

Example `lazy.nvim` spec with a custom toggle keymap and lowercase command abbreviations:

```lua
{
  "your-user/pyo.nvim",
  lazy = false,
  opts = {
    keymaps = {
      toggle_view = "<leader>jv",
    },
  },
  config = function(_, opts)
    require("pyo").setup(opts)
    for lhs, rhs in pairs({
      jstart = "Jstart",
      jstop  = "Jstop",
      jr     = "Jr",
      ["jr!"] = "Jr!",
      ja     = "Ja",
    }) do
      vim.cmd(string.format(
        "cnoreabbrev <expr> %s (getcmdtype() == ':' && getcmdline() ==# '%s') ? '%s' : '%s'",
        lhs, lhs, rhs, lhs
      ))
    end
  end,
}
```

## Notes

- **Code cells only**: Only code cells are numbered (`1..N`); markdown and raw cells are unnumbered.
- **Automatic repo imports (`PYTHONPATH`)**: Launching a kernel automatically prepends the repo root (`.git` or `requirements.txt` / `pyproject.toml` ancestor), `<repo_root>/src`, and the notebook directory to `PYTHONPATH`.
- **Strictly ephemeral `requirements.txt` venvs**: If `<repo_root>/requirements.txt` exists, `pyo` creates an isolated temporary venv outside the repo, installs `ipykernel` + `requirements.txt` for this server session, and deletes the venv when `:Jstop` runs or Neovim exits.
- **AST cell dependency resolution**: When running `:Jr <N>` (or a forward range), `pyo` statically analyzes earlier cells via Python's `ast` module and executes only unexecuted or modified prerequisite cells in order before the target. Explicit reverse ranges (like `:Jr 3-1`) and `:Jr! <N>` skip automatic dependency resolution.
- **View-only rendered mode**: Toggle via `:Jview` or `<Plug>(PyoToggleView)` to render markdown cells, boxed Python code cells, inline PNG figures, and interactive `ipywidgets` (`IntSlider`, `FloatSlider`, `Checkbox`, `Dropdown`, `ToggleButtons`, `Button`, `Output`).
  - Widget controls in rendered mode: `h`/`l` (or `-`/`+`, `<Left>`/`<Right>`, mouse click) adjust sliders/choices; `H`/`L` step by `10x`; `<CR>`/`<Space>` toggle checkboxes or click buttons.
- **tmux + Kitty inline figures**: `pyo.nvim` enables `allow-passthrough` on the active tmux pane automatically when possible; you can also add `set -gq allow-passthrough on` to `~/.tmux.conf`.
