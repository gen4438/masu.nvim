-- Neovim config used only for recording the README demo (see record.py)
vim.opt.rtp:prepend(vim.env.MASU_ROOT)
vim.o.termguicolors = true
vim.o.background = "dark"
vim.cmd.colorscheme("catppuccin")
vim.o.swapfile = false
vim.o.shadafile = "NONE"
vim.o.wrap = false
vim.o.ruler = false
vim.o.showcmd = false
vim.o.statusline = "%<%f %h%w%m%r" -- the default one shows the host name over SSH
vim.opt.shortmess:append("I")
vim.opt.fillchars = { eob = " " }
require("masu").setup({})

-- The theme's borders are too faint for a small GIF
for _, group in ipairs({ "FloatBorder", "MasuBorder" }) do
  vim.api.nvim_set_hl(0, group, { fg = "#7f849c" })
end
vim.api.nvim_set_hl(0, "NormalFloat", { fg = "#cdd6f4", bg = "#313244" })
