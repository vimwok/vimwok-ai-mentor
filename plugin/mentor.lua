if vim.g.loaded_mentor then
  return
end
vim.g.loaded_mentor = true
if vim.fn.has("nvim-0.10") == 0 then
  vim.notify("Mentor requires Neovim 0.10 or newer", vim.log.levels.ERROR)
  return
end
require("mentor").register()
