"""Writes a small EPUB with chapters, Ukrainian text and a colour picture."""
import struct, sys, zipfile, zlib

def png(w, h):
    rows = b"".join(b"\0" + bytes(v for x in range(w) for v in (255 * x // w, 60, 255 - 255 * y // h)) for y in range(h))
    chunk = lambda kind, data: struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0)) + chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b"")

page = lambda title, body: f'<?xml version="1.0" encoding="utf-8"?><html xmlns="http://www.w3.org/1999/xhtml"><head><title>{title}</title></head><body><h1>{title}</h1>{body}</body></html>'
para = "".join(f"<p>Sentence number {i} is here. Це речення номер {i}, і воно українською! Does it <b>work</b> &amp; stay &lt;safe&gt;?</p>" for i in range(60))
with zipfile.ZipFile(sys.argv[1], "w") as z:
    z.writestr("mimetype", "application/epub+zip")
    z.writestr("META-INF/container.xml", '<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles><rootfile full-path="OEBPS/c.opf" media-type="application/oebps-package+xml"/></rootfiles></container>')
    z.writestr("OEBPS/c.opf", '<package xmlns="http://www.idpf.org/2007/opf" version="2.0" unique-identifier="i"><metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:identifier id="i">t</dc:identifier><dc:title>Test &lt;Book&gt;</dc:title><dc:creator>Леся Українка</dc:creator><dc:language>uk</dc:language></metadata><manifest><item id="a" href="a.html" media-type="application/xhtml+xml"/><item id="b" href="b.html" media-type="application/xhtml+xml"/><item id="p" href="img/pic one.png" media-type="image/png"/><item id="n" href="t.ncx" media-type="application/x-dtbncx+xml"/></manifest><spine toc="n"><itemref idref="a"/><itemref idref="b"/></spine></package>')
    z.writestr("OEBPS/t.ncx", '<ncx xmlns="http://www.daisy.org/z3986/2005/ncx/" version="2005-1"><navMap><navPoint id="1" playOrder="1"><navLabel><text>Picture</text></navLabel><content src="a.html"/></navPoint><navPoint id="2" playOrder="2"><navLabel><text>Words</text></navLabel><content src="b.html"/></navPoint></navMap></ncx>')
    z.writestr("OEBPS/a.html", page("Picture", '<p>A picture in colour:</p><img src="img/pic%20one.png"/>'))
    z.writestr("OEBPS/b.html", page("Words", para))
    z.writestr("OEBPS/img/pic one.png", png(200, 120))
