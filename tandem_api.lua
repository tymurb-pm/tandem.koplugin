-- What the phone can ask for. Routes run in KOReader's normal flow; streams run inside the
-- connection's coroutine and use request:main() for anything that touches KOReader.
local Archiver = require("ffi/archiver")
local Device = require("device")
local DocumentRegistry = require("document/documentregistry")
local Event = require("ui/event")
local JSON = require("rapidjson")
local UIManager = require("ui/uimanager")
local ffiUtil = require("ffi/util")
local filemanagerutil = require("apps/filemanager/filemanagerutil")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local util = require("util")
local Voice = require("tandem_pacer")

local FOLDER = "From phone"
local MAX_FILE = 1024 * 1024 * 1024
local MAX_BOOKS = 5000
local MAX_PICTURE = 40 * 1024 * 1024

local Api = {
    ui = nil,        -- the reader or file manager that is open now
    changes = 0,     -- goes up whenever a highlight changes, so the phone knows to refresh
    job = nil,       -- the article being saved: { text, busy, id }
    routes = {}, streams = {},
}

-- The phone never sends paths, only numbers from this list.
local files, ids = {}, {}
local function idFor(path)
    if not ids[path] then
        table.insert(files, path)
        ids[path] = #files
    end
    return ids[path]
end

local function decode(text)
    return (text:gsub("%%(%x%x)", function(hex) return string.char(tonumber(hex, 16)) end))
end
local function clean(text) return text and util.fixUtf8(text, "\u{FFFD}") or nil end
local function list(items) return JSON.array(items) end

local function needBook()
    local ui = Api.ui
    if ui and ui.document then return ui end
end
local NO_BOOK = "Open a book on the e-reader first."

local function hasPictures(ui) return ui.document.file:lower():match("%.epub$") and true or nil end

-- Minutes to the end of the chapter, once KOReader's statistics know how fast you read this book.
local function minutesLeft(ui, page)
    local stats = ui.statistics
    if not stats or not stats:isEnabled() or (stats.book_read_pages or 0) < 5 or not stats.avg_time then return end
    local pages = ui.toc:getChapterPagesLeft(page) or ui.document:getTotalPagesLeft(page)
    return math.ceil((pages + 1) * stats.avg_time / 60)
end

-- State ---------------------------------------------------------------------------

-- The text box that is open on the e-reader, if any.
local function findInput()
    for widget in UIManager:topdown_widgets_iter() do
        local input = widget.inputbox or widget._input_widget
        if type(input) == "table" and input.addChars and input.charlist and not input.readonly then
            return input, type(input.parent) == "table" and input.parent or widget
        end
    end
end

-- Every new text box gets its own number, so late typing can't land in a different one.
local input_ids, last_input = setmetatable({}, { __mode = "k" }), 0
local function inputId(input)
    if not input_ids[input] then
        last_input = last_input + 1
        input_ids[input] = last_input
    end
    return input_ids[input]
end

local function describeInput()
    local input, widget = findInput()
    if not input then return end
    local secret = input.text_type == "password"
    return {
        id = inputId(input),
        title = clean(type(widget.title) == "string" and widget.title or input.hint) or "",
        secret = secret,
        lines = not input.enter_callback,
        text = secret and "" or clean(table.concat(input.charlist)),
    }
end

Api.routes["GET state"] = function()
    local ui = Api.ui
    if not ui then return nil, 503, "Opening…" end
    local power = Device:getPowerDevice()
    local state = {
        changes = Api.changes,
        job = Api.job,
        input = describeInput(),
        night = G_reader_settings:isTrue("night_mode"),
        light = Device:hasFrontlight() and {
            value = power:isFrontlightOn() and power:frontlightIntensity() or power.fl_min,
            min = power.fl_min, max = power.fl_max,
            warmth = Device:hasNaturalLight() and power:frontlightWarmth() or nil,
        } or nil,
    }
    if ui.document then
        local page = ui:getCurrentPage()
        state.voice = Voice.describe(ui)
        state.book = {
            id = idFor(ui.document.file),
            title = clean(ui.doc_props.display_title),
            authors = clean(ui.doc_props.authors),
            language = ui.doc_props.language,
            page = page,
            can_mark = ui.rolling and true or nil,
            has_pictures = hasPictures(ui),
            minutes = minutesLeft(ui, page),
            pages = ui.document:getPageCount(),
            chapter = clean(ui.toc:getTocTitleByPage(page)),
        }
    end
    return state
end

-- Reading -------------------------------------------------------------------------

local page_images = {}

local function pageText(ui)
    local doc, page = ui.document, ui:getCurrentPage()
    page_images = {}
    if ui.paging then
        local lines = {}
        for _, line in ipairs(doc:getTextBoxes(page) or {}) do
            local words = {}
            for _, box in ipairs(line) do if box.word then table.insert(words, box.word) end end
            table.insert(lines, table.concat(words, " "))
        end
        return table.concat(lines, "\n")
    end
    local from = doc:getPageXPointer(page)
    local next_page = page + doc:getVisiblePageCount()
    local to = next_page <= doc:getPageCount() and doc:getPageXPointer(next_page)
    if not to then
        local size = Device.screen:getSize()
        local range = doc:getTextFromPositions({ x = 0, y = 0 }, { x = size.w, y = size.h }, true)
        to = range and range.pos1
    end
    if not from or not to then return "" end
    local html = doc:getHTMLFromXPointers(from, to, 0, false) or ""
    for tag in html:gmatch("<[iI][mM][^>]+>") do -- <img src> and SVG's <image xlink:href>
        local source = tag:match('src="([^"]+)"') or tag:match('href="([^"]+)"')
        if source and not source:match("^data:") then
            table.insert(page_images, (source:gsub("&amp;", "&")))
        end
    end
    return doc:getTextFromXPointers(from, to) or ""
end

Api.routes["GET page"] = function()
    local ui = needBook()
    if not ui then return nil, 409, NO_BOOK end
    local text = pageText(ui)
    return { page = ui:getCurrentPage(), text = clean(text), images = #page_images }
end

local TYPES = { jpg = "image/jpeg", jpeg = "image/jpeg", png = "image/png", gif = "image/gif",
    svg = "image/svg+xml", webp = "image/webp" }

-- The picture as it is in the book, before the e-reader turns it grey.
Api.streams["GET image"] = function(request)
    local source = page_images[tonumber(request.args.n)]
    local data = source and request:main(function()
        local ui = needBook()
        return ui and ui.document.getDocumentFileContent and ui.document:getDocumentFileContent(source)
    end)
    if not data then return request:reply(404, { error = "That picture is no longer on the page." }) end
    request:reply(200, data, TYPES[(source:match("%.(%w+)$") or ""):lower()] or "application/octet-stream")
end

-- Every picture in the book, so a map or family tree is one tap away while the page stays put.
Api.routes["GET pictures"] = function()
    local ui = needBook()
    if not ui or not hasPictures(ui) then return nil, 409, "This only works in EPUB books." end
    local items, book = {}, Archiver.Reader:new()
    if book:open(ui.document.file) then
        for entry in book:iterate() do
            local kind = TYPES[(entry.path:match("%.(%w+)$") or ""):lower()]
            -- Tiny ones are ornaments and bullets.
            if entry.mode == "file" and kind and entry.size > 3000 and entry.size < MAX_PICTURE then
                table.insert(items, { n = entry.index })
            end
        end
        book:close()
    end
    return { book = idFor(ui.document.file), items = list(items) }
end

Api.streams["GET picture"] = function(request)
    local path, n, kind = files[tonumber(request.args.book)], tonumber(request.args.n), nil
    local data = path and n and request:main(function()
        local book, found = Archiver.Reader:new(), nil
        if not book:open(path) then return end
        for entry in book:iterate() do
            if entry.index == n then
                kind = TYPES[(entry.path:match("%.(%w+)$") or ""):lower()]
                if kind and entry.size < MAX_PICTURE then found = book:extractToMemory(n) end
                break
            end
        end
        book:close()
        return found
    end)
    if not data then return request:reply(404, { error = "That picture is gone." }) end
    request:reply(200, data, kind)
end

-- Where a name or phrase appeared, up to the page you are on and never further: no spoilers.
-- KOReader's own search does it, in a separate process so the e-reader stays usable.
local FIRST, LATEST = 5, 45
Api.streams["POST lookback"] = function(request)
    local parts = {}
    if request.length > 10000 then return request:refuse(413, "That is too much text.") end
    request:readBody(function(data) table.insert(parts, data) end)
    local ok, args = pcall(JSON.decode, table.concat(parts))
    local text = ok and type(args) == "table" and type(args.text) == "string" and util.trim(args.text:gsub("%s+", " ")) or ""
    if text == "" then return request:reply(400, { error = "Type a name or a word first." }) end
    if #text > 400 then return request:reply(400, { error = "That is too long to look for. Pick a few words." }) end
    local pid, pipe = request:main(function()
        local ui = needBook()
        if not ui then return end
        local doc, last = ui.document, ui:getCurrentPage()
        if ui.rolling then last = last + doc:getVisiblePageCount() - 1 end
        return ffiUtil.runInSubProcess(function(_, out)
            local found = {}
            for _, hit in ipairs(doc:findAllText(text, true, 12, 5000, false, 0x00FF) or {}) do
                local page = ui.rolling and doc:getPageFromXPointer(hit.start) or hit.start
                if page > last then break end
                table.insert(found, { page = page, before = clean(hit.prev_text) or "", after = clean(hit.next_text) or "",
                    text = clean((hit.matched_word_prefix or "") .. hit.matched_text .. (hit.matched_word_suffix or "")) })
            end
            local items = {}
            for i, item in ipairs(found) do
                if i <= FIRST or i > #found - LATEST then table.insert(items, item) end
            end
            ffiUtil.writeToFD(out, JSON.encode({ total = #found, items = list(items) }), true)
        end, true)
    end)
    if not pid then return request:reply(409, { error = NO_BOOK }) end
    -- Yielding lets KOReader go on until there is an answer.
    local give_up = os.time() + 90
    while ffiUtil.getNonBlockingReadSize(pipe) == 0 and not ffiUtil.isSubProcessDone(pid) do
        if os.time() > give_up then ffiUtil.terminateSubProcess(pid) break end
        coroutine.yield()
    end
    local answer = ffiUtil.readAllFromFD(pipe)
    ffiUtil.isSubProcessDone(pid, true) -- collect it
    if answer == "" then return request:reply(500, { error = "The search didn't finish." }) end
    request:reply(200, answer, "application/json")
end

Api.routes["POST turn"] = function(args)
    local ui = needBook()
    if not ui then return nil, 409, NO_BOOK end
    if args.whole then -- reading aloud: never stop half-way down a tall PDF page
        local page = ui:getCurrentPage() + (ui.rolling and ui.document:getVisiblePageCount() or 1)
        if page <= ui.document:getPageCount() then ui:handleEvent(Event:new("GotoPage", page)) end
    else
        ui:handleEvent(Event:new("GotoViewRel", args.back and -1 or 1))
    end
    return { page = ui:getCurrentPage() }
end

Api.routes["GET contents"] = function()
    local ui = needBook()
    if not ui then return nil, 409, NO_BOOK end
    ui.toc:fillToc()
    local items = {}
    for _, entry in ipairs(ui.toc.toc) do
        table.insert(items, { title = clean(entry.title), page = entry.page, depth = entry.depth })
    end
    return { items = list(items) }
end

Api.routes["POST goto"] = function(args)
    local ui, page = needBook(), tonumber(args.page)
    if not ui then return nil, 409, NO_BOOK end
    if not page then return nil, 400, "Which page?" end
    page = math.max(1, math.min(ui.document:getPageCount(), math.floor(page)))
    ui.link:addCurrentLocationToStack() -- so "go back" on the e-reader works
    ui:handleEvent(Event:new("GotoPage", page))
    return { page = page }
end

Api.routes["POST light"] = function(args)
    local power = Device:getPowerDevice()
    if tonumber(args.value) then
        local value = math.floor(args.value)
        if value > power.fl_min and power:isFrontlightOff() then power:turnOnFrontlight() end
        power:setIntensity(value)
    end
    if tonumber(args.warmth) then power:setWarmth(math.floor(args.warmth)) end
    if type(args.night) == "boolean" then UIManager:broadcastEvent(Event:new("SetNightMode", args.night)) end
    return { ok = true }
end

-- Typing --------------------------------------------------------------------------

Api.routes["POST type"] = function(args)
    local input, dialog = findInput()
    if not input or inputId(input) ~= args.id then return nil, 409, "That text box was closed." end
    if type(args.text) == "string" then
        local text = args.text:gsub("\r\n?", "\n")
        if input.enter_callback then text = text:gsub("\n", " ") end
        -- The same steps as typing by hand, so KOReader also enables its Save button.
        input:delAll()
        if text ~= "" then input:addChars(text) end
    end
    if args.enter then
        -- Presses the dialog's main button, such as Save. Notes keep Enter for new lines.
        local press = input.enter_callback or dialog.enter_callback
        if press then UIManager:nextTick(press) end
    end
    return { ok = true }
end

Api.routes["POST find"] = function(args)
    local ui, text = Api.ui, type(args.text) == "string" and util.trim(args.text) or ""
    if text == "" then return nil, 400, "Type something first." end
    if args.meaning then
        UIManager:nextTick(function() ui.dictionary:onLookupWord(text, false) end)
    elseif ui.document then
        UIManager:nextTick(function() ui.search:searchText(text) end)
    else
        return nil, 409, NO_BOOK
    end
    return { ok = true }
end

-- Pacer with the phone's voice ------------------------------------------------------

Api.streams["GET narration"] = Voice.ask
Api.routes["POST narrated"] = function(args) return Voice.tell(Api.ui, args) end

-- Highlights ----------------------------------------------------------------------

Api.routes["GET highlights"] = function()
    local ui = needBook()
    if not ui then return nil, 409, NO_BOOK end
    local items = {}
    for i, a in ipairs(ui.annotation.annotations) do
        if a.drawer then
            table.insert(items, {
                index = i, time = a.datetime, page = a.pageref or a.pageno,
                text = clean(a.text) or "", note = clean(a.note), chapter = clean(a.chapter),
            })
        end
    end
    return { items = list(items) }
end

-- The exporter plugin already knows how to read every book's highlights, old formats included.
Api.streams["GET library"] = function(request)
    local books = request:main(function()
        -- KOReader keeps the open book's highlights in memory until it is closed.
        if needBook() then Api.ui:saveSettings() end
        local paths = {}
        for _, item in ipairs(require("readhistory").hist) do
            if not item.dim then table.insert(paths, item.file) end
        end
        return paths
    end)
    local result = {}
    for _, path in ipairs(books or {}) do
        request:main(function()
            local Clip = dofile("plugins/exporter.koplugin/clip.lua")
            if not require("ui/widget/booklist").hasBookBeenOpened(path) then return end
            local found = {}
            Clip:new{ ui = Api.ui, settings = {} }:getClippingsFromBook(found, path)
            for _, book in pairs(found) do
                local items = {}
                for _, group in ipairs(book) do
                    local h = group[1]
                    table.insert(items, { text = clean(h.text) or "", note = clean(h.note), chapter = clean(h.chapter),
                        page = h.page, time = h.time and os.date("%Y-%m-%d %H:%M:%S", h.time) })
                end
                if #items > 0 then
                    table.insert(result, { id = idFor(path), title = clean(book.title), authors = clean(book.author), items = items })
                end
            end
        end)
        request:breathe()
    end
    request:reply(200, { books = list(result) })
end

-- Finds a highlight even if others were added or removed since the phone last looked.
local function findHighlight(args)
    local ui = needBook()
    if not ui then return end
    local all = ui.annotation.annotations
    local a = all[args.index]
    if a and a.datetime == args.time and a.drawer then return ui, a, args.index end
    for i, other in ipairs(all) do
        if other.datetime == args.time and other.drawer then return ui, other, i end
    end
end

local function setNote(ui, a, text)
    local note = util.trim(text)
    if note == "" then note = nil end
    if note == a.note then return end
    local delta = (note and 1 or 0) - (a.note and 1 or 0)
    ui.highlight:writePdfAnnotation("content", a, note or "")
    a.note = note
    ui:handleEvent(Event:new("AnnotationsModified", { a, nb_highlights_added = -delta, nb_notes_added = delta }))
    UIManager:setDirty(ui.dialog, "ui")
end

-- Turns text selected on the phone into a place in the book. The phone sends the page's text
-- before the selection and the selection itself; both are measured without spaces, because
-- browsers and books disagree about those. The result is rounded to whole words.
local function locate(doc, before, selected)
    local function size(text) return #(text or ""):gsub("%s+", "") end
    local page = doc:getCurrentPage()
    local from = doc:getPageXPointer(page)
    local first, last = size(before), size(before) + size(selected)
    local function upTo(place)
        if place == from then return 0 end -- the engine would give one letter, not none
        return size(doc:getTextFromXPointers(from, place))
    end
    local words = {}
    local stop = doc:getNextVisibleWordEnd(from)
    local start = stop and doc:getPrevVisibleWordStart(stop)
    while start and stop and #words < 3000 do
        table.insert(words, { start, stop })
        if doc:getPageFromXPointer(start) > page + doc:getVisiblePageCount() - 1 then break end
        start = doc:getNextVisibleWordStart(start)
        stop = start and doc:getNextVisibleWordEnd(start)
    end
    -- How many words satisfy the test, given that all those come first.
    local function count(test)
        local low, high = 0, #words
        while low < high do
            local middle = math.ceil((low + high) / 2)
            if test(words[middle]) then low = middle else high = middle - 1 end
        end
        return low
    end
    local a = count(function(word) return upTo(word[2]) <= first end) + 1
    local b = count(function(word) return upTo(word[1]) < last end)
    if a > b then return end
    local pos0, pos1 = words[a][1], words[b][2]
    -- Take the quotes and full stops around it as well, if they were selected.
    for _ = 1, 4 do
        local wider = upTo(pos0) > first and doc:getPrevVisibleChar(pos0)
        if not wider then break end
        pos0 = wider
    end
    for _ = 1, 4 do
        local wider = upTo(pos1) < last and doc:getNextVisibleChar(pos1)
        if not wider or upTo(wider) > last then break end
        pos1 = wider
    end
    return pos0, pos1
end

Api.routes["POST mark"] = function(args)
    local ui = needBook()
    if not ui then return nil, 409, NO_BOOK end
    if not ui.rolling then return nil, 409, "This only works in books, not PDFs." end
    if type(args.before) ~= "string" or type(args.text) ~= "string" then return nil, 400, "Select some text first." end
    if args.page ~= ui:getCurrentPage() then return nil, 409, "The page was turned. Select the text again." end
    local pos0, pos1 = locate(ui.document, args.before, args.text)
    if not pos0 then return nil, 400, "Select at least one word." end
    local highlight = ui.highlight
    local selected = highlight.selected_text
    highlight.selected_text = { pos0 = pos0, pos1 = pos1, text = ui.document:getTextFromXPointers(pos0, pos1) }
    local ok, index = pcall(highlight.saveHighlight, highlight)
    highlight.selected_text = selected
    if not ok or not index then return nil, 500, "The e-reader couldn't make that highlight." end
    local a = ui.annotation.annotations[index]
    if type(args.note) == "string" then setNote(ui, a, args.note) end
    UIManager:setDirty(ui.dialog, "ui")
    return { text = clean(a.text) }
end

local GONE = "That highlight isn't in the open book any more."

Api.routes["POST note"] = function(args)
    local ui, a = findHighlight(args)
    if not a or type(args.text) ~= "string" then return nil, 409, GONE end
    setNote(ui, a, args.text)
    return { ok = true }
end

Api.routes["POST remove"] = function(args)
    local ui, a, index = findHighlight(args)
    if not a then return nil, 409, GONE end
    ui.highlight:deleteHighlight(index)
    return { ok = true }
end

Api.routes["POST show"] = function(args)
    local ui, a = findHighlight(args)
    if not a then return nil, 409, GONE end
    ui.link:addCurrentLocationToStack()
    ui.bookmark:gotoBookmark(a.page, a.pos0)
    return { ok = true }
end

-- Books ---------------------------------------------------------------------------

local function home() return ffiUtil.realpath(filemanagerutil.getHomeFolder()) end

local function refreshBrowser()
    local browser = require("apps/filemanager/filemanager").instance
    if browser then browser:onRefresh() end
end

Api.streams["GET books"] = function(request)
    local root = request:main(home)
    local books, folders = {}, { root }
    while #folders > 0 and #books < MAX_BOOKS do
        local folder = table.remove(folders)
        local ok, iter, dir = pcall(lfs.dir, folder)
        for name in ok and iter or function() end, dir do
            local path = folder .. "/" .. name
            -- Hidden folders hold the e-reader's own files, .sdr ones KOReader's notes.
            if name:sub(1, 1) ~= "." and not name:match("%.sdr$") then
                local attr = lfs.attributes(path) or {}
                if attr.mode == "directory" then
                    -- A link could lead back up and never end.
                    if lfs.symlinkattributes(path, "mode") ~= "link" then table.insert(folders, path) end
                elseif attr.mode == "file" and request:main(function() return DocumentRegistry:hasProvider(path) end) then
                    table.insert(books, { id = idFor(path), name = clean(name), folder = clean(folder:sub(#root + 2)),
                        size = attr.size, time = attr.modification })
                end
            end
            request:breathe()
        end
    end
    request:reply(200, { books = list(books) })
end

Api.streams["GET file"] = function(request)
    local path = files[tonumber(request.args.id)]
    local size = path and lfs.attributes(path, "size")
    local file = size and io.open(path, "rb")
    if not file then return request:reply(404, { error = "That file is gone." }) end
    local ok, err = pcall(function()
        request:head(200, { ["Content-Type"] = "application/octet-stream", ["Content-Length"] = size })
        while true do
            local data = file:read(65536)
            if not data then break end
            request:send(data)
            request.server:stayAwake()
            request:breathe()
        end
    end)
    file:close()
    if not ok then error(err, 0) end
end

local function folderForPhone()
    local folder = home() .. "/" .. FOLDER
    util.makePath(folder)
    return folder
end

-- Never replaces a file that is already there.
local function freePath(folder, name)
    local safe = util.getSafeFilename(name:gsub("[/\\%c]", "_"):gsub("^%.+", ""), folder, 180)
    local base, ext = safe:match("^(.+)(%.[^.]+)$")
    if not base then base, ext = safe, "" end
    local path, n = folder .. "/" .. safe, 1
    while lfs.attributes(path, "mode") do
        n = n + 1
        path = ("%s/%s (%d)%s"):format(folder, base, n, ext)
    end
    return path
end

Api.streams["PUT file"] = function(request)
    local name = request.args.name or ""
    if request.length == 0 then return request:reply(411, { error = "That file is empty." }) end
    if request.length > MAX_FILE then return request:reply(413, { error = "That file is over 1 GB." }) end
    if not request:main(function() return DocumentRegistry:hasProvider("/" .. name) end) then
        return request:refuse(415, "KOReader can't open this kind of file.")
    end
    local folder = request:main(folderForPhone)
    local free = request:main(function() return util.diskUsage(folder).available end)
    if free and free < request.length + 20 * 1024 * 1024 then
        return request:refuse(507, "Not enough space on the e-reader.")
    end
    local part = ("%s/.%d-%d.part"):format(folder, os.time(), math.random(1e6))
    local file = io.open(part, "wb")
    if not file then return request:refuse(500, "The e-reader couldn't create the file.") end
    -- A half-received book is removed, whatever went wrong.
    local ok, err = pcall(function()
        request:readBody(function(data) if not file:write(data) then error("write failed", 0) end end)
    end)
    local closed = file:close()
    if not ok or not closed then
        os.remove(part)
        if err == "write failed" or not closed then
            return request:reply(507, { error = "The e-reader couldn't save the file. Is it full?" })
        end
        error(err, 0)
    end
    local path = request:main(freePath, folder, name)
    if not os.rename(part, path) then
        os.remove(part)
        return request:reply(500, { error = "The e-reader couldn't save the file." })
    end
    request:main(refreshBrowser)
    request:reply(200, { id = idFor(path), name = clean(path:match("[^/]+$")) })
end

Api.routes["POST open"] = function(args)
    local path = files[args.id]
    if not path or lfs.attributes(path, "mode") ~= "file" then return nil, 404, "That file is gone." end
    UIManager:nextTick(function() filemanagerutil.openFile(Api.ui, path, nil, true) end)
    return { ok = true }
end

-- Articles ------------------------------------------------------------------------

local KEEP = { "article", "main", "[role=main]", ".entry-content", ".post-content", "#content", ".content", "body" }
local DROP = { "nav", "header", "footer", "aside", "form", "button", "script", "style", "noscript", "iframe" }

-- Runs in a separate process: downloading a page with pictures can take a minute, and
-- the e-reader should stay usable. Returns the article's title, or nil and an error.
local function buildArticle(path, args)
    -- The news downloader does the real work. It reports progress through Trapper, which has
    -- no screen in here.
    package.loaded["ui/trapper"] = setmetatable({}, { __index = function() return function() return true end end })
    local lang, topic = (args.link or ""):gsub("[?#].*$", ""):match("^https?://(%a[%w-]*)%.m?%.?wikipedia%.org/wiki/(.+)$")
    if topic then -- KOReader has its own, better, way to make a book from Wikipedia
        topic = decode(topic):gsub("_", " ")
        if not require("ui/wikipedia"):createEpub(path, topic, lang, true) then error("Wikipedia failed", 0) end
        return topic
    end
    package.path = "plugins/newsdownloader.koplugin/?.lua;plugins/newsdownloader.koplugin/lib/?.lua;" .. package.path
    local News = require("epubdownloadbackend")
    local html, address, title = nil, args.link or "http://localhost/", nil
    if args.link then
        local kind
        kind, html = News:loadPage(args.link)
        if not kind or not kind:match("html") then error("not a web page", 0) end
        title = html:match("<title[^>]*>(.-)</title>")
        title = title and util.trim(util.htmlEntitiesToUtf8(title):gsub("%s+", " ")) or ""
        if title == "" then title = args.link:match("^https?://([^/]+)") end
        if not html:match("<title[^>]*>.-</title>") then
            html = "<title>" .. util.htmlEscape(title) .. "</title>" .. html
        end
    else
        title = util.trim(args.text:match("[^\n]+")):gsub("%s+", " ")
        if #title > 80 then title = util.fixUtf8(title:sub(1, 80), "") .. "…" end
        local parts = { "<html><head><title>", (util.htmlEscape(title)), "</title></head><body>" }
        for line in args.text:gmatch("[^\n]+") do
            table.insert(parts, "<p>" .. util.htmlEscape(line) .. "</p>")
        end
        table.insert(parts, "</body></html>")
        html = table.concat(parts)
    end
    local ok = News:createEpub(path, html, address, args.link ~= nil, "", args.link ~= nil, KEEP, DROP)
    if ok and args.link then
        -- If the clean-up threw away nearly everything, a cluttered page beats an empty one.
        local book = Archiver.Reader:new()
        local text = ""
        if book:open(path) then
            for entry in book:iterate() do
                if entry.path == "OEBPS/content.html" then text = book:extractToMemory(entry.index) or "" break end
            end
            book:close()
        end
        if #text:gsub("<[^>]*>", ""):gsub("%s+", "") < 200 then
            ok = News:createEpub(path, html, address, true, "", false)
        end
    end
    if not ok then error("could not build the book", 0) end
    return title
end

Api.routes["POST article"] = function(args)
    if Api.job and Api.job.busy then return nil, 409, "Still saving the last one." end
    if args.link and not tostring(args.link):match("^https?://[^%s]+$") then return nil, 400, "That isn't a web link." end
    if not args.link and (type(args.text) ~= "string" or util.trim(args.text) == "") then
        return nil, 400, "Paste a link or some text first."
    end
    if args.text then args.text = util.trim(args.text:gsub("\r\n?", "\n")) end
    local folder = folderForPhone()
    local temp = ("%s/.%d-%d.epub"):format(folder, os.time(), math.random(1e6))
    local job = { busy = true, text = args.link and "Fetching the article…" or "Saving…" }
    Api.job = job
    local Trapper = require("ui/trapper")
    UIManager:nextTick(function()
        Trapper:wrap(function()
            local done, ok, title = Trapper:dismissableRunInSubprocess(function()
                return pcall(buildArticle, temp, args)
            end)
            job.busy = false
            if done and ok and lfs.attributes(temp, "mode") == "file" then
                local path = freePath(folder, title .. ".epub")
                os.rename(temp, path)
                job.id, job.text = idFor(path), "Saved: " .. clean(title)
                refreshBrowser()
            else
                os.remove(temp)
                os.remove(temp .. ".tmp")
                logger.warn("Tandem: article failed:", title)
                job.text = "Couldn't save that page. It may need a login or block e-readers. "
                    .. "Copy its text and paste that instead."
                job.failed = true
            end
        end)
    end)
    return { ok = true }
end

return Api
