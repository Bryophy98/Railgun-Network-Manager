-- ============================================================================
-- EXPORT SHIPPER API (Persistent FIFO Queue + Dedupe + 36-Slot Checker)
-- Save as: exporter/apis/export_shipper.lua
-- ============================================================================

local M = {}

local QUEUE_FILE = "data/export_queue.dat"
local PROXY_LOCAL_PROTOCOL = "local_proxy_link"

local state = {
    dimension   = nil,
    me          = nil,
    chatBox     = nil,
    routes      = {},
    routeCaps   = {}, -- optional per-destination slot overrides
    proxyTarget = nil,
    queue       = {},
    seenIds     = {},
    busyRoutes  = {},
    slotCap     = 36, -- current bus/loader slot count
    minFree     = 1,
}

local function saveQueue()
    if not fs.exists("data") then fs.makeDir("data") end
    local payload = {
        queue   = state.queue,
        seenIds = state.seenIds,
    }
    local ok, serialized = pcall(textutils.serialize, payload)
    if not ok or not serialized then return end
    local tmp = QUEUE_FILE .. ".tmp"
    local f = fs.open(tmp, "w")
    if f then
        f.write(serialized)
        f.close()
        if fs.exists(QUEUE_FILE) then fs.delete(QUEUE_FILE) end
        fs.move(tmp, QUEUE_FILE)
    end
end

local function loadQueue()
    if not fs.exists(QUEUE_FILE) then return end
    local f = fs.open(QUEUE_FILE, "r")
    if not f then return end
    local raw = f.readAll()
    f.close()
    local ok, saved = pcall(textutils.unserialize, raw)
    if ok and type(saved) == "table" then
        state.queue   = type(saved.queue) == "table" and saved.queue or {}
        state.seenIds = type(saved.seenIds) == "table" and saved.seenIds or {}
    end
end

local function getOrderKey(msg)
    return tostring(msg.id or msg.reqId or msg.orderId or "")
end

local function getCapForDim(destDim)
    if destDim and state.routeCaps[destDim] then
        return tonumber(state.routeCaps[destDim]) or state.slotCap
    end
    return state.slotCap
end

-- Returns: ok (bool), freeSlots (number), totalSlots (number), reason (string)
local function checkLoaderSlots(loaderName, destDim)
    local cap = getCapForDim(destDim)

    if not loaderName or loaderName == "" then
        return false, 0, cap, "no_route"
    end
    if not peripheral.isPresent(loaderName) then
        return false, 0, cap, "peripheral_missing"
    end

    local inv = peripheral.wrap(loaderName)
    if not inv or not inv.list then
        return true, math.max(0, cap - state.minFree), cap, "unverified_ok"
    end

    local totalSlots = cap
    if inv.size then
        local okSize, size = pcall(inv.size)
        if okSize and type(size) == "number" and size > 0 then
            totalSlots = math.min(cap, size)
        end
    end

    local okList, list = pcall(inv.list)
    if not okList or type(list) ~= "table" then
        return false, 0, totalSlots, "list_error"
    end

    local used = 0
    for _ in pairs(list) do
        used = used + 1
    end

    local freeSlots = math.max(0, totalSlots - used)
    if freeSlots <= state.minFree then
        return false, freeSlots, totalSlots, "slots_full"
    end
    return true, freeSlots, totalSlots, "ok"
end

local function estimateStacksNeeded(order)
    local qty = tonumber(order.batchSize or order.required or order.count) or 1
    local maxStack = tonumber(order.maxStack or 64) or 64
    if maxStack <= 0 then maxStack = 64 end
    return math.max(1, math.ceil(qty / maxStack))
end

local function exportOrderToLoader(order, loaderName)
    if not state.me then
        return false, "no_me_bridge"
    end

    local itemSpec = {
        name  = order.item,
        count = tonumber(order.batchSize or order.required or order.count) or 1,
    }
    if order.nbt then itemSpec.nbt = order.nbt end
    if order.fingerprint then itemSpec.fingerprint = order.fingerprint end

    local ok, result = pcall(function()
        if state.me.exportItemToPeripheral then
            return state.me.exportItemToPeripheral(itemSpec, loaderName)
        elseif state.me.exportItem then
            return state.me.exportItem(itemSpec, loaderName)
        end
        error("no export method on meBridge")
    end)

    if not ok then
        return false, tostring(result)
    end
    return true, result
end

function M.init(dimension, me, chatBox, routes, opts)
    state.dimension = dimension
    state.me        = me
    state.chatBox   = chatBox
    state.routes    = type(routes) == "table" and routes or {}
    if type(opts) == "table" then
        if opts.slotCap then state.slotCap = tonumber(opts.slotCap) or state.slotCap end
        if opts.minFree then state.minFree = tonumber(opts.minFree) or state.minFree end
        if type(opts.routeCaps) == "table" then state.routeCaps = opts.routeCaps end
    end
    loadQueue()
end

function M.setProxyTarget(gatewayId)
    state.proxyTarget = gatewayId
end

function M.fulfill(message)
    if type(message) ~= "table" then return end

    local key = getOrderKey(message)
    if key ~= "" and state.seenIds[key] then
        print(string.format("[Queue] Duplicate %s ignored.", key))
        return
    end

    local destDim = string.lower(tostring(message.requestingDim or message.targetDim or message.senderDim or ""))
    local entry = {
        key           = key ~= "" and key or ("local_" .. os.epoch("local") .. "_" .. math.random(100, 999)),
        orderId       = message.orderId,
        reqId         = message.reqId,
        sourceQueryId = message.sourceQueryId,
        sourceProxyId = message.sourceProxyId,
        targetProxyId = message.targetProxyId,
        requestingDim = destDim,
        item          = message.item,
        nbt           = message.nbt,
        fingerprint   = message.fingerprint,
        batchSize     = message.batchSize,
        required      = message.required,
        attempts      = 0,
        queuedAt      = os.epoch("utc"),
    }

    if key ~= "" then
        state.seenIds[key] = true
    end

    table.insert(state.queue, entry)
    saveQueue()
    print(string.format("[Queue] Enqueued %s -> %s (depth=%d)", tostring(entry.item), destDim, #state.queue))
end

function M.processQueue()
    if #state.queue == 0 then return end

    local remaining = {}

    for _, order in ipairs(state.queue) do
        local destDim = order.requestingDim
        local loaderName = state.routes[destDim]

        if not loaderName then
            print(string.format("[Queue Warn] No route for dim '%s' (order %s); holding.", tostring(destDim), order.key))
            table.insert(remaining, order)
        elseif state.busyRoutes[loaderName] then
            table.insert(remaining, order)
        else
            local okSlots, freeSlots, totalSlots, reason = checkLoaderSlots(loaderName, destDim)
            local neededStacks = estimateStacksNeeded(order)

            if not okSlots or freeSlots < neededStacks then
                order.attempts = (order.attempts or 0) + 1
                if order.attempts == 1 or (order.attempts % 20 == 0) then
                    print(string.format("[SlotWait] %s (%s): %d/%d free, need %d (%s)",
                        loaderName, destDim, freeSlots, totalSlots, neededStacks, reason))
                end
                table.insert(remaining, order)
            else
                state.busyRoutes[loaderName] = true
                local okExport, info = exportOrderToLoader(order, loaderName)
                state.busyRoutes[loaderName] = nil

                if okExport then
                    print(string.format("[Shipped] %s -> %s (%s)", tostring(order.item), destDim, loaderName))
                    if state.proxyTarget then
                        rednet.send(state.proxyTarget, {
                            type          = "STOCK_RESPONSE",
                            id            = order.key,
                            reqId         = order.reqId,
                            orderId       = order.orderId,
                            sourceQueryId = order.sourceQueryId,
                            sourceProxyId = order.sourceProxyId,
                            targetProxyId = order.targetProxyId,
                            requestingDim = destDim,
                            item          = order.item,
                            status        = "EXPORTED",
                        }, PROXY_LOCAL_PROTOCOL)
                    end
                else
                    order.attempts = (order.attempts or 0) + 1
                    print(string.format("[ExportRetry] %s failed (%s); keeping in queue.", order.key, tostring(info)))
                    table.insert(remaining, order)
                end
            end
        end
    end

    state.queue = remaining
    saveQueue()
end

return M