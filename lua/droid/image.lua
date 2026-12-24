--- :DroidImagePicker: pick images in the system's file dialog and add them to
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
---@param callback fun(name: string|nil) nil when the prompt is dismissed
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
            else
                callback(nil)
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
---@param callback fun(stdout: string|nil, stderr: string|nil) nil on failure, which is notified
local function run_java(program, options, args, what, callback)
    local java = require("droid.lsp.shared.jre").find_java(require("droid.config").get().lsp.jre_path)
    if not java then
        fail(what .. ": this needs a JDK. Install one, or set $JAVA_HOME")
        callback(nil)
        return
    end
    local source = vim.api.nvim_get_runtime_file("java/" .. program, false)[1]
    local cmd = vim.iter({ java, "-Djava.awt.headless=true", options, source, args }):flatten():totable()
    vim.system(cmd, {}, function(result)
        vim.schedule(function()
            local messages = vim.trim(result.stderr or "")
            if result.code ~= 0 or (result.stdout or "") == "" then
                fail(what .. ": " .. (messages ~= "" and messages or "java failed"))
                callback(nil)
                return
            end
            callback(result.stdout, messages)
        end)
    end)
end

--- Convert an SVG to vector drawable XML.
---@param svg string
---@param callback fun(xml: string|nil, warnings: string|nil) nil on failure, which is notified
local function convert(svg, callback)
    local jar = M.converter_jar()
    if not jar then
        fail "Converting an SVG needs the Android SDK command-line tools. Install them with :DroidSdk install cmdline-tools/latest"
        callback(nil)
        return
    end
    run_java("SvgToVector.java", { "-cp", jar }, { svg }, "SVG not converted", callback)
end

--- Save an image into the drawable folder of every density.
---@param image string
---@param res string
---@param file string name with extension
---@param done fun(message: string|nil) what was saved, nil on failure
local function save_densities(image, res, file, done)
    run_java("DensityImages.java", {}, { image, res, file }, "Density images not created", function(size)
        local where = vim.fs.joinpath(vim.fn.fnamemodify(res, ":."), "drawable-{mdpi,hdpi,xhdpi,xxhdpi,xxxhdpi}", file)
        done(size and ("Saved %s, %s dp"):format(where, size))
    end)
end

---@param dir string
---@param file string name with extension
---@param write fun(path: string): boolean?, string? writes the file, or returns the error
---@return string|nil message what was saved, nil on failure, which is notified
local function save(dir, file, write)
    vim.fn.mkdir(dir, "p")
    local path = vim.fs.joinpath(dir, file)
    local ok, err = write(path)
    if not ok then
        fail(("Could not save %s: %s"):format(path, err))
        return nil
    end
    return "Saved " .. vim.fn.fnamemodify(path, ":.")
end

---@class droid.ImageJob
---@field image string
---@field folder "drawable"|"raw"
---@field how "copy"|"vector"|"densities"

--- Put one image in a module.
---@param job droid.ImageJob
---@param module { path: string, dir: string }
---@param done fun(message: string|nil, warned: boolean|nil) nil when it was not saved
local function add_one(job, module, done)
    local dir = vim.fs.joinpath(res_dir(module.dir), job.folder)
    local stem, ext = M._split(job.image)
    free_name(dir, M._resource_name(stem), function(name)
        if not name then
            done(nil)
        elseif job.how == "densities" then
            save_densities(job.image, vim.fs.dirname(dir), name .. "." .. ext, done)
        elseif job.how == "vector" then
            convert(job.image, function(xml, warnings)
                local message = xml
                    and save(dir, name .. ".xml", function(path)
                        local file, err = io.open(path, "wb")
                        if not file then
                            return nil, err
                        end
                        local ok, write_err = file:write(xml)
                        file:close()
                        return ok ~= nil, write_err
                    end)
                local warned = message and warnings ~= ""
                done(warned and message .. ", but parts of the SVG did not convert:\n" .. warnings or message, warned)
            end)
        else
            done(save(dir, name .. "." .. ext, function(path)
                return vim.uv.fs_copyfile(job.image, path, { excl = true })
            end))
        end
    end)
end

--- Ask for the module when there are several, then put the images in it.
---@param jobs droid.ImageJob[]
---@param root string
local function add(jobs, root)
    local modules = M._modules(root)
    if #modules == 0 then
        fail("No Gradle module found in " .. root)
        return
    end
    local function add_to(module)
        if not module then
            return
        end
        local saved, level = {}, vim.log.levels.INFO
        -- One at a time: each name is checked against the images before it.
        local function step(i)
            if jobs[i] then
                add_one(jobs[i], module, function(message, warned)
                    table.insert(saved, message)
                    level = warned and vim.log.levels.WARN or level
                    step(i + 1)
                end)
            elseif #jobs == 1 and saved[1] then
                vim.notify(saved[1], level)
            elseif #jobs > 1 then
                table.insert(saved, 1, ("Added %d of %d images to %s"):format(#saved, #jobs, module.path))
                vim.notify(table.concat(saved, "\n"), level)
            end
        end
        step(1)
    end
    if #modules == 1 then
        add_to(modules[1])
        return
    end
    vim.schedule(function()
        vim.ui.select(modules, {
            prompt = #jobs == 1 and "Select module for the image:"
                or ("Select module for the %d images:"):format(#jobs),
            format_item = function(module)
                return module.path
            end,
        }, add_to)
    end)
end

--- Command that opens the system's file dialog and prints the picked paths,
--- one per line, or nil when there is none, such as over SSH.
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
            .. "$d.Multiselect = $true; if ($d.ShowDialog() -eq 'OK') { $d.FileNames } else { exit 1 }"
        return { "powershell", "-NoProfile", "-STA", "-Command", script:format(table.concat(patterns, ";")) }
    end
    if vim.fn.has "mac" == 1 then
        if vim.env.SSH_CONNECTION then
            return nil
        end
        return {
            "osascript",
            "-e",
            'set picked to choose file with prompt "Select images" of type {"public.image"} with multiple selections allowed',
            "-e",
            'set out to ""',
            "-e",
            "repeat with f in picked",
            "-e",
            "set out to out & POSIX path of f & linefeed",
            "-e",
            "end repeat",
            "-e",
            "return out",
        }
    end
    if not vim.env.DISPLAY and not vim.env.WAYLAND_DISPLAY then
        return nil
    end
    -- Both match case-sensitively, and cameras write .JPG.
    local filter = table.concat(patterns, " ") .. " " .. table.concat(patterns, " "):upper()
    if vim.fn.executable "zenity" == 1 then
        return {
            "zenity",
            "--file-selection",
            "--multiple",
            "--separator=\n",
            "--title=Select images",
            "--file-filter=Images | " .. filter,
        }
    end
    if vim.fn.executable "kdialog" == 1 then
        local images = "Images (" .. filter .. ")"
        return { "kdialog", "--multiple", "--separate-output", "--getopenfilename", vim.fn.expand "~", images }
    end
    return nil
end

--- Let the user pick files: in the system's dialog, or by typing one path
--- where there is no dialog.
---@param callback fun(paths: string[]) not called when the user cancels
local function pick_files(callback)
    local function ask()
        vim.ui.input({ prompt = "Image: ", completion = "file" }, function(answer)
            answer = answer and vim.trim(answer) or ""
            if answer ~= "" then
                callback { vim.fs.normalize(vim.fn.fnamemodify(answer, ":p")) }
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
            local paths = {}
            for path in (result.stdout or ""):gmatch "[^\r\n]+" do
                table.insert(paths, vim.fs.normalize(path))
            end
            if result.code == 0 and #paths > 0 then
                callback(paths)
            elseif result.code ~= 0 and result.code ~= 1 then
                -- 1 is the user cancelling.
                ask()
            end
        end)
    end)
end

--- Ask one question about `count` images, or none when there are no such images.
---@param count integer
---@param prompt string
---@param choices string[]
---@param callback fun(choice: string|nil) not called when the question is dismissed
local function ask_about(count, prompt, choices, callback)
    if count == 0 then
        callback(nil)
        return
    end
    vim.schedule(function()
        vim.ui.select(choices, { prompt = prompt }, function(choice)
            if choice then
                callback(choice)
            end
        end)
    end)
end

--- Pick images and add them to a module's resources. Each question is asked
--- once and answers for every picked image it applies to.
function M.pick()
    local root = vim.fs.root(0, SETTINGS_FILES) or android.find_project_root()
    if not root then
        fail "No Gradle project found. Open a file of the project first"
        return
    end
    root = vim.fs.normalize(root)
    pick_files(function(images)
        local jobs, svgs, scalable = {}, {}, {}
        for _, image in ipairs(images) do
            local stat = vim.uv.fs_stat(image)
            local _, ext = M._split(image)
            local job = { image = image, folder = "drawable", how = "copy" }
            if not stat or stat.type ~= "file" then
                fail("Not a file: " .. image)
            elseif ext == "svg" then
                table.insert(svgs, job)
                table.insert(jobs, job)
            elseif ext == "png" or ext == "jpg" or ext == "jpeg" then
                table.insert(scalable, job)
                table.insert(jobs, job)
            elseif ext == "9.png" or vim.tbl_contains(DRAWABLE, ext) then
                -- The JDK cannot scale these, or scaling would break them.
                table.insert(jobs, job)
            else
                fail(
                    ("%s: Android has no drawable of type .%s. Pick one of: svg, %s"):format(
                        vim.fs.basename(image),
                        ext,
                        table.concat(DRAWABLE, ", ")
                    )
                )
            end
        end
        if #jobs == 0 then
            return
        end

        -- Gradle rejects an SVG in res/drawable, so one that stays as it is
        -- goes to res/raw, where image libraries can load it.
        local vector = "Convert to vector XML (res/drawable)"
        local keep = "Keep as SVG (res/raw)"
        local convert_prompt = #svgs == 1 and "Convert this SVG?" or ("Convert these %d SVGs?"):format(#svgs)
        ask_about(#svgs, convert_prompt, { vector, keep }, function(svg_choice)
            for _, job in ipairs(svgs) do
                job.folder = svg_choice == vector and "drawable" or "raw"
                job.how = svg_choice == vector and "vector" or "copy"
            end
            local as_is = "Put as is (res/drawable)"
            local densities = "Create density images (res/drawable-mdpi to -xxxhdpi)"
            local add_prompt = #scalable == 1 and "How to add this image?"
                or ("How to add these %d PNG/JPEG images?"):format(#scalable)
            ask_about(#scalable, add_prompt, { as_is, densities }, function(choice)
                for _, job in ipairs(scalable) do
                    job.how = choice == densities and "densities" or "copy"
                end
                add(jobs, root)
            end)
        end)
    end)
end

return M
