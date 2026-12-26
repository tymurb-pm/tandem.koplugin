"""Pacer with the phone's voice, with a pretend phone that speaks at a known speed.
Needs Pacer in KOReader's plugins folder too. First: tests/start.sh /path/to/koreader"""
import importlib.util, json, os, sys, threading, time
src = open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "live.py"), encoding="utf8").read()
exec(src[:src.index('@test("only a phone')])

class Phone:
    """Speaks one sentence after another. gap: silence between them. words: reports single words too."""
    def __init__(self, speed=14.0, gap=0.25, words=False, lag=0.0):
        self.speed, self.gap, self.words, self.lag = speed, gap, words, lag
        self.turn, self.after, self.queue, self.alive, self.mute = -1, 0, [], True, False
        self.now, self.log, self.news, self.gaps = None, [], None, []
        self.lock = threading.Lock()
        for job in (self.listen, self.speak): threading.Thread(target=job, daemon=True).start()
    def tell(self, event, **more):
        at = time.monotonic() - 500; time.sleep(self.lag); post("narrated", event=event, turn=self.turn, at=at, **more)
    def listen(self):
        while self.alive:
            if self.mute: time.sleep(0.1); continue
            news = get(f"narration?turn={self.turn}&after={self.after}"); self.news = news
            if not news["on"]: self.alive = False; return
            with self.lock:
                if news["turn"] != self.turn: self.turn, self.after, self.queue, self.now = news["turn"], 0, [], None
                if "words" in news: self.after = news["n"]; self.queue.append((news["turn"], news["n"], news["words"], news["rate"]))
    def speak(self):
        ended = time.monotonic()
        while self.alive:
            if not self.queue or self.mute: time.sleep(0.01); continue
            with self.lock:
                if not self.queue: continue
                turn, n, words, rate = self.queue.pop(0)
            began = time.monotonic(); self.gaps.append(began - ended); said = began
            self.tell("start", n=n, rate=rate)
            t = began
            for i, word in enumerate(words):
                if turn != self.turn or self.mute: break
                self.now = (word, n, i, time.monotonic()); self.log.append(word)
                if self.words and time.monotonic() - said > 0.6: said = time.monotonic(); self.tell("word", n=n, i=i + 1)
                t += (len(word) + 1 + (4 if word[-1] in ",;:" else 0)) / (self.speed * rate)
                time.sleep(max(0, t - time.monotonic()))
            else: self.tell("end", n=n)
            ended = time.monotonic(); time.sleep(self.gap)

shown = 'local p = ui.pacer.player; return p and (tostring(p.playing).."|"..p.chunk[1].text.."|"..#p.chunk.."|"..ui:getCurrentPage()) or "none"'
def follow(phone, seconds, settle=3):
    """How far, in words, the e-reader is from the voice. Compared by the order of the words in the book."""
    off = []; end = time.monotonic() + seconds; begin = time.monotonic() + settle
    while time.monotonic() < end:
        now = phone.now; playing, word, size, page = reader(shown).split("|")
        if now and phone.now == now and time.monotonic() > begin:
            around = phone.log[-6:]
            assert size == "1"
            off.append(next((k for k in range(0, 6) if k < len(around) and around[-1 - k] == word), 9))
    print("      the very word:", round(100 * sum(o == 0 for o in off) / len(off)), "%")
    return off

@test("pacer waits for no phone, and joins the voice when asked")
def _():
    reader("for i = 1, 9 do local top = UIManager:getTopmostVisibleWidget() if top.name == 'ReaderUI' then break end UIManager:close(top) end return 1")
    post("goto", page=2); assert get("state")["voice"]["mode"] == "closed" and not get("state")["voice"]["on"]
    post("narrated", event="on")
    v = get("state")["voice"]; assert v["on"] and v["mode"] == "play", v

@test("words follow the voice, over several pages")
def _():
    global phone
    phone = Phone(); off = follow(phone, 16)
    good = sum(o <= 1 for o in off) / len(off); print("      within a word:", round(good * 100), "%  samples", len(off), " longest silence between sentences", round(max(phone.gaps[1:]), 2))
    start = get("state")["book"]["page"]
    assert good > 0.75, off
    assert max(phone.gaps[1:]) < 0.5, phone.gaps

@test("pause, go on, jump, speed")
def _():
    turn = phone.turn; reader("ui.pacer.player:onTap(nil, { pos = { x = 9, y = 9 } }) return 1"); wait(lambda: phone.turn != turn, 1); assert get("state")["voice"]["mode"] == "pause"
    n = len(phone.log); time.sleep(1); assert len(phone.log) <= n + 1, "still speaking"
    post("narrated", event="play"); wait(lambda: len(phone.log) > n + 3, 4)
    turn = phone.turn; t = time.monotonic(); reader("ui.pacer.player:jumpSentence(1) return 1"); wait(lambda: phone.turn != turn, 1); print("      a jump reaches the phone in", round((time.monotonic() - t) * 1000), "ms")
    wait(lambda: phone.now, 3); off = follow(phone, 5, 2); assert sum(o <= 1 for o in off) / len(off) > 0.7, off
    reader("ui.pacer.player:onSwipe(nil, { direction = 'north' }) return 1"); assert get("state")["voice"]["rate"] == 1.1
    before = int(reader("return ui.pacer.settings.wpm")); post("narrated", event="rate", rate=1.5); assert get("state")["voice"]["rate"] == 1.5 and int(reader("return ui.pacer.settings.wpm")) == before
    off = follow(phone, 9, 5); print("      at 1.5x within a word:", round(100 * sum(o <= 1 for o in off) / len(off)), "%"); assert sum(o <= 1 for o in off) / len(off) > 0.6, off

@test("a late start, slow Wi-Fi and word reports")
def _():
    phone.alive = False; post("narrated", event="off"); time.sleep(0.3); post("narrated", event="on")
    p = Phone(speed=10, words=True, lag=0.12); off = follow(p, 9, 3); p.alive = False
    print("      slow voice within a word:", round(100 * sum(o <= 1 for o in off) / len(off)), "%"); assert sum(o <= 1 for o in off) / len(off) > 0.7, off

@test("the phone disappears: pacer reads on in silence, then the voice can come back")
def _():
    wait(lambda: not get("state")["voice"]["on"], 25)
    a = reader(shown); time.sleep(1.5); b = reader(shown); assert a.startswith("true") and b.startswith("true") and a != b, (a, b)
    post("narrated", event="on"); assert get("state")["voice"]["mode"] == "play"
    p = Phone(); wait(lambda: p.now, 4); p.alive = False
    reader("ui.pacer.player:onExit() return 1"); assert reader(shown) == "none" and get("state")["voice"] == {"on": True, "mode": "closed", "rate": 1.5}
    # Starting Pacer on the e-reader brings the voice back by itself.
    reader("ui:handleEvent(require('ui/event'):new('PacerStart')) if not ui.pacer.player.playing then ui.pacer.player:play() end return 1")
    assert get("state")["voice"]["mode"] == "play"; p = Phone(); wait(lambda: p.now, 4)

@test("the end of the book")
def _():
    global phone
    reader("ui.pacer.player:onExit() return 1"); post("goto", page=7); post("narrated", event="rate", rate=2.5); post("narrated", event="play")
    p = Phone(speed=60, gap=0.05); wait(lambda: get("state")["voice"]["mode"] == "pause", 25); assert p.log[-1] == "<safe>?", p.log[-3:]
    reader("ui.pacer.player:onExit() return 1"); post("narrated", event="off")
    for bad in ({}, {"event": "nothing"}, {"event": "start"}, {"event": "word", "n": "x"}, {"event": "rate"}): raw("POST", "/api/narrated", json.dumps(bad))
    get("state")

log = open(BOX + "/log").read(); bad = [l for l in log.splitlines() if "Tandem:" in l or "rror" in l and "ERROR" in l]
assert not bad, bad
if failed: raise SystemExit(f"{len(failed)} failed")
print("all passed")
