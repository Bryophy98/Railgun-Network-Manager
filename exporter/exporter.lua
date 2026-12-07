-- ============================================================================
-- EXPORTER PC (Dedicated Railgun Shipper + Persistent Queue Loop)
-- Save as: exporter/exporter.lua
-- ============================================================================

local wizard         = require("wizard")
local export_shipper = require("apis.export_shipper")
local dash           = require("apis.node_dashboard")

local config = wizard.load(true)
if not config then
    wizard.run(true, "EXPORTER")
    config = wizard.load(true)
end

local MY_DIMENSION = config.dimension
local dimRoutes    = config.routes

local PROXY_LOCAL_PROTOCOL = "local_proxy_link"

if not fs.exists("data") then fs.makeDir("data") end

local gatewayProxyId = nil
if fs.exists("data/exporter_gateway.dat") then
    local f = fs.open("data/exporter_gateway.dat", "r")
    gatewayProxyId = tonumber(f.readAll())
    f.close()
end

local me      = peripheral.find("meBridge")
local chatBox = peripheral.find("chatBox")

dash.init(
    "EXPORTER: " .. MY_DIMENSION:upper(),
    string.format("PC #%d | GW: %s | ME: %s", os.computerID(), tostring(gatewayProxyId or "Seeking"), me and "OK" or "Missing")
)
_G.print = dash.log

if not me then dash.log("[Warning] ME Bridge peripheral not found!") end
if not chatBox then dash.log("[Warning] Chat Box peripheral not found!") end

if peripheral.getType("bottom") == "modem" then
    rednet.open("bottom")
else
    peripheral.find("modem", function(name) rednet.open(name) end)
end

if gatewayProxyId then
    rednet.send(gatewayProxyId, { type = "REGISTER_EXPORTER" }, PROXY_LOCAL_PROTOCOL)
else
    rednet.broadcast({ type = "REGISTER_EXPORTER" }, PROXY_LOCAL_PROTOCOL)
end
dash.log("[Init] Sent registration ping to Proxy gateway.")

export_shipper.init(MY_DIMENSION, me, chatBox, dimRoutes)
if gatewayProxyId then
    export_shipper.setProxyTarget(gatewayProxyId)
end

local queueTimer = os.startTimer(0.5)

while true do
    local event, p1, p2, p3 = os.pullEvent()

    if event == "rednet_message" then
        local senderId, message, protocol = p1, p2, p3

        if protocol == PROXY_LOCAL_PROTOCOL and type(message) == "table" then
            local isFromGateway = (gatewayProxyId and senderId == gatewayProxyId)
            local isAck = (message.type == "GATEWAY_ACK")

            if isFromGateway or isAck or not gatewayProxyId then
                if message.type == "GATEWAY_ACK" then
                    gatewayProxyId = message.gatewayId or senderId
                    local f = fs.open("data/exporter_gateway.dat", "w")
                    f.write(tostring(gatewayProxyId))
                    f.close()
                    export_shipper.setProxyTarget(gatewayProxyId)
                    dash.setStatus(nil, string.format("PC #%d | GW: #%d | ME: %s", os.computerID(), gatewayProxyId, me and "OK" or "Missing"))
                    dash.log(string.format("[Gateway] Bound to Proxy ID: #%d", gatewayProxyId))
                else
                    if not gatewayProxyId or gatewayProxyId ~= senderId then
                        gatewayProxyId = senderId
                        local f = fs.open("data/exporter_gateway.dat", "w")
                        f.write(tostring(gatewayProxyId))
                        f.close()
                        dash.setStatus(nil, string.format("PC #%d | GW: #%d | ME: %s", os.computerID(), gatewayProxyId, me and "OK" or "Missing"))
                    end

                    export_shipper.setProxyTarget(senderId)

                    if message.type == "STOCK_REQUEST" then
                        export_shipper.fulfill(message)
                        export_shipper.processQueue()
                    end
                end
            end
        end

    elseif event == "timer" and p1 == queueTimer then
        export_shipper.processQueue()
        queueTimer = os.startTimer(0.5)
    end
end