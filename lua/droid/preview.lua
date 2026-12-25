--- Render a Compose preview to a picture with android-cli's `android preview`,
--- which needs neither a device nor Android Studio.

local cli = require "droid.backends.android_cli"

local M = {}

-- The variant picked per module, for modules without a plain `debug` one.
---@type table<string, string>
local variants = {}

---@type vim.SystemObj|nil
local running = nil

local string_end

--- The `}` closing a string template, with `at` just past its `${`.
---@param text string
---@param at integer
---@return integer
local function template_end(text, at)
    local depth = 1
    while at <= #text do
        local char = text:sub(at, at)
        if char == '"' then
            local triple = text:sub(at, at + 2) == '"""'
            at = string_end(text, at + (triple and 3 or 1), triple) + 1
        elseif char == "'" then
            at = (text:find("'", at + (text:sub(at + 1, at + 1) == "\\" and 3 or 2), true) or #text) + 1
        else
            depth = depth + (char == "{" and 1 or char == "}" and -1 or 0)
            if depth == 0 then
                return at
            end
            at = at + 1
        end
    end
    return #text
end

--- The last character of the string whose content starts at `at`. Templates
--- are skipped, so a quote or brace inside one does not end the string.
---@param text string
---@param at integer
---@param triple boolean
---@return integer
function string_end(text, at, triple)
    while at <= #text do
        local char = text:sub(at, at)
        if char == "$" and text:sub(at + 1, at + 1) == "{" then
            at = template_end(text, at + 2) + 1
        elseif char == '"' and (not triple or text:sub(at, at + 2) == '"""') then
            return triple and select(2, text:find('""""*', at)) or at
        elseif char == "\n" and not triple then
            return at - 1
        else
            at = at + (char == "\\" and not triple and 2 or 1)
        end
    end
    return #text
end

--- Blank out comments and literals, so the braces and words left are code.
--- Columns may shift, lines do not.
---@param text string
---@return string[]
local function code_lines(text)
    local out, pos = {}, 1
    local function skip_to(stop)
        out[#out + 1] = text:sub(pos, stop):gsub("[^\n]", " ")
        pos = stop + 1
    end
    while pos <= #text do
        local two, three = text:sub(pos, pos + 1), text:sub(pos, pos + 2)
        local char = two:sub(1, 1)
        if two == "//" then
            skip_to((text:find("\n", pos, true) or #text + 1) - 1)
        elseif two == "/*" then
            -- Kotlin's block comments nest.
            local depth, at = 1, pos + 2
            while depth > 0 and at <= #text do
                local mark = text:sub(at, at + 1)
                depth = depth + (mark == "/*" and 1 or mark == "*/" and -1 or 0)
                at = at + ((mark == "/*" or mark == "*/") and 2 or 1)
            end
            skip_to(at - 1)
        elseif three == '"""' then
            skip_to(string_end(text, pos + 3, true))
        elseif char == '"' then
            skip_to(string_end(text, pos + 1, false))
        elseif char == "'" then
            local at = pos + 1
            while at <= #text and not text:sub(at, at):match "[\n']" do
                at = at + (text:sub(at, at) == "\\" and 2 or 1)
            end
            skip_to(text:sub(at, at) == "\n" and at - 1 or math.min(at, #text))
        else
            local stop = (text:find("[/\"']", pos + 1) or #text + 1) - 1
            out[#out + 1] = text:sub(pos, stop)
            pos = stop + 1
        end
    end
    return vim.split(table.concat(out), "\n", { plain = true })
end

--- The last line of the declaration that starts on line `first`.
---@param lines string[] from code_lines
---@param first integer
---@return integer
local function last_line(lines, first)
    local depth = 0
    for i = first, #lines do
        for bracket in lines[i]:gmatch "[%(%){}]" do
            depth = depth + ((bracket == "(" or bracket == "{") and 1 or -1)
        end
        local following = lines[i + 1] or ""
        -- A declaration goes on after `=`, or when the next line continues it.
        if depth <= 0 and not lines[i]:match "=%s*$" and not following:match "^%s*[{=:.]" then
            return i
        end
    end
    return #lines
end

--- The function whose annotations, signature or body cover a line.
---@param text string Kotlin source
---@param row integer 1-based
---@param filename string names the class of top-level functions
---@return { name: string, fqn: string, annotated: boolean, first: integer, at: integer }|nil `annotated`
---when it carries an annotation besides @Composable, so it may be a preview. `first` is the line of its
---first annotation, `at` the one with its name
function M._function_at(text, row, filename)
    local lines = code_lines(text)
    local srclines = vim.split(text, "\n", { plain = true })
    local name, at, first
    for i, line in ipairs(lines) do
        name = line:match "%f[%w]fun%s+`?([^`(]-)`?%s*%("
        if name then
            first = i
            -- Annotations sit right above, with no blank line or other code between.
            while first > 1 and srclines[first - 1]:find "%S" and not lines[first - 1]:find "[{}]" do
                if lines[first - 1]:find "%f[%w]fun%f[%W]" then
                    break
                end
                first = first - 1
            end
            if first <= row and row <= last_line(lines, i) then
                at = i
                break
            end
        end
    end
    if not at then
        return nil
    end

    local annotated = false
    for i = first, at do
        for annotation in lines[i]:gmatch "@([%w_.]+)" do
            annotated = annotated or not annotation:match "%f[%w]Composable$"
        end
    end

    -- vibekit: a class opening on the function's own line is not seen. Scan
    -- by position instead of by line if unformatted sources matter.
    local package, classes = nil, {}
    for i = 1, at - 1 do
        package = package or lines[i]:match "^%s*package%s+([%w_.`]+)"
        local class = lines[i]:match "%f[%w]class%s+([%w_]+)"
            or lines[i]:match "%f[%w]interface%s+([%w_]+)"
            or lines[i]:match "%f[%w]object%s+([%w_]+)"
            or lines[i]:match "%f[%w]companion%s+object%f[%W]" and "Companion"
        if class and last_line(lines, i) >= at then
            classes[#classes + 1] = class
        end
    end
    if #classes == 0 then
        local stem = vim.fs.basename(filename):gsub("%.kt$", ""):gsub("[^%w_]", "_")
        classes[1] = text:match '@file:%s*JvmName%(%s*"([^"]+)"' or (stem:sub(1, 1):upper() .. stem:sub(2) .. "Kt")
    end
    local fqn = table.concat(classes, "$") .. "." .. name
    if package then
        fqn = package:gsub("`", "") .. "." .. fqn
    end
    return { name = name, fqn = fqn, annotated = annotated, first = first, at = at }
end

--- Split a render's results into the pictures worth opening and the errors.
---@param results table[]
---@return { images: string[], errors: string[], not_preview: boolean }
local function read_results(results)
    local read = { images = {}, errors = {}, not_preview = false }
    for _, item in ipairs(results) do
        local failed = false
        for _, issue in ipairs(item.issues or {}) do
            if issue.severity == "ERROR" then
                failed = true
                read.not_preview = read.not_preview
                    or vim.startswith(issue.message or "", "No @Preview annotations found")
                -- An exception and the line that threw it say more than its message.
                local trace = vim.split(issue.stackTrace or "", "\n")
                local thrown = trace[1] ~= "" and vim.trim(trace[1] .. " " .. vim.trim(trace[2] or ""))
                table.insert(read.errors, thrown or issue.message or "unknown error")
            end
        end
        -- A preview that crashed may still come with a picture, a blank one.
        if item.imagePath and not failed then
            table.insert(read.images, item.imagePath)
        end
    end
    return read
end

--- What a picture shows, from its file name: the function, the preview's own
--- name and its number, without the hashes in between.
---@param path string
---@return string
local function label(path)
    local name, number = vim.fs.basename(path):gsub("%.png$", ""):match "^(.*)(_%d+)$"
    if not name then
        return (vim.fs.basename(path):gsub("%.png$", ""))
    end
    local stripped
    repeat
        name, stripped = name:gsub("_%x%x%x%x%x%x%x%x$", "")
    until stripped == 0
    return name .. number
end

--- The arguments of each `@Preview(...)` without a name above a function.
---@param text string Kotlin source
---@param target { name: string, fqn: string, file: string }
---@return string[]
local function unnamed_arguments(text, target)
    local lines = vim.split(text, "\n", { plain = true })
    for row, line in ipairs(lines) do
        if line:find("%f[%w]fun%s+`?" .. vim.pesc(target.name) .. "`?%s*%(") then
            local found = M._function_at(text, row, target.file)
            if found and found.fqn == target.fqn then
                local above = {}
                for i = found.first, found.at do
                    table.insert(above, (lines[i]:gsub("^%s*//.*", "")))
                end
                local all = {}
                for arguments in table.concat(above, " "):gmatch "@[%w_.]*%f[%w]Preview%s*(%b())" do
                    arguments = vim.trim(arguments:sub(2, -2):gsub("%s+", " "):gsub(",%s*$", ""))
                    if arguments ~= "" and not arguments:find "%f[%w]name%s*=" and not arguments:find '^"' then
                        table.insert(all, arguments)
                    end
                end
                return all
            end
        end
    end
    return {}
end

--- A tab's name for the arguments of an unnamed preview.
---@param arguments string
---@return string
local function describe(arguments)
    local mode = arguments:match "^uiMode%s*=%s*([^,]+)$"
    if mode and (mode:find "NIGHT_YES" or mode == "32" or mode == "33" or mode == "0x20" or mode == "0x21") then
        return "Night"
    end
    return vim.fn.strcharlen(arguments) > 30 and vim.fn.strcharpart(arguments, 0, 29) .. "…" or arguments
end

--- Short names that tell the pictures of one function apart. A file is named
--- after the function, the preview's name if it has one, a hash of its
--- arguments if it has any, a hash of its parameter provider if it has one,
--- and a number.
---@param images string[]
---@param target { name: string, fqn: string, file: string }
---@param text string the function's source
---@return string[]
function M._tab_names(images, target, text)
    local parts, last_hash = {}, nil
    local same_hash = #images > 1
    for i, path in ipairs(images) do
        local rest, number = vim.fs.basename(path):gsub("%.png$", ""):match "^(.*)_(%d+)$"
        rest = rest or vim.fs.basename(path)
        if vim.startswith(rest, target.name) then
            rest = rest:sub(#target.name + 1)
        end
        local hash = rest:match "_(%x%x%x%x%x%x%x%x)$"
        last_hash = last_hash or hash
        same_hash = same_hash and hash ~= nil and hash == last_hash
        parts[i] = { rest = rest, number = tonumber(number) or 0 }
    end

    local counts, variants = {}, {}
    for _, part in ipairs(parts) do
        -- The hash they all end in is the provider's.
        part.rest = same_hash and part.rest:sub(1, -10) or part.rest
        part.key = part.rest
        counts[part.key] = (counts[part.key] or 0) + 1
        local name = part.rest:gsub("_%x%x%x%x%x%x%x%x$", ""):gsub("^_", "")
        if name ~= "" then
            part.name = name
        elseif part.rest == "" then
            part.name = "Default"
        elseif not vim.list_contains(variants, part.key) then
            table.insert(variants, part.key)
        end
    end

    local arguments = #variants > 0 and unnamed_arguments(text, target) or {}
    local names = {}
    for i, part in ipairs(parts) do
        local name = part.name
        if not name then
            -- With several, nothing says which arguments gave which hash.
            name = #variants == 1 and #arguments == 1 and describe(arguments[1])
                or "Variant " .. vim.fn.index(variants, part.key) + 1
        end
        names[i] = counts[part.key] > 1 and ("%s %d"):format(name, part.number + 1) or name
    end
    return names
end

--- A PNG's width and height in pixels, from its header.
---@param data string
---@return integer?, integer?
local function png_size(data)
    if data:sub(1, 8) ~= "\137PNG\r\n\26\n" or #data < 24 then
        return nil
    end
    local function u32(at)
        local a, b, c, d = data:byte(at, at + 3)
        return ((a * 256 + b) * 256 + c) * 256 + d
    end
    return u32(17), u32(21)
end

-- The terminal's answer to the kitty graphics query, for the vim.ui.img asked.
local supported = { img = nil, answer = false }

--- Whether pictures can be drawn inside Neovim: 0.13's vim.ui.img, in a
--- terminal that answers the kitty graphics query.
---@return boolean
local function draws_images()
    if not require("droid.config").get().preview.in_editor then
        return false
    end
    local ok, img = pcall(function()
        return vim.ui.img
    end)
    if not ok or type(img) ~= "table" then
        return false
    end
    -- A terminal that never answers costs a second per query, so ask once.
    if supported.img ~= img then
        supported.img, supported.answer = img, img._supported() == true
    end
    return supported.answer
end

--- The size in cells of a picture fitted inside max_w by max_h cells.
---@return integer width, integer height
local function fit(px_w, px_h, max_w, max_h)
    -- vibekit: assumes a cell twice as tall as wide. Ask the terminal for its
    -- cell size if pictures come out stretched.
    local height = math.max(1, math.min(max_h, math.floor(max_w * px_h / (2 * px_w))))
    local width = math.max(1, math.min(max_w, math.floor(height * 2 * px_w / px_h + 0.5)))
    return width, height
end

---@param path string
---@return string? data, integer? px_w, integer? px_h
local function read_png(path)
    local ok, data = pcall(vim.fn.readblob, path)
    local px_w, px_h = png_size(ok and data or "")
    if not px_w or px_w == 0 or px_h == 0 then
        return nil
    end
    return data, px_w, px_h
end

--- Where a picture goes in the terminal's stack: behind all text, so messages
--- and popups over it stay readable. Without a background of its own, Neovim
--- leaves the terminal's, and the picture can go behind the background of
--- popups too. Otherwise that background would cover it.
---@return integer
local function layer()
    local normal = vim.api.nvim_get_hl(0, { name = "Normal", link = false })
    local background = normal.bg
    if not vim.o.termguicolors then
        background = normal.ctermbg
    end
    -- Below half the lowest number, the kitty protocol draws behind backgrounds.
    return background and -1 or -1073741825
end

---@param names string[]
---@param index integer
---@param by integer
---@return integer
local function step(names, index, by)
    return (index - 1 + by) % #names + 1
end

--- The last picture shown in a float, and how to close it while it is open.
---@type { images: string[], names: string[], index: integer, close: fun()|nil }|nil
local float

--- Show a picture in a centered floating window. q or <Esc> closes it, o
--- opens it in the system viewer, <Tab> and <S-Tab> go through the others.
---@param images string[]
---@param names string[]
---@param index integer
---@return boolean shown
local function show_float(images, names, index)
    local path = images[index]
    local data, px_w, px_h = read_png(path)
    if not data then
        return false
    end
    local max_h = vim.o.lines - vim.o.cmdheight
    local width, height = fit(px_w, px_h, math.floor(vim.o.columns * 0.8), math.floor(max_h * 0.8))

    local buf = vim.api.nvim_create_buf(false, true)
    vim.bo[buf].bufhidden = "wipe"
    local win = vim.api.nvim_open_win(buf, true, {
        relative = "editor",
        row = math.floor((max_h - height) / 2) - 1,
        col = math.floor((vim.o.columns - width) / 2) - 1,
        width = width,
        height = height,
        style = "minimal",
        border = "rounded",
        title = #images > 1 and (" %s (%d/%d) "):format(names[index], index, #images) or " " .. label(path) .. " ",
        title_pos = "center",
        footer = #images > 1 and " <Tab> next, q close, o open in viewer " or " q close, o open in viewer ",
        footer_pos = "center",
    })
    vim.wo[win].winhighlight = "NormalFloat:Normal"
    vim.cmd.redraw()
    local pos = vim.fn.win_screenpos(win)
    -- win_screenpos is the border's corner, the picture starts one cell in.
    local id =
        vim.ui.img.set(data, { row = pos[1] + 1, col = pos[2] + 1, width = width, height = height, zindex = layer() })

    local group = vim.api.nvim_create_augroup("droid_preview_view", { clear = true })
    local function close()
        float.close = nil
        vim.api.nvim_del_augroup_by_id(group)
        vim.ui.img.del(id)
        if vim.api.nvim_win_is_valid(win) then
            vim.api.nvim_win_close(win, true)
        end
    end
    float = { images = images, names = names, index = index, close = close }
    vim.api.nvim_create_autocmd("WinLeave", { group = group, buffer = buf, once = true, callback = close })
    vim.api.nvim_create_autocmd("VimResized", { group = group, once = true, callback = close })
    for _, key in ipairs { "q", "<Esc>" } do
        vim.keymap.set("n", key, close, { buffer = buf, nowait = true })
    end
    vim.keymap.set("n", "o", function()
        close()
        vim.ui.open(path)
    end, { buffer = buf, nowait = true })
    for key, by in pairs { ["<Tab>"] = 1, ["<S-Tab>"] = -1 } do
        vim.keymap.set("n", key, function()
            M.step(by)
        end, { buffer = buf, nowait = true })
    end
    return true
end

local render

local spinner = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }

--- The preview on the right. It outlives its window, so a hidden one can be
--- shown again. data is the picture, nil while there is none. status is "loading", "error" or nil.
---@class droid.PreviewPane
---@field win integer -1 while hidden
---@field buf integer
---@field tab integer
---@field group integer
---@field target droid.PreviewTarget
---@field status string|nil
---@field text string[] centered in the window while there is no picture
---@field frame integer
---@field timer uv.uv_timer_t|nil
---@field images string[] the function's pictures, a tab each
---@field names string[] what the tabs are called
---@field index integer the tab shown
---@field path string|nil
---@field data string|nil
---@field px_w integer|nil
---@field px_h integer|nil
---@field img integer|nil
---@field placed table|nil where the picture was last put

---@type droid.PreviewPane|nil
local pane

local function hide_picture()
    if pane and pane.img then
        vim.ui.img.del(pane.img)
        pane.img = nil
    end
end

--- Wrap text to width, keeping words whole.
---@param text string
---@param width integer
---@return string[]
local function wrap(text, width)
    local lines, line = {}, ""
    for word in text:gmatch "%S+" do
        if line ~= "" and vim.fn.strdisplaywidth(line .. " " .. word) > width then
            table.insert(lines, line)
            line = word
        else
            line = line == "" and word or line .. " " .. word
        end
    end
    if line ~= "" then
        table.insert(lines, line)
    end
    return lines
end

--- Show the pane's text in the middle of the window, or nothing when there
--- is a picture.
local function draw_text()
    local info = vim.fn.getwininfo(pane.win)[1]
    local lines = {}
    if not pane.data then
        for _, item in ipairs(pane.text) do
            vim.list_extend(lines, wrap(item, math.max(1, info.width - 4)))
        end
        for i, line in ipairs(lines) do
            lines[i] = (" "):rep(math.max(0, math.floor((info.width - vim.fn.strdisplaywidth(line)) / 2))) .. line
        end
        for _ = 1, math.max(0, math.floor((info.height - #lines) / 2)) do
            table.insert(lines, 1, "")
        end
    end
    vim.bo[pane.buf].modifiable = true
    vim.api.nvim_buf_set_lines(pane.buf, 0, -1, false, lines)
    vim.bo[pane.buf].modifiable = false
end

--- The tabs of the winbar, from the first one that lets the shown one fit.
---@param width integer
---@return string
local function tabline(width)
    local from, used = pane.index, 0
    for i = pane.index, 1, -1 do
        used = used + vim.fn.strdisplaywidth(pane.names[i]) + 2
        if used > width and i < pane.index then
            break
        end
        from = i
    end
    local out = {}
    for i = from, #pane.names do
        local group = i == pane.index and "TabLineSel" or "TabLine"
        local name = pane.names[i]:gsub("%%", "%%%%")
        table.insert(out, ("%%%d@v:lua.require'droid.preview'._click@%%#%s# %s %%X"):format(i, group, name))
    end
    return table.concat(out) .. "%*"
end

local function draw_winbar()
    local busy = pane.data and pane.status == "loading" and "  " .. spinner[pane.frame] .. " rendering" or ""
    if pane.data and #pane.images > 1 then
        local width = vim.api.nvim_win_get_width(pane.win) - vim.fn.strdisplaywidth(busy)
        vim.wo[pane.win].winbar = tabline(width) .. busy
        return
    end
    local name = pane.data and label(pane.path) or pane.target.name
    vim.wo[pane.win].winbar = (" " .. name .. busy):gsub("%%", "%%%%")
end

--- Draw the pane: the picture at the top of the window, centered across it,
--- or the text. The terminal draws the picture at a screen position, so it
--- moves when the window does.
local function draw_pane()
    if not pane or not vim.api.nvim_win_is_valid(pane.win) then
        return
    end
    draw_winbar()
    draw_text()
    if not pane.data or vim.api.nvim_get_current_tabpage() ~= pane.tab then
        hide_picture()
        return
    end
    local info = vim.fn.getwininfo(pane.win)[1]
    local width, height = fit(pane.px_w, pane.px_h, info.width, info.height)
    local opts = {
        row = info.winrow + info.winbar,
        col = info.wincol + math.floor((info.width - width) / 2),
        width = width,
        height = height,
        zindex = layer(),
    }
    if pane.img and vim.deep_equal(opts, pane.placed) then
        return
    end
    if pane.img then
        vim.ui.img.set(pane.img, opts)
    else
        pane.img = vim.ui.img.set(pane.data, opts)
    end
    pane.placed = opts
end

local settle = 0

--- Send the picture again in full once the screen settles. Resizing Neovim
--- clears the screen and the terminal drops pictures with it, and a
--- multiplexer such as tmux or herdr may redraw its own screen a moment later
--- and drop it again. The wait also turns a drag into one send, as each one
--- carries the whole image.
local function redraw_pane()
    settle = settle + 1
    local this = settle
    -- vibekit: 150 ms covers a multiplexer's redraw in practice. A slower one
    -- needs a longer wait.
    vim.defer_fn(function()
        if this == settle and pane then
            hide_picture()
            vim.cmd.redraw()
            draw_pane()
        end
    end, 150)
end

local function stop_spinner()
    if pane and pane.timer then
        pane.timer:stop()
        pane.timer:close()
        pane.timer = nil
    end
end

--- Close the window and keep what it showed for :DroidPreviewShow. A render
--- still going finishes out of sight.
local function hide_pane()
    if not pane then
        return
    end
    hide_picture()
    local win = pane.win
    pane.win = -1
    pcall(vim.api.nvim_del_augroup_by_id, pane.group)
    if vim.api.nvim_win_is_valid(win) then
        -- Fails only for the last window, which then stays.
        pcall(vim.api.nvim_win_close, win, true)
    end
end

local function drop_pane()
    hide_pane()
    stop_spinner()
    pane = nil
end

--- Open the pane's window on the right of this tab, leaving the cursor where
--- it is. Until it closes, saving a file of the module renders again.
local function open_window()
    local buf = vim.api.nvim_create_buf(false, true)
    vim.bo[buf].bufhidden = "wipe"
    local width = math.floor(vim.o.columns * 0.4)
    local win = vim.api.nvim_open_win(buf, false, { split = "right", win = -1, width = width })
    for option, value in pairs {
        winfixwidth = true,
        number = false,
        relativenumber = false,
        signcolumn = "no",
        foldcolumn = "0",
        cursorline = false,
        list = false,
        wrap = false,
        -- The picture is behind the text, so nothing else may be drawn here.
        colorcolumn = "",
        cursorcolumn = false,
        fillchars = "eob: ",
        winhighlight = "NormalNC:Normal",
    } do
        vim.wo[win][option] = value
    end
    local group = vim.api.nvim_create_augroup("droid_preview_pane", { clear = true })
    pane.win, pane.buf, pane.tab, pane.group = win, buf, vim.api.nvim_get_current_tabpage(), group
    vim.api.nvim_create_autocmd({ "VimResized", "TabEnter" }, { group = group, callback = redraw_pane })
    -- Resizing windows inside Neovim leaves the screen alone, so the picture
    -- only moves, without sending it again.
    vim.api.nvim_create_autocmd({ "WinResized", "ColorScheme" }, { group = group, callback = draw_pane })
    vim.api.nvim_create_autocmd("TabLeave", { group = group, callback = hide_picture })
    vim.api.nvim_create_autocmd("WinClosed", { group = group, pattern = tostring(win), callback = hide_pane })
    vim.api.nvim_create_autocmd("BufWritePost", {
        group = group,
        callback = function(args)
            local file = vim.fs.normalize(vim.fn.fnamemodify(args.file, ":p"))
            if pane and vim.startswith(file, pane.target.module .. "/") then
                render(pane.target)
            end
        end,
    })
    vim.keymap.set("n", "q", hide_pane, { buffer = buf, nowait = true })
    for key, by in pairs { ["<Tab>"] = 1, ["<S-Tab>"] = -1 } do
        vim.keymap.set("n", key, function()
            M.step(by)
        end, { buffer = buf, nowait = true })
    end
end

--- Open the window on the right, or keep the open one, and say the preview
--- is rendering. A picture of the same function stays until the new one is
--- ready. Saving a file of the module renders the preview again.
---@param target droid.PreviewTarget
local function pane_loading(target)
    if not (pane and vim.api.nvim_win_is_valid(pane.win)) then
        drop_pane()
        float = nil
        pane = { win = -1, group = -1, buf = -1, tab = -1, target = target, text = {}, frame = 1 }
        pane.images, pane.names, pane.index = {}, {}, 1
        open_window()
    end
    if pane.data and pane.target.fqn ~= target.fqn then
        hide_picture()
        pane.data, pane.path = nil, nil
    end
    pane.target, pane.status = target, "loading"
    local function frame_text()
        return { spinner[pane.frame] .. " Rendering", ("building :%s..."):format(vim.fs.basename(target.module)) }
    end
    pane.text = frame_text()
    if not pane.timer then
        pane.timer = assert(vim.uv.new_timer())
        pane.timer:start(
            100,
            100,
            vim.schedule_wrap(function()
                if not pane or pane.status ~= "loading" or not vim.api.nvim_win_is_valid(pane.win) then
                    return
                end
                pane.frame = pane.frame % #spinner + 1
                pane.text = pane.data and pane.text or frame_text()
                draw_winbar()
                if not pane.data then
                    draw_text()
                end
            end)
        )
    end
    draw_pane()
end

--- Say in the window why there is no picture. It stays until the next render.
---@param target droid.PreviewTarget
---@param text string[]
local function pane_failed(target, text)
    if not pane or pane.status ~= "loading" or pane.target.fqn ~= target.fqn then
        return
    end
    stop_spinner()
    hide_picture()
    pane.status, pane.data, pane.text = "error", nil, text
    draw_pane()
end

--- Put a picture in the pane, for later when it is hidden.
---@param images string[]
---@param names string[]
---@param index integer
---@return boolean shown
local function show_pane(images, names, index)
    local data, px_w, px_h = read_png(images[index])
    if not data or not pane then
        return false
    end
    hide_picture()
    pane.images, pane.names, pane.index = images, names, index
    pane.path, pane.data, pane.px_w, pane.px_h = images[index], data, px_w, px_h
    vim.cmd.redraw()
    draw_pane()
    return true
end

---@param images string[]
---@param target droid.PreviewTarget
local function open(images, target)
    local ok, source = pcall(vim.fn.readfile, target.file)
    local names = M._tab_names(images, target, ok and table.concat(source, "\n") or "")
    local index = 1
    if pane and pane.status == "loading" and pane.target.fqn == target.fqn then
        -- After a save, stay on the tab the pane showed.
        local shown = pane.path and vim.fs.basename(pane.path)
        for i, path in ipairs(images) do
            if vim.fs.basename(path) == shown then
                index = i
            end
        end
        stop_spinner()
        pane.status, pane.text = nil, {}
        if show_pane(images, names, index) then
            return
        end
    elseif require("droid.config").get().preview.layout == "float" and draws_images() then
        if show_float(images, names, index) then
            return
        end
    end

    local function view(path)
        if not path then
            return
        end
        local _, err = vim.ui.open(path)
        if err then
            vim.notify(("Preview saved to %s, but it did not open: %s"):format(path, err), vim.log.levels.WARN)
        end
    end
    if #images == 1 then
        view(images[1])
        return
    end
    vim.ui.select(images, {
        prompt = "Select preview to open:",
        format_item = function(path)
            return names[vim.fn.index(images, path) + 1]
        end,
    }, view)
end

---@class droid.PreviewTarget
---@field file string the source file
---@field name string what messages call it: the function, or the module when listing
---@field fqn string|nil the function's compiled name, nil when listing
---@field module string directory of the module's build script
---@field project string|nil directory of the Gradle project's settings script

--- Report a build that failed. A missing `debug` variant asks which one to use
--- and tries again.
---@param target droid.PreviewTarget
---@param result vim.SystemCompleted
---@param again fun(target: droid.PreviewTarget)
local function build_failed(target, result, again)
    local stderr = result.stderr or ""
    local available = stderr:match "Available variants: ([^\r\n]+)"
    if available then
        -- Release variants cannot render: they have no preview tooling.
        local choices = vim.tbl_filter(function(variant)
            return not variant:match "[rR]elease$"
        end, vim.split(vim.trim(available), ",%s*"))
        local function use(variant)
            if variant then
                variants[target.module] = variant
                again(target)
            else
                pane_failed(target, { "No variant picked", "Save a file to try again" })
            end
        end
        if #choices == 1 then
            use(choices[1])
        elseif #choices > 1 then
            vim.ui.select(choices, { prompt = "Select variant to preview:" }, use)
        end
        if #choices > 0 then
            return
        end
    end

    -- stderr holds only the first errors. The log it names has them all.
    local log = stderr:match "Build log: ([^\r\n]+)"
    local output = log and vim.uv.fs_stat(log) and table.concat(vim.fn.readfile(log), "\n") or stderr
    local root = vim.fs.root(target.file, { "settings.gradle.kts", "settings.gradle" }) or target.module
    local hint = require("droid.build_errors").report(output, result.code, root)
    if hint == "" then
        local cause
        for line in stderr:gmatch "[^\r\n]+" do
            cause = line:match "^%s*> (.+)$" or cause
        end
        hint = (cause and ": " .. cause or "") .. (log and ". Full log: " .. log or "")
    end
    vim.notify(("Preview of %s: the build failed%s"):format(target.name, hint), vim.log.levels.ERROR)
    pane_failed(target, { "Build failed", (hint:gsub("^[.:]%s*", "")) })
end

--- Build the module and run an `android preview` subcommand on it. One still
--- going is stopped, so the newest one wins.
---@param target droid.PreviewTarget
---@param args string[]
---@param again fun(target: droid.PreviewTarget) starts over once a variant is picked
---@param done fun(output: table) gets the decoded JSON of a build that worked
local function run(target, args, again, done)
    local argv = vim.list_extend({ "preview" }, args)
    if variants[target.module] then
        table.insert(argv, "@" .. variants[target.module])
    end
    if running then
        running:kill "sigterm"
    end
    local process
    process = vim.system(cli.argv(argv), {
        text = true,
        cwd = target.module,
        env = require("droid.gradle").sdk_env(),
    }, function(result)
        vim.schedule(function()
            if running ~= process then
                return
            end
            running = nil
            -- The CLI may add a notice about a new version around the JSON.
            local json = (result.stdout or ""):match "{.*}" or ""
            local ok, output = pcall(vim.json.decode, json, { luanil = { object = true, array = true } })
            if not ok or type(output) ~= "table" or not (output.results or output.previews) then
                local message = vim.trim(result.stderr or "")
                pane_failed(target, { "Preview failed", message ~= "" and message or "exit " .. result.code })
                vim.notify(
                    ("Preview failed: %s. `android update` gets the latest android-cli"):format(
                        message ~= "" and message or "exit " .. result.code
                    ),
                    vim.log.levels.ERROR
                )
            elseif output.globalError then
                -- A failed build leaves nothing to show.
                build_failed(target, result, again)
            else
                done(output)
            end
        end)
    end)
    running = process
end

--- The Gradle project a file belongs to, the folder of its settings script.
---@param file string
---@param module string
---@return string
local function project_of(file, module)
    return vim.fs.root(file, { "settings.gradle.kts", "settings.gradle" }) or module
end

local pick

--- The last preview rendered, which :DroidPreview renders again away from
--- any preview function.
---@type droid.PreviewTarget|nil
local last

---@param target droid.PreviewTarget
function render(target)
    target.project = target.project or project_of(target.file, target.module)
    last = target
    local open_pane = pane and vim.api.nvim_win_is_valid(pane.win)
    if open_pane or require("droid.config").get().preview.layout ~= "float" and draws_images() then
        pane_loading(target)
    else
        vim.notify(("Rendering %s..."):format(target.name), vim.log.levels.INFO)
    end
    -- A new folder each time, which Neovim deletes when it exits.
    local folder = "--output=" .. vim.fn.tempname()
    local args = { "render", "--daemon", "--format=json", "--fqn=" .. target.fqn, folder }
    run(target, args, render, function(output)
        local read = read_results(output.results or {})
        if read.not_preview then
            -- Annotated with something else, such as @OptIn.
            pane_failed(target, { "Not a preview", "Pick one from the list" })
            last = nil
            pick(target.file, target.module)
            return
        end
        if #read.errors > 0 and #read.images == 0 then
            pane_failed(target, { "Preview failed", read.errors[1] })
        end
        if #read.errors > 0 then
            vim.notify(
                ("Preview of %s failed: %s"):format(target.name, table.concat(read.errors, "\n")),
                vim.log.levels.ERROR
            )
        end
        if #read.images > 0 then
            open(read.images, target)
        elseif #read.errors == 0 then
            vim.notify(("Preview of %s gave no picture"):format(target.name), vim.log.levels.ERROR)
            pane_failed(target, { "No picture", "The render gave nothing to show" })
        end
    end)
end

--- Ask which of the module's previews to render.
---@param file string
---@param module string
function pick(file, module)
    local name = vim.fs.basename(module)
    vim.notify(("Looking for previews in %s..."):format(name), vim.log.levels.INFO)
    local function list(target)
        run(target, { "list", "--format=json" }, list, function(output)
            -- A function is listed once per picture it gives.
            local fqns, seen = {}, {}
            for _, preview in ipairs(output.previews or {}) do
                local fqn = preview.methodFqn
                if fqn and not seen[fqn] then
                    seen[fqn] = true
                    table.insert(fqns, fqn)
                end
            end
            if #fqns == 0 then
                vim.notify(("No @Preview functions in %s"):format(name), vim.log.levels.WARN)
                return
            end
            vim.ui.select(fqns, {
                prompt = "Select preview to render:",
                format_item = function(fqn)
                    return (fqn:gsub("^(.*)%.(.-)$", "%2 (%1)"))
                end,
            }, function(fqn)
                if fqn then
                    render { file = file, name = fqn:match "[^.]+$", fqn = fqn, module = module }
                end
            end)
        end)
    end
    list { file = file, name = name, module = module }
end

--- The saved file of the current buffer and its module, or nil after saying
--- why there is none.
---@return string? file, string? module
local function current_module()
    if not cli.is_available() then
        vim.notify(
            "DroidPreview requires android-cli (`android` not on PATH). See :checkhealth droid.",
            vim.log.levels.ERROR
        )
        return
    end
    local file = vim.fs.normalize(vim.api.nvim_buf_get_name(0))
    if vim.bo.buftype ~= "" or file == "" then
        vim.notify("Open a file of the module to preview first", vim.log.levels.WARN)
        return
    end
    if vim.bo.modified or not vim.uv.fs_stat(file) then
        vim.notify("Save the file first: the preview is built from disk", vim.log.levels.WARN)
        return
    end
    local module = vim.fs.root(file, { "build.gradle.kts", "build.gradle" })
    if not module then
        vim.notify("No build.gradle(.kts) found above this file", vim.log.levels.ERROR)
        return
    end
    return file, module
end

--- Render the @Preview function at the cursor and open its picture.
--- Anywhere else, render the last one rendered in this Gradle project, and
--- with none yet, ask which of the module's previews to render.
function M.at_cursor()
    local file, module = current_module()
    if not file or not module then
        return
    end
    local found
    if file:match "%.kt$" then
        local text = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
        found = M._function_at(text, vim.api.nvim_win_get_cursor(0)[1], file)
    end
    if found and found.annotated then
        render { file = file, name = found.name, fqn = found.fqn, module = module }
    elseif last and last.project == project_of(file, module) then
        render(last)
    else
        pick(file, module)
    end
end

--- Ask which of the module's previews to render, wherever the cursor is.
function M.list()
    local file, module = current_module()
    if file and module then
        pick(file, module)
    end
end

--- Whether the preview is open in this tab.
---@return boolean
local function is_visible()
    if float then
        return float.close ~= nil
    end
    return pane ~= nil and vim.api.nvim_win_is_valid(pane.win) and pane.tab == vim.api.nvim_get_current_tabpage()
end

--- Close the preview without forgetting it.
function M.hide()
    if float and float.close then
        float.close()
    else
        hide_pane()
    end
end

--- Show the preview again as it was, without rendering it.
function M.show()
    if is_visible() then
        return
    end
    if float then
        show_float(float.images, float.names, float.index)
    elseif not pane then
        vim.notify("No preview to show. Render one with :DroidPreview", vim.log.levels.WARN)
    else
        hide_pane()
        open_window()
        vim.cmd.redraw()
        draw_pane()
    end
end

function M.toggle()
    if is_visible() then
        M.hide()
    else
        M.show()
    end
end

--- Show another picture of the function, going around at the ends.
---@param by integer 1 for the next, -1 for the previous
function M.step(by)
    local shown = float or pane
    if not shown or not is_visible() or pane and not float and not pane.data then
        vim.notify("No preview is open", vim.log.levels.WARN)
    elseif #shown.images < 2 then
        vim.notify("This function has only one preview", vim.log.levels.INFO)
    elseif float then
        local current = float
        current.close()
        show_float(current.images, current.names, step(current.names, current.index, by))
    else
        show_pane(pane.images, pane.names, step(pane.names, pane.index, by))
    end
end

--- A click on a tab in the winbar.
---@param index integer
function M._click(index)
    if pane and pane.data and pane.images[index] then
        show_pane(pane.images, pane.names, index)
    end
end

return M
