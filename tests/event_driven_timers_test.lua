package.path = "./src/?.lua;" .. package.path

local fakeNow = 100000
local nextTimerId = 0
local startedTimers = {}
local cancelledTimers = {}
local queuedEvents = {}
local sleepCalls = {}

os.epoch = function()
    return fakeNow
end

os.getComputerID = function()
    return 42
end

os.startTimer = function(seconds)
    nextTimerId = nextTimerId + 1
    startedTimers[#startedTimers + 1] = {
        id = nextTimerId,
        seconds = seconds,
    }
    return nextTimerId
end

os.cancelTimer = function(timerId)
    cancelledTimers[#cancelledTimers + 1] = timerId
end

os.queueEvent = function(event, ...)
    queuedEvents[#queuedEvents + 1] = { event, ... }
end

sleep = function(seconds)
    sleepCalls[#sleepCalls + 1] = seconds
    fakeNow = fakeNow + math.floor((seconds * 1000) + 0.5)
end

fs = {
    exists = function(path)
        return path == "audio/guidance/bell.dfpwm"
    end,
    isDir = function()
        return false
    end,
    getSize = function()
        return 0
    end,
}

local Scheduler = require("core.client.scheduler")
local GuidanceServer = require("core.server.guidance")
local Coordinator = require("core.client.coordinator")

-- function: Assert equality with a descriptive error message.
local function assertEqual(actual, expected, message)
    if actual ~= expected then
        error(("%s: expected %s, got %s"):format(
            tostring(message),
            tostring(expected),
            tostring(actual)
        ), 2)
    end
end

-- function: Reset shared timer and event spies between test scenarios.
local function resetSpies()
    nextTimerId = 0
    startedTimers = {}
    cancelledTimers = {}
    queuedEvents = {}
    sleepCalls = {}
end

-- 1. Scheduler: periodic stepping computes exact deadlines and idles without polling in APPROACH.
resetSpies()
local queue = { items = {} }
-- function: Append a queued request in tests.
function queue:enqueue(req)
    self.items[#self.items + 1] = req
    return true
end
-- function: Remove queued requests below a priority threshold.
function queue:removeBelow(priority)
    for i = #self.items, 1, -1 do
        if (tonumber(self.items[i].priority) or 0) < priority then
            table.remove(self.items, i)
        end
    end
    return 0
end
-- function: Remove queued requests matching a type set.
function queue:removeTypes(types)
    for i = #self.items, 1, -1 do
        if types[self.items[i].type] then
            table.remove(self.items, i)
        end
    end
    return 0
end

local trackState = { value = "IDLE" }
-- function: Return the current fake track state.
function trackState:get()
    return self.value
end
-- function: Update the fake track state.
function trackState:set(v)
    self.value = v
end

local player = {}
-- function: Record priority interruption calls without side effects.
function player:interruptBelow()
    return false
end

local metadataProvider = {}
-- function: Return static train metadata for scheduler tests.
function metadataProvider:get()
    return { class = "local", destination = "test" }
end
-- function: Ignore metadata invalidation in scheduler tests.
function metadataProvider:invalidate()
end

local scheduler = Scheduler.new({
    config = {
        trackNumber = 1,
        TIMEOUT_TIMING = 0,
        queue = {
            preemptPriority = 2,
            priorities = { approach = 2, departure = 3, next_train = 0, stopped_train = 0 },
            ttlMs = { approach = 30000, departure = 30000, next_train = 10000, stopped_train = 10000 },
        },
        periodic = {
            stopped = {
                enabled = true,
                state = "PLATFORM",
                type = "stopped_train",
                initialDelayMs = 30000,
                intervalMs = 30000,
            },
            nextTrain = {
                enabled = true,
                state = "IDLE",
                type = "next_train",
                initialDelayMs = 60000,
                intervalMs = 60000,
            },
        },
        guidanceBell = { enabled = false, initialDelaySeconds = 7, intervalSeconds = 1, priority = -1 },
    },
    queue = queue,
    trackState = trackState,
    player = player,
    metadataProvider = metadataProvider,
    composer = {},
    departureTiming = { dynamic = false, staticDelaySeconds = 5, fallbackDelaySeconds = 0, leadSeconds = 3 },
})
scheduler.guidanceConfig = { initialDelaySeconds = 7 }

fakeNow = 100000
scheduler:_resetPeriodicTimers()
assertEqual(scheduler:_stepPeriodic(fakeNow), 160000, "IDLE periodic deadline must be 60s ahead")

scheduler:_handleApproach()
assertEqual(scheduler:_stepPeriodic(fakeNow), nil, "APPROACH must have no periodic deadline")

-- 2. Scheduler: monitorDepartureSchedule idles with zero timers, then sets one timer on reservation.
resetSpies()
scheduler:_handleReset()
resetSpies()

local pullCalls = 0
os.pullEvent = function(filter)
    pullCalls = pullCalls + 1
    if pullCalls == 1 then
        assertEqual(filter, "railway_scheduler_departure_wake", "idle departure monitor must wait on wake event without timers")
        assertEqual(#startedTimers, 0, "idle departure monitor must not start any timer")
        scheduler:_handleDeparture()
        return "railway_scheduler_departure_wake"
    elseif pullCalls == 2 then
        assertEqual(#startedTimers, 1, "departure reservation must start exactly one deadline timer")
        assertEqual(startedTimers[1].seconds, 5, "departure timer must match reservation delay")
        fakeNow = fakeNow + 5000
        return "timer", startedTimers[1].id
    elseif pullCalls == 3 then
        assertEqual(filter, "railway_scheduler_departure_wake", "after dispatching departure, monitor must return to zero-timer idle")
        error("STOP_LOOP")
    end
end

local ok, err = pcall(function()
    scheduler:monitorDepartureSchedule()
end)
assert(not ok and tostring(err):find("STOP_LOOP", 1, true), "departure monitor loop test must reach stop sentinel")
assertEqual(#startedTimers, 1, "departure reservation must trigger only one timer across the full cycle")
assertEqual(queue.items[#queue.items].type, "departure", "departure must be enqueued when deadline timer fires")

-- 3. Scheduler: monitorDepartureSchedule cancels its timer on early reset.
resetSpies()
fakeNow = 200000
scheduler:_handleReset()
scheduler:_handleDeparture()
resetSpies()

pullCalls = 0
os.pullEvent = function()
    pullCalls = pullCalls + 1
    if pullCalls == 1 then
        assertEqual(#startedTimers, 1, "reserved departure must start one timer")
        scheduler:_handleReset()
        return "railway_scheduler_departure_wake"
    end
    error("STOP_LOOP")
end

ok, err = pcall(function()
    scheduler:monitorDepartureSchedule()
end)
assert(not ok and tostring(err):find("STOP_LOOP", 1, true), "early reset test must reach stop sentinel")
assertEqual(#cancelledTimers, 1, "early reset must cancel the pending departure timer")
assertEqual(cancelledTimers[1], startedTimers[1].id, "cancelled timer ID must match started timer ID")

-- 4. GuidanceServer: disabled guidance exits immediately; active guidance computes exact wake deadlines.
resetSpies()
local disabledGuidance = GuidanceServer.new({ enabled = false })
disabledGuidance:run()
assertEqual(#sleepCalls, 0, "disabled guidance server must return without sleeping")
assertEqual(#startedTimers, 0, "disabled guidance server must not start timers")

resetSpies()
fakeNow = 300000
local playbackServer = { idle = true, submitted = {} }
-- function: Report whether the fake playback server is idle.
function playbackServer:isIdle()
    return self.idle
end
-- function: Record internal guidance submissions.
function playbackServer:submitInternal(req)
    self.submitted[#self.submitted + 1] = req
    return true
end
-- function: Ignore guidance interruption in wake tests.
function playbackServer:interruptGuidance()
    return true
end

local guidance = GuidanceServer.new({
    enabled = true,
    path = "audio/guidance/bell.dfpwm",
    initialDelaySeconds = 7,
    intervalSeconds = 1,
    priority = -1,
})
guidance:setPlaybackServer(playbackServer)
assertEqual(guidance:_nextWakeAt(fakeNow), 307000, "idle guidance must wake at initialDelay deadline")

-- While a client blocks guidance, wake only at client lease expiry (not 0.05s polling).
queuedEvents = {}
guidance:updateClient(10, { revision = 1, blocked = true }, "boot-1")
assertEqual(#queuedEvents, 1, "blocking client state change must queue one wake event")
assertEqual(guidance:_nextWakeAt(fakeNow), 303501, "blocked guidance must wake at client lease expiry")

-- Identical heartbeat refresh must not emit redundant wake events.
queuedEvents = {}
fakeNow = 301000
guidance:updateClient(10, { revision = 1, blocked = true }, "boot-1")
assertEqual(#queuedEvents, 0, "unchanged heartbeat state must not emit redundant wake event")
assertEqual(guidance:_nextWakeAt(fakeNow), 304501, "lease wake deadline must track latest heartbeat")

-- When unblocked and bell is queued/playing, wake deadline is nil (event-driven completion).
fakeNow = 302000
guidance:updateClient(10, { revision = 2, blocked = false }, "boot-1")
assertEqual(guidance:_nextWakeAt(fakeNow), 309000, "unblocked client must schedule initialDelay wake")
fakeNow = 309000
guidance:_tryQueueBell()
assertEqual(#playbackServer.submitted, 1, "bell must queue when deadline arrives")
assertEqual(guidance:_nextWakeAt(fakeNow), nil, "active bell must sleep without polling until playback finishes")

-- 5. Coordinator: server exits _watchServer immediately; client sleeps until lease deadline.
resetSpies()
fakeNow = 400000
local serverCoord = Coordinator.new({}, nil)
serverCoord.isServer = true
serverCoord:_watchServer()
assertEqual(#sleepCalls, 0, "server coordinator must return from _watchServer without sleeping")

resetSpies()
fakeNow = 400000
local clientCoord = Coordinator.new({}, nil)
clientCoord.isServer = false
clientCoord.serverId = 1
clientCoord.lastServerSeenAt = 400000
local rebootedReason = nil
-- function: Capture client lease-expiry reboot without calling os.reboot.
function clientCoord:_reboot(reason)
    rebootedReason = reason
    error("REBOOTED")
end

ok, err = pcall(function()
    clientCoord:_watchServer()
end)
assert(not ok and tostring(err):find("REBOOTED", 1, true), "client coordinator must reboot when lease expires")
assertEqual(#sleepCalls, 1, "client watchdog must sleep once for the full lease instead of polling every 0.25s")
assert(sleepCalls[1] >= 3.5, "client watchdog sleep must cover the 3.5s lease window")
assert(rebootedReason ~= nil, "client watchdog must provide a reboot reason")

print("event-driven timer tests passed")
