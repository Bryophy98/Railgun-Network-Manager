-- ============================================================================
-- CRAFTING MANAGER API (isItemCrafting Completion Check + 60s Cooldown)
-- Save as: crafter/apis/crafting_manager.lua
-- ============================================================================

local storage   = require("apis.storage")
local ae2_guard = require("apis.ae2_guard")

local crafting_manager = {}

local MY_DIMENSION       = "crafter"
local proxyTargetId      = nil
local me                 = nil
local chatBox            = nil
local craftableExports   = {}
local CHECK_COOLDOWN_SEC = 60

local function persistData()
    storage.save("craftable_exports.dat", craftableExports)
end

local function broadcastChat(message)
    print(message)
    if chatBox then
        pcall(function()
            if chatBox.sendMessage then chatBox.sendMessage(message)
            elseif chatBox.say then chatBox.say(message) end
        end)
    end
end

function crafting_manager.init(meRef, chatRef, dimName)
    me               = meRef
    chatBox          = chatRef
    MY_DIMENSION     = dimName or "crafter"

    local raw        = storage.load("craftable_exports.dat") or {}
    craftableExports = {}

    for itemKey, data in pairs(raw) do
        craftableExports[itemKey] = {
            targetStock = tonumber(data.targetStock) or 0,
            batchSize   = tonumber(data.batchSize) or 1,
            status      = data.status or "IDLE",
            lastCheckAt = tonumber(data.lastCheckAt) or 0
        }
    end
    persistData()
end

function crafting_manager.setProxyTarget(id)
    proxyTargetId = id
end

function crafting_manager.setCraftableItem(itemKey, targetStock, batchSize)
    local existing = craftableExports[itemKey]
    craftableExports[itemKey] = {
        targetStock = tonumber(targetStock) or 0,
        batchSize   = tonumber(batchSize) or 1,
        status      = existing and existing.status or "IDLE",
        lastCheckAt = existing and existing.lastCheckAt or 0
    }
    persistData()
    broadcastChat(string.format("§a[CraftConfig] Rule saved: %s (Target: %d, Batch: %d)", itemKey, tonumber(targetStock) or 0, tonumber(batchSize) or 1))
end

function crafting_manager.removeCraftableItem(itemKey)
    if craftableExports[itemKey] then
        craftableExports[itemKey] = nil
        persistData()
        broadcastChat(string.format("§c[CraftConfig] Rule removed: %s", itemKey))
    end
end

function crafting_manager.handleConfigSync(data)
    if not data then return end
    local act = data.action
    if act == "ADD_CRAFT" then
        crafting_manager.setCraftableItem(data.item, data.targetStock, data.batchSize)
    elseif act == "REMOVE_CRAFT" then
        crafting_manager.removeCraftableItem(data.item)
    end
end

function crafting_manager.checkCraftables()
    if not ae2_guard.isOnline(me, chatBox, MY_DIMENSION) then return end
    if next(craftableExports) == nil then return end

    local now   = os.epoch("local") / 1000
    local dirty = false

    -- 1. Check any CRAFTING rules whose 60-second cooldown has elapsed using isItemCrafting()
    for itemKey, data in pairs(craftableExports) do
        if data.status == "CRAFTING" and (now - (data.lastCheckAt or 0)) >= CHECK_COOLDOWN_SEC then
            data.lastCheckAt = now
            dirty = true

            local ok, active, err = pcall(function()
                return me.isItemCrafting({ name = itemKey })
            end)

            if ok and active == false and not err then
                broadcastChat(string.format("§a[Craft Complete] %s finished crafting.", itemKey))
                data.status = "IDLE"
            elseif not ok or err then
                print(string.format("[Craft Check Warning] %s: %s", itemKey, tostring(err or active)))
            end
        end
    end

    -- 2. Only call listCraftableItems() if at least one rule is currently IDLE
    local hasIdleRule = false
    for _, data in pairs(craftableExports) do
        if data.status == "IDLE" then
            hasIdleRule = true
            break
        end
    end

    if hasIdleRule then
        local ok, list = pcall(function() return me.listCraftableItems() end)
        if ok and type(list) == "table" then
            local stockMap   = {}
            local patternMap = {}
            for _, item in ipairs(list) do
                if item and item.name then
                    stockMap[item.name]   = tonumber(item.amount or item.count) or 0
                    patternMap[item.name] = (item.isCraftable ~= false)
                end
            end

            for itemKey, data in pairs(craftableExports) do
                if data.status == "IDLE" then
                    local amount     = stockMap[itemKey] or 0
                    local hasPattern = patternMap[itemKey]

                    if amount < data.targetStock then
                        if not hasPattern then
                            if (now - (data.lastCheckAt or 0)) >= CHECK_COOLDOWN_SEC then
                                broadcastChat(string.format("§c[Craft Warning] No pattern in AE2 for %s", itemKey))
                                data.lastCheckAt = now
                                dirty = true
                            end
                        else
                            local craftOk, err = pcall(function()
                                return me.craftItem({ name = itemKey, count = data.batchSize })
                            end)
                            if craftOk then
                                data.status      = "CRAFTING"
                                data.lastCheckAt = now
                                dirty = true
                                broadcastChat(string.format("§6[Crafting Trigger] %s low (%d/%d). Initiating batch of %d...", itemKey, amount, data.targetStock, data.batchSize))
                            else
                                data.lastCheckAt = now
                                dirty = true
                                broadcastChat(string.format("§4[Craft Error] %s: %s", itemKey, tostring(err)))
                            end
                        end
                    end
                end
            end
        end
    end

    if dirty then persistData() end
end

function crafting_manager.getCraftablesList()
    if not ae2_guard.isOnline(me, chatBox, MY_DIMENSION) then return {} end
    local success, craftables = pcall(function() return me.listCraftableItems() end)
    if not success or not craftables then return {} end

    local cleanList = {}
    for _, item in ipairs(craftables) do
        if item and item.name and item.isCraftable ~= false then
            table.insert(cleanList, {
                name        = item.name,
                count       = item.amount or item.count or 0,
                displayName = item.displayName or item.name
            })
        end
    end
    return cleanList
end

function crafting_manager.getRulesList()
    local list = {}
    for itemKey, data in pairs(craftableExports) do
        table.insert(list, {
            item        = tostring(itemKey),
            targetStock = tonumber(data.targetStock) or 0,
            batchSize   = tonumber(data.batchSize) or 0,
            status      = tostring(data.status or "IDLE")
        })
    end
    return list
end

return crafting_manager
