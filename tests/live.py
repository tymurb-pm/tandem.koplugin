"""Checks Tandem inside a real KOReader. First: tests/start.sh /path/to/koreader"""
import http.client, json, os, socket, threading, time, traceback, urllib.parse
from http.server import BaseHTTPRequestHandler, HTTPServer

BOX = "/tmp/tandem-box"
def raw(method, path, body=None, key="testkey", headers=None):
    c = http.client.HTTPConnection("127.0.0.1", 8095, timeout=20)
    h = {"X-Key": key} if key else {}
    c.request(method, path, body, {**h, **(headers or {})})
    r = c.getresponse()
    return r.status, r.read(), dict(r.getheaders())
def get(name):
    status, body, _ = raw("GET", "/api/" + name)
    assert status == 200, (name, status, body)
    return json.loads(body)
def post(name, want=200, **args):
    status, body, _ = raw("POST", "/api/" + name, json.dumps(args))
    assert status == want, (name, status, body)
    return json.loads(body)
def reader(code):  # what the person holding the e-reader does
    open(BOX + "/do.tmp", "w").write(code); os.rename(BOX + "/do.tmp", BOX + "/do.lua")
    for _ in range(100):
        time.sleep(0.05)
        if os.path.exists(BOX + "/done"):
            out = open(BOX + "/done").read(); os.remove(BOX + "/done")
            assert out.startswith("ok "), out
            return out[3:]
    raise AssertionError("the reader is stuck")
def wait(check, seconds=15):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        value = check()
        if value: return value
        time.sleep(0.1)
    raise AssertionError("timed out")
failed = []
def test(name):
    def run(fn):
        try: fn(); print("ok  ", name, flush=True)
        except Exception: failed.append(name); print("FAIL", name, traceback.format_exc(limit=-2), flush=True)
    return run

@test("only a phone with the key gets in")
def _():
    s, page, h = raw("GET", "/", key=None)
    assert s == 200 and b"testkey" not in page and "default-src 'none'" in h["Content-Security-Policy"]
    for key in (None, "", "testke", "testkeyy"):
        for method, path in (("GET", "/api/state"), ("GET", "/api/file?id=1"), ("POST", "/api/turn"), ("PUT", "/api/file?name=a.txt")):
            assert raw(method, path, b"x" if method != "GET" else None, key)[0] == 401, (key, path)
    s, _, h = raw("OPTIONS", "/api/turn", key=None, headers={"Origin": "http://evil.example", "Access-Control-Request-Headers": "x-key"})
    assert s == 401 and not [n for n in h if n.lower().startswith("access-control")]
    assert raw("GET", "/../settings.reader.lua")[0] == 404 and raw("GET", "/api/nothing")[0] == 404

@test("page, colour picture, contents, turning")
def _():
    post("goto", page=1)
    b = get("state")["book"]
    assert b["title"] == "Test <Book>" and b["authors"] == "Леся Українка" and b["page"] == 1 and b["language"] == "uk", b
    page = get("page")
    assert "A picture in colour" in page["text"] and page["images"] == 1, page
    s, png, h = raw("GET", "/api/image?n=1")
    assert png[:8] == b"\x89PNG\r\n\x1a\n" and h["Content-Type"] == "image/png"
    assert raw("GET", "/api/image?n=9")[0] == 404
    items = get("contents")["items"]
    assert [i["title"] for i in items] == ["Picture", "Words"], items
    post("goto", page=items[1]["page"])
    pages, seen = b["pages"], []
    for _ in range(pages + 2):
        p = get("page"); seen.append(p["text"]); post("turn")
    text = " ".join(seen)
    for i in range(60): assert f"Sentence number {i} is here" in " ".join(text.split()), i
    assert " ".join(text.split()).count("номер 30,") == 1, "text repeated between pages"
    assert get("state")["book"]["page"] == pages
    post("turn", back=True); assert get("state")["book"]["page"] == pages - 1
    post("goto", page=99999); post("goto", page=-5); post("goto", 400, page="x")

@test("typing goes into the open text box, and only that one")
def _():
    assert "input" not in get("state")
    box = '''local D = require("ui/widget/inputdialog"); _G.d = D:new{ title = "%s", input = "%s", allow_newline = %s, text_type = %s,
      buttons = {{{ text = "Save", id = "save", is_enter_default = true, callback = function() _G.saved = _G.d:getInputText() end }}} }
      UIManager:show(_G.d); _G.d:onShowKeyboard()'''
    reader(box % ("One", "old", "false", "nil"))
    i = get("state")["input"]
    assert i["title"] == "One" and i["text"] == "old" and not i["lines"], i
    post("type", id=i["id"], text="Привіт 🎉 it's\nme")
    assert reader("return _G.d:getInputText()") == "Привіт 🎉 it's me"
    post("type", id=i["id"], text="done", enter=True)
    wait(lambda: reader("return _G.saved") == "done")
    reader("UIManager:close(_G.d)")
    post("type", 409, id=i["id"], text="late")
    reader(box % ("Two", "", "true", "nil"))
    j = get("state")["input"]
    assert j["id"] != i["id"] and j["lines"]
    post("type", 409, id=i["id"], text="late")
    post("type", id=j["id"], text="a\nb"); assert reader("return _G.d:getInputText()") == "a\nb"
    post("type", id=j["id"], text="n\nn", enter=True); wait(lambda: reader("return _G.saved") == "n\nn")
    post("type", id=j["id"], text=""); assert reader("return _G.d:getInputText()") == ""
    reader("UIManager:close(_G.d)")
    reader(box % ("Secret", "hunter2", "false", '"password"'))
    s = get("state")["input"]
    assert s["secret"] and s["text"] == "", s
    reader("UIManager:close(_G.d)")

@test("highlights: sync, note, show, delete")
def _():
    before = get("state")["changes"]
    make = '''local doc = ui.document; local E = require("ui/event")
      local a = doc:getPageXPointer(%d); local b = doc:getNextVisibleWordEnd(doc:getNextVisibleWordEnd(a) or a)
      local item = { page = a, pos0 = a, pos1 = b, text = "%s", datetime = "%s", drawer = "lighten", color = "yellow", chapter = "Words", pageno = %d }
      ui.annotation:addItem(item)
      ui:handleEvent(E:new("AnnotationsModified", { item, nb_highlights_added = 1 }))'''
    reader(make % (2, "перша", "2026-12-26 10:00:00", 2)); reader(make % (4, "second", "2026-12-26 11:00:00", 4))
    assert get("state")["changes"] == before + 2
    one, two = get("highlights")["items"]
    assert one["text"] == "перша" and two["page"] == 4, (one, two)
    post("note", index=two["index"], time=two["time"], text="  моя нотатка\nline 2 ")
    # The phone's list is out of date once the first one is gone. The right one must still be found.
    post("remove", index=one["index"], time=one["time"])
    post("remove", 409, index=one["index"], time=one["time"])
    post("show", index=two["index"], time=two["time"]); p = get("state")["book"]["page"]; assert p == 4, (p, two, reader("return ui.document:getPageFromXPointer(ui.annotation.annotations[1].page)"))
    left = get("highlights")["items"]
    assert len(left) == 1 and left[0]["note"] == "моя нотатка\nline 2", left
    lib = get("library")["books"]
    assert len(lib) == 1 and lib[0]["title"] == "Test <Book>" and lib[0]["items"][0]["note"] == "моя нотатка\nline 2", lib
    post("note", index=1, time=two["time"], text=""); assert "note" not in get("highlights")["items"][0]

@test("text selected on the phone becomes a highlight")
def _():
    start = len(get("highlights")["items"])
    checked = 0
    for page in (2, 3, 7):
        post("goto", page=page)
        now = get("page"); text = now["text"]
        def mark(a, b, **more):
            return post("mark", page=now["page"], before=text[:a], text=text[a:b], **more)["text"]
        def same(x, y):
            assert "".join(x.split()) == "".join(y.split()), (page, x, y)
            return True
        # Whole sentences, wherever they are: start, middle, across paragraphs, end of the page.
        n = text.index("Sentence number"); m = text.index("?", n) + 1
        assert same(mark(n, m), text[n:m]), (mark(n, m), text[n:m])
        n = text.index("Це речення", m); m = text.index("Does it", text.index("\n", n)) + 4
        assert same(mark(n, m), text[n:m]), text[n:m]
        # Part of a word grows to the whole word.
        n = text.index("українською"); assert mark(n + 2, n + 5) == "українською"
        end = len(text.rstrip()); n = text.rindex(" ", 0, end - 12) + 1
        assert same(mark(n, end), text[n:end]), text[n:end]
        n = len(text) - len(text.lstrip()); m = text.index(" ", n + 5); assert same(mark(n, m), text[n:m]), text[n:m]
        checked += 5
    items = get("highlights")["items"]
    assert len(items) == start + checked + 0, (len(items), start, checked)
    n = text.index("Sentence"); mark(n, n + 8, note=" з телефона ")
    assert [i for i in get("highlights")["items"] if i.get("note") == "з телефона"][0]["text"] == "Sentence"
    assert reader("return tostring(ui.highlight.selected_text)") == "nil"
    post("mark", 409, page=1, before="", text="x"); post("mark", 400, page=7, before="", text="  ")
    for _ in range(40):
        for p in (4, 2, 6):
            i = next((i for i in items if i["page"] == p), None)
            if i: post("show", index=i["index"], time=i["time"]); assert get("state")["book"]["page"] == p, (p, i, get("state")["book"])

@test("look back finds earlier places only; every picture in the book")
def _():
    post("goto", page=3); last = get("page")["text"]
    look = lambda text: json.loads(raw("POST", "/api/lookback", json.dumps({"text": text}))[1])
    a = look("українсько")
    assert a["total"] > 10 and all(i["page"] <= 3 for i in a["items"]) and a["items"][0]["text"] == "українською", a
    import re
    shown = max(map(int, re.findall(r"Sentence number (\d+)", last)))
    assert look(f"number {shown}")["total"] >= 1 and look(f"number {shown + 2} ")["total"] == 0, shown
    assert look("NUMBER 1 IS")["items"][0]["before"].strip().endswith("Sentence"), look("NUMBER 1 IS")
    assert look("no such words") == {"total": 0, "items": []}
    post("goto", page=7); a = look("Does it"); assert a["total"] == 60 and len(a["items"]) == 50 and a["items"][5]["page"] >= 2, a["total"]
    for bad in ("", "  ", "x" * 500): assert raw("POST", "/api/lookback", json.dumps({"text": bad}))[0] == 400
    assert raw("POST", "/api/lookback", b"nonsense")[0] == 400
    results = []
    thread = threading.Thread(target=lambda: results.append(look("Does it"))); thread.start(); get("state"); thread.join(); assert results[0]["total"] == 60
    assert get("state")["book"]["page"] == 7 and get("state")["book"]["has_pictures"]
    post("goto", page=5); reader("ui.statistics.book_read_pages = 9; ui.statistics.avg_time = 60"); assert get("state")["book"]["minutes"] == 3, get("state")["book"]
    p = get("pictures"); assert len(p["items"]) == 1, p
    s, png, h = raw("GET", f"/api/picture?book={p['book']}&n={p['items'][0]['n']}"); assert s == 200 and png[:4] == b"\x89PNG" and h["Content-Type"] == "image/png"
    for q in ("", "?book=1&n=1", "?book=99&n=1", "?book=1&n=999", "?book=x"): assert raw("GET", "/api/picture" + q)[0] == 404, q

@test("files: list, send, download, never overwrite")
def _():
    names = {(b["folder"], b["name"]) for b in get("books")["books"]}
    assert ("", "test.epub") in names and ("Sub", "друга книга.epub") in names, names
    data = open(BOX + "/books/test.epub", "rb").read()
    put = lambda name, body: raw("PUT", "/api/file?name=" + urllib.parse.quote(name, safe=""), body)
    s, body, _ = put("Моя книга.epub", data); first = json.loads(body); assert s == 200, body
    s, body, _ = put("Моя книга.epub", b"other"); assert json.loads(body)["name"] == "Моя книга (2).epub"
    s, got, _ = raw("GET", f"/api/file?id={first['id']}"); assert got == data
    for name in ("../../evil.txt", "..\\evil.txt", "/etc/evil.txt", ".hidden.txt"):
        s, body, _ = put(name, b"x"); assert s == 200, (name, body)
    inside = os.listdir(BOX + "/books/From phone")
    assert len(inside) == 6 and not os.path.exists(BOX + "/evil.txt"), inside
    assert put("virus.exe", b"x" * 3_000_000)[0] == 415 and put("empty.epub", b"")[0] == 411
    # A connection that breaks half-way leaves nothing behind.
    c = socket.create_connection(("127.0.0.1", 8095))
    c.sendall(b"PUT /api/file?name=half.epub HTTP/1.1\r\nX-Key: testkey\r\nContent-Length: 1000000\r\n\r\n" + b"x" * 5000)
    time.sleep(0.5); c.close(); time.sleep(0.5)
    assert len(os.listdir(BOX + "/books/From phone")) == 6, os.listdir(BOX + "/books/From phone")

@test("a big book arrives whole while pages keep turning")
def _():
    big = os.urandom(1 << 20) * 60
    result = {}
    def send():
        t = time.monotonic(); result["answer"] = raw("PUT", "/api/file?name=big.pdf", big); result["time"] = time.monotonic() - t
    thread = threading.Thread(target=send); thread.start()
    slowest = 0
    while thread.is_alive():
        t = time.monotonic(); post("turn", back=True); slowest = max(slowest, time.monotonic() - t)
    assert result["answer"][0] == 200, result
    assert open(BOX + "/books/From phone/big.pdf", "rb").read() == big
    print(f"      60 MB in {result['time']:.1f}s, slowest page turn {slowest * 1000:.0f} ms")
    assert slowest < 1
    os.remove(BOX + "/books/From phone/big.pdf")

@test("broken and silent connections don't get in the way")
def _():
    idle = [socket.create_connection(("127.0.0.1", 8095)) for _ in range(6)]
    for i, junk in enumerate((b"\x00\xff" * 50, b"GET\r\n\r\n", b"GET / HTTP/9\r\n\r\n", b"A" * 40000)): idle[i].sendall(junk)
    t = time.monotonic(); get("state"); assert time.monotonic() - t < 1
    assert raw("POST", "/api/turn", b"{bad")[0] == 400 and raw("POST", "/api/turn", b"5")[0] == 400
    assert raw("POST", "/api/type", b"[]", headers={})[0] == 409
    for c in idle: c.close()

@test("an article becomes a book, pictures included, and opens")
def _():
    png = raw("GET", "/api/image?n=1")[1] if get("page")["images"] else b""
    class Site(BaseHTTPRequestHandler):
        def do_GET(self):
            time.sleep(1.5 if self.path == "/slow" else 0)
            pic = self.path.endswith(".png")
            if self.path == "/odd":
                body = b"<html><head><title>Odd</title></head><body><header>" + b"All of it is in the header. " * 20 + b"</header></body></html>"
                self.send_response(200); self.send_header("Content-Type", "text/html"); self.end_headers(); self.wfile.write(body); return
            body = PNG if pic else ("<html><head><title>Стаття &amp; more: a/b?</title></head><body><nav>menu</nav><article><header>top menu</header><h1>Hi</h1><p>Текст статті.<br>Two</p><p>" + "Long enough to be an article. " * 10 + "</p><img src='/pic.png' width=200 height=120></article></body></html>").encode()
            self.send_response(200); self.send_header("Content-Type", "image/png" if pic else "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
        def log_message(self, *a): pass
    import zipfile
    PNG = zipfile.ZipFile(BOX + "/books/test.epub").read("OEBPS/img/pic one.png")
    site = HTTPServer(("127.0.0.1", 8099), Site); threading.Thread(target=site.serve_forever, daemon=True).start()
    post("article", link="http://127.0.0.1:8099/slow")
    t = time.monotonic(); assert get("state")["job"]["busy"] and time.monotonic() - t < 0.7, "frozen while downloading"
    post("article", 409, text="again")
    job = wait(lambda: (lambda j: not j["busy"] and j)(get("state")["job"]))
    assert "id" in job and "Стаття & more: a/b?" in job["text"], job
    post("open", id=job["id"])
    book = wait(lambda: (lambda s: s and s["title"].startswith("Стаття") and s)(json.loads(raw("GET", "/api/state")[1]).get("book")))
    page = get("page")
    assert "Текст статті." in page["text"] and "menu" not in page["text"] and "Hi" in page["text"] and page["images"] == 1, page
    assert raw("GET", "/api/image?n=1")[1] == PNG
    post("article", link="http://127.0.0.1:8099/odd"); job = wait(lambda: (lambda j: not j["busy"] and j)(get("state")["job"]))
    post("open", id=job["id"]); wait(lambda: "in the header" in (json.loads(raw("GET", "/api/page")[1]).get("text") or ""))
    post("article", link="http://127.0.0.1:1/x"); job = wait(lambda: (lambda j: not j["busy"] and j)(get("state")["job"])); assert job["failed"]
    post("article", 400, link="file:///etc/passwd"); post("article", 400, text="  ")
    post("article", text="Мій текст <b>\n\nдругий & рядок"); job = wait(lambda: (lambda j: not j["busy"] and j)(get("state")["job"]))
    assert job["text"] == "Saved: Мій текст <b>", job
    post("open", id=job["id"])
    wait(lambda: "другий & рядок" in (json.loads(raw("GET", "/api/page")[1]).get("text") or ""))
    left = [n for n in os.listdir(BOX + "/books/From phone") if n.startswith(".")]; assert not left, left

@test("light, search, sleep, turning off")
def _():
    post("light", night=True); assert get("state")["night"]; post("light", night=False)
    post("find", text="другий"); post("find", 400, text=" ")
    time.sleep(0.5); reader("UIManager:broadcastEvent(require('ui/event'):new('Suspend'))")
    try: raw("GET", "/"); raise SystemExit("still on while asleep")
    except OSError: pass
    reader("UIManager:broadcastEvent(require('ui/event'):new('NetworkConnected'))"); get("state")

log = open(BOX + "/log").read()
assert "Tandem:" not in log.replace("Tandem: article failed", ""), [l for l in log.splitlines() if "Tandem:" in l]
if failed: raise SystemExit(f"{len(failed)} failed")
print("all passed")
