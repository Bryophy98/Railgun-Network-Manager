-- ============================================================================
-- EXPORT SHIPPER API (Supplier Railgun Fulfillment + Queue + 36-Slot Check)
-- Save as: monitor/apis/export_shipper.lua
-- ============================================================================

local storage   = require("apis.storage")
local ae2_guard = require("apis.ae2_guard")

local export_shipper = {}

local MY_DIMENSION    = "unknown"
local localProtocol   = "local_proxy_link"
local me              = nil
local chatBox         = nil
local dimRoutes       = {}
local proxyTargetId   = nil
local fulfilledOrders = {}
local pendingQueue    = {}

local DEFAULT_SLOT_CAP = 36
local MIN_FREE_SLOTS   = 1
local QUEUE_FILE       = "export_queue.dat"

local function chat(msg)
    print(msg)
    if chatBox then
        pcall(function()
            if chatBox.sendMessage then chatBox.sendMessage(msg)
            elseif chatBox.say then chatBox.say(msg) end
        end)
    end
end

local function normalizeDim(dim)
    if type(dim) ~= "string" then return nil end
    local clean = string.lower(dim:match("^%s*(.-)%s*$") or "")
    return clean ~= "" and clean or nil
end

local function getExactStock(itemName, targetNbt, targetFingerprint)
    local ok, items = pcall(function() return me.listItems() end)
    if not ok or type(items) ~= "table" then return 0 end

    local total    = 0
    local wantsNbt = (targetNbt ~= nil and targetNbt ~= "") or (targetFingerprint ~= nil and targetFingerprint ~= "")

    for _, entry in ipairs(items) do
        if entry and entry.name == itemName then
            if wantsNbt then
                if (targetFingerprint and entry.fingerprint == targetFingerprint)
                    or (targetNbt and entry.nbt == targetNbt) then
                    total = total + (tonumber(entry.amount or entry.count) or 0)
                end
            else
                if not entry.nbt or entry.nbt == "" then
                    total = total + (tonumber(entry.amount or entry.count) or 0)
                end
            end
        end
    end
    return total
end

local function saveQueue()
    storage.save(QUEUE_FILE, pendingQueue)
end

local function checkLoaderSlots(targetPeripheral, neededStacks)
    if not targetPeripheral or targetPeripheral == "" then
        return false, 0, DEFAULT_SLOT_CAP, "no_route"
    end
    if not peripheral.isPresent(targetPeripheral) then
        return false, 0, DEFAULT_SLOT_CAP, "peripheral_missing"
    end

    local inv = peripheral.wrap(targetPeripheral)
    if not inv or not inv.list then
        return true, DEFAULT_SLOT_CAP, DEFAULT_SLOT_CAP, "unverified_ok"
    end

    local totalSlots = DEFAULT_SLOT_CAP
    if inv.size then
        local okSize, size = pcall(inv.size)
        if okSize and type(size) == "number" and size > 0 then
            totalSlots = math.min(DEFAULT_SLOT_CAP, size)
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
    if freeSlots <= MIN_FREE_SLOTS or freeSlots < neededStacks then
        return false, freeSlots, totalSlots, "slots_full"
    end
    return true, freeSlots, totalSlots, "ok"
end

local function didExportSucceed(result)
    if type(result) == "number" then
        return result > 0, result
    elseif type(result) == "table" then
        local exported = tonumber(result.amount or result.count or result.exported)
        if exported then
            return exported > 0, exported
        end
        return next(result) ~= nil, result
    elseif type(result) == "boolean" then
        return result, result
    end
    return false, result
end

function export_shipper.init(dimension, meRef, chatRef, routesRef)
    MY_DIMENSION    = normalizeDim(dimension) or "unknown"
    me              = meRef
    chatBox         = chatRef
    dimRoutes       = {}
    if type(routesRef) == "table" then
        for dimKey, periphName in pairs(routesRef) do
            local normKey = normalizeDim(dimKey)
            if normKey then
                dimRoutes[normKey] = periphName
            end
        end
    end
    fulfilledOrders = storage.load("fulfilled_orders.dat") or {}
    pendingQueue    = storage.load(QUEUE_FILE) or {}
    for _, order in ipairs(pendingQueue) do
        local normDim = normalizeDim(order.requestingDim)
        if normDim then
            order.requestingDim = normDim
        end
    end
end

function export_shipper.setProxyTarget(id)
    proxyTargetId = id
end

local function sendReply(targetProxyId, replyType, payload)
    if not proxyTargetId then return end
    payload.targetProxyId = targetProxyId
    payload.type          = replyType
    rednet.send(proxyTargetId, payload, localProtocol)
end

function export_shipper.fulfill(req)
    if not req then return end

    local item          = req.item or (req.data and req.data.item)
    local itemNbt       = req.nbt or (req.data and req.data.nbt)
    local itemFp        = req.fingerprint or (req.data and req.data.fingerprint)
    local batchSize     = tonumber(req.batchSize or (req.data and req.data.batchSize))
    local requestingDim = normalizeDim(req.requestingDim or (req.data and req.data.requestingDim))
    local sourceProxyId = req.sourceProxyId or (req.data and req.data.sourceProxyId)
    local orderId       = req.orderId or (req.data and req.data.orderId)
                          or (requestingDim and item and (requestingDim .. ":" .. tostring(item)))
    local dedupeKey     = req.reqId or (req.data and req.data.reqId) or req.id or orderId

    if not item or not batchSize or not requestingDim then return end

    local now = os.epoch("local") / 1000
    if dedupeKey and fulfilledOrders[dedupeKey] and (now - fulfilledOrders[dedupeKey]) < 120 then
        print(string.format("[Export Dedupe] Packet %s already shipped. Re-sending ACK.", tostring(dedupeKey)))
        sendReply(sourceProxyId, "STOCK_RESPONSE", {
            orderId = orderId, item = item, nbt = itemNbt, fingerprint = itemFp, batchSize = batchSize,
            data    = { orderId = orderId, item = item, nbt = itemNbt, fingerprint = itemFp, batchSize = batchSize }
        })
        return
    end

    for _, queued in ipairs(pendingQueue) do
        if dedupeKey and queued.dedupeKey == dedupeKey then
            print(string.format("[Export Queue] Duplicate packet %s already queued.", tostring(dedupeKey)))
            return
        end
    end

    table.insert(pendingQueue, {
        item          = item,
        nbt           = itemNbt,
        fingerprint   = itemFp,
        batchSize     = batchSize,
        requestingDim = requestingDim,
        sourceProxyId = sourceProxyId,
        orderId       = orderId,
        dedupeKey     = dedupeKey,
        attempts      = 0,
    })
    saveQueue()
    print(string.format("[Export Queue] Queued %s -> %s (depth=%d)", orderId, requestingDim, #pendingQueue))
end

function export_shipper.processQueue()
    if #pendingQueue == 0 then return end
    if not ae2_guard.isOnline(me, chatBox, MY_DIMENSION) then return end

    local now = os.epoch("local") / 1000
    for k, ts in pairs(fulfilledOrders) do
        if (now - ts) > 300 then
            fulfilledOrders[k] = nil
        end
    end

    local remaining  = {}
    local busyRoutes = {}
    local changed    = false

    for _, order in ipairs(pendingQueue) do
        local destDim          = normalizeDim(order.requestingDim)
        local targetPeripheral = destDim and dimRoutes[destDim] or nil

        if not destDim or not targetPeripheral then
            chat(string.format("§4[Export Error] No peripheral route for: %s", tostring(order.requestingDim)))
            changed = true
        elseif busyRoutes[targetPeripheral] then
            table.insert(remaining, order)
        else
            order.requestingDim = destDim
            local amount = getExactStock(order.item, order.nbt, order.fingerprint)
            if amount < order.batchSize then
                chat(string.format("§c[Export Warning] Low stock for %s (%d/%d).", order.orderId, amount, order.batchSize))
                sendReply(order.sourceProxyId, "STOCK_LOW_ACK", {
                    orderId = order.orderId, item = order.item, nbt = order.nbt, fingerprint = order.fingerprint,
                    available = amount, required = order.batchSize,
                    data = { orderId = order.orderId, item = order.item, nbt = order.nbt, fingerprint = order.fingerprint,
                             available = amount, required = order.batchSize }
                })
                changed = true
            else
                local neededStacks = math.max(1, math.ceil(order.batchSize / 64))
                local okSlots, freeSlots, totalSlots, reason = checkLoaderSlots(targetPeripheral, neededStacks)

                if not okSlots then
                    order.attempts = (order.attempts or 0) + 1
                    if order.attempts == 1 or (order.attempts % 20 == 0) then
                        print(string.format("[SlotWait] %s (%s): %d/%d free, need %d (%s)",
                            targetPeripheral, destDim, freeSlots, totalSlots, neededStacks, reason))
                    end
                    table.insert(remaining, order)
                else
                    busyRoutes[targetPeripheral] = true
                    local filter = { name = order.item, count = order.batchSize }
                    if order.nbt and order.nbt ~= "" then filter.nbt = order.nbt end
                    if order.fingerprint and order.fingerprint ~= "" then filter.fingerprint = order.fingerprint end

                    local okCall, exportResult = pcall(function()
                        return me.exportItemToPeripheral(filter, targetPeripheral)
                    end)
                    busyRoutes[targetPeripheral] = nil

                    local exportedOk, exportedInfo = false, exportResult
                    if okCall then
                        exportedOk, exportedInfo = didExportSucceed(exportResult)
                    end

                    if exportedOk then
                        changed = true
                        if order.dedupeKey then
                            fulfilledOrders[order.dedupeKey] = now
                            storage.save("fulfilled_orders.dat", fulfilledOrders)
                        end
                        chat(string.format("§a[Export Success] Dispatched %s to %s", order.orderId, destDim))
                        sendReply(order.sourceProxyId, "STOCK_RESPONSE", {
                            orderId = order.orderId, item = order.item, nbt = order.nbt, fingerprint = order.fingerprint,
                            batchSize = order.batchSize,
                            data = { orderId = order.orderId, item = order.item, nbt = order.nbt, fingerprint = order.fingerprint,
                                     batchSize = order.batchSize }
                        })
                    else
                        order.attempts = (order.attempts or 0) + 1
                        local reasonText = okCall and ("zero_exported:" .. tostring(exportedInfo)) or tostring(exportResult)
                        chat(string.format("§4[Export Error] Push failed: %s (retrying)", reasonText))
                        table.insert(remaining, order)
                    end
                end
            end
        end
    end

    pendingQueue = remaining
    if changed then
        saveQueue()
    end
end

return export_shipper