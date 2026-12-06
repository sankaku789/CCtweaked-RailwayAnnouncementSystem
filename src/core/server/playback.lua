local Protocol = require("core.protocol")

local PlaybackServer = {}
PlaybackServer.__index = PlaybackServer

local SEEN_TERMINAL_RETENTION_MS = 5 * 60 * 1000

local TERMINAL_ACTIONS = {
    [Protocol.ACTION.PLAY_COMPLETED] = true,
    [Protocol.ACTION.PLAY_INTERRUPTED] = true,
    [Protocol.ACTION.PLAY_CANCELLED] = true,
    [Protocol.ACTION.PLAY_FAILED] = true,
    [Protocol.ACTION.PLAY_EXPIRED] = true,
    [Protocol.ACTION.PLAY_REJECTED] = true,
}

local function now()
    return os.epoch("utc")
end

local function priorityOf(request)
    return tonumber(request.priority) or 0
end

local function requestLabel(request)
    return tostring(request.label or request.requestId)
end

-- function: Create the authoritative playback server and global queue.
function PlaybackServer.new(options)
    local self = setmetatable({
        player = options.player,
        logger = options.logger,
        guidance = options.guidance,
        assets = options.assets,
        groupId = options.groupId,
        instanceId = options.instanceId,
        queue = {},
        sequence = 0,
        current = nil,
        seen = {},
    }, PlaybackServer)

    if self.guidance then
        self.guidance:setPlaybackServer(self)
    end
    return self
end

-- function: Reply through local event transport or rednet.
function PlaybackServer:_reply(clientId, action, payload)
    local message = Protocol.message(self.groupId, action, payload, self.instanceId)

    if tonumber(clientId) == os.getComputerID() then
        os.queueEvent(Protocol.PLAYBACK_EVENT, message)
        return true
    end

    local ok = pcall(rednet.send, clientId, message, Protocol.REDNET_PROTOCOL)
    return ok
end

-- function: Store the latest lifecycle state for request deduplication.
function PlaybackServer:_rememberSeen(key, action, payload)
    self.seen[key] = {
        action = action,
        payload = payload,
        updatedAt = now(),
    }
end

-- function: Drop old terminal dedupe states while retaining queued/active requests.
function PlaybackServer:_pruneSeen()
    local current = now()
    for key, state in pairs(self.seen) do
        if TERMINAL_ACTIONS[state.action]
            and current - (tonumber(state.updatedAt) or current) > SEEN_TERMINAL_RETENTION_MS
        then
            self.seen[key] = nil
        end
    end
end

-- function: Validate a client playback request without interpreting railway type.
function PlaybackServer:_validate(sourceId, request)
    if type(request) ~= "table" then
        return false, "request must be a table"
    end
    if type(request.requestId) ~= "string" or request.requestId == "" then
        return false, "requestId is required"
    end
    if type(request.segments) ~= "table" or #request.segments == 0 then
        return false, "segments are required"
    end
    if tonumber(sourceId) == nil then
        return false, "sourceId is invalid"
    end
    return true
end

-- function: Return the highest-priority oldest server-received queued item.
function PlaybackServer:_bestIndex()
    local bestIndex = nil
    local bestPriority = nil
    local bestSequence = nil

    for index, request in ipairs(self.queue) do
        local priority = priorityOf(request)
        local sequence = tonumber(request.serverSequence) or math.huge
        if bestIndex == nil
            or priority > bestPriority
            or (priority == bestPriority and sequence < bestSequence)
        then
            bestIndex = index
            bestPriority = priority
            bestSequence = sequence
        end
    end

    return bestIndex
end

-- function: Remove a queued guidance bell superseded by normal work or policy.
function PlaybackServer:_dropQueuedGuidanceBelow(priority)
    priority = tonumber(priority) or 0

    for index = #self.queue, 1, -1 do
        local request = self.queue[index]
        if request.internalGuidance == true and priority > priorityOf(request) then
            table.remove(self.queue, index)
            if self.guidance then
                self.guidance:onPlaybackFinished(request, false, now())
            end
        end
    end
end

-- function: Add one request to the authoritative queue.
function PlaybackServer:_enqueue(request)
    if request.internalGuidance ~= true then
        self:_dropQueuedGuidanceBelow(priorityOf(request))
    end

    self.sequence = self.sequence + 1
    request.serverSequence = self.sequence
    self.queue[#self.queue + 1] = request
    os.queueEvent(Protocol.SERVER_QUEUE_EVENT)

    if self.current and priorityOf(request) > priorityOf(self.current) then
        self.player:interruptBelow(priorityOf(request))
    end
end

-- function: Submit a client request, deduplicating by source and request ID.
function PlaybackServer:submit(sourceId, request)
    self:_pruneSeen()

    sourceId = tonumber(sourceId)
    local valid, reason = self:_validate(sourceId, request)
    if not valid then
        if sourceId then
            self:_reply(sourceId, Protocol.ACTION.PLAY_REJECTED, {
                requestId = type(request) == "table" and request.requestId or nil,
                reason = reason,
            })
        end
        return false
    end

    local seenKey = ("%s:%s"):format(tostring(sourceId), request.requestId)
    local seen = self.seen[seenKey]
    if seen then
        self:_reply(sourceId, seen.action or Protocol.ACTION.PLAY_ACCEPTED, seen.payload or {
            requestId = request.requestId,
            duplicate = true,
        })
        return true
    end

    local resolvedSegments = request.segments
    if self.assets then
        local assetError
        resolvedSegments, assetError = self.assets:resolveSegments(sourceId, request.segments)
        if not resolvedSegments then
            self:_reply(sourceId, Protocol.ACTION.PLAY_REJECTED, {
                requestId = request.requestId,
                reason = assetError,
            })
            return false
        end
    end

    local queued = {
        requestId = request.requestId,
        sourceId = sourceId,
        priority = tonumber(request.priority) or 0,
        createdAt = tonumber(request.createdAt) or now(),
        expiresAt = tonumber(request.expiresAt),
        segments = resolvedSegments,
        label = request.label,
        internalGuidance = false,
    }

    local acceptedPayload = {
        requestId = queued.requestId,
        acceptedAt = now(),
    }
    self:_rememberSeen(seenKey, Protocol.ACTION.PLAY_ACCEPTED, acceptedPayload)

    self:_reply(sourceId, Protocol.ACTION.PLAY_ACCEPTED, acceptedPayload)
    self:_enqueue(queued)
    return true
end

-- function: Submit one server-internal request such as the shared guidance bell.
function PlaybackServer:submitInternal(request)
    if type(request) ~= "table"
        or type(request.requestId) ~= "string"
        or type(request.segments) ~= "table"
        or #request.segments == 0
    then
        return false
    end

    local queued = {
        requestId = request.requestId,
        sourceId = 0,
        priority = tonumber(request.priority) or 0,
        createdAt = tonumber(request.createdAt) or now(),
        expiresAt = tonumber(request.expiresAt),
        segments = request.segments,
        label = request.label,
        internalGuidance = request.internalGuidance == true,
    }
    self:_enqueue(queued)
    return true
end

-- function: Cancel one queued or active request from its owning client.
function PlaybackServer:cancel(sourceId, requestId, reason)
    self:_pruneSeen()

    sourceId = tonumber(sourceId)
    requestId = tostring(requestId or "")
    if not sourceId or requestId == "" then
        return false
    end

    local seenKey = ("%s:%s"):format(tostring(sourceId), requestId)
    local seen = self.seen[seenKey]
    if seen and TERMINAL_ACTIONS[seen.action] then
        self:_reply(sourceId, seen.action, seen.payload or { requestId = requestId })
        return true
    end

    for index = #self.queue, 1, -1 do
        local request = self.queue[index]
        if request.sourceId == sourceId and request.requestId == requestId then
            table.remove(self.queue, index)
            self:_finishClientRequest(request, Protocol.ACTION.PLAY_CANCELLED, {
                requestId = requestId,
                cancelledAt = now(),
                reason = reason,
            })
            if self.guidance then
                self.guidance:notifyStateChanged()
            end
            return true
        end
    end

    if self.current
        and self.current.sourceId == sourceId
        and self.current.requestId == requestId
    then
        self.current.cancelRequested = true
        self.current.superseded = reason == "superseded"
        self.player:interrupt()
        return true
    end

    local payload = {
        requestId = requestId,
        cancelledAt = now(),
        reason = reason,
    }
    self:_rememberSeen(seenKey, Protocol.ACTION.PLAY_CANCELLED, payload)
    self:_reply(sourceId, Protocol.ACTION.PLAY_CANCELLED, payload)
    return true
end

-- function: Interrupt a currently playing guidance bell when policy becomes blocked.
function PlaybackServer:interruptGuidance()
    local changed = false

    for index = #self.queue, 1, -1 do
        local request = self.queue[index]
        if request.internalGuidance == true then
            table.remove(self.queue, index)
            changed = true
            if self.guidance then
                self.guidance:onPlaybackFinished(request, false, now())
            end
        end
    end

    if self.current and self.current.internalGuidance == true then
        self.current.cancelRequested = true
        changed = self.player:interrupt() or changed
    end

    if changed then
        os.queueEvent(Protocol.SERVER_QUEUE_EVENT)
    end
    return changed
end

-- function: Return whether no request is playing or waiting.
function PlaybackServer:isIdle()
    return self.current == nil and #self.queue == 0
end

-- function: Store and send a terminal lifecycle event for a client request.
function PlaybackServer:_finishClientRequest(request, action, payload)
    if request.sourceId == 0 then
        return
    end

    local seenKey = ("%s:%s"):format(tostring(request.sourceId), request.requestId)
    self:_rememberSeen(seenKey, action, payload)
    self:_reply(request.sourceId, action, payload)
end

-- function: Return the next non-expired queued request.
function PlaybackServer:_pop()
    while true do
        local index = self:_bestIndex()
        if not index then
            return nil
        end

        local request = table.remove(self.queue, index)
        if request.expiresAt and request.expiresAt < now() then
            self:_finishClientRequest(request, Protocol.ACTION.PLAY_EXPIRED, {
                requestId = request.requestId,
                expiredAt = now(),
            })
        else
            return request
        end
    end
end

-- function: Wait until the authoritative queue contains a playable request.
function PlaybackServer:_waitNext()
    while true do
        local request = self:_pop()
        if request then
            return request
        end
        os.pullEvent(Protocol.SERVER_QUEUE_EVENT)
    end
end

-- function: Process queued requests sequentially while allowing network-side interruption.
function PlaybackServer:_processQueue()
    while true do
        local request = self:_waitNext()
        self.current = request
        request.cancelRequested = false
        request.superseded = false

        if self.logger and not request.internalGuidance then
            self.logger.info(("Server dispatching: %s priority=%s source=%s request=%s"):format(
                requestLabel(request),
                tostring(request.priority),
                tostring(request.sourceId),
                tostring(request.requestId)
            ))
        end

        local startedAt = nil
        local completed = false
        local ok, result = pcall(function()
            return self.player:playSegments(
                request.segments,
                request.priority,
                function(epoch)
                    startedAt = tonumber(epoch) or now()
                    if self.logger and not request.internalGuidance then
                        self.logger.info(("Server audio started: %s request=%s"):format(
                            requestLabel(request),
                            tostring(request.requestId)
                        ))
                    end
                    if request.sourceId ~= 0 then
                        local payload = {
                            requestId = request.requestId,
                            startedAt = startedAt,
                        }
                        local seenKey = ("%s:%s"):format(
                            tostring(request.sourceId),
                            request.requestId
                        )
                        self:_rememberSeen(seenKey, Protocol.ACTION.PLAY_STARTED, payload)
                        self:_reply(request.sourceId, Protocol.ACTION.PLAY_STARTED, payload)
                    end
                end
            )
        end)

        if ok then
            completed = result == true
        end

        local completedAt = now()
        if self.logger and not request.internalGuidance then
            if not ok then
                self.logger.error(("Server playback failed: %s request=%s reason=%s"):format(
                    requestLabel(request),
                    tostring(request.requestId),
                    tostring(result)
                ))
            elseif completed then
                self.logger.info(("Server playback completed: %s request=%s"):format(
                    requestLabel(request),
                    tostring(request.requestId)
                ))
            elseif request.superseded then
                self.logger.info(("Server playback interrupted: %s request=%s reason=superseded"):format(
                    requestLabel(request),
                    tostring(request.requestId)
                ))
            elseif request.cancelRequested then
                self.logger.info(("Server playback cancelled: %s request=%s"):format(
                    requestLabel(request),
                    tostring(request.requestId)
                ))
            else
                self.logger.warn(("Server playback ended incomplete: %s request=%s"):format(
                    requestLabel(request),
                    tostring(request.requestId)
                ))
            end
        end

        if request.sourceId ~= 0 then
            if not ok then
                self:_finishClientRequest(request, Protocol.ACTION.PLAY_FAILED, {
                    requestId = request.requestId,
                    failedAt = completedAt,
                    reason = tostring(result),
                })
            elseif completed then
                self:_finishClientRequest(request, Protocol.ACTION.PLAY_COMPLETED, {
                    requestId = request.requestId,
                    startedAt = startedAt,
                    completedAt = completedAt,
                })
            elseif request.superseded then
                self:_finishClientRequest(request, Protocol.ACTION.PLAY_INTERRUPTED, {
                    requestId = request.requestId,
                    startedAt = startedAt,
                    interruptedAt = completedAt,
                    reason = "superseded",
                })
            elseif request.cancelRequested then
                self:_finishClientRequest(request, Protocol.ACTION.PLAY_CANCELLED, {
                    requestId = request.requestId,
                    startedAt = startedAt,
                    cancelledAt = completedAt,
                })
            else
                self:_finishClientRequest(request, Protocol.ACTION.PLAY_INTERRUPTED, {
                    requestId = request.requestId,
                    startedAt = startedAt,
                    interruptedAt = completedAt,
                })
            end
        end

        if self.guidance then
            self.guidance:onPlaybackFinished(request, completed, completedAt)
        end

        self.current = nil
        self:_pruneSeen()
        os.queueEvent(Protocol.SERVER_QUEUE_EVENT)
    end
end

-- function: Apply client liveness and embedded guidance state from heartbeat traffic.
function PlaybackServer:observeClientPresence(clientId, payload)
    if not self.guidance then
        return
    end

    local instanceId = type(payload) == "table" and payload.instanceId or nil
    self.guidance:touchClient(clientId, instanceId)
    if type(payload) == "table" and type(payload.guidanceState) == "table" then
        self.guidance:updateClient(clientId, payload.guidanceState, instanceId)
    end
end

-- function: Apply an explicit client guidance state packet.
function PlaybackServer:observeGuidanceState(clientId, state, instanceId)
    if self.guidance then
        self.guidance:updateClient(clientId, state, instanceId)
    end
end

-- function: Receive remote client playback, asset, and guidance traffic.
function PlaybackServer:_monitorNetwork()
    while true do
        local _, senderId, message, protocol = os.pullEvent("rednet_message")
        if protocol == Protocol.REDNET_PROTOCOL and Protocol.matches(message, self.groupId) then
            senderId = tonumber(senderId)
            local payload = message.payload or {}

            if self.assets and self.assets:handles(message.action) then
                self.assets:handle(senderId, message.action, payload)
            elseif message.action == Protocol.ACTION.PLAY_REQUEST then
                self:submit(senderId, payload)
            elseif message.action == Protocol.ACTION.PLAY_CANCEL then
                self:cancel(senderId, payload.requestId, payload.reason)
            elseif message.action == Protocol.ACTION.GUIDANCE_STATE then
                self:observeGuidanceState(senderId, payload, message.instanceId)
            elseif message.action == Protocol.ACTION.CLIENT_PRESENCE then
                self:observeClientPresence(senderId, payload)
            end
        end
    end
end

-- function: Run network intake, global queue processing, and the server guidance service.
function PlaybackServer:run()
    local tasks = {
        function()
            self:_monitorNetwork()
        end,
        function()
            self:_processQueue()
        end,
    }

    if self.guidance then
        tasks[#tasks + 1] = function()
            self.guidance:run()
        end
    end

    parallel.waitForAll(table.unpack(tasks))
end

return PlaybackServer
