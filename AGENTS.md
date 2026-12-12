# Contributor & Agent Testing Guide (`pyo.nvim`)

## Architecture & Compatibility Floors
- **Python**: `>= 3.10` (no PEP 701 backslashes or nested same-quotes inside f-string `{...}`; no 3.11+ stdlib imports).
- **Neovim**: `>= 0.10` (`lua/pyo/` must avoid 0.10-deprecated APIs like `vim.tbl_flatten`, `vim.tbl_islist`, `vim.loop`, and guard 0.11-only APIs like `vim.lsp.config`, `vim.lsp.enable`, and `vim.lsp.Client` colon methods behind `has("nvim-0.11")`).
- Zero third-party test runners: Python uses stdlib `unittest` (`tests/`), Lua uses pure-Lua headless runner (`tests/nvim/run.lua`).

## Test Layout
- `tests/test_ipc.py` — `_pyo_ipc.py` sanitization, NDJSON framing, signal/watchdog tests
- `tests/test_driver.py` — `pyo_driver.py` unit, renderers, font catalog, daemon lifecycle tests
- `tests/test_server.py` — `pyo_server.py` AST dependency graph, venv/cache/install, Jupyter kernel & comm tests
- `tests/test_fuzz.py` — Seed-reproducible Python fuzzer (`PYO_FUZZ_SEED`, `PYO_FUZZ_SCALE`)
- `tests/test_contract.py` — Deterministic Python<->Lua IPC, CLI/doc/dependency, and fuzz parity interlocks
- `tests/test_nvim.lua` -> `tests/nvim/run.lua` — Modular headless Lua suites (`tests/nvim/test_*.lua`)
- `tests/fuzz_lua.lua` — Seed-reproducible headless Lua fuzzer

## Deterministic Core-to-Test Interlocks
When adding or changing commands, config options, IPC commands/events, renderers, widget models/actions, or Lua public functions:
1. `tests/test_contract.py` fails unless:
   - New `pyo_server._COMMANDS` / `pyo_driver._COMMANDS` / `pyo_driver._RENDERERS` entries have executable probes and fuzz coverage (`test_fuzz.py`).
   - Python<->Lua IPC commands and events match across `lua/pyo/{server,driver,buffer}.lua` and `python/{pyo_server,pyo_driver}.py`.
   - New `:J*` commands and `lua/pyo/init.lua` defaults keys appear in `commands.lua` header, `README.md`, and `doc/pyo.txt`.
   - `python/requirements.txt` and `lua/pyo/health.lua` match.
2. `tests/nvim/test_contract.lua` fails unless:
   - Every live `:J*` command, config leaf key (`pyo.defaults()`), `<Plug>` mapping, `widgets._SUPPORTED_MODELS` / `_ACTIONS`, and `render._OUTPUT_MIMES` entry is registered and exercised.
   - Every non-`_`-prefixed export across `lua/pyo/*.lua` is actually invoked during tests (via `tests/nvim/run.lua` call-witnessing; max 5 justified entries in `UNEXECUTABLE_HEADLESS`).
3. Every `tests/nvim/test_*.lua` file on disk must be listed in `DOMAIN_FILES` inside `tests/nvim/run.lua`.

## Single-Source CI & Local Verification
GitHub Actions (`.github/workflows/ci.yml`) and `tests/run_ci_local.sh` both execute the exact same runner scripts in `tests/ci/`:
- `tests/ci/check_static.py` (Python 3.10 AST/PEP-701/reqs/path/API/`:helptags`)
- `tests/ci/run_py.py` (`unittest` + strict warnings + zero skips)
- `tests/ci/run_nvim.sh` (native Neovim + simulated 0.10 LSP compat + `tests/fuzz_lua.lua`)

Commands:
```sh
bash tests/run_ci_local.sh          # Full local CI parity gate
bash tests/run_ci_local.sh --audit  # Parity gate + Surface Scorecard + Python trace & Lua line coverage
PYO_FUZZ_SCALE=3 python tests/test_fuzz.py
PYO_FUZZ_SCALE=3 nvim --headless -u NONE -i NONE --cmd "set rtp+=." -l tests/fuzz_lua.lua
```

Optional pre-push hook:
```sh
git config core.hooksPath .githooks
```
