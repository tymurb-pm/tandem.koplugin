-- Pacer with a voice: the phone speaks, and Pacer shows each word as it is spoken.
-- The voice leads. The phone gets whole sentences ahead of time and says when each one starts, so
-- a slow moment on the Wi-Fi is never heard. In between, words are timed by their length, at the
-- speed measured from the sentences before; if the phone also reports single words, those correct it.
-- Pacer itself is not changed: a few of its methods are replaced on the open player only.
local JSON = require("rapidjson")
local Event = require("ui/event")
local Notification = require("ui/widget/notification")
local UIManager = require("ui/uimanager")
local time = require("ui/time")
local T = require("ffi/util").template
local util = require("util")
local _ = require("gettext")

local AHEAD = 3         -- sentences the phone may have before they are spoken
local SLICE = 0.02      -- seconds of preparing text at a time
local HOLD = 10         -- seconds a question from the phone is kept open
local LOST = 6          -- seconds of unexpected silence before Pacer goes on without the voice

local Voice = { on = false, turn = 0, rate = 1, pace = 0.067 } -- pace: seconds per letter at 1×
local player, class     -- the Pacer screen that is linked now, and its own methods
local sentences, building, next_word, current, begun, due, drawing
local shown             -- the word of the current sentence on the screen
local skew              -- this clock minus the phone's

local function now() return time.to_number(time.now()) end
local function lead() return G_reader_settings:readSetting("tandem_voice_lead") or 0.1 end
local function say(text) Notification:notify(text, Notification.SOURCE_ALWAYS_SHOW) end

-- Sentences ----------------------------------------------------------------------

-- Collects the next sentence, a few words per call: finding words is slow, and doing a whole
-- sentence at once would hold up the screen. Very long ones are cut at a comma: phones choke on them.
local function gather()
    if not next_word then return end
    local Pacing = require("pacer_pacing")
    local s = building or { words = {}, tokens = {}, ends = {}, size = 0 }
    building = s
    local stop = now() + SLICE
    repeat
        local word = next_word
        local comma, sentence = word.text:find("[,;:]%W*$"), Pacing.endsSentence(word.text)
        table.insert(s.tokens, word)
        table.insert(s.words, util.fixUtf8(word.text, "\u{FFFD}"))
        s.size = s.size + Pacing.length(word.text) + 1.5 + (comma and 5 or 0)
        table.insert(s.ends, s.size)
        next_word = player.source:next(word) or nil
        if sentence or not next_word or next_word.para or comma and s.size > 200 or s.size > 320 then
            building = nil
            table.insert(sentences, s)
            return s
        end
    until now() > stop
end

-- Showing words ------------------------------------------------------------------

local clock

local function wake(seconds)
    UIManager:unschedule(clock)
    UIManager:scheduleIn(math.max(0.02, seconds), clock)
end

local function detach()
    UIManager:unschedule(clock)
    local was = player
    if was then
        for name in pairs(Voice.replaced) do was[name] = nil end
        player = nil
    end
    return was
end

function Voice.off()
    if not Voice.on then return end
    Voice.on, Voice.turn, Voice.mode = false, Voice.turn + 1, "off"
    local was = detach()
    if was and was.playing then was:schedule(was:duration() + 0.5) end -- goes on by itself, silently
end

-- Lets Pacer draw word i of the sentence being spoken, turning the page if needed.
local function show(i)
    local tokens = sentences[current].tokens
    if i <= shown then return end -- a little early: wait for the voice, never step back
    shown = i
    if player.chunk[1] == tokens[i] then return end
    local before = tokens[i - 1]
    if not before and current > 1 then
        local last = sentences[current - 1].tokens
        before = last[#last]
    end
    if not before then return end
    drawing = true
    player.chunk = { before }
    class.advance(player)
    drawing = false
end

clock = function()
    if not player or not player.playing then return end
    if now() > due then
        Voice.off()
        return say(_("The phone went quiet. Reading on without the voice."))
    end
    if not begun then return wake(0.5) end
    local s = sentences[current]
    local letter = s.letter
    local at = (now() - begun + lead()) / letter
    local i = 1
    while s.ends[i] < at and i < #s.ends do i = i + 1 end
    show(i)
    if not player or not player.playing then return end -- a dialog came up and Pacer paused
    -- Words too short for the screen are skipped, not queued, so it never falls behind.
    if i == #s.ends then return wake(0.5) end
    wake(math.max(player:minFrame(), begun + s.ends[i] * letter - lead() - now()))
end

-- Pacer starts, jumps or resumes: everything the phone still has is out of date.
local function restart()
    sentences, building, next_word = {}, nil, player.chunk[1]
    current, begun, skew = 0, nil, nil
    due = now() + LOST + 2
    player.deadline = time.now() -- Pacer expects one, also when it was opened paused
    Voice.turn, Voice.mode = Voice.turn + 1, "play"
    wake(0.5)
end

local function setRate(rate)
    Voice.rate = math.max(0.5, math.min(2.5, math.floor(rate * 10 + 0.5) / 10))
end

Voice.replaced = {
    schedule = function(self, ...)
        if not drawing then return restart() end
        self.shown_at = time.now()
        self.deadline = self.shown_at + time.s(self:minFrame())
        require("pluginshare").pause_auto_suspend = true
    end,
    pause = function(self)
        UIManager:unschedule(clock)
        Voice.turn, Voice.mode = Voice.turn + 1, "pause"
        class.pause(self)
    end,
    chunkSize = function() return 1 end,
    changeWpm = function(_self, delta)
        setRate(Voice.rate + (delta > 0 and 0.1 or -0.1))
        say(T(_("Voice speed: %1×"), ("%.1f"):format(Voice.rate)))
    end,
    onSwipe = function(self, arg, ges)
        if ges.direction ~= "north" and ges.direction ~= "south" then return class.onSwipe(self, arg, ges) end
        self:changeWpm(ges.direction == "north" and 1 or -1)
        return true
    end,
    onCloseWidget = function(self)
        detach()
        Voice.turn, Voice.mode = Voice.turn + 1, "closed"
        self:onCloseWidget()
    end,
}

local function attach(ui)
    local open = ui and ui.pacer and ui.pacer.player
    -- Pacer's own Listen has a voice already.
    if not Voice.on or not open or open == player or open.audio or open.closed then return end
    detach()
    player = open
    class = getmetatable(open).__index
    for name, method in pairs(Voice.replaced) do open[name] = method end
    if open.playing then
        UIManager:unschedule(open.tick)
        open:setChunk(open.token)
        restart()
    else
        Voice.turn, Voice.mode = Voice.turn + 1, "pause"
    end
end

-- Called for every book: links the voice whenever Pacer is opened there.
function Voice.watch(ui)
    local pacer = ui.pacer
    if not pacer or not pacer.start then return end
    local start = pacer.start
    pacer.start = function(self, ...)
        start(self, ...)
        attach(ui)
    end
end

-- What the phone asks and tells -----------------------------------------------------

function Voice.describe(ui)
    if not ui.pacer then return end
    return { on = Voice.on, mode = Voice.on and ui.pacer.player and Voice.mode or "closed", rate = Voice.rate }
end

local function news(turn, after)
    if not Voice.on then return { on = false } end
    local fresh = turn ~= Voice.turn
    if fresh then after = 0 end
    local answer = { on = true, turn = Voice.turn, mode = Voice.mode, rate = Voice.rate }
    if player and Voice.mode == "play" and after < current + AHEAD then
        local s = sentences[after + 1] or after == #sentences and gather()
        if s then
            answer.n, answer.words = after + 1, JSON.array(s.words)
            return answer
        end
    end
    return fresh and answer or nil
end

-- Answers as soon as there is something to say or something changed.
function Voice.ask(request)
    local turn, after, stop = tonumber(request.args.turn), tonumber(request.args.after) or 0, now() + HOLD
    local answer
    repeat
        answer = request:main(news, turn, after)
        if not answer then coroutine.yield() end
    until answer or now() > stop
    request:reply(200, answer or { on = Voice.on, turn = turn, mode = Voice.mode, rate = Voice.rate })
end

local events = {}

function events.on(ui)
    if not ui.pacer then return nil, 409, _("Pacer isn't installed on the e-reader.") end
    Voice.on, Voice.mode = true, "closed"
    Voice.turn = Voice.turn + 1
    attach(ui)
    if not ui.pacer.player then ui:handleEvent(Event:new("PacerStart")) end
    if player and not player.playing then player:play() end
end

function events.off() Voice.off() end
function events.pause() if player and player.playing then player:pause() end end
function events.play(ui)
    if not player then return events.on(ui) end
    if not player.playing then player:play() end
end
function events.rate(_ui, args) if tonumber(args.rate) then setRate(tonumber(args.rate)) end end

-- Screens, speakers and Wi-Fi differ, so the reader can move the words against the voice.
function events.shift(_ui, args)
    local by = tonumber(args.by) or 0
    G_reader_settings:saveSetting("tandem_voice_lead", math.max(-1, math.min(1.5, lead() + by)))
end

-- When it happened, not when the message got here. The quickest message so far sets the clock.
local function moment(args)
    local at = tonumber(args.at)
    if not at then return now() end
    skew = math.min((skew or math.huge) + 0.03, now() - at) -- and may creep, as clocks drift
    return at + skew
end

local function speaking(args)
    local n = tonumber(args.n)
    return player and player.playing and args.turn == Voice.turn and n and sentences[n] and n
end

function events.start(_ui, args)
    local n = speaking(args)
    if not n or n < current then return end
    current, begun, shown = n, moment(args), 0
    local s = sentences[n]
    s.rate, s.begun = Voice.rate, begun
    if tonumber(args.rate) then s.rate = math.max(0.3, math.min(4, tonumber(args.rate))) end
    s.letter = Voice.pace / s.rate
    due = begun + s.size * s.letter * 1.8 + LOST
    clock()
end

function events.word(_ui, args)
    local n, i = speaking(args), tonumber(args.i)
    if n ~= current or not begun or not i or not sentences[n].ends[i] then return end
    local s, at = sentences[n], moment(args)
    local before = s.ends[i - 1] or 0
    if before > 25 then s.letter = math.max(0.01, math.min(0.4, (at - s.begun) / before)) end
    begun = at - before * s.letter
    clock()
end

events["end"] = function(_ui, args)
    local n = speaking(args)
    if n ~= current or not begun then return end
    local s = sentences[n]
    if s.size > 25 then -- short ones are mostly pause
        local measured = (moment(args) - s.begun) * s.rate / s.size
        Voice.pace = math.max(0.025, math.min(0.2, Voice.pace + 0.4 * (measured - Voice.pace)))
    end
    show(#s.tokens)
    due = now() + LOST
    if n == #sentences and not next_word and player then class.advance(player) end -- the end of the book
end

function Voice.tell(ui, args)
    local event = events[args.event]
    if not event or not ui or not ui.document then return nil, 409, _("Open a book on the e-reader first.") end
    local _ok, code, message = event(ui, args)
    if code then return nil, code, message end
    return { ok = true }
end

return Voice
