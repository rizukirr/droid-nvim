--- :DroidVersions: the latest versions of libraries and tools, read from the
--- repositories Gradle downloads them from.

local M = {}

local GOOGLE = "https://dl.google.com/dl/android/maven2/"
local CENTRAL = "https://repo1.maven.org/maven2/"
local GRADLE = "https://services.gradle.org/versions/current"

--- Short names for what most projects look up.
M.ALIASES = {
    agp = "com.android.tools.build:gradle",
    compose = "androidx.compose:compose-bom",
    gradle = "gradle",
    kotlin = "org.jetbrains.kotlin:kotlin-gradle-plugin",
    ksp = "com.google.devtools.ksp:symbol-processing-api",
}

---@param version string
---@return boolean
local function is_preview(version)
    local v = version:lower()
    for _, mark in ipairs { "alpha", "beta", "%f[%a]rc", "%f[%a]cr%d", "dev", "snapshot", "eap", "preview", "%-m%d" } do
        if v:find(mark) then
            return true
        end
    end
    return false
end

--- Whether version `a` is older than `b`. A preview is older than its release.
---@param a string
---@param b string
---@return boolean
local function older(a, b)
    local function split(version)
        local release = version:match "^[%d.]+" or ""
        return vim.tbl_map(tonumber, vim.split(release, ".", { plain = true, trimempty = true })),
            version:sub(#release + 1)
    end
    local na, rest_a = split(a)
    local nb, rest_b = split(b)
    for i = 1, math.max(#na, #nb) do
        if (na[i] or 0) ~= (nb[i] or 0) then
            return (na[i] or 0) < (nb[i] or 0)
        end
    end
    if is_preview(a) ~= is_preview(b) then
        return is_preview(a)
    end
    -- alpha09 before alpha10.
    local function pad(rest)
        return (rest:lower():gsub("%d+", function(n)
            return ("%08d"):format(tonumber(n))
        end))
    end
    return pad(rest_a) < pad(rest_b)
end

--- The newest stable version in a maven-metadata.xml, and the newest preview
--- when it is newer than that.
---@param xml string
---@return { stable: string|nil, preview: string|nil }
function M._latest(xml)
    local latest = {}
    for version in xml:gmatch "<version>%s*([^<%s]+)%s*</version>" do
        -- Some old libraries once used a date, such as 20030203.000550.
        if not version:match "^%d%d%d%d%d%d%d%d" then
            local kind = is_preview(version) and "preview" or "stable"
            if not latest[kind] or older(latest[kind], version) then
                latest[kind] = version
            end
        end
    end
    if latest.stable and latest.preview and older(latest.preview, latest.stable) then
        latest.preview = nil
    end
    return latest
end

--- The dependency a line names, as `group:artifact` or in a version catalog's
--- `group = "...", name = "..."` form.
---@param line string
---@return string|nil
function M._artifact(line)
    local group = line:match "%f[%w]group%s*=%s*[\"']([%w_.-]+)[\"']"
    local name = line:match "%f[%w]name%s*=%s*[\"']([%w_.-]+)[\"']"
    if group and name then
        return group .. ":" .. name
    end
    return line:match "[%w_.-]+:[%w_.-]+"
end

---@param url string
---@param callback fun(body: string|nil, missing: boolean|nil) `missing` when the server has no such page
local function fetch(url, callback)
    vim.system({ "curl", "-fsSL", "--max-time", "15", url }, { text = true }, function(result)
        vim.schedule(function()
            callback(result.code == 0 and result.stdout or nil, result.code == 22)
        end)
    end)
end

--- Look one id up and describe the result in a line.
---@param id string
---@param callback fun(line: string, ok: boolean)
local function lookup(id, callback)
    local artifact = M.ALIASES[id:lower()] or id
    if artifact == "gradle" then
        fetch(GRADLE, function(body)
            local version = body and body:match '"version"%s*:%s*"([^"]+)"'
            callback(version and "gradle  " .. version or "gradle: could not reach services.gradle.org", version ~= nil)
        end)
        return
    end
    local group, name = artifact:match "^([%w_.-]+):([%w_.-]+)"
    if not group then
        local names = vim.tbl_keys(M.ALIASES)
        table.sort(names)
        callback(("%s: not a group:artifact, nor one of %s"):format(id, table.concat(names, ", ")), false)
        return
    end
    artifact = group .. ":" .. name

    -- Both, because one may hold an outdated copy: Google Maven has an old KSP.
    local path = group:gsub("%.", "/") .. "/" .. name .. "/maven-metadata.xml"
    local bodies, left, unreachable = {}, 2, false
    for _, repo in ipairs { GOOGLE, CENTRAL } do
        fetch(repo .. path, function(body, missing)
            table.insert(bodies, body)
            unreachable = unreachable or not (body or missing)
            left = left - 1
            if left > 0 then
                return
            end
            local latest = M._latest(table.concat(bodies, "\n"))
            if latest.stable and latest.preview then
                callback(("%s  %s  (preview %s)"):format(artifact, latest.stable, latest.preview), true)
            elseif latest.stable or latest.preview then
                callback(("%s  %s"):format(artifact, latest.stable or latest.preview .. " (preview)"), true)
            elseif unreachable then
                callback(artifact .. ": could not reach Google Maven or Maven Central", false)
            else
                callback(artifact .. ": not on Google Maven or Maven Central", false)
            end
        end)
    end
end

--- Show the latest stable and preview versions of libraries and tools. With no
--- arguments, looks up the dependency on the current line.
---@param ids string[] e.g. { "androidx.compose.ui:ui", "agp", "kotlin" }
function M.show(ids)
    if #ids == 0 then
        local artifact = M._artifact(vim.api.nvim_get_current_line())
        if not artifact then
            vim.notify(
                "Usage: :DroidVersions <group:artifact|agp|kotlin|compose|gradle|ksp>, or put the cursor on a line naming a dependency",
                vim.log.levels.WARN
            )
            return
        end
        ids = { artifact }
    end
    if vim.fn.executable "curl" ~= 1 then
        vim.notify("Looking up versions needs curl", vim.log.levels.ERROR)
        return
    end
    local lines, left, level = {}, #ids, vim.log.levels.INFO
    for i, id in ipairs(ids) do
        lookup(id, function(line, ok)
            lines[i], left = line, left - 1
            level = ok and level or vim.log.levels.WARN
            if left == 0 then
                vim.notify(table.concat(lines, "\n"), level)
            end
        end)
    end
end

return M
