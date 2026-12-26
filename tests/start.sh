#!/bin/bash
# Starts a throwaway desktop KOReader with this plugin and a test book.
# Usage: tests/start.sh /path/to/koreader   (the folder that has reader.lua)
set -e
KO=$1; HERE=$(cd "$(dirname "$0")/.." && pwd); BOX=/tmp/tandem-box
if [ -f $BOX/pid ]; then kill $(cat $BOX/pid) 2>/dev/null || true; sleep 1; fi
rm -rf $BOX; mkdir -p $BOX/books/Sub $BOX/config/koreader
rm -rf "$KO/plugins/tandem.koplugin"; cp -r "$HERE" "$KO/plugins/tandem.koplugin"
rm -rf "$KO/plugins/tandemtest.koplugin"; cp -r "$HERE/tests/driver" "$KO/plugins/tandemtest.koplugin"
python3 "$HERE/tests/make_book.py" $BOX/books/test.epub
cp $BOX/books/test.epub "$BOX/books/Sub/друга книга.epub"
cat > $BOX/config/koreader/settings.reader.lua <<X
return { ["home_dir"] = "$BOX/books", ["lastdir"] = "$BOX/books", ["tandem_key"] = "testkey",
  ["httpinspector"] = { ["port"] = 8080, ["autostart"] = true }, ["quickstart_shown_version"] = 999999999999,
  ["color_rendering"] = false, ["language"] = "en", ["emulator_fake_wifi_connected"] = true, ["wifi_enable_action"] = "turn_on" }
X
cd "$KO"
export KO_MULTIUSER=1 XDG_CONFIG_HOME=$BOX/config HOME=$BOX SDL_VIDEODRIVER=dummy EMULATE_READER_W=632 EMULATE_READER_H=840
nohup setsid ./luajit reader.lua $BOX/books/test.epub > $BOX/log 2>&1 &
echo $! > $BOX/pid
for i in $(seq 40); do
  curl -s -o /dev/null -m 2 localhost:8080/koreader/event/TandemConnect || true
  curl -s -o /dev/null -m 1 localhost:8095/ && echo ready && exit 0
  sleep 0.4
done
echo "did not start"; tail -20 $BOX/log; exit 1
