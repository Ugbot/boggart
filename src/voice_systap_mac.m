/* voice_systap_mac.m -- system audio capture on macOS through a Core Audio
 * process tap. See src/voice_systap.h.
 *
 * Why a process tap: ScreenCaptureKit would also give system audio, but it
 * brings the screen-recording permission and a capture session meant for
 * video. A process tap (macOS 14.2+) is audio only, needs no virtual driver
 * such as BlackHole, and leaves the speakers playing as before (CATapUnmuted).
 *
 * The tap is not a device, so it cannot be opened like a microphone. It is
 * wrapped in a private aggregate device, and that device's IOProc receives
 * the tapped mix as its input. Both are made per start and destroyed at stop,
 * so nothing outlives a capture or shows in Audio MIDI Setup.
 *
 * Permission: the first tap makes macOS ask to "record system audio" (Privacy
 * & Security > Screen & System Audio Recording), attributed to the app that
 * launched boggart. Until it is allowed the tap delivers silence rather than
 * an error, which is why lvoice.c tells the user when the stream stays
 * digitally silent.
 *
 * An SDK older than 14.2 has no process tap. A build with one has none either,
 * and says so when it is asked for; the microphone does not come through here. */
#include "voice_systap.h"

#if !__has_include(<CoreAudio/AudioHardwareTapping.h>)

const char *boggart_systap_unsupported(void) {
  return "system audio capture is not in this build (it was built with a macOS SDK older than 14.2)";
}
const char *boggart_systap_start(boggart_systap_fn fn, void *ud) {
  (void)fn; (void)ud;
  return boggart_systap_unsupported();
}
void boggart_systap_stop(void) {}

#else

#import <Foundation/Foundation.h>
#import <CoreAudio/CoreAudio.h>
#import <CoreAudio/CATapDescription.h>
#import <CoreAudio/AudioHardwareTapping.h>
#include <unistd.h>

static struct {
  AudioObjectID       tap;
  AudioObjectID       agg;
  AudioDeviceIOProcID proc;
  boggart_systap_fn   fn;
  void               *ud;
  double              rate;
  int                 up;
} S = { kAudioObjectUnknown, kAudioObjectUnknown, NULL, NULL, NULL, 0, 0 };

/* Planar input (one buffer per channel) is mixed here first, so the callback
 * only ever sees interleaved frames. Static: the IO thread must not allocate. */
#define SYSTAP_SCRATCH 4096
static float scratch[SYSTAP_SCRATCH];

static OSStatus systap_io(AudioObjectID dev, const AudioTimeStamp *now,
                          const AudioBufferList *in, const AudioTimeStamp *in_time,
                          AudioBufferList *out, const AudioTimeStamp *out_time, void *client) {
  (void)dev; (void)now; (void)in_time; (void)out; (void)out_time; (void)client;
  boggart_systap_fn fn = S.fn;
  if (!fn || !in || in->mNumberBuffers == 0) return noErr;
  const AudioBuffer *b0 = &in->mBuffers[0];
  if (!b0->mData || b0->mNumberChannels == 0) return noErr;
  if (in->mNumberBuffers == 1) {
    uint32_t ch = b0->mNumberChannels;
    fn(S.ud, (const float *)b0->mData, b0->mDataByteSize / (uint32_t)(sizeof(float) * ch), ch, S.rate);
    return noErr;
  }
  /* one channel per buffer: average them, a scratch-full at a time */
  uint32_t frames = b0->mDataByteSize / (uint32_t)sizeof(float);
  for (uint32_t at = 0; at < frames; at += SYSTAP_SCRATCH) {
    uint32_t n = frames - at < SYSTAP_SCRATCH ? frames - at : SYSTAP_SCRATCH;
    uint32_t used = 0;
    memset(scratch, 0, n * sizeof(float));
    for (UInt32 k = 0; k < in->mNumberBuffers; k++) {
      const AudioBuffer *b = &in->mBuffers[k];
      if (!b->mData || b->mDataByteSize / sizeof(float) < at + n) continue;
      const float *src = (const float *)b->mData + at;
      for (uint32_t i = 0; i < n; i++) scratch[i] += src[i];
      used++;
    }
    if (used > 1)
      for (uint32_t i = 0; i < n; i++) scratch[i] /= (float)used;
    fn(S.ud, scratch, n, 1, S.rate);
  }
  return noErr;
}

const char *boggart_systap_unsupported(void) {
  if (@available(macOS 14.2, *)) return NULL;
  return "system audio capture needs macOS 14.2 or later";
}

static AudioObjectPropertyAddress global_addr(AudioObjectPropertySelector sel) {
  AudioObjectPropertyAddress a = { sel, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
  return a;
}

/* The UID of the device system sounds play through, which the aggregate
 * device is clocked from. nil when there is no output device. */
static NSString *output_uid(void) {
  AudioObjectID dev = kAudioObjectUnknown;
  UInt32 size = sizeof dev;
  AudioObjectPropertyAddress a = global_addr(kAudioHardwarePropertyDefaultSystemOutputDevice);
  if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &a, 0, NULL, &size, &dev) != noErr ||
      dev == kAudioObjectUnknown)
    return nil;
  CFStringRef uid = NULL;
  size = sizeof uid;
  a = global_addr(kAudioDevicePropertyDeviceUID);
  if (AudioObjectGetPropertyData(dev, &a, 0, NULL, &size, &uid) != noErr || !uid) return nil;
  return (__bridge_transfer NSString *)uid;
}

/* Our own process as an audio object, so the tap can leave it out: boggart
 * reading a reply aloud should not be transcribed back as system audio. */
static NSArray<NSNumber *> *self_process(void) {
  pid_t pid = getpid();
  AudioObjectID obj = kAudioObjectUnknown;
  UInt32 size = sizeof obj;
  AudioObjectPropertyAddress a = global_addr(kAudioHardwarePropertyTranslatePIDToProcessObject);
  if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &a, sizeof pid, &pid, &size, &obj) != noErr ||
      obj == kAudioObjectUnknown)
    return @[];
  return @[ @(obj) ];
}

void boggart_systap_stop(void) {
  if (S.agg != kAudioObjectUnknown) {
    if (S.up) AudioDeviceStop(S.agg, S.proc);   /* waits out a running IOProc */
    if (S.proc) AudioDeviceDestroyIOProcID(S.agg, S.proc);
    AudioHardwareDestroyAggregateDevice(S.agg);
  }
  if (S.tap != kAudioObjectUnknown) {
    if (@available(macOS 14.2, *)) AudioHardwareDestroyProcessTap(S.tap);
  }
  S.tap = S.agg = kAudioObjectUnknown;
  S.proc = NULL;
  S.up = 0;
  S.fn = NULL;
  S.ud = NULL;
}

const char *boggart_systap_start(boggart_systap_fn fn, void *ud) {
  const char *why = boggart_systap_unsupported();
  if (why) return why;
  if (S.tap != kAudioObjectUnknown) return "system audio capture is already running";
  if (@available(macOS 14.2, *)) {
    @autoreleasepool {
      NSString *out_uid = output_uid();
      if (!out_uid) return "no audio output device to capture system audio from";

      CATapDescription *desc = [[CATapDescription alloc] initStereoGlobalTapButExcludeProcesses:self_process()];
      desc.name = @"boggart system audio";
      desc.privateTap = YES;
      desc.muteBehavior = CATapUnmuted;
      if (AudioHardwareCreateProcessTap(desc, &S.tap) != noErr || S.tap == kAudioObjectUnknown) {
        S.tap = kAudioObjectUnknown;
        return "macOS refused the system audio tap (allow it under Privacy & Security > "
               "Screen & System Audio Recording)";
      }

      AudioStreamBasicDescription fmt = {0};
      UInt32 size = sizeof fmt;
      AudioObjectPropertyAddress a = global_addr(kAudioTapPropertyFormat);
      if (AudioObjectGetPropertyData(S.tap, &a, 0, NULL, &size, &fmt) != noErr ||
          fmt.mFormatID != kAudioFormatLinearPCM || !(fmt.mFormatFlags & kAudioFormatFlagIsFloat) ||
          fmt.mBitsPerChannel != 32 || fmt.mSampleRate <= 0) {
        boggart_systap_stop();
        return "the system audio tap is not 32-bit float PCM";
      }

      NSDictionary *agg = @{
        @(kAudioAggregateDeviceNameKey): @"boggart system audio",
        @(kAudioAggregateDeviceUIDKey): [[NSUUID UUID] UUIDString],
        @(kAudioAggregateDeviceMainSubDeviceKey): out_uid,
        @(kAudioAggregateDeviceIsPrivateKey): @YES,
        @(kAudioAggregateDeviceIsStackedKey): @NO,
        @(kAudioAggregateDeviceTapAutoStartKey): @YES,
        @(kAudioAggregateDeviceSubDeviceListKey): @[ @{ @(kAudioSubDeviceUIDKey): out_uid } ],
        @(kAudioAggregateDeviceTapListKey): @[ @{
          @(kAudioSubTapDriftCompensationKey): @YES,
          @(kAudioSubTapUIDKey): [desc.UUID UUIDString],
        } ],
      };
      if (AudioHardwareCreateAggregateDevice((__bridge CFDictionaryRef)agg, &S.agg) != noErr ||
          S.agg == kAudioObjectUnknown) {
        S.agg = kAudioObjectUnknown;
        boggart_systap_stop();
        return "could not create the device that reads the system audio tap";
      }

      S.fn = fn;
      S.ud = ud;
      S.rate = fmt.mSampleRate;
      if (AudioDeviceCreateIOProcID(S.agg, systap_io, NULL, &S.proc) != noErr || !S.proc) {
        S.proc = NULL;
        boggart_systap_stop();
        return "could not read from the system audio tap";
      }
      if (AudioDeviceStart(S.agg, S.proc) != noErr) {
        boggart_systap_stop();
        return "could not start system audio capture";
      }
      S.up = 1;
      return NULL;
    }
  }
  return "system audio capture needs macOS 14.2 or later";
}

#endif
