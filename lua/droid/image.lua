--- :DroidImagePicker: pick an image in the system's file dialog and add it to
--- a module's resources. An SVG can be converted to a vector drawable on the
--- way, with the converter Android Studio uses, from the SDK's cmdline-tools. A
--- PNG or JPEG can be scaled down for each screen density.

local android = require "droid.android"

local M = {}

-- What Gradle accepts in res/drawable, besides XML.
local DRAWABLE = { "png", "jpg", "jpeg", "webp", "gif", "bmp", "avif" }

local SETTINGS_FILES = { "settings.gradle.kts", "settings.gradle" }

-- Names the generated R class cannot have as a field.
local JAVA_KEYWORDS = {}
for word in
    ([[abstract assert boolean break byte case catch char class const continue default do double else enum extends
    false final finally float for goto if implements import instanceof int interface long native new null package
    private protected public return short static strictfp super switch synchronized this throw throws transient true
    try void volatile while _]]):gmatch "%S+"
do
    JAVA_KEYWORDS[word] = true
end

---@param message string
local function fail(message)
    vim.notify(message, vim.log.levels.ERROR)
end

--- Split a path into the file's name and lowercase extension. A nine-patch
--- keeps its double one, `9.png`.
---@param path string
---@return string stem, string extension empty when there is none
function M._split(path)
    local name = vim.fs.basename(path)
    local stem, ext = name:match "^(.+)%.(9%.[pP][nN][gG])$"
    if not stem then
        stem, ext = name:match "^(.+)%.([^.]+)$"
    end
    return stem or name, (ext or ""):lower()
end

--- Turn any text into a valid resource name: lowercase letters, digits and
--- underscores, starting with a letter.
---@param text string
---@return string
function M._resource_name(text)
    local name = text:lower():gsub("[^a-z0-9]+", "_"):gsub("^_+", ""):gsub("_+$", "")
    if name == "" then
        return "image"
    end
    if name:match "^%d" or JAVA_KEYWORDS[name] then
        return "img_" .. name
    end
    return name
end

--- Read the modules a settings script includes, in the Kotlin or Groovy form:
---   include(":app", ":core:ui")
---   include ':app', ':core:ui'
---   include([':app', ':core:ui'])
---   project(":app").projectDir = file("apps/main")
---@param text string
---@param root string
---@return table<string, string> dirs folder of each module, keyed by Gradle path
---@return boolean complete false when an include is computed, such as in a loop
function M._included(text, root)
    -- Without comments. The `//` of a URL is not one.
    text = ("\n" .. text):gsub("/%*.-%*/", ""):gsub("([^:])//[^\n]*", "%1")
    local dirs, complete = {}, true
    local at = 1
    while true do
        local _, stop = text:find("%f[%w_]include%f[^%w_]%s*%(?%s*%[?", at)
        if not stop then
            break
        end
        at = stop + 1
        repeat
            local _, last, _, name = text:find("^%s*([\"'])([^\"'\n]*)%1%s*", at)
            if not name or name:find("$", 1, true) then
                -- A list may end in a comma.
                complete = complete and text:find("^%s*[%])]", at) ~= nil
                break
            end
            name = name:gsub("^:", "")
            dirs[":" .. name] = vim.fs.joinpath(root, (name:gsub(":", "/")))
            at = last + 1
            local comma = text:sub(at, at) == ","
            at = comma and at + 1 or at
        until not comma
    end
    for name, value in text:gmatch "project%s*%(%s*[\"']:?([^\"']+)[\"']%s*%)%.projectDir%s*=([^\n]*)" do
        local dir = value:match "[\"']([^\"']+)[\"']"
        dir = dir and dir:gsub("^%${?[%w.]*[dD]ir}?/", "")
        if dirs[":" .. name] and dir and not dir:find("$", 1, true) then
            local absolute = dir:match "^/" or dir:match "^%a:[/\\]"
            dirs[":" .. name] = vim.fs.normalize(absolute and dir or vim.fs.joinpath(root, dir))
        end
    end
    return dirs, complete
end

--- The modules of a Gradle project, as its settings script includes them. When
--- the script computes some, every folder with a build script counts as well,
--- except buildSrc and included builds such as build-logic/. The root is one
--- when it holds sources itself.
---@param root string
---@return { path: string, dir: string }[] sorted by Gradle path
function M._modules(root)
    local dirs, complete = {}, false
    for _, name in ipairs(SETTINGS_FILES) do
        local file = io.open(vim.fs.joinpath(root, name), "r")
        if file then
            dirs, complete = M._included(file:read "*a", root)
            file:close()
            break
        end
    end
    if not complete or not next(dirs) then
        local known = {}
        for _, dir in pairs(dirs) do
            known[dir] = true
        end
        for _, script in ipairs(android.build_scripts(root)) do
            local dir = vim.fs.dirname(script)
            local rel = dir:sub(#root + 2)
            local ours = vim.fs.root(script, SETTINGS_FILES) or root
            if rel ~= "" and not known[dir] and ours == root and rel:match "^[^/]*" ~= "buildSrc" then
                dirs[":" .. rel:gsub("/", ":")] = dir
            end
        end
    end
    if vim.uv.fs_stat(vim.fs.joinpath(root, "src")) then
        dirs[":"] = root
    end
    local modules = {}
    for path, dir in pairs(dirs) do
        if vim.uv.fs_stat(dir) then
            table.insert(modules, { path = path, dir = dir })
        end
    end
    table.sort(modules, function(a, b)
        return a.path < b.path
    end)
    return modules
end

--- The module's res folder. A Kotlin Multiplatform module has it in
--- src/androidMain instead of src/main.
---@param module string
---@return string
local function res_dir(module)
    local main, kmp = vim.fs.joinpath(module, "src", "main"), vim.fs.joinpath(module, "src", "androidMain")
    local source_set = not vim.uv.fs_stat(main) and vim.uv.fs_stat(kmp) and kmp or main
    return vim.fs.joinpath(source_set, "res")
end

--- Whether `dir` has a resource called `name`. Its extension does not matter:
--- icon.png and icon.xml are the same resource to Android.
--- Neither do qualifiers: drawable-hdpi/icon.png is that resource too.
---@param dir string such as res/drawable
---@param name string
---@return boolean
local function is_taken(dir, name)
    local res, folder = vim.fs.dirname(dir), vim.fs.basename(dir)
    for sibling in vim.fs.dir(res) do
        if sibling == folder or vim.startswith(sibling, folder .. "-") then
            for file in vim.fs.dir(vim.fs.joinpath(res, sibling)) do
                if file:match "^[^.]+" == name then
                    return true
                end
            end
        end
    end
    return false
end

--- Find a free name in `dir`, asking for another one while it is taken, so an
--- existing resource is never overwritten.
---@param dir string
---@param name string
---@param callback fun(name: string) not called when the prompt is dismissed
local function free_name(dir, name, callback)
    if not is_taken(dir, name) then
        callback(name)
        return
    end
    local n = 2
    while is_taken(dir, name .. "_" .. n) do
        n = n + 1
    end
    -- Scheduled, because a prompt opened from inside a picker's callback can
    -- lose focus while the picker closes.
    vim.schedule(function()
        vim.ui.input({ prompt = name .. " already exists, save as: ", default = name .. "_" .. n }, function(answer)
            if answer and vim.trim(answer) ~= "" then
                free_name(dir, M._resource_name(answer), callback)
            end
        end)
    end)
end

--- The jar of the SDK's cmdline-tools whose manifest pulls in the converter.
---@return string|nil
function M.converter_jar()
    local sdk = android.detect_android_sdk(true)
    if not sdk then
        return nil
    end
    local jar = { "lib", "lint-classpath.jar" }
    local latest = vim.fs.joinpath(sdk, "cmdline-tools", "latest", unpack(jar))
    if vim.uv.fs_stat(latest) then
        return latest
    end
    -- Installed under a version number instead.
    return vim.fn.glob(vim.fs.joinpath(sdk, "cmdline-tools", "*", unpack(jar)), false, true)[1]
end

--- Run one of droid's Java programs from its source, which a JDK can do.
---@param program string file name in java/
---@param options string[] for java itself
---@param args string[]
---@param what string what failed, for the message
---@param callback fun(stdout: string, stderr: string) not called on failure, which is notified
local function run_java(program, options, args, what, callback)
    local java = require("droid.lsp.shared.jre").find_java(require("droid.config").get().lsp.jre_path)
    if not java then
        fail(what .. ": this needs a JDK. Install one, or set $JAVA_HOME")
        return
    end
    local source = vim.api.nvim_get_runtime_file("java/" .. program, false)[1]
    local cmd = vim.iter({ java, "-Djava.awt.headless=true", options, source, args }):flatten():totable()
    vim.system(cmd, {}, function(result)
        vim.schedule(function()
            local messages = vim.trim(result.stderr or "")
            if result.code ~= 0 or (result.stdout or "") == "" then
                fail(what .. ": " .. (messages ~= "" and messages or "java failed"))
                return
            end
            callback(result.stdout, messages)
        end)
    end)
end

--- Convert an SVG to vector drawable XML.
---@param svg string
---@param callback fun(xml: string, warnings: string)
local function convert(svg, callback)
    local jar = M.converter_jar()
    if not jar then
        fail "Converting an SVG needs the Android SDK command-line tools. Install them with :DroidSdk install cmdline-tools/latest"
        return
    end
    run_java("SvgToVector.java", { "-cp", jar }, { svg }, "SVG not converted", callback)
end

--- Save an image into the drawable folder of every density.
---@param image string
---@param res string
---@param file string name with extension
local function save_densities(image, res, file)
    run_java("DensityImages.java", {}, { image, res, file }, "Density images not created", function(size)
        local where = vim.fs.joinpath(vim.fn.fnamemodify(res, ":."), "drawable-{mdpi,hdpi,xhdpi,xxhdpi,xxxhdpi}", file)
        vim.notify(("Saved %s, %s dp"):format(where, size), vim.log.levels.INFO)
    end)
end

---@param dir string
---@param file string name with extension
---@param write fun(path: string): boolean?, string? writes the file, or returns the error
---@param warnings? string
local function save(dir, file, write, warnings)
    vim.fn.mkdir(dir, "p")
    local path = vim.fs.joinpath(dir, file)
    local ok, err = write(path)
    if not ok then
        fail(("Could not save %s: %s"):format(path, err))
        return
    end
    local message = "Saved " .. vim.fn.fnamemodify(path, ":.")
    if warnings and warnings ~= "" then
        vim.notify(message .. ", but parts of the SVG did not convert:\n" .. warnings, vim.log.levels.WARN)
    else
        vim.notify(message, vim.log.levels.INFO)
    end
end

--- Ask for the module when there are several, then put the image in it.
---@param image string
---@param root string
---@param folder "drawable"|"raw"
---@param how "copy"|"vector"|"densities"
local function add(image, root, folder, how)
    local modules = M._modules(root)
    if #modules == 0 then
        fail("No Gradle module found in " .. root)
        return
    end
    local function add_to(module)
        if not module then
            return
        end
        local dir = vim.fs.joinpath(res_dir(module.dir), folder)
        local stem, ext = M._split(image)
        free_name(dir, M._resource_name(stem), function(name)
            if how == "densities" then
                save_densities(image, vim.fs.dirname(dir), name .. "." .. ext)
            elseif how == "vector" then
                convert(image, function(xml, warnings)
                    save(dir, name .. ".xml", function(path)
                        local file, err = io.open(path, "wb")
                        if not file then
                            return nil, err
                        end
                        local ok, write_err = file:write(xml)
                        file:close()
                        return ok ~= nil, write_err
                    end, warnings)
                end)
            else
                save(dir, name .. "." .. ext, function(path)
                    return vim.uv.fs_copyfile(image, path, { excl = true })
                end)
            end
        end)
    end
    if #modules == 1 then
        add_to(modules[1])
        return
    end
    vim.schedule(function()
        vim.ui.select(modules, {
            prompt = "Select module for the image:",
            format_item = function(module)
                return module.path
            end,
        }, add_to)
    end)
end

--- Command that opens the system's file dialog and prints the picked path, or
--- nil when there is none, such as over SSH.
---@return string[]|nil
local function dialog_command()
    local extensions = vim.list_extend({ "svg" }, DRAWABLE)
    local patterns = {}
    for _, ext in ipairs(extensions) do
        table.insert(patterns, "*." .. ext)
    end
    if vim.fn.has "win32" == 1 then
        local script = "[Console]::OutputEncoding = [Text.Encoding]::UTF8; Add-Type -AssemblyName System.Windows.Forms; "
            .. "$d = New-Object System.Windows.Forms.OpenFileDialog; $d.Filter = 'Images|%s'; "
            .. "if ($d.ShowDialog() -eq 'OK') { $d.FileName } else { exit 1 }"
        return { "powershell", "-NoProfile", "-STA", "-Command", script:format(table.concat(patterns, ";")) }
    end
    if vim.fn.has "mac" == 1 then
        if vim.env.SSH_CONNECTION then
            return nil
        end
        return {
            "osascript",
            "-e",
            'POSIX path of (choose file with prompt "Select an image" of type {"public.image"})',
        }
    end
    if not vim.env.DISPLAY and not vim.env.WAYLAND_DISPLAY then
        return nil
    end
    -- Both match case-sensitively, and cameras write .JPG.
    local filter = table.concat(patterns, " ") .. " " .. table.concat(patterns, " "):upper()
    if vim.fn.executable "zenity" == 1 then
        return { "zenity", "--file-selection", "--title=Select an image", "--file-filter=Images | " .. filter }
    end
    if vim.fn.executable "kdialog" == 1 then
        return { "kdialog", "--getopenfilename", vim.fn.expand "~", "Images (" .. filter .. ")" }
    end
    return nil
end

--- Let the user pick a file: in the system's dialog, or by typing its path
--- where there is no dialog.
---@param callback fun(path: string) not called when the user cancels
local function pick_file(callback)
    local function ask()
        vim.ui.input({ prompt = "Image: ", completion = "file" }, function(answer)
            answer = answer and vim.trim(answer) or ""
            if answer ~= "" then
                callback(vim.fs.normalize(vim.fn.fnamemodify(answer, ":p")))
            end
        end)
    end
    local cmd = dialog_command()
    if not cmd then
        ask()
        return
    end
    vim.system(cmd, { text = true }, function(result)
        vim.schedule(function()
            local path = (result.stdout or ""):gsub("[\r\n]+$", "")
            if result.code == 0 and path ~= "" then
                callback(vim.fs.normalize(path))
            elseif result.code ~= 0 and result.code ~= 1 then
                -- 1 is the user cancelling.
                ask()
            end
        end)
    end)
end

--- Pick an image and add it to a module's resources.
function M.pick()
    local root = vim.fs.root(0, SETTINGS_FILES) or android.find_project_root()
    if not root then
        fail "No Gradle project found. Open a file of the project first"
        return
    end
    root = vim.fs.normalize(root)
    pick_file(function(image)
        local stat = vim.uv.fs_stat(image)
        if not stat or stat.type ~= "file" then
            fail("Not a file: " .. image)
            return
        end
        local _, ext = M._split(image)
        if ext == "svg" then
            -- Gradle rejects an SVG in res/drawable, so one that stays as it
            -- is goes to res/raw, where image libraries can load it.
            local vector = "Convert to vector XML (res/drawable)"
            local keep = "Keep as SVG (res/raw)"
            vim.ui.select({ vector, keep }, { prompt = "Convert this SVG?" }, function(choice)
                if choice then
                    add(image, root, choice == vector and "drawable" or "raw", choice == vector and "vector" or "copy")
                end
            end)
        elseif ext == "png" or ext == "jpg" or ext == "jpeg" then
            local as_is = "Put as is (res/drawable)"
            local densities = "Create density images (res/drawable-mdpi to -xxxhdpi)"
            vim.ui.select({ as_is, densities }, { prompt = "How to add this image?" }, function(choice)
                if choice then
                    add(image, root, "drawable", choice == densities and "densities" or "copy")
                end
            end)
        elseif ext == "9.png" or vim.tbl_contains(DRAWABLE, ext) then
            -- The JDK cannot scale these, or scaling would break them.
            add(image, root, "drawable", "copy")
        else
            fail(
                ("Android has no drawable of type .%s. Pick one of: svg, %s"):format(ext, table.concat(DRAWABLE, ", "))
            )
        end
    end)
end

return M
