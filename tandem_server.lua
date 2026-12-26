-- A small web server on top of KOReader's own SimpleTCPServer.
-- That one waits for each phone request and holds everything in memory. This one never waits:
-- each connection is a coroutine, so a 200 MB book can arrive while you keep turning pages.
local Event = require("ui/event")
local JSON = require("rapidjson")
local SimpleTCPServer = require("ui/message/simpletcpserver")
local logger = require("logger")
local time = require("ui/time")

local MAX_CONNECTIONS = 12
local MAX_HEAD = 16 * 1024
local MAX_JSON = 1024 * 1024
local QUIET = 20      -- seconds without a byte before a connection is dropped
local SLICE = 0.04    -- seconds a transfer may use before the screen gets its turn

-- Not the clock on the wall: that one jumps when the e-reader sets its time over Wi-Fi.
local function now() return time.to_number(time.now()) end

local STATUS = {
    [200] = "OK", [400] = "Bad Request", [401] = "Unauthorized", [404] = "Not Found", [409] = "Conflict",
    [411] = "Length Required", [413] = "Payload Too Large", [415] = "Unsupported Media Type",
    [500] = "Internal Server Error", [503] = "Service Unavailable", [507] = "Insufficient Storage",
}

local Request = {}
Request.__index = Request

-- Runs fn outside the coroutine. KOReader's own code must never run inside one: some of it
-- checks for a coroutine and would pause ours.
function Request:main(fn, ...)
    local args = { n = select("#", ...), ... }
    return coroutine.yield(function() return fn(unpack(args, 1, args.n)) end)
end

function Request:pause()
    if now() - self.moved > QUIET then error("quiet", 0) end
    coroutine.yield()
end

-- Lets the screen have a turn when this slice is used up.
function Request:breathe()
    if now() > self.server.deadline then coroutine.yield() end
end

function Request:receive()
    while true do
        local data, err, partial = self.client:receive(65536)
        data = data or partial
        if data and data ~= "" then
            self.moved = now()
            return data
        elseif err == "closed" then
            error("closed", 0)
        end
        self:pause()
    end
end

function Request:send(data)
    local at = 1
    while at <= #data do
        local sent, err, last = self.client:send(data, at)
        local reached = sent or last or at - 1
        if reached >= at then self.moved = now() end
        at = reached + 1
        if at <= #data then
            if err == "closed" then error("closed", 0) end
            self:pause()
        end
    end
end

-- Hands the body to sink piece by piece.
function Request:readBody(sink)
    local left = self.length
    while left > 0 do
        local data = self.rest
        self.rest = nil
        if not data or data == "" then data = self:receive() end
        if #data > left then data = data:sub(1, left) end
        left = left - #data
        sink(data)
        self.server:stayAwake()
        self:breathe()
    end
end

function Request:head(code, headers)
    local lines = { ("HTTP/1.1 %d %s"):format(code, STATUS[code] or "Error") }
    headers["Connection"] = "close"
    headers["Cache-Control"] = "no-store"
    headers["X-Content-Type-Options"] = "nosniff"
    headers["Referrer-Policy"] = "no-referrer"
    for name, value in pairs(headers) do
        table.insert(lines, name .. ": " .. tostring(value):gsub("[\r\n]", " "))
    end
    self:send(table.concat(lines, "\r\n") .. "\r\n\r\n")
end

function Request:reply(code, body, content_type, headers)
    if type(body) == "table" then
        body, content_type = JSON.encode(body), "application/json"
    end
    headers = headers or {}
    headers["Content-Type"] = content_type or "text/plain; charset=utf-8"
    headers["Content-Length"] = #body
    self:head(code, headers)
    self:send(body)
end

-- Reads and drops the body, so the phone gets our answer instead of a broken connection.
function Request:refuse(code, message)
    self:readBody(function() end)
    self:reply(code, { error = message })
end

local function decode(text)
    return (text:gsub("+", " "):gsub("%%(%x%x)", function(hex) return string.char(tonumber(hex, 16)) end))
end

local function serve(self)
    local buffer, stop = "", nil
    while true do
        local from, to = buffer:find("\r\n\r\n", 1, true)
        if from then stop = to break end
        if #buffer > MAX_HEAD then return end
        buffer = buffer .. self:receive()
    end
    local head = buffer:sub(1, stop - 2)
    self.rest = buffer:sub(stop + 1)
    local method, target = head:match("^(%u+) (/%S*) HTTP/1%.[01]\r\n")
    if not method then return end
    local headers = {}
    for name, value in head:gmatch("\r\n([^:\r\n]+):[ \t]*([^\r\n]*)") do headers[name:lower()] = value end
    self.length = tonumber((headers["content-length"] or "0"):match("^%d+$") or 0)
    local path, query = target:match("^([^?]*)%??(.*)$")
    self.args = {}
    for name, value in query:gmatch("([^&=]+)=([^&]*)") do self.args[decode(name)] = decode(value) end

    if method == "GET" and path == "/" then
        return self:reply(200, self.server.page, "text/html; charset=utf-8", {
            ["Content-Security-Policy"] = "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; "
                .. "connect-src 'self'; img-src blob: data:; media-src blob:; base-uri 'none'; form-action 'none'; frame-ancestors 'none'",
        })
    end
    local name = path:match("^/api/(%w+)$")
    -- The key travels in a header no other website can make a browser send here, so a page
    -- open in another tab can neither read nor change anything.
    if not name or headers["x-key"] ~= self.server.key then
        return self:reply(name and 401 or 404, { error = name and "Scan the code on your e-reader again." or "Not found" })
    end
    self.server:contact()

    local stream = self.server.streams[method .. " " .. name]
    if stream then return stream(self) end
    local route = self.server.routes[method .. " " .. name]
    if not route then return self:refuse(404, "Not found") end
    if self.length > MAX_JSON then return self:reply(413, { error = "That is too much text." }) end
    if method == "POST" then
        local parts = {}
        self:readBody(function(data) table.insert(parts, data) end)
        local ok, body = pcall(JSON.decode, table.concat(parts))
        if not ok or type(body) ~= "table" then return self:reply(400, { error = "Bad request" }) end
        self.args = body
        self.server:stayAwake(true)
    end
    local result, code, message = self:main(route, self.args)
    if result then return self:reply(200, result) end
    self:reply(code or 500, { error = message or "Something went wrong on the e-reader." })
end

local Server = SimpleTCPServer:new{ host = "*" }

function Server:start()
    local ok, err = SimpleTCPServer.start(self)
    if not ok then return ok, err end
    self.server:settimeout(0)
    self.connections = {}
    self.seen = now()
    self.awake = 0
    return true
end

function Server:quietFor() return now() - self.seen end

function Server:stop()
    if not self.server then return end
    self.server:close()
    self.server = nil
    for _, request in ipairs(self.connections) do request.client:close() end
    self.connections = {}
end

function Server:contact()
    self.seen = now()
    if self.on_contact then
        local fn = self.on_contact
        self.on_contact = nil
        coroutine.yield(fn)
    end
end

-- Something you did on the phone counts as touching the e-reader, so it doesn't fall asleep.
-- Merely leaving the page open does not.
function Server:stayAwake(always)
    self.seen = now()
    if always or self.seen - self.awake > 5 then
        self.awake = self.seen
        self.touched = true
    end
end

local function step(request)
    local values = { n = 1, request } -- only the first resume looks at this
    while true do
        local ok, call = coroutine.resume(request.thread, unpack(values, 1, values.n))
        if not ok then
            if call ~= "closed" and call ~= "quiet" then logger.warn("Tandem:", call) end
            return false
        end
        if coroutine.status(request.thread) == "dead" then return false end
        if type(call) ~= "function" then return true end
        local results = { pcall(call) }
        if results[1] then
            values = { n = table.maxn(results) - 1, unpack(results, 2, table.maxn(results)) }
        else
            logger.warn("Tandem:", results[2])
            values = { n = 0 }
        end
    end
end

-- KOReader calls this many times a second while the server is on.
function Server:waitEvent()
    if not self.server then return end
    while #self.connections < MAX_CONNECTIONS do
        local client = self.server:accept()
        if not client then break end
        client:settimeout(0)
        table.insert(self.connections, setmetatable({
            client = client, server = self, moved = now(), length = 0, args = {},
            thread = coroutine.create(serve),
        }, Request))
    end
    self.deadline = now() + SLICE
    local alive = {}
    for _, request in ipairs(self.connections) do
        local keep = step(request)
        if keep and self.server then table.insert(alive, request) else request.client:close() end
    end
    self.connections = alive
    if self.touched then
        self.touched = nil
        return Event:new("InputEvent")
    end
end

return Server
