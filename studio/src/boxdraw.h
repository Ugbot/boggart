#ifndef BOGGART_BOXDRAW_H
#define BOGGART_BOXDRAW_H
#include "renderer.h"
#include <stddef.h>
#include <stdint.h>

/* Box drawing (U+2500..U+257F), block elements (U+2580..U+259F) and the
 * powerline separators (U+E0B0..U+E0B3), drawn from rectangles to fill the
 * whole cell instead of taken from a font.
 *
 * A font draws these inside its own em box, at its own stroke weight and
 * offset, and almost never to the exact edges of the cell the terminal laid
 * out -- so a border drawn from them breaks into dashes at every cell seam,
 * and a powerline prompt shows a sliver of background between the arrow and
 * the segment it points out of. Drawing them here makes every line meet its
 * neighbour exactly, at any font, size or line height.
 *
 * `text` must be the whole cluster: a box character followed by a combining
 * mark or a variation selector is left to the font. `light` is the light
 * stroke in pixels (heavy is twice it, double is two light strokes a light
 * stroke apart). Returns false, having drawn nothing, for anything else. */
bool boxdraw_cluster(const char *text, size_t length, int x, int y, int w, int h,
                     int light, RenColor color);
bool boxdraw_handles(uint32_t cp);
#endif
