local ns = vim.api.nvim_create_namespace("stonecutter_escaped_comments")

local function refresh(buf)
	if not vim.api.nvim_buf_is_valid(buf) then
		return
	end
	vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
	local open
	for row, line in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
		local col = 1
		while true do
			local s = line:find(open and "^/" or "/^", col, true)
			if not s then
				break
			end
			if open then
				vim.api.nvim_buf_set_extmark(buf, ns, open[1], open[2], {
					end_row = row - 1,
					end_col = s + 1,
					hl_group = "@comment",
					priority = 150,
				})
				open = nil
			else
				open = { row - 1, s - 1 }
			end
			col = s + 2
		end
	end
end

vim.api.nvim_create_autocmd("FileType", {
	pattern = "java",
	callback = function(ev)
		refresh(ev.buf)
		vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, {
			buffer = ev.buf,
			callback = function()
				vim.schedule(function()
					refresh(ev.buf)
				end)
			end,
		})
	end,
})
