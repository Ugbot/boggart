#!/usr/bin/env python3
"""Build colrv1-test.ttf, the COLRv1 fixture for tests/c/font_colr.c.

Each colour glyph exercises one paint format on a 1000-unit square, so the
test can check a few pixels and know what they must be. Code points are in
the Private Use Area: U+E000 + the index in GLYPHS below. The checked-in .ttf
is the source of truth for the test; rerun this (it needs fontTools) only to
change the fixture, and update the test with it.

    python3 make_colrv1_font.py colrv1-test.ttf
"""
import sys

from fontTools.fontBuilder import FontBuilder
from fontTools.pens.ttGlyphPen import TTGlyphPen
from fontTools.ttLib.tables import otTables as ot

RED, BLUE, GREEN, WHITE = 0, 1, 2, 3
FOREGROUND = 0xFFFF


def box(x0, y0, x1, y1):
    pen = TTGlyphPen(None)
    pen.moveTo((x0, y0))
    pen.lineTo((x0, y1))
    pen.lineTo((x1, y1))
    pen.lineTo((x1, y0))
    pen.closePath()
    return pen.glyph()


def solid(index, alpha=1.0):
    return {"Format": ot.PaintFormat.PaintSolid, "PaletteIndex": index, "Alpha": alpha}


def glyph(name, paint):
    return {"Format": ot.PaintFormat.PaintGlyph, "Glyph": name, "Paint": paint}


def stops(*pairs, extend="pad"):
    return {"Extend": extend,
            "ColorStop": [{"StopOffset": o, "PaletteIndex": i, "Alpha": 1.0} for o, i in pairs]}


GLYPHS = [
    ("c_solid", glyph("square", solid(RED))),
    ("c_linear", glyph("square", {
        "Format": ot.PaintFormat.PaintLinearGradient, "ColorLine": stops((0, RED), (1, BLUE)),
        "x0": 0, "y0": 0, "x1": 1000, "y1": 0, "x2": 0, "y2": 1000})),
    ("c_radial", glyph("square", {
        "Format": ot.PaintFormat.PaintRadialGradient, "ColorLine": stops((0, RED), (1, BLUE)),
        "x0": 500, "y0": 500, "r0": 0, "x1": 500, "y1": 500, "r1": 500})),
    ("c_sweep", glyph("square", {
        "Format": ot.PaintFormat.PaintSweepGradient, "ColorLine": stops((0, RED), (1, BLUE)),
        "centerX": 500, "centerY": 500, "startAngle": 0, "endAngle": 360})),
    # Blue under a half-transparent red left half.
    ("c_layers", {"Format": ot.PaintFormat.PaintColrLayers,
                  "Layers": [glyph("square", solid(BLUE)), glyph("left", solid(RED, 0.5))]}),
    ("c_translate", {"Format": ot.PaintFormat.PaintTranslate, "dx": 500, "dy": 0,
                     "Paint": glyph("left", solid(GREEN))}),
    ("c_rotate", {"Format": ot.PaintFormat.PaintRotateAroundCenter, "angle": 90,
                  "centerX": 500, "centerY": 500, "Paint": glyph("left", solid(GREEN))}),
    ("c_composite", {"Format": ot.PaintFormat.PaintComposite, "CompositeMode": "src_in",
                     "SourcePaint": glyph("square", solid(RED)),
                     "BackdropPaint": glyph("left", solid(WHITE))}),
    ("c_colrglyph", {"Format": ot.PaintFormat.PaintColrGlyph, "Glyph": "c_solid"}),
    ("c_scale", {"Format": ot.PaintFormat.PaintScaleUniformAroundCenter, "scale": 0.5,
                 "centerX": 500, "centerY": 500, "Paint": glyph("square", solid(RED))}),
    ("c_skew", {"Format": ot.PaintFormat.PaintSkew, "xSkewAngle": -45, "ySkewAngle": 0,
                "Paint": glyph("left", solid(GREEN))}),
    ("c_foreground", glyph("square", solid(FOREGROUND))),
    ("c_reflect", glyph("square", {
        "Format": ot.PaintFormat.PaintLinearGradient,
        "ColorLine": stops((0, RED), (1, BLUE), extend="reflect"),
        "x0": 0, "y0": 0, "x1": 500, "y1": 0, "x2": 0, "y2": 1000})),
    ("c_multiply", {"Format": ot.PaintFormat.PaintComposite, "CompositeMode": "multiply",
                    "SourcePaint": glyph("square", solid(GREEN)),
                    "BackdropPaint": glyph("square", solid(WHITE))}),
]


def main(out):
    names = [".notdef", "square", "left"] + [n for n, _ in GLYPHS]
    fb = FontBuilder(1000, isTTF=True)
    fb.setupGlyphOrder(names)
    fb.setupCharacterMap({0xE000 + i: n for i, (n, _) in enumerate(GLYPHS)})
    empty = TTGlyphPen(None).glyph()
    glyphs = {".notdef": empty, "square": box(0, 0, 1000, 1000), "left": box(0, 0, 500, 1000)}
    for n, _ in GLYPHS:
        glyphs[n] = TTGlyphPen(None).glyph()
    fb.setupGlyf(glyphs)
    fb.setupHorizontalMetrics({n: (1000, 0) for n in names})
    fb.setupHorizontalHeader(ascent=1000, descent=0)
    fb.setupNameTable({"familyName": "COLRv1 Test", "styleName": "Regular"})
    fb.setupOS2(sTypoAscender=1000, sTypoDescender=0, usWinAscent=1000, usWinDescent=0)
    fb.setupPost()
    fb.setupCPAL([[(1, 0, 0, 1), (0, 0, 1, 1), (0, 1, 0, 1), (1, 1, 1, 1)]])
    # Half the glyphs carry a clip box and half do not, so both ways of
    # finding the drawing's bounds are exercised.
    clips = {n: (0, 0, 1000, 1000) for i, (n, _) in enumerate(GLYPHS) if i % 2 == 0}
    fb.setupCOLR({n: p for n, p in GLYPHS}, version=1, clipBoxes=clips)
    fb.save(out)


if __name__ == "__main__":
    main(sys.argv[1] if len(sys.argv) > 1 else "colrv1-test.ttf")
