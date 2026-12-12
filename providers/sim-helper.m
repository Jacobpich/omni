// Shows and drives one iOS Simulator for Omni's Simulator tab: its screen goes out as JPEG frames, and touches, keys
// and buttons come in. It uses the same private frameworks as Xcode's own Simulator window, so it works with that
// window closed and never takes the Mac's mouse or keyboard.
//
// simulator.mjs builds this with the Mac's own Xcode the first time it's needed (simulators need Xcode anyway).
//
//   sim-helper <developer dir> <udid>
//   stdout: frames, each [4 bytes: length, big-endian][1 byte: 'J' JPEG | 'I' JSON][that many bytes]
//   stdin:  one JSON object a line:
//     {"t":"ok"}                              the last frame arrived: another may be sent (two go out before the first ok)
//     {"t":"size","h":1400}                   tallest frame wanted, in pixels
//     {"t":"touch","p":"down|move|up","x":0…1,"y":0…1,"x2":…,"y2":…}   x2/y2: a second finger
//     {"t":"key","k":<HID usage>,"m":[<HID modifier usages>]}   {"t":"button","b":"home|lock|siri"}
#import <Foundation/Foundation.h>
#import <CoreImage/CoreImage.h>
#import <IOSurface/IOSurface.h>
#import <objc/message.h>
#import <dlfcn.h>

typedef void *(*MouseFn)(CGPoint *, CGPoint *, uint32_t, uint64_t, uint64_t, double, double);
typedef void *(*KeyFn)(uint32_t, uint32_t);
typedef void *(*ButtonFn)(uint32_t, uint32_t, uint32_t);
static MouseFn mouseMsg; static KeyFn keyMsg; static ButtonFn buttonMsg;
static id hid, device;
static NSFileHandle *out;
static dispatch_queue_t outQ, hidQ;
static int credit = 2, maxHeight = 1400;

static id call(id o, const char *s) { return ((id (*)(id, SEL))objc_msgSend)(o, sel_registerName(s)); }

static void emit(char kind, NSData *d) {
  uint32_t n = htonl((uint32_t)d.length);
  NSMutableData *m = [NSMutableData dataWithBytes:&n length:4];
  [m appendBytes:&kind length:1];
  [m appendData:d];
  @try { [out writeData:m]; } @catch (id e) { exit(0); }
}
static void say(NSDictionary *d) { emit('I', [NSJSONSerialization dataWithJSONObject:d options:0 error:nil]); }
static void fail(NSString *why) { say(@{@"error": why}); exit(1); }

static void sendHID(void *msg) {
  if (!msg) return;
  SEL s = sel_registerName("sendWithMessage:freeWhenDone:completionQueue:completion:");
  ((void (*)(id, SEL, void *, BOOL, dispatch_queue_t, id))objc_msgSend)(hid, s, msg, YES, hidQ, ^(NSError *e) {});
}

static double num(id v) { return [v respondsToSelector:@selector(doubleValue)] ? [v doubleValue] : 0; }
static double unit(id v) { return fmin(1, fmax(0, num(v))); }

static void touch(NSDictionary *m) {
  NSString *p = m[@"p"];
  uint64_t type = [p isEqual:@"down"] ? 1 : [p isEqual:@"up"] ? 2 : 6;   // NSEvent's left mouse down, up, dragged
  CGPoint a = {unit(m[@"x"]), unit(m[@"y"])}, b = {unit(m[@"x2"]), unit(m[@"y2"])};
  // A swipe that starts at the very top or bottom edge is the system's (Control Center, Home), as on a real one.
  static uint64_t edge = 0;
  if (type == 1) edge = a.y > 0.985 ? 3 : a.y < 0.01 ? 1 : 0;
  sendHID(mouseMsg(&a, m[@"x2"] ? &b : NULL, 0x32, type, edge, 1, 1));
}

static void key(NSDictionary *m) {
  NSArray *mods = [m[@"m"] isKindOfClass:[NSArray class]] ? m[@"m"] : @[];
  for (id k in mods) sendHID(keyMsg((uint32_t)num(k), 1));
  uint32_t k = (uint32_t)num(m[@"k"]);
  if (k) { sendHID(keyMsg(k, 1)); sendHID(keyMsg(k, 2)); }
  for (id k in mods.reverseObjectEnumerator) sendHID(keyMsg((uint32_t)num(k), 2));
}

static void button(NSDictionary *m) {
  NSString *b = m[@"b"];
  uint32_t src = [b isEqual:@"lock"] ? 0x1 : [b isEqual:@"siri"] ? 0x400002 : 0x0;
  sendHID(buttonMsg(src, 1, 0x33));
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 60 * NSEC_PER_MSEC), hidQ, ^{ sendHID(buttonMsg(src, 2, 0x33)); });
}

/// The phone's main screen: the port with a picture, and the biggest if there are several (CarPlay, an external display).
static IOSurfaceRef screen(void) {
  IOSurfaceRef best = NULL;
  for (id port in call(call(device, "io"), "ioPorts")) {
    id d = call(port, "descriptor");
    if (![d respondsToSelector:sel_registerName("framebufferSurface")]) continue;
    IOSurfaceRef s = (__bridge IOSurfaceRef)call(d, "framebufferSurface");
    if (s && (!best || IOSurfaceGetHeight(s) * IOSurfaceGetWidth(s) > IOSurfaceGetHeight(best) * IOSurfaceGetWidth(best))) best = s;
  }
  return best ? (IOSurfaceRef)CFRetain(best) : NULL;
}

int main(int argc, char **argv) { @autoreleasepool {
  signal(SIGPIPE, SIG_IGN);
  out = [NSFileHandle fileHandleWithStandardOutput];
  if (argc < 3) return 2;
  NSString *dev = @(argv[1]), *udid = @(argv[2]);
  dlopen("/Library/Developer/PrivateFrameworks/CoreSimulator.framework/CoreSimulator", RTLD_NOW);
  void *kit = NULL;
  for (NSString *p in @[@"../SharedFrameworks/SimulatorKit.framework/SimulatorKit", @"Library/PrivateFrameworks/SimulatorKit.framework/SimulatorKit"])
    if (!kit) kit = dlopen([dev stringByAppendingPathComponent:p].stringByStandardizingPath.UTF8String, RTLD_NOW);
  if (!kit) fail(@"This Mac's Xcode has no SimulatorKit.");
  mouseMsg = dlsym(kit, "IndigoHIDMessageForMouseNSEvent");
  keyMsg = dlsym(kit, "IndigoHIDMessageForKeyboardArbitrary");
  buttonMsg = dlsym(kit, "IndigoHIDMessageForButton");
  NSError *e = nil;
  id ctx = ((id (*)(id, SEL, id, NSError **))objc_msgSend)(objc_getClass("SimServiceContext"), sel_registerName("sharedServiceContextForDeveloperDir:error:"), dev, &e);
  id set = ((id (*)(id, SEL, NSError **))objc_msgSend)(ctx, sel_registerName("defaultDeviceSetWithError:"), &e);
  for (id d in call(set, "devices")) if ([[call(d, "UDID") UUIDString] isEqualToString:udid]) device = d;
  if (!device) fail(@"That simulator is gone.");
  Class H = objc_getClass("SimulatorKit.SimDeviceLegacyHIDClient") ?: objc_getClass("_TtC12SimulatorKit24SimDeviceLegacyHIDClient");
  hid = H ? ((id (*)(id, SEL, id, NSError **))objc_msgSend)([H alloc], sel_registerName("initWithDevice:error:"), device, &e) : nil;
  BOOL drives = hid && mouseMsg && keyMsg && buttonMsg;
  outQ = dispatch_queue_create("frames", DISPATCH_QUEUE_SERIAL);
  hidQ = dispatch_queue_create("hid", DISPATCH_QUEUE_SERIAL);

  // ---- commands in ----
  static NSMutableData *pending; pending = [NSMutableData data];
  NSFileHandle *in = [NSFileHandle fileHandleWithStandardInput];
  in.readabilityHandler = ^(NSFileHandle *h) {
    NSData *d = h.availableData;
    if (!d.length) exit(0);   // Omni's server went away
    [pending appendData:d];
    const char nl = '\n';
    for (;;) {
      NSRange r = [pending rangeOfData:[NSData dataWithBytes:&nl length:1] options:0 range:NSMakeRange(0, pending.length)];
      if (r.location == NSNotFound) break;
      NSDictionary *m = [NSJSONSerialization JSONObjectWithData:[pending subdataWithRange:NSMakeRange(0, r.location)] options:0 error:nil];
      [pending replaceBytesInRange:NSMakeRange(0, r.location + 1) withBytes:NULL length:0];
      if (![m isKindOfClass:[NSDictionary class]]) continue;
      NSString *t = m[@"t"];
      if ([t isEqual:@"ok"]) dispatch_async(outQ, ^{ credit = MIN(credit + 1, 3); });
      else if ([t isEqual:@"size"]) dispatch_async(outQ, ^{ maxHeight = (int)fmin(3000, fmax(300, num(m[@"h"]))); });
      else if (!drives) continue;
      else if ([t isEqual:@"touch"]) dispatch_async(hidQ, ^{ touch(m); });
      else if ([t isEqual:@"key"]) dispatch_async(hidQ, ^{ key(m); });
      else if ([t isEqual:@"button"]) dispatch_async(hidQ, ^{ button(m); });
    }
  };

  // ---- the screen out ----
  CIContext *ci = [CIContext contextWithOptions:@{kCIContextCacheIntermediates: @NO}];
  CGColorSpaceRef rgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
  __block IOSurfaceRef surface = NULL; __block uint32_t seed = 0; __block int tick = 0, sentH = 0; __block BOOL told = NO;
  dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, outQ);
  dispatch_source_set_timer(timer, DISPATCH_TIME_NOW, NSEC_PER_SEC / 30, NSEC_PER_MSEC * 5);
  dispatch_source_set_event_handler(timer, ^{ @autoreleasepool {
    // The surface can be swapped for another (a restart, an app changing its size), and the simulator can be shut down.
    if (tick++ % 30 == 0 || !surface) {
      if (![call(device, "stateString") isEqual:@"Booted"]) { if (told) { say(@{@"state": @"off"}); exit(0); } }
      IOSurfaceRef now = screen();
      if (now != surface) { if (surface) CFRelease(surface); surface = now; seed = 0; sentH = 0; } else if (now) CFRelease(now);
      if (surface && !told) { told = YES; say(@{@"state": @"on", @"width": @(IOSurfaceGetWidth(surface)), @"height": @(IOSurfaceGetHeight(surface)), @"touch": @(drives)}); }
    }
    if (!surface || credit <= 0) return;
    uint32_t s = IOSurfaceGetSeed(surface);
    if (s == seed && sentH == maxHeight) return;
    seed = s; sentH = maxHeight;
    CIImage *img = [CIImage imageWithIOSurface:surface];
    double k = fmin(1, (double)maxHeight / img.extent.size.height);
    if (k < 1) img = [img imageByApplyingTransform:CGAffineTransformMakeScale(k, k) highQualityDownsample:YES];
    NSData *jpg = [ci JPEGRepresentationOfImage:img colorSpace:rgb options:@{(id)kCGImageDestinationLossyCompressionQuality: @0.72}];
    if (!jpg) return;
    credit--;
    emit('J', jpg);
  } });
  dispatch_resume(timer);
  dispatch_main();
} }
