-- Lets tests act as the person holding the e-reader: runs /tmp/tandem-box/do.lua when it appears.
local UIManager = require("ui/uimanager")
local Driver = require("ui/widget/container/widgetcontainer"):extend{ name = "tandemtest" }
local current, running
local function poll()
    local file = io.open("/tmp/tandem-box/do.lua")
    if file then
        local code = file:read("*a")
        file:close()
        os.remove("/tmp/tandem-box/do.lua")
        local fn, err = loadstring("local ui, UIManager = ...\n" .. code)
        local ok, result
        if fn then ok, result = pcall(fn, current, UIManager) else result = err end
        local out = io.open("/tmp/tandem-box/done.tmp", "w")
        out:write((ok and "ok " or "error ") .. tostring(result))
        out:close()
        os.rename("/tmp/tandem-box/done.tmp", "/tmp/tandem-box/done")
    end
    UIManager:scheduleIn(0.05, poll)
end
function Driver:init()
    current = self.ui
    if not running then running = true UIManager:scheduleIn(0.5, poll) end
end
return Driver
