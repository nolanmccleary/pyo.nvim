if vim.g.loaded_pyo_nvim then
  return
end
vim.g.loaded_pyo_nvim = 1

local pyo = require("pyo")
if not pyo._did_setup then
  pyo.setup()
end
