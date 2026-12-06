local Updater = {}

local DEFAULT_REPOSITORY = "sankaku789/CCtweaked-RailwayAnnouncementSystem"
local DEFAULT_REF = "main"
local DEFAULT_COOLDOWN_HOURS = 48
local DEFAULT_STATE_PATH = "/.updater_state"
local DEFAULT_VERSION_PATH = "/VERSION"
local USER_AGENT = "CCtweaked-RailwayAnnouncementSystem-Updater"

local function trim(value)
    if type(value) ~= "string" then
        return ""
    end
    return (value:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function defaultNow()
    return os.epoch("utc")
end

local function defaultExists(path)
    return type(fs) == "table" and type(fs.exists) == "function" and fs.exists(path) and not fs.isDir(path)
end

local function defaultReadFile(path)
    if not defaultExists(path) then
        return nil
    end

    local handle = fs.open(path, "r")
    if not handle then
        return nil
    end

    local content = handle.readAll()
    handle.close()
    return content
end

local function defaultWriteFile(path, content)
    local handle = fs.open(path, "w")
    if not handle then
        return false, "Could not open file for writing: " .. tostring(path)
    end

    handle.write(content)
    handle.close()
    return true
end

local function defaultHttpGet(url)
    if type(http) ~= "table" or type(http.get) ~= "function" then
        return nil, "HTTP API unavailable"
    end

    local response, err = http.get(url, {
        ["User-Agent"] = USER_AGENT,
    })
    if not response then
        return nil, tostring(err or "HTTP request failed")
    end

    local body = response.readAll()
    response.close()
    return body, nil
end

local function defaultRunInstaller(script, ref)
    local chunk, loadErr = load(script, "=updater_install.lua")
    if not chunk then
        return false, "Failed to load installer: " .. tostring(loadErr)
    end

    local ok, runErr = pcall(chunk, ref)
    if not ok then
        return false, "Installer failed: " .. tostring(runErr)
    end

    return true, nil
end

local function serializeState(state)
    if type(textutils) == "table" and type(textutils.serialize) == "function" then
        return textutils.serialize(state)
    end

    return ("{ lastCheckedAt = %s, installedVersion = %q }\n"):format(
        tostring(state.lastCheckedAt or 0),
        tostring(state.installedVersion or "")
    )
end

local function unserializeState(raw)
    if type(raw) ~= "string" or raw == "" then
        return nil
    end

    if type(textutils) == "table" and type(textutils.unserialize) == "function" then
        local parsed = textutils.unserialize(raw)
        if type(parsed) == "table" then
            return parsed
        end
    end

    local chunk = load("return " .. raw, "=updater_state", "t", {})
    if not chunk then
        return nil
    end

    local ok, parsed = pcall(chunk)
    if ok and type(parsed) == "table" then
        return parsed
    end

    return nil
end

local function rawUrl(repository, ref, path)
    return ("https://raw.githubusercontent.com/%s/%s/%s"):format(repository, ref, path)
end

-- function: Check remote VERSION with cooldown and run install.lua when an update is available.
function Updater.checkAndUpdate(options)
    options = type(options) == "table" and options or {}

    if options.enabled == false then
        return { status = "disabled" }
    end

    local repository = type(options.repository) == "string" and options.repository ~= ""
        and options.repository or DEFAULT_REPOSITORY
    local ref = type(options.ref) == "string" and options.ref ~= ""
        and options.ref or DEFAULT_REF
    local cooldownHours = tonumber(options.cooldownHours)
    if cooldownHours == nil or cooldownHours < 0 then
        cooldownHours = DEFAULT_COOLDOWN_HOURS
    end
    local cooldownMs = cooldownHours * 3600 * 1000

    local statePath = options.statePath or DEFAULT_STATE_PATH
    local versionPath = options.versionPath or DEFAULT_VERSION_PATH
    local nowFn = options.now or defaultNow
    local readFile = options.readFile or defaultReadFile
    local writeFile = options.writeFile or defaultWriteFile
    local httpGet = options.httpGet or defaultHttpGet
    local runInstaller = options.runInstaller or defaultRunInstaller
    local logFn = options.log or print

    local currentTime = nowFn()
    local state = unserializeState(readFile(statePath)) or {}
    local lastCheckedAt = tonumber(state.lastCheckedAt)

    if lastCheckedAt ~= nil and cooldownMs > 0 then
        local elapsedMs = currentTime - lastCheckedAt
        if elapsedMs >= 0 and elapsedMs < cooldownMs then
            return {
                status = "skipped_cooldown",
                remainingMs = cooldownMs - elapsedMs,
                installedVersion = state.installedVersion,
            }
        end
    end

    local remoteRaw, versionErr = httpGet(rawUrl(repository, ref, "VERSION"))
    if not remoteRaw then
        logFn("[Updater] Version check skipped: " .. tostring(versionErr))
        return {
            status = "error",
            reason = tostring(versionErr),
        }
    end

    local remoteVersion = trim(remoteRaw)
    if remoteVersion == "" then
        logFn("[Updater] Version check skipped: empty remote VERSION")
        return {
            status = "error",
            reason = "empty remote VERSION",
        }
    end

    local localVersion = trim(readFile(versionPath) or "")
    if localVersion == "" and type(state.installedVersion) == "string" then
        localVersion = trim(state.installedVersion)
    end

    if localVersion ~= "" and localVersion == remoteVersion then
        writeFile(statePath, serializeState({
            lastCheckedAt = currentTime,
            installedVersion = remoteVersion,
        }))
        return {
            status = "up_to_date",
            version = remoteVersion,
        }
    end

    logFn(("[Updater] Update available (%s -> %s). Downloading installer..."):format(
        localVersion ~= "" and localVersion or "unknown",
        remoteVersion
    ))

    local installerScript, installDownloadErr = httpGet(rawUrl(repository, ref, "install.lua"))
    if not installerScript or installerScript == "" then
        logFn("[Updater] Failed to download install.lua: " .. tostring(installDownloadErr))
        return {
            status = "error",
            reason = tostring(installDownloadErr or "empty install.lua"),
        }
    end

    local installed, installErr = runInstaller(installerScript, ref)
    if not installed then
        logFn("[Updater] Update failed: " .. tostring(installErr))
        return {
            status = "error",
            reason = tostring(installErr),
        }
    end

    writeFile(statePath, serializeState({
        lastCheckedAt = nowFn(),
        installedVersion = remoteVersion,
    }))

    logFn("[Updater] Updated runtime to " .. remoteVersion)
    return {
        status = "updated",
        previousVersion = localVersion ~= "" and localVersion or nil,
        version = remoteVersion,
    }
end

return Updater
