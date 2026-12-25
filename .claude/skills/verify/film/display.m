// Adds a 1200x760 @2x virtual display, makes it the main one, and keeps it until killed.
#import <Cocoa/Cocoa.h>
@interface CGVirtualDisplayMode : NSObject
- (instancetype)initWithWidth:(unsigned)w height:(unsigned)h refreshRate:(double)r;
@end
@interface CGVirtualDisplayDescriptor : NSObject
@property(retain) dispatch_queue_t queue; @property(retain) NSString *name;
@property unsigned maxPixelsWide, maxPixelsHigh, productID, vendorID, serialNum; @property CGSize sizeInMillimeters;
@end
@interface CGVirtualDisplaySettings : NSObject
@property unsigned hiDPI; @property(retain) NSArray *modes;
@end
@interface CGVirtualDisplay : NSObject
@property(readonly) unsigned displayID;
- (instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)d;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)s;
@end
int main(void) { @autoreleasepool {
  CGVirtualDisplayDescriptor *d = [NSClassFromString(@"CGVirtualDisplayDescriptor") new];
  d.queue = dispatch_get_main_queue(); d.name = @"Film"; d.maxPixelsWide = 2400; d.maxPixelsHigh = 1520;
  d.sizeInMillimeters = CGSizeMake(330, 206); d.productID = 1; d.vendorID = 1; d.serialNum = 1;
  CGVirtualDisplay *v = [[NSClassFromString(@"CGVirtualDisplay") alloc] initWithDescriptor:d];
  CGVirtualDisplaySettings *s = [NSClassFromString(@"CGVirtualDisplaySettings") new];
  s.hiDPI = 1;
  s.modes = @[[[NSClassFromString(@"CGVirtualDisplayMode") alloc] initWithWidth:1200 height:760 refreshRate:60]];
  BOOL ok = [v applySettings:s];
  sleep(1);
  CGDirectDisplayID ids[8]; uint32_t n = 0; CGGetOnlineDisplayList(8, ids, &n);
  CGDisplayConfigRef c; CGBeginDisplayConfiguration(&c);
  CGConfigureDisplayOrigin(c, v.displayID, 0, 0); int x = 1200;
  for (uint32_t i = 0; i < n; i++) if (ids[i] != v.displayID) { CGConfigureDisplayOrigin(c, ids[i], x, 0); x += 1920; }
  printf("configure=%d\n", CGCompleteDisplayConfiguration(c, kCGConfigureForSession));
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
    CGRect b = CGDisplayBounds(v.displayID); CGDisplayModeRef m = CGDisplayCopyDisplayMode(v.displayID);
    printf("%d %.0f %.0f %.0f %.0f px=%zu\n", ok, b.origin.x, b.origin.y, b.size.width, b.size.height, m ? CGDisplayModeGetPixelWidth(m) : 0);
    fflush(stdout);
  });
  dispatch_main();
} }
