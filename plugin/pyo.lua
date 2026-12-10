if vim.fn.has("nvim-0.10") ~= 1 then
  vim.notify("pyo.nvim requires Neovim >= 0.10", vim.log.levels.ERROR)
  return
end

if vim.g.loaded_pyo_nvim then
  return
end
vim.g.loaded_pyo_nvim = 1

local pyo = require("pyo")
if not pyo._did_setup then
  pyo.setup()
end
