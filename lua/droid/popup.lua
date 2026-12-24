--- A small list of places at the cursor. Picking one jumps to it.

local M = {}

local MAX_WIDTH, MAX_HEIGHT = 110, 15

--- Go to a place in a window. The buffer is switched to, never read again, so
--- a file with unsaved changes keeps them.
---@param item table quickfix item with `filename`, `lnum` and `col`
---@param win? integer defaults to the current window
function M.jump(item, win)
    win = win or vim.api.nvim_get_current_win()
    vim.api.nvim_win_call(win, function()
        vim.cmd "normal! m'" -- so <C-o> comes back
    end)
    local buf = vim.fn.bufadd(item.filename)
    vim.bo[buf].buflisted = true
    vim.api.nvim_win_set_buf(win, buf)
    local lnum = math.min(item.lnum, vim.api.nvim_buf_line_count(buf))
    vim.api.nvim_win_set_cursor(win, { lnum, math.max(0, (item.col or 1) - 1) })
    vim.api.nvim_win_call(win, function()
        vim.cmd "normal! zv"
    end)
end

--- One line per item: the file, the line number and the code. Files that share
--- a name show their path.
---@param items table[]
---@return string[] lines, integer place_width
function M._lines(items)
    local by_name = {}
    for _, item in ipairs(items) do
        local name = vim.fs.basename(item.filename)
        by_name[name] = by_name[name] or {}
        by_name[name][item.filename] = true
    end
    local places, width = {}, 0
    for i, item in ipairs(items) do
        local name = vim.fs.basename(item.filename)
        if vim.tbl_count(by_name[name]) > 1 then
            name = vim.fn.fnamemodify(item.filename, ":~:.")
        end
        places[i] = ("%s:%d"):format(name, item.lnum)
        width = math.max(width, #places[i])
    end
    local lines = {}
    for i, item in ipairs(items) do
        local text = vim.trim(item.text or ""):gsub("%s+", " ")
        lines[i] = places[i] .. (" "):rep(width - #places[i] + 2) .. text
    end
    return lines, width
end

--- Show items at the cursor, or go straight to a lone one. Enter or a click
--- jumps, <C-q> moves the list to quickfix, q and <Esc> close it.
---@param title string
---@param items table[] quickfix items
function M.show(title, items)
    local origin = vim.api.nvim_get_current_win()
    if #items == 1 then
        M.jump(items[1], origin)
        return
    end

    local lines, place_width = M._lines(items)
    local buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.bo[buf].modifiable = false
    vim.bo[buf].bufhidden = "wipe"
    local ns = vim.api.nvim_create_namespace "droid-popup"
    for i = 1, #lines do
        vim.api.nvim_buf_set_extmark(buf, ns, i - 1, 0, { end_col = place_width, hl_group = "Directory" })
    end

    local heading = (" %s (%d) "):format(title, #items)
    local width = vim.fn.strdisplaywidth(heading)
    for _, line in ipairs(lines) do
        width = math.max(width, vim.fn.strdisplaywidth(line))
    end
    width = math.max(1, math.min(width, MAX_WIDTH, vim.o.columns - 4))
    local options = vim.lsp.util.make_floating_popup_options(width, math.min(#items, MAX_HEIGHT), {
        border = "rounded",
        title = heading,
    })
    local win = vim.api.nvim_open_win(buf, true, options)
    vim.wo[win].cursorline = true
    vim.wo[win].wrap = false

    local function close()
        if vim.api.nvim_win_is_valid(win) then
            vim.api.nvim_win_close(win, true)
        end
    end
    local function pick(index)
        close()
        if items[index] and vim.api.nvim_win_is_valid(origin) then
            vim.api.nvim_set_current_win(origin)
            M.jump(items[index], origin)
        end
    end
    local function map(key, action)
        vim.keymap.set("n", key, action, { buffer = buf, nowait = true })
    end
    map("<CR>", function()
        pick(vim.api.nvim_win_get_cursor(win)[1])
    end)
    map("<LeftRelease>", function()
        local mouse = vim.fn.getmousepos()
        if mouse.winid == win and mouse.line > 0 then
            pick(mouse.line)
        end
    end)
    map("<C-q>", function()
        close()
        vim.fn.setqflist({}, " ", { title = title, items = items })
        vim.cmd "botright copen"
    end)
    map("q", close)
    map("<Esc>", close)
    vim.api.nvim_create_autocmd("WinLeave", { buffer = buf, once = true, callback = vim.schedule_wrap(close) })
end

return M
