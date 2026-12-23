/* Black-box timing of any macOS terminal app, from outside it (BMUX-11).
 *
 *   screen_probe start [options] -- TARGET [ARGS...]
 *   screen_probe keys  [options] -- TARGET [ARGS...]
 *
 * TARGET is an executable, spawned directly, or an .app bundle, launched
 * through LaunchServices as a new instance. The probe starts it, times it and
 * stops what it started; it never touches an instance that was already there.
 *
 * start: launch to the first normal window the window server lists on screen.
 * keys:  a key event posted to the app to the display time of the first
 *        captured frame in which it shows. The app must run something that
 *        repaints one spot per key (termbench_pty). Which pixel that is comes
 *        from warmup keys, so no font, padding or colour profile is assumed.
 *        --prepare runs a shell command, retried until it succeeds, once the
 *        window is up: for an app whose arguments cannot start that program.
 *
 * It opens windows on, and with activation takes the focus of, the current
 * desktop. Exit 77: this session has no display or lacks a privacy grant, so
 * nothing was measured. JSON on stdout; everything else on stderr. */
#import <Cocoa/Cocoa.h>
#import <CoreMedia/CoreMedia.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#include <libproc.h>
#include <mach/mach_time.h>
#include <signal.h>
#include <spawn.h>
#include <sys/wait.h>
extern char **environ;

enum { UNAVAILABLE=77, MIN_WINDOW=50, MIN_CHANGE=24, WINDOW_POLL_MS=1 };
/* Far enough apart that the marker's red moves by 90 of 255, and both
 * unshifted, so no modifier events are needed. */
static const struct { CGKeyCode code; unichar text; } KEYS[2]={{49,' '},{6,'z'}};

static uint64_t to_ns(uint64_t ticks) {
  static mach_timebase_info_data_t base;
  if (!base.denom) mach_timebase_info(&base);
  return (uint64_t)((__uint128_t)ticks*base.numer/base.denom);
}
static uint64_t now_ns(void) { return to_ns(mach_absolute_time()); }
static void fail(int code, NSString *why) {
  fprintf(stderr,"screen_probe: %s\n",why.UTF8String);
  exit(code);
}
static void turn(double ms) { CFRunLoopRunInMode(kCFRunLoopDefaultMode,ms/1000,false); }

/* ---- the app under test ------------------------------------------------ */
typedef struct { pid_t pid; CGWindowID window; uint64_t launched, shown; bool child; } Target;
static Target target;

static void stop_target(void) {
  if (!target.pid) return;
  pid_t pid=target.pid; target.pid=0;
  kill(pid,SIGTERM);
  for (int i=0;i<5000;i++) {
    if (target.child ? waitpid(pid,NULL,WNOHANG)!=0 : kill(pid,0)!=0) return;
    usleep(1000);
    if (i==3000) kill(pid,SIGKILL);
  }
}
static void interrupted(int sig) { (void)sig; if (target.pid) kill(target.pid,SIGTERM); _exit(130); }

static bool runs_from(pid_t pid, NSString *bundle) {
  char path[PROC_PIDPATHINFO_MAXSIZE];
  if (proc_pidpath(pid,path,sizeof path)<=0) return false;
  return [@(path) hasPrefix:[bundle stringByAppendingString:@"/"]];
}
static NSArray *windows(void) {
  return CFBridgingRelease(CGWindowListCopyWindowInfo(
    kCGWindowListOptionOnScreenOnly|kCGWindowListExcludeDesktopElements,kCGNullWindowID));
}
static bool usable(NSDictionary *w) {
  CGRect r;
  return [w[(id)kCGWindowLayer] intValue]==0 && [w[(id)kCGWindowAlpha] doubleValue]>0
    && CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)w[(id)kCGWindowBounds],&r)
    && r.size.width>=MIN_WINDOW && r.size.height>=MIN_WINDOW;
}
static NSSet *running_from(NSString *bundle) {
  NSMutableSet *pids=[NSMutableSet set];
  int bytes=proc_listallpids(NULL,0);
  NSMutableData *buffer=[NSMutableData dataWithLength:(NSUInteger)(bytes+256)*sizeof(pid_t)];
  int n=proc_listallpids(buffer.mutableBytes,(int)buffer.length);
  const pid_t *all=buffer.bytes;
  for (int i=0;i<n;i++) if (runs_from(all[i],bundle)) [pids addObject:@(all[i])];
  return pids;
}

static void launch(NSArray<NSString *> *command, bool activate, double timeout) {
  NSString *path=command[0];
  bool bundle=[path hasSuffix:@".app"];
  target=(Target){.child=!bundle};
  __block NSString *problem=nil;
  NSSet *before=nil;
  if (bundle) {
    path=path.stringByStandardizingPath.stringByResolvingSymlinksInPath;
    /* proc_pidpath reports the real path; Foundation strips /private. */
    char real[PATH_MAX];
    if (!realpath(path.fileSystemRepresentation,real)) fail(1,[@"no such app: " stringByAppendingString:path]);
    path=@(real);
    before=running_from(path);
    NSWorkspaceOpenConfiguration *config=[NSWorkspaceOpenConfiguration configuration];
    config.createsNewApplicationInstance=YES;
    config.activates=activate;
    config.addsToRecentItems=NO;
    config.arguments=[command subarrayWithRange:NSMakeRange(1,command.count-1)];
    target.launched=now_ns();
    [NSWorkspace.sharedWorkspace openApplicationAtURL:[NSURL fileURLWithPath:path] configuration:config
      completionHandler:^(NSRunningApplication *app, NSError *error) {
        (void)app;
        if (error) { NSString *why=error.localizedDescription; dispatch_async(dispatch_get_main_queue(),^{ problem=why; }); }
      }];
  } else {
    char **argv=calloc(command.count+1,sizeof *argv);
    for (NSUInteger i=0;i<command.count;i++) argv[i]=(char *)command[i].fileSystemRepresentation;
    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    /* stdout is this program's JSON */
    posix_spawn_file_actions_adddup2(&actions,STDERR_FILENO,STDOUT_FILENO);
    target.launched=now_ns();
    int why=posix_spawn(&target.pid,argv[0],&actions,NULL,argv,environ);
    posix_spawn_file_actions_destroy(&actions);
    free(argv);
    if (why) { target.pid=0; fail(1,[NSString stringWithFormat:@"cannot start %@: %s",path,strerror(why)]); }
  }
  /* The app's own idea of "launched" can come after its window is up, so the
   * window list is the only clock, for a bundle too. */
  while (now_ns()-target.launched<(uint64_t)(timeout*1e9)) {
    @autoreleasepool {
      for (NSDictionary *w in windows()) {
        pid_t pid=[w[(id)kCGWindowOwnerPID] intValue];
        if (!usable(w)) continue;
        if (bundle ? [before containsObject:@(pid)] || !runs_from(pid,path) : pid!=target.pid) continue;
        target.shown=now_ns();
        target.pid=pid;
        target.window=[w[(id)kCGWindowNumber] unsignedIntValue];
        return;
      }
      if (problem) fail(1,problem);
      if (!bundle && waitpid(target.pid,NULL,WNOHANG)==target.pid) {
        target.pid=0; fail(1,@"the target exited before it showed a window");
      }
      turn(WINDOW_POLL_MS);
    }
  }
  if (bundle) {
    for (NSNumber *pid in running_from(path)) if (![before containsObject:pid]) target.pid=pid.intValue;
  }
  stop_target();
  fail(1,@"no window appeared before the timeout");
}

/* ---- captured frames --------------------------------------------------- */
API_AVAILABLE(macos(12.3))
@interface Frames : NSObject <SCStreamOutput, SCStreamDelegate>
@property(atomic) NSString *error;
@end
@implementation Frames {
  @public
  NSLock *lock;
  NSMutableData *last;   /* newest frame, tightly packed BGRA */
  size_t width, height;
  uint64_t count;
  NSInteger watched;     /* pixel index, or -1 while calibrating */
  uint32_t watched_from; /* its value when the key was sent */
  uint64_t armed, hit;   /* key time; display time of the first changed frame */
}
- (instancetype)init {
  if ((self=[super init])) { lock=[NSLock new]; watched=-1; }
  return self;
}
static bool differs(uint32_t a, uint32_t b) {
  int sum=0;
  for (int shift=0;shift<24;shift+=8) sum+=abs((int)(a>>shift&255)-(int)(b>>shift&255));
  return sum>=MIN_CHANGE;
}
- (void)stream:(SCStream *)stream didOutputSampleBuffer:(CMSampleBufferRef)sample ofType:(SCStreamOutputType)type {
  (void)stream;
  if (type!=SCStreamOutputTypeScreen || !CMSampleBufferIsValid(sample)) return;
  NSArray *attachments=(__bridge NSArray *)CMSampleBufferGetSampleAttachmentsArray(sample,false);
  NSDictionary *info=attachments.firstObject;
  if ([info[SCStreamFrameInfoStatus] integerValue]!=SCFrameStatusComplete) return;
  uint64_t shown=to_ns([info[SCStreamFrameInfoDisplayTime] unsignedLongLongValue]);
  CVPixelBufferRef image=CMSampleBufferGetImageBuffer(sample);
  if (!image || CVPixelBufferLockBaseAddress(image,kCVPixelBufferLock_ReadOnly)) return;
  size_t w=CVPixelBufferGetWidth(image),h=CVPixelBufferGetHeight(image),stride=CVPixelBufferGetBytesPerRow(image);
  const uint8_t *base=CVPixelBufferGetBaseAddress(image);
  [lock lock];
  if (watched>=0 && w==width && h==height) {
    uint32_t value;
    memcpy(&value,base+(size_t)watched/w*stride+(size_t)watched%w*4,4);
    if (armed && !hit && shown>=armed && differs(value,watched_from)) hit=shown;
    memcpy((uint32_t *)last.mutableBytes+watched,&value,4);
  } else {
    if (w!=width || h!=height) { width=w; height=h; last=[NSMutableData dataWithLength:w*h*4]; }
    for (size_t y=0;y<h;y++) memcpy((uint8_t *)last.mutableBytes+y*w*4,base+y*stride,w*4);
  }
  count++;
  [lock unlock];
  CVPixelBufferUnlockBaseAddress(image,kCVPixelBufferLock_ReadOnly);
}
- (void)stream:(SCStream *)stream didStopWithError:(NSError *)error {
  (void)stream; self.error=error.localizedDescription;
}
@end

static void abandon(NSString *why) { stop_target(); fail(1,why); }

API_AVAILABLE(macos(12.3))
static SCStream *capture(Frames *frames, NSDictionary **shape) {
  __block SCShareableContent *content=nil; __block NSString *problem=nil; __block bool done=false;
  [SCShareableContent getShareableContentWithCompletionHandler:^(SCShareableContent *c, NSError *e) {
    dispatch_async(dispatch_get_main_queue(),^{ content=c; problem=e.localizedDescription; done=true; });
  }];
  uint64_t until=now_ns()+10000000000ull;
  while (!done && now_ns()<until) turn(5);
  SCWindow *window=nil;
  for (SCWindow *w in content.windows) if (w.windowID==target.window) window=w;
  if (!window) abandon(problem ?: @"the window server does not share the target's window");
  double scale=1;
  for (NSScreen *screen in NSScreen.screens) scale=MAX(scale,screen.backingScaleFactor);
  SCStreamConfiguration *config=[SCStreamConfiguration new];
  config.width=(size_t)(window.frame.size.width*scale);
  config.height=(size_t)(window.frame.size.height*scale);
  config.pixelFormat=kCVPixelFormatType_32BGRA;
  config.minimumFrameInterval=kCMTimeZero; /* every refresh, not the 60 Hz default */
  config.showsCursor=NO;
  config.queueDepth=8;
  SCStream *stream=[[SCStream alloc] initWithFilter:[[SCContentFilter alloc] initWithDesktopIndependentWindow:window]
    configuration:config delegate:frames];
  NSError *error=nil;
  dispatch_queue_t queue=dispatch_queue_create("termbench.frames",
    dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL,QOS_CLASS_USER_INTERACTIVE,0));
  if (![stream addStreamOutput:frames type:SCStreamOutputTypeScreen sampleHandlerQueue:queue error:&error])
    abandon(error.localizedDescription);
  [stream startCaptureWithCompletionHandler:^(NSError *e) { if (e) frames.error=e.localizedDescription; }];
  until=now_ns()+10000000000ull;
  uint64_t count=0;
  while (!count) {
    if (frames.error) abandon(frames.error);
    if (now_ns()>until) abandon(@"no frame was captured (is the display asleep or locked?)");
    turn(5);
    [frames->lock lock]; count=frames->count; [frames->lock unlock];
  }
  *shape=@{@"width":@(config.width),@"height":@(config.height),@"scale":@(scale)};
  return stream;
}

/* Presses alternate, so each one changes the marker. */
static uint64_t press(void) {
  static int next;
  int which=next; next^=1;
  CGEventRef down=CGEventCreateKeyboardEvent(NULL,KEYS[which].code,true);
  CGEventRef up=CGEventCreateKeyboardEvent(NULL,KEYS[which].code,false);
  /* Text set explicitly: the key code alone means another letter on another layout. */
  CGEventKeyboardSetUnicodeString(down,1,&KEYS[which].text);
  CGEventKeyboardSetUnicodeString(up,1,&KEYS[which].text);
  CGEventSetFlags(down,0); CGEventSetFlags(up,0);
  uint64_t sent=now_ns();
  CGEventPostToPid(target.pid,down);
  CGEventPostToPid(target.pid,up);
  CFRelease(down); CFRelease(up);
  return sent;
}

/* The pixel to watch: one that every warmup key changed. Anything else that
 * moves (a title, a clock, a blinking cursor) misses at least one of them. */
API_AVAILABLE(macos(12.3))
static NSInteger calibrate(Frames *frames, int warmups) {
  NSMutableData *votes=nil; NSData *previous=nil;
  size_t width=0,height=0;
  for (int i=0;i<=warmups;i++) {
    /* The first press only sets a known state, so its change is not counted. */
    press();
    turn(300);
    if (frames.error) abandon(frames.error);
    [frames->lock lock];
    NSData *current=[frames->last copy];
    if (frames->width!=width || frames->height!=height) {
      width=frames->width; height=frames->height; previous=nil;
      votes=[NSMutableData dataWithLength:width*height*sizeof(uint16_t)]; i=0;
    }
    [frames->lock unlock];
    if (previous) {
      const uint32_t *a=previous.bytes,*b=current.bytes; uint16_t *v=votes.mutableBytes;
      for (size_t p=0;p<width*height;p++) if (differs(a[p],b[p])) v[p]++;
    }
    previous=current;
  }
  const uint16_t *v=votes.bytes; size_t matched=0;
  for (size_t p=0;p<width*height;p++) if (v[p]==warmups) matched++;
  if (!matched) return -1;
  /* The middle one, away from the marker's antialiased edge. */
  size_t row_lo=height,row_hi=0,col_lo=width,col_hi=0;
  for (size_t p=0;p<width*height;p++) if (v[p]==warmups) {
    row_lo=MIN(row_lo,p/width); row_hi=MAX(row_hi,p/width);
    col_lo=MIN(col_lo,p%width); col_hi=MAX(col_hi,p%width);
  }
  size_t middle=(row_lo+row_hi)/2*width+(col_lo+col_hi)/2;
  if (v[middle]==warmups) return (NSInteger)middle;
  for (size_t p=0;p<width*height;p++) if (v[p]==warmups) return (NSInteger)p;
  return -1;
}

API_AVAILABLE(macos(12.3))
static NSDictionary *measure_keys(int samples, int warmups, double settle, bool activate, NSString *prepare) {
  /* stdout is this program's JSON */
  NSString *shell=prepare ? [NSString stringWithFormat:@"{ %@\n} >&2",prepare] : nil;
  for (int tries=0;shell && system(shell.UTF8String);tries++) {
    if (tries==20) abandon(@"the --prepare command kept failing");
    turn(500);
  }
  if (activate) [[NSRunningApplication runningApplicationWithProcessIdentifier:target.pid]
    activateWithOptions:NSApplicationActivateAllWindows];
  turn(settle*1000);
  Frames *frames=[Frames new]; NSDictionary *shape=nil;
  SCStream *stream=capture(frames,&shape);
  NSInteger pixel=calibrate(frames,warmups);
  if (pixel<0) abandon(@"no pixel answered every warmup key: is the target focused and running termbench_pty?");
  [frames->lock lock]; frames->watched=pixel; size_t width=frames->width; [frames->lock unlock];
  NSMutableArray *raw=[NSMutableArray array];
  srandom(28);
  for (int i=0;i<samples;i++) {
    /* Not in step with the refresh, or every sample would see the same phase. */
    turn(30+random()%40);
    [frames->lock lock];
    memcpy(&frames->watched_from,(const uint32_t *)frames->last.bytes+pixel,4);
    frames->hit=0; frames->armed=now_ns();
    [frames->lock unlock];
    uint64_t sent=press(),shown=0;
    while (!shown) {
      if (frames.error) abandon(frames.error);
      if (now_ns()-sent>5000000000ull) abandon([NSString stringWithFormat:@"key %d never showed",i+1]);
      turn(1);
      [frames->lock lock]; shown=frames->hit; [frames->lock unlock];
    }
    if (shown<sent) shown=sent; /* a frame between arming and the post itself */
    [raw addObject:@{@"sent_ns":@(sent),@"displayed_ns":@(shown),@"latency_ns":@(shown-sent)}];
  }
  __block bool stopped=false;
  [stream stopCaptureWithCompletionHandler:^(NSError *e) { (void)e; dispatch_async(dispatch_get_main_queue(),^{ stopped=true; }); }];
  for (int i=0;i<200 && !stopped;i++) turn(5);
  return @{@"raw":raw,@"capture":shape,@"pixel":@{@"x":@((size_t)pixel%width),@"y":@((size_t)pixel/width)}};
}

static double number(NSString *name, NSString *text, double lo, double hi) {
  char *end; double v=text ? strtod(text.UTF8String,&end) : lo-1;
  if (!text || *end || v<lo || v>hi) fail(2,[NSString stringWithFormat:@"%@ takes %g to %g",name,lo,hi]);
  return v;
}
int main(int argc, char **argv) { @autoreleasepool {
  NSMutableArray<NSString *> *command=[NSMutableArray array];
  NSString *mode=argc>1 ? @(argv[1]) : @"";
  NSString *prepare=nil;
  int samples=20,warmups=6; double timeout=30,settle=2; bool activate=true;
  if (![@[@"start",@"keys"] containsObject:mode])
    fail(2,@"usage: screen_probe start|keys [--samples N] [--warmups N] [--timeout S] [--settle S] [--prepare CMD] [--no-activate] -- TARGET [ARGS...]");
  int at=2;
  for (;at<argc && strcmp(argv[at],"--");at++) {
    NSString *name=@(argv[at]);
    if ([name isEqual:@"--no-activate"]) { activate=false; continue; }
    NSString *value=at+1<argc ? @(argv[++at]) : nil;
    if ([name isEqual:@"--samples"]) samples=(int)number(name,value,1,10000);
    else if ([name isEqual:@"--warmups"]) warmups=(int)number(name,value,3,1000);
    else if ([name isEqual:@"--timeout"]) timeout=number(name,value,1,600);
    else if (value && [name isEqual:@"--prepare"]) prepare=value;
    else if ([name isEqual:@"--settle"]) settle=number(name,value,0,60);
    else fail(2,[@"unknown option " stringByAppendingString:name]);
  }
  for (at++;at<argc;at++) [command addObject:@(argv[at])];
  if (!command.count) fail(2,@"a target is required after --");
  bool keys=[mode isEqual:@"keys"];
  if (keys) {
    /* Asked, never requested: a request pops a system dialog on the desktop. */
    if (!CGPreflightScreenCaptureAccess()) fail(UNAVAILABLE,@"the terminal running this lacks the Screen Recording permission");
    if (!CGPreflightPostEventAccess()) fail(UNAVAILABLE,@"the terminal running this lacks the Accessibility permission");
  }
  if (!CGMainDisplayID() || !windows()) fail(UNAVAILABLE,@"no window server session");
  [NSApplication sharedApplication];
  signal(SIGINT,interrupted); signal(SIGTERM,interrupted);
  NSMutableDictionary *out=[@{@"schema":@1,@"mode":mode,@"target":command,@"warmups":@(warmups),
    @"launch":[command[0] hasSuffix:@".app"] ? @"launchservices" : @"spawn",
    @"load_average":({ double l[3]={0}; getloadavg(l,3); @[@(l[0]),@(l[1]),@(l[2])]; })} mutableCopy];
  if (keys) {
    if (@available(macOS 12.3,*)) {
      launch(command,activate,timeout);
      [out addEntriesFromDictionary:measure_keys(samples,warmups,settle,activate,prepare)];
      stop_target();
    } else fail(UNAVAILABLE,@"ScreenCaptureKit needs macOS 12.3");
  } else {
    NSMutableArray *raw=[NSMutableArray array];
    for (int i=0;i<samples;i++) {
      launch(command,activate,timeout);
      [raw addObject:@{@"launched_ns":@(target.launched),@"window_ns":@(target.shown),
        @"elapsed_ns":@(target.shown-target.launched)}];
      stop_target();
    }
    out[@"raw"]=raw;
    [out removeObjectForKey:@"warmups"]; /* every launch is reported */
  }
  NSData *json=[NSJSONSerialization dataWithJSONObject:out options:NSJSONWritingSortedKeys error:NULL];
  fwrite(json.bytes,1,json.length,stdout); putchar('\n');
  return fflush(stdout) ? 1 : 0;
} }
