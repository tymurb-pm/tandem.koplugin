-- Tandem: your phone as a second screen for KOReader. Menu, QR code and on/off.
local ButtonDialog = require("ui/widget/buttondialog")
local Device = require("device")
local Dispatcher = require("dispatcher")
local Font = require("ui/font")
local InfoMessage = require("ui/widget/infomessage")
local NetworkMgr = require("ui/network/manager")
local QRWidget = require("ui/widget/qrwidget")
local Size = require("ui/size")
local TextBoxWidget = require("ui/widget/textboxwidget")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local socket = require("socket")
local _ = require("gettext")
local Api = require("tandem_api")
local Server = require("tandem_server")
local Voice = require("tandem_pacer")

local PORT = 8095
local IDLE = 10 * 60 -- turn off after this long without hearing from the phone

local folder = debug.getinfo(1, "S").source:match("^@(.*)/[^/]*$")

local Tandem = WidgetContainer:extend{ name = "tandem", is_doc_only = false }

-- Shared: KOReader makes a new copy of the plugin for every book it opens.
local server, dialog, watch
local wake -- was on when the e-reader fell asleep

local function hasButton(entries)
    for _i, entry in ipairs(entries or {}) do
        if type(entry.action) == "table" and entry.action.tandem_connect or hasButton(entry.children) then return true end
    end
    return false
end

-- Zen OS hides other plugins' menus, so put a button in its Launcher. Only once: if you
-- remove it, it stays removed. Without Zen OS, or if Zen OS changes, nothing happens.
local function addZenButton()
    pcall(function()
        local Launcher = require("modules/menu/app_launcher/model")
        local config = Launcher.ensure()
        if config.tandem_button then return end
        config.tandem_button = true
        if not hasButton(config.entries) then
            table.insert(config.entries, { id = Launcher.next_id(config), type = "action", label = "Tandem",
                icon = "tablet", action = { tandem_connect = true } })
        end
        Launcher.save(config)
    end)
end

function Tandem:init()
    Api.ui = self.ui
    self.ui.menu:registerToMainMenu(self)
    Dispatcher:registerAction("tandem_connect",
        { category = "none", event = "TandemConnect", title = _("Tandem: connect phone"), general = true })
    UIManager:nextTick(function() -- once every plugin is loaded
        addZenButton()
        Voice.watch(self.ui)
    end)
end

function Tandem:onCloseWidget()
    if Api.ui == self.ui then Api.ui = nil end
end

function Tandem:onAnnotationsModified()
    Api.changes = Api.changes + 1
end

local function newKey()
    local random = assert(io.open("/dev/urandom", "rb"))
    local bytes = random:read(20)
    random:close()
    assert(bytes and #bytes == 20)
    -- 32 letters and digits that are hard to confuse, so no value is likelier than another.
    local letters = "abcdefghijkmnpqrstuvwxyz23456789"
    return (bytes:gsub(".", function(c)
        local i = c:byte() % 32 + 1
        return letters:sub(i, i)
    end))
end

local function key()
    local value = G_reader_settings:readSetting("tandem_key")
    if not value then
        value = newKey()
        G_reader_settings:saveSetting("tandem_key", value)
    end
    return value
end

-- Asks which address this device uses. Nothing is sent.
local function address()
    local udp = socket.udp()
    udp:setpeername("10.254.254.254", 9)
    local ip = udp:getsockname()
    udp:close()
    return ip and ip ~= "0.0.0.0" and ip or nil
end

-- A Kindle blocks incoming connections; a Kobo does not.
local function firewall(action)
    if not Device:isKindle() then return end
    os.execute(("iptables -%s INPUT -p tcp --dport %d -m conntrack --ctstate NEW,ESTABLISHED -j ACCEPT"):format(action, PORT))
    os.execute(("iptables -%s OUTPUT -p tcp --sport %d -m conntrack --ctstate ESTABLISHED -j ACCEPT"):format(action, PORT))
end

local function stop()
    if watch then UIManager:unschedule(watch) end
    if not server then return end
    Voice.off()
    UIManager:removeZMQ(server)
    server:stop()
    server = nil
    firewall("D")
end

local function start()
    if server then return true end
    local file = assert(io.open(folder .. "/web/index.html", "rb"))
    local page = file:read("*a")
    file:close()
    local new = Server:new{ port = PORT, key = key(), page = page, routes = Api.routes, streams = Api.streams }
    local ok, err = new:start()
    if not ok then return nil, err end
    server = new
    firewall("A")
    UIManager:insertZMQ(server)
    watch = function()
        if not server then return end
        if server:quietFor() > IDLE then stop() else UIManager:scheduleIn(60, watch) end
    end
    UIManager:scheduleIn(60, watch)
    return true
end

function Tandem:onTandemConnect()
    NetworkMgr:runWhenConnected(function() self:showCode() end)
    return true
end

function Tandem:showCode()
    local ip = address()
    local ok, err = start()
    if not ok or not ip then
        UIManager:show(InfoMessage:new{ text = _("Tandem couldn't start.") .. "\n" .. (err or _("No Wi-Fi address.")) })
        return
    end
    if dialog then UIManager:close(dialog) end
    local link = ("http://%s:%d/#%s"):format(ip, PORT, server.key)
    local shown
    local function close()
        UIManager:close(shown)
        if dialog == shown then dialog = nil end
        if server then server.on_contact = nil end
    end
    shown = ButtonDialog:new{
        title = _("Point your phone's camera at the code"),
        title_align = "center",
        tap_close_callback = close,
        buttons = {
            { { text = _("Turn off"), callback = function() close() stop() end },
              { text = _("Hide"), callback = close } },
            { { text = _("Forget all phones"), callback = function()
                close()
                stop()
                G_reader_settings:delSetting("tandem_key")
                self:showCode()
            end } },
        },
    }
    local width = shown:getAddedWidgetAvailableWidth()
    local size = math.floor(math.min(width * 0.8, Device.screen:getHeight() * 0.45))
    shown:addWidget(VerticalGroup:new{
        align = "center",
        VerticalSpan:new{ width = Size.padding.large },
        QRWidget:new{ text = link, width = size, height = size },
        VerticalSpan:new{ width = Size.padding.large },
        TextBoxWidget:new{
            text = _("The phone must be on the same Wi-Fi. Or type this address:") .. "\n" .. link,
            face = Font:getFace("xx_smallinfofont"), alignment = "center", width = width,
        },
    })
    dialog = shown
    -- The code goes away by itself once the phone has it.
    server.on_contact = function() if dialog == shown then close() end end
    UIManager:show(shown)
end

function Tandem:addToMainMenu(menu_items)
    menu_items.tandem = {
        text_func = function() return server and _("Tandem: phone companion (on)") or _("Tandem: phone companion") end,
        sorting_hint = "tools",
        callback = function() self:onTandemConnect() end,
        hold_callback = function(menu)
            stop()
            if menu then menu:updateItems() end
        end,
    }
end

function Tandem:onSuspend()
    wake = wake or server ~= nil
    stop()
end

-- Wi-Fi comes back a few seconds after waking up.
function Tandem:onNetworkConnected()
    if wake then
        wake = nil
        start()
    end
end

-- Some set-ups keep Wi-Fi on while asleep, and then nothing announces it.
function Tandem:onResume()
    if wake then
        UIManager:scheduleIn(8, function()
            if NetworkMgr:isConnected() then self:onNetworkConnected() end
        end)
    end
end

function Tandem:onExit() stop() end

return Tandem
