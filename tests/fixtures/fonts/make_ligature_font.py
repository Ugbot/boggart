"""Build LigatureTest.ttf, the terminal ligature fixture (BMUX-25).

A tiny monospace font whose `liga` feature turns "->" into one two-cell arrow.
The arrow's shaft runs unbroken across the seam between its two cells, where
the separate '-' and '>' glyphs leave a gap, so a pixel test can tell shaped
from unshaped output. Needs fontTools: python3 make_ligature_font.py
"""
import os
from fontTools.fontBuilder import FontBuilder
from fontTools.pens.ttGlyphPen import TTGlyphPen

ADVANCE = 600
GLYPHS = [".notdef", "space", "hyphen", "greater", "equal", "a", "arrow"]


def rects(*boxes):
    pen = TTGlyphPen(None)
    for x0, y0, x1, y1 in boxes:
        pen.moveTo((x0, y0)); pen.lineTo((x0, y1)); pen.lineTo((x1, y1)); pen.lineTo((x1, y0))
        pen.closePath()
    return pen.glyph()


def chevron(x0, x1):
    pen = TTGlyphPen(None)
    pen.moveTo((x0, 80)); pen.lineTo((x0, 160)); pen.lineTo((x1, 290))
    pen.lineTo((x0, 420)); pen.lineTo((x0, 500)); pen.lineTo((x1 + 60, 290))
    pen.closePath()
    return pen.glyph()


def build(path):
    fb = FontBuilder(1000, isTTF=True)
    fb.setupGlyphOrder(GLYPHS)
    fb.setupCharacterMap({0x20: "space", 0x2D: "hyphen", 0x3E: "greater", 0x3D: "equal", 0x61: "a"})
    # The '-' bar stops 100 units short of its cell's right edge, and the
    # arrow's shaft crosses the seam at x=600: the pixel test looks there.
    arrow = rects((60, 250, 1000, 330))
    head = chevron(940, 1080)
    pen = TTGlyphPen(None)
    arrow.draw(pen, None)
    head.draw(pen, None)
    fb.setupGlyf({
        ".notdef": rects((50, 0, 550, 700)),
        "space": TTGlyphPen(None).glyph(),
        "hyphen": rects((100, 250, 500, 330)),
        "greater": chevron(120, 420),
        "equal": rects((100, 180, 500, 240), (100, 340, 500, 400)),
        "a": rects((100, 0, 500, 500)),
        "arrow": pen.glyph(),
    })
    metrics = {g: (ADVANCE, 0) for g in GLYPHS}
    metrics["arrow"] = (2 * ADVANCE, 0)
    fb.setupHorizontalMetrics(metrics)
    fb.setupHorizontalHeader(ascent=800, descent=-200)
    fb.setupNameTable({"familyName": "Boggart Ligature Test", "styleName": "Regular"})
    fb.setupOS2(sTypoAscender=800, sTypoDescender=-200, usWinAscent=800, usWinDescent=200)
    fb.setupPost(isFixedPitch=1)
    fb.addOpenTypeFeatures("feature liga { sub hyphen greater by arrow; } liga;")
    fb.save(path)


if __name__ == "__main__":
    build(os.path.join(os.path.dirname(os.path.abspath(__file__)), "LigatureTest.ttf"))
