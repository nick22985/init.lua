-- Neovim detects .env files as `env` (vim 9.2.0033) but some builds lack its ftplugin, leaving commentstring empty
vim.bo.commentstring = "# %s"
vim.bo.comments = "b:#"
