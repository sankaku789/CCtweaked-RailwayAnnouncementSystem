package.path = "./src/?.lua;./src/?/init.lua;" .. package.path

local Updater = require("util.updater")

local HOUR_MS = 3600 * 1000

local function makeHarness(initialFiles, remoteFiles, startTimeMs)
    local files = {}
    for k, v in pairs(initialFiles or {}) do
        files[k] = v
    end

    local currentTime = startTimeMs or (1000 * HOUR_MS)
    local httpCalls = {}
    local installerCalls = {}
    local logs = {}

    local harness = {
        files = files,
        httpCalls = httpCalls,
        installerCalls = installerCalls,
        logs = logs,
        advanceHours = function(hours)
            currentTime = currentTime + (hours * HOUR_MS)
        end,
        options = function(overrides)
            local opts = {
                enabled = true,
                ref = "main",
                cooldownHours = 48,
                statePath = "/.updater_state",
                versionPath = "/VERSION",
                now = function()
                    return currentTime
                end,
                readFile = function(path)
                    return files[path]
                end,
                writeFile = function(path, content)
                    files[path] = content
                    return true
                end,
                httpGet = function(url)
                    httpCalls[#httpCalls + 1] = url
                    local entry = remoteFiles[url]
                    if type(entry) == "function" then
                        return entry(url)
                    end
                    if entry == nil then
                        return nil, "404 Not Found"
                    end
                    return entry, nil
                end,
                runInstaller = function(script, ref)
                    installerCalls[#installerCalls + 1] = { script = script, ref = ref }
                    return true, nil
                end,
                log = function(msg)
                    logs[#logs + 1] = msg
                end,
            }
            for k, v in pairs(overrides or {}) do
                opts[k] = v
            end
            return opts
        end,
    }

    return harness
end

local BASE_URL = "https://raw.githubusercontent.com/sankaku789/CCtweaked-RailwayAnnouncementSystem/main/"

-- 1. Disabled updater does nothing.
do
    local h = makeHarness({}, {})
    local res = Updater.checkAndUpdate(h.options({ enabled = false }))
    assert(res.status == "disabled", "expected disabled")
    assert(#h.httpCalls == 0, "expected no HTTP calls when disabled")
end

-- 2. Up-to-date check records state and skips within 48h cooldown.
do
    local h = makeHarness(
        { ["/VERSION"] = "2026-12-06.1\n" },
        { [BASE_URL .. "VERSION"] = "2026-12-06.1\n" }
    )

    local res1 = Updater.checkAndUpdate(h.options())
    assert(res1.status == "up_to_date", "expected up_to_date")
    assert(#h.httpCalls == 1, "expected 1 HTTP call")
    assert(#h.installerCalls == 0, "expected no installer call")

    h.advanceHours(47)
    local res2 = Updater.checkAndUpdate(h.options())
    assert(res2.status == "skipped_cooldown", "expected skipped_cooldown before 48h")
    assert(#h.httpCalls == 1, "expected no additional HTTP call during cooldown")

    h.advanceHours(1)
    local res3 = Updater.checkAndUpdate(h.options())
    assert(res3.status == "up_to_date", "expected check after 48h")
    assert(#h.httpCalls == 2, "expected 2nd HTTP call after cooldown")
end

-- 3. New version triggers installer and enters cooldown afterward.
do
    local h = makeHarness(
        { ["/VERSION"] = "2026-12-06.1\n" },
        {
            [BASE_URL .. "VERSION"] = "2026-12-08.1\n",
            [BASE_URL .. "install.lua"] = "-- fake installer",
        }
    )

    local res1 = Updater.checkAndUpdate(h.options())
    assert(res1.status == "updated", "expected updated")
    assert(res1.version == "2026-12-08.1", "expected new version")
    assert(#h.installerCalls == 1, "expected installer to run once")
    assert(h.installerCalls[1].ref == "main", "expected ref passed to installer")

    -- Immediate reboot after update must skip via cooldown.
    local res2 = Updater.checkAndUpdate(h.options())
    assert(res2.status == "skipped_cooldown", "expected cooldown immediately after update")
    assert(#h.httpCalls == 2, "expected no HTTP call on immediate reboot")
end

-- 4. Network or installer failure does not lock out future checks.
do
    local h = makeHarness({ ["/VERSION"] = "2026-12-06.1\n" }, {})
    local res1 = Updater.checkAndUpdate(h.options())
    assert(res1.status == "error", "expected error on network failure")
    assert(h.files["/.updater_state"] == nil, "expected state not saved on failure")
end

print("updater_test.lua passed")
