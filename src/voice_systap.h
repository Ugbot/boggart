/* voice_systap.h -- system audio (what the speakers play) as a capture source.
 *
 * Used by src/lvoice.c for voice.start{source="system"}. Built only with
 * BOGGART_VOICE on Apple (BOGGART_SYSTAP), where src/voice_systap_mac.m does it
 * with a Core Audio process tap (macOS 14.2+): no virtual audio driver, and the
 * system shows its own "record system audio" prompt the first time. The tap
 * needs a macOS SDK 14.2 or later; a build with an older one has these three
 * functions, and they say it is not there. */
#ifndef BOGGART_VOICE_SYSTAP_H
#define BOGGART_VOICE_SYSTAP_H

#include <stdint.h>

/* Called on Core Audio's IO thread with `frames` frames of float PCM,
 * interleaved over `channels` channels, at `rate` Hz. Must not block or
 * allocate. */
typedef void (*boggart_systap_fn)(void *ud, const float *pcm, uint32_t frames, uint32_t channels,
                                  double rate);

/* NULL when this machine can tap system audio, else why not (static). */
const char *boggart_systap_unsupported(void);

/* Start tapping the mix every process plays (except this one), delivering it
 * to fn. Returns NULL, or an error (static). */
const char *boggart_systap_start(boggart_systap_fn fn, void *ud);

/* Stop and tear the tap down; after it returns fn is not called again.
 * Safe to call when nothing is running. */
void boggart_systap_stop(void);

#endif
