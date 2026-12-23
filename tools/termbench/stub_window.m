/* A stand-in terminal for testing screen_probe (BMUX-11): a small window that
 * shows after --window-delay ms and repaints a corner cell --key-delay ms after
 * each key, so the probe's answers can be checked against known delays. It is
 * an accessory app and never takes focus. */
#import <Cocoa/Cocoa.h>
static double window_delay,key_delay;
static NSView *cell;

static void paint(unichar key) {
  cell.layer.backgroundColor=[NSColor colorWithSRGBRed:key/255. green:64/255. blue:192/255. alpha:1].CGColor;
}
@interface StubApplication : NSApplication
@end
@implementation StubApplication
/* Taken here because an app that is not active has no key window to send to. */
- (void)sendEvent:(NSEvent *)event {
  if (event.type!=NSEventTypeKeyDown) { [super sendEvent:event]; return; }
  unichar key=event.characters.length ? [event.characters characterAtIndex:0] : 0;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)(key_delay*1e6)),dispatch_get_main_queue(),^{ paint(key); });
}
@end

int main(int argc, char **argv) { @autoreleasepool {
  for (int i=1;i+1<argc;i+=2) {
    if (!strcmp(argv[i],"--window-delay")) window_delay=atof(argv[i+1]);
    if (!strcmp(argv[i],"--key-delay")) key_delay=atof(argv[i+1]);
  }
  NSApplication *app=[StubApplication sharedApplication];
  app.activationPolicy=NSApplicationActivationPolicyAccessory;
  NSWindow *window=[[NSWindow alloc] initWithContentRect:NSMakeRect(40,40,160,100)
    styleMask:NSWindowStyleMaskTitled backing:NSBackingStoreBuffered defer:NO];
  window.title=@"termbench stub";
  window.contentView.wantsLayer=YES;
  cell=[[NSView alloc] initWithFrame:NSMakeRect(20,60,16,24)];
  cell.wantsLayer=YES;
  [window.contentView addSubview:cell];
  paint(0);
  /* A probe that died must not leave this on the desktop. */
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW,60ll*NSEC_PER_SEC),dispatch_get_main_queue(),^{ exit(3); });
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)(window_delay*1e6)),dispatch_get_main_queue(),^{
    [window orderFrontRegardless];
  });
  [app run];
} }
