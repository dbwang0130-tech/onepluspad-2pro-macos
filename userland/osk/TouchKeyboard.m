// SPDX-License-Identifier: BSD-2-Clause-Patent
// The desktop's on-screen keyboard. The system runs it as an input method of the palette kind, which works beside the user's own
// input method and hears whenever the focus enters or leaves a client: it rises where text can go, and types as a HID keyboard.
// Whether there is a real keyboard, and the login window and lock screen, are erhai-osk's business.
#import <AppKit/AppKit.h>
#import <AudioToolbox/AudioToolbox.h>
#import <Carbon/Carbon.h>
#import <InputMethodKit/InputMethodKit.h>
#import <IOKit/hid/IOHIDKeys.h>
#import <IOKit/hidsystem/IOHIDUserDevice.h>
#import <QuartzCore/QuartzCore.h>
#include <mach/mach_time.h>
#include "TouchKeys.h"

// From one field to the next the focus leaves and enters, up to 0.26 s apart on this tablet: the keyboard waits that long to lower.
static const NSTimeInterval kNextField = 0.3;
// The system ignores a caps lock shorter than 75 ms (IOHIDFamily IOHIDKeyboardFilter.mm, kCapsLockDelayMS).
static const NSTimeInterval kCapsLockHold = 0.1;
// The click of a key: the one the system's own on-screen keyboard has, a tenth of a second long.
static NSString *const kClickSound = @"/System/Library/Input Methods/Assistive Control.app/Contents/Resources/SoundPressKey.aiff";
// A finger on the key that changes the layout drags the keyboard once it has moved this far, in points.
static const CGFloat kDragStart = 6;
// Between a keyboard that floats and the edge of the screen it settles at.
static const CGFloat kEdgeGap = 6;
// A keyboard that is being dragged shows what is under it.
static const CGFloat kDraggedAlpha = 0.8;
// How long it takes to settle where it was dropped, and the two halves of a change of layout: the user changes it often.
static const NSTimeInterval kSettle = 0.18, kLayoutOut = 0.06, kLayoutIn = 0.12;
// What the keyboard remembers: the layout, where the one that floats was left, and whether the wide one was left at the top.
static NSString *const kLayoutKey = @"layout", *const kFloatOriginKey = @"floatOrigin", *const kWideAtTopKey = @"wideAtTop";
// Set when the user has turned the click off: `defaults write org.erhai.inputmethod.touchkeyboard silent -bool true` does too.
static NSString *const kSilentKey = @"silent";


@interface NSEvent (ErhaiTouchKeyboard)
// Tells when a finger comes down in another process.
+ (id)addBackgroundTouchMonitorWithHandler:(void (^)(void))handler;
@end

// What each key says on the current keyboard layout, with these modifiers of HIToolbox down.
static NSArray<NSString *> *legendsWith(UInt32 modifiers) {
    TISInputSourceRef source = TISCopyCurrentKeyboardLayoutInputSource();
    CFDataRef layout = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData);
    NSMutableArray *legends = [NSMutableArray new];
    for (unsigned key = 0; key < kTouchKeyCount; ++key) {
        UniChar text[4];
        UniCharCount length = 0;
        UInt32 dead = 0;
        if (layout && kTouchKeys[key].mac != kTouchNoCode)
            UCKeyTranslate((const UCKeyboardLayout *)CFDataGetBytePtr(layout), kTouchKeys[key].mac, kUCKeyActionDown, modifiers >> 8,
                           LMGetKbdType(), kUCKeyTranslateNoDeadKeysMask, &dead, 4, &length, text);
        [legends addObject:kTouchKeys[key].name ? @(kTouchKeys[key].name) : [NSString stringWithCharacters:text length:length]];
    }
    CFRelease(source);
    return legends;
}

@interface KeyView : NSView
- (void)touches:(NSEvent *)event;
- (void)forgetFingers;
@end

@interface KeyTouches : NSGestureRecognizer
@end

@interface Keyboard : NSObject
- (void)press:(unsigned)key at:(NSTimeInterval)time;
- (void)lift:(unsigned)key at:(NSTimeInterval)time;
- (void)enter:(id)controller client:(id<IMKTextInput>)client;
- (void)leave:(id)controller;
- (BOOL)isOn:(unsigned)key;
- (BOOL)isDown:(unsigned)key;
- (NSString *)legend:(unsigned)key;
- (unsigned)layout;
- (void)nextLayout;
- (void)dragTo:(NSPoint)origin;
- (void)dropped;
- (void)click;
@end

static Keyboard *keyboard;

@interface TouchKeyboardController : IMKInputController
@end

@implementation TouchKeyboardController
- (void)activateServer:(id)sender {
    [keyboard enter:self client:sender];
}

- (void)deactivateServer:(id)sender {
    (void)sender;
    [keyboard leave:self];
}
@end

// AppKit gives a finger to gesture recognizers only, and to a view without one the clicks it makes of it.
@implementation KeyTouches
- (void)touchesBeganWithEvent:(NSEvent *)event {
    [(KeyView *)self.view touches:event];
    if (self.state == NSGestureRecognizerStatePossible) self.state = NSGestureRecognizerStateBegan;
}

- (void)touchesMovedWithEvent:(NSEvent *)event {
    [(KeyView *)self.view touches:event];
    if (self.state == NSGestureRecognizerStateBegan) self.state = NSGestureRecognizerStateChanged;
}

- (void)touchesEndedWithEvent:(NSEvent *)event {
    [(KeyView *)self.view touches:event];
    if (![event touchesMatchingPhase:NSTouchPhaseTouching inView:self.view].count) self.state = NSGestureRecognizerStateEnded;
}

- (void)touchesCancelledWithEvent:(NSEvent *)event {
    [self touchesEndedWithEvent:event];
}
@end

@implementation KeyView {
    NSMutableDictionary<id<NSCopying>, NSNumber *> *fingers;  // the key under each
    NSEvent *seen;
    id mover;                 // the finger on the key that changes the layout
    NSPoint grabbed, corner;  // on the screen: where it came down, and the window's origin then
    BOOL moved;               // it drags the keyboard: lifting it changes no layout
}

- (instancetype)initWithFrame:(NSRect)frame {
    self = [super initWithFrame:frame];
    fingers = [NSMutableDictionary new];
    self.wantsLayer = YES;
    KeyTouches *touches = [[KeyTouches alloc] initWithTarget:nil action:nil];
    touches.allowedTouchTypes = NSTouchTypeMaskDirect;
    [self addGestureRecognizer:touches];
    self.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    return self;
}

- (BOOL)isFlipped {
    return YES;
}

- (void)forgetFingers {
    [fingers removeAllObjects];
    mover = nil;
}

- (NSPoint)onScreen:(NSPoint)p {
    return [self.window convertPointToScreen:[self convertPoint:p toView:nil]];
}

- (void)lift:(id<NSCopying>)finger at:(NSTimeInterval)time {
    if ([(id)finger isEqual:mover]) {
        mover = nil;
        self.needsDisplay = YES;
        if (moved) [keyboard dropped];
        else [keyboard nextLayout];
        return;
    }
    NSNumber *key = fingers[finger];
    if (!key) return;
    [fingers removeObjectForKey:finger];
    [keyboard lift:key.unsignedIntValue at:time];
}

- (void)press:(id<NSCopying>)finger point:(NSPoint)p at:(NSTimeInterval)time {
    const NSSize size = self.bounds.size;
    const unsigned key = touch_hit(keyboard.layout, (float)p.x, (float)p.y, (float)size.width, (float)size.height);
    [self lift:finger at:time];
    if (key == kTouchKeyCount) return;
    if (kTouchKeys[key].usage == kTouchSwitch) {
        if (mover) return;
        mover = finger;
        [keyboard click];
        grabbed = [self onScreen:p];
        corner = self.window.frame.origin;
        moved = NO;
        self.needsDisplay = YES;
        return;
    }
    fingers[finger] = @(key);
    [keyboard press:key at:time];
}

// The window follows the finger, so the finger is told by where it is on the screen.
- (void)drag:(NSPoint)now {
    const CGFloat dx = now.x - grabbed.x, dy = now.y - grabbed.y;
    if (!moved && hypot(dx, dy) < kDragStart) return;
    moved = YES;
    [keyboard dragTo:NSMakePoint(corner.x + dx, corner.y + dy)];
}

- (BOOL)moves:(unsigned)key {
    return mover && kTouchKeys[key].usage == kTouchSwitch;
}

// One event can carry a finger that lifts and one that lands, and then comes twice.
- (void)touches:(NSEvent *)event {
    if (event == seen) return;
    seen = event;
    for (NSTouch *t in [event touchesMatchingPhase:NSTouchPhaseEnded | NSTouchPhaseCancelled inView:self])
        [self lift:(id<NSCopying>)t.identity at:event.timestamp];
    // The finger that drags is asked for without a view: 42's system gives none for this view once the window moves under it.
    if (mover && ![mover isEqual:@"mouse"])
        for (NSTouch *t in [event touchesMatchingPhase:NSTouchPhaseMoved | NSTouchPhaseStationary inView:nil])
            if ([t.identity isEqual:mover]) [self drag:[self.window convertPointToScreen:[t locationInView:nil]]];
    for (NSTouch *t in [event touchesMatchingPhase:NSTouchPhaseBegan inView:self])
        [self press:(id<NSCopying>)t.identity point:[t locationInView:self] at:event.timestamp];
}

- (BOOL)acceptsFirstMouse:(NSEvent *)event {
    (void)event;
    return YES;
}

// A pen comes as a mouse, and a mouse may type as well.
- (void)mouseDown:(NSEvent *)event {
    [self press:@"mouse" point:[self convertPoint:event.locationInWindow fromView:nil] at:event.timestamp];
}

- (void)mouseDragged:(NSEvent *)event {
    (void)event;
    if ([mover isEqual:@"mouse"]) [self drag:NSEvent.mouseLocation];
}

- (void)mouseUp:(NSEvent *)event {
    [self lift:@"mouse" at:event.timestamp];
}

- (void)drawRect:(NSRect)dirty {
    const float width = (float)self.bounds.size.width, height = (float)self.bounds.size.height;
    const TouchLayout *layout = &kTouchLayouts[keyboard.layout];
    const CGFloat unit = height / layout->rows;
    // The keys are on dark glass (Keyboard's), which the view leaves to show through.
    for (unsigned key = layout->first; key < (unsigned)layout->first + layout->count; ++key) {
        const TouchRect r = touch_rect(key, width, height);
        NSRect cap = NSInsetRect(NSMakeRect(r.x, r.y, r.w, r.h), unit * 0.05, unit * 0.05);
        if (!NSIntersectsRect(cap, dirty)) continue;
        // What stays on is in the accent colour, and so is the Globe key while it is held to speak; a key under a finger lights
        // up. On the wide layout the keys that type a character are lighter than the others.
        const BOOL down = [keyboard isDown:key];
        const BOOL on = [keyboard isOn:key] || [self moves:key] || (down && kTouchKeys[key].usage == kTouchGlobe);
        // The keys at the rim keep as far from it as from each other.
        const CGFloat rim = unit * 0.05;
        if (r.x < 1) cap.origin.x += rim, cap.size.width -= rim;
        if (r.x + r.w > width - 1) cap.size.width -= rim;
        if (r.y < 1) cap.origin.y += rim, cap.size.height -= rim;
        if (r.y + r.h > height - 1) cap.size.height -= rim;
        const CGFloat rest = layout->wide || !kTouchKeys[key].name || kTouchKeys[key].usage == kTouchSpace ? 0.15 : 0.08;
        [on ? NSColor.controlAccentColor : [NSColor colorWithWhite:1 alpha:down ? 0.36 : rest] setFill];
        const CGFloat round = unit * (layout->wide ? 0.2 : 0.14);
        [[NSBezierPath bezierPathWithRoundedRect:cap xRadius:round yRadius:round] fill];
        if (kTouchKeys[key].usage == kTouchSpace) continue;

        NSColor *ink = [NSColor colorWithWhite:1 alpha:0.92];
        // The pad has few keys and is small: its legends are larger for their keys.
        const CGFloat size = unit * (!kTouchKeys[key].name ? 0.4 : layout->wide ? 0.26 : 0.24);
        if (touch_is_symbol(key)) {
            NSImageSymbolConfiguration *look = [[NSImageSymbolConfiguration configurationWithPointSize:size weight:NSFontWeightRegular]
                configurationByApplyingConfiguration:[NSImageSymbolConfiguration configurationWithHierarchicalColor:ink]];
            NSImage *image = [[NSImage imageWithSystemSymbolName:[keyboard legend:key] accessibilityDescription:nil]
                imageWithSymbolConfiguration:look];
            const NSSize extent = image.size;
            [image drawInRect:NSMakeRect(NSMidX(cap) - extent.width / 2, NSMidY(cap) - extent.height / 2, extent.width, extent.height)
                     fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1 respectFlipped:YES hints:nil];
        } else {
            NSDictionary *look = @{NSFontAttributeName: [NSFont systemFontOfSize:size], NSForegroundColorAttributeName: ink};
            const NSSize extent = [[keyboard legend:key] sizeWithAttributes:look];
            [[keyboard legend:key] drawAtPoint:NSMakePoint(NSMidX(cap) - extent.width / 2, NSMidY(cap) - extent.height / 2)
                                withAttributes:look];
        }
    }
}
@end

@implementation Keyboard {
    IMKServer *server;
    IOHIDUserDeviceRef device;
    id elsewhere;
    TouchState state;
    NSTimeInterval since[kTouchKeyCount];
    BOOL capsLock;
    NSArray<NSString *> *legends;
    unsigned layout;
    SystemSoundID sound;  // 0 without the file

    NSStatusItem *item;
    NSPanel *panel;
    NSVisualEffectView *glass;  // under the keys
    KeyView *keys;
    BOOL shown, atTop;
    BOOL changing;  // from one layout to the other: the keyboard is fading out or in for that
    BOOL dragged;   // a finger is moving it

    __weak id focus;  // the controller of the client that has it
    BOOL takesText;   // that client does
    BOOL locked;
    enum { kNoChoice, kRaise, kLower } choice;  // the user's, until the focus changes
}

- (instancetype)init {
    self = [super init];
    const NSInteger last = [NSUserDefaults.standardUserDefaults integerForKey:kLayoutKey];
    layout = last > 0 && last < kTouchLayoutCount ? (unsigned)last : 0;
    [self publish];
    // A user interface sound: as loud as alerts are, and silent when the user has turned those of the interface off.
    if (AudioServicesCreateSystemSoundID((__bridge CFURLRef)[NSURL fileURLWithPath:kClickSound], &sound) != kAudioServicesNoError) sound = 0;
    panel = [[NSPanel alloc] initWithContentRect:NSZeroRect styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                         backing:NSBackingStoreBuffered defer:NO];
    panel.level = kCGAssistiveTechHighWindowLevel;
    panel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary |
                               NSWindowCollectionBehaviorStationary | NSWindowCollectionBehaviorIgnoresCycle;
    panel.hidesOnDeactivate = NO;
    panel.animationBehavior = NSWindowAnimationBehaviorNone;
    panel.opaque = NO;
    panel.backgroundColor = NSColor.clearColor;
    panel.contentView.wantsLayer = YES;
    glass = [[NSVisualEffectView alloc] initWithFrame:panel.contentView.bounds];
    glass.material = NSVisualEffectMaterialHUDWindow;
    glass.blendingMode = NSVisualEffectBlendingModeBehindWindow;
    glass.state = NSVisualEffectStateActive;
    glass.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    glass.wantsLayer = YES;
    glass.layer.cornerCurve = kCACornerCurveContinuous;
    glass.layer.masksToBounds = YES;
    glass.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    [panel.contentView addSubview:glass];
    keys = [[KeyView alloc] initWithFrame:panel.contentView.bounds];
    [panel.contentView addSubview:keys];
    [self dress];

    NSString *name = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleDisplayName"];
    item = [NSStatusBar.systemStatusBar statusItemWithLength:NSSquareStatusItemLength];
    item.button.image = [NSImage imageWithSystemSymbolName:@"keyboard" accessibilityDescription:name];
    item.button.toolTip = name;
    item.button.target = self;
    item.button.action = @selector(toggle);
    [item.button sendActionOn:NSEventMaskLeftMouseUp | NSEventMaskRightMouseUp];

    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(screenChanged)
                                               name:NSApplicationDidChangeScreenParametersNotification object:nil];
    NSNotificationCenter *workspace = NSWorkspace.sharedWorkspace.notificationCenter;
    [workspace addObserver:self selector:@selector(letGo) name:NSWorkspaceWillSleepNotification object:nil];
    [workspace addObserver:self selector:@selector(letGo) name:NSWorkspaceSessionDidResignActiveNotification object:nil];
    [self listen:(__bridge NSString *)kTISNotifySelectedKeyboardInputSourceChanged with:@selector(relabel)];
    [self listen:@"com.apple.screenIsLocked" with:@selector(lock)];
    [self listen:@"com.apple.screenIsUnlocked" with:@selector(unlock)];
    [self relabel];
    elsewhere = [NSEvent addBackgroundTouchMonitorWithHandler:^{ [self touchedElsewhere]; }];
    server = [[IMKServer alloc] initWithName:@TOUCH_KEYBOARD_ID "_Connection" bundleIdentifier:@TOUCH_KEYBOARD_ID];
    return self;
}

// AppKit holds these back from an application that is not active, and this one never is.
- (void)listen:(NSString *)name with:(SEL)selector {
    [NSDistributedNotificationCenter.defaultCenter addObserver:self selector:selector name:name object:nil
                                            suspensionBehavior:NSNotificationSuspensionBehaviorDeliverImmediately];
}

#pragma mark Keys

- (void)publish {
    NSDictionary *properties = @{
        @kIOHIDReportDescriptorKey: [NSData dataWithBytes:kTouchDescriptor length:sizeof(kTouchDescriptor)],
        @kIOHIDProductKey: @TOUCH_KEYBOARD_PRODUCT,
        // Every login session has a keyboard, and all of them see each other's.
        @kIOHIDSerialNumberKey: @(getuid()).stringValue,
        @kIOHIDBuiltInKey: @YES,
        // IOHIDEventDriver::parseKeyboardElement takes the Globe key only from a keyboard with this property.
        @"AppleVendorSupported": @YES,
    };
    device = IOHIDUserDeviceCreateWithProperties(NULL, (__bridge CFDictionaryRef)properties, IOHIDUserDeviceOptionsCreateOnActivate);
    if (!device) {
        NSLog(@"the system refused the HID keyboard");
        exit(1);
    }
    IOHIDUserDeviceRegisterSetReportBlock(device, ^(IOHIDReportType type, uint32_t identifier, const uint8_t *report, CFIndex length) {
        (void)type, (void)identifier;
        const BOOL lit = length > 0 && report[0] & 1;
        dispatch_async(dispatch_get_main_queue(), ^{
            self->capsLock = lit;
            [self relabel];
        });
        return kIOReturnSuccess;
    });
    // Not the main queue: the system waits for the answer to a report, and the main thread may be waiting for an application.
    IOHIDUserDeviceSetDispatchQueue(device, dispatch_queue_create(TOUCH_KEYBOARD_ID, DISPATCH_QUEUE_SERIAL));
    IOHIDUserDeviceActivate(device);
}

- (void)send:(TouchReports)out {
    for (unsigned i = 0; i < out.count; ++i)
        IOHIDUserDeviceHandleReportWithTimeStamp(device, mach_absolute_time(), (const uint8_t *)&out.report[i], sizeof(TouchReport));
}

- (void)click {
    if (sound && ![NSUserDefaults.standardUserDefaults boolForKey:kSilentKey]) AudioServicesPlaySystemSound(sound);
}

- (void)toggleClick {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    [defaults setBool:![defaults boolForKey:kSilentKey] forKey:kSilentKey];
    [self click];
}

- (void)press:(unsigned)key at:(NSTimeInterval)time {
    since[key] = time;
    [self click];
    if (kTouchKeys[key].usage == kTouchHide) return;
    const uint8_t before = state.now.modifiers;
    [self send:touch_down(&state, key)];
    [self redraw:key from:before];
}

- (void)lift:(unsigned)key at:(NSTimeInterval)time {
    const NSTimeInterval held = time - since[key];
    if (kTouchKeys[key].usage == kTouchHide) {
        choice = kLower;
        [self settleAfter:0];
        return;
    }
    // The time after which AppKit's press gesture takes a press for more than a click.
    const BOOL tapped = held < NSEvent.doubleClickInterval;
    if (kTouchKeys[key].usage == kTouchCapsLock && held < kCapsLockHold)
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)((kCapsLockHold - held) * NSEC_PER_SEC)), dispatch_get_main_queue(),
                       ^{ [self up:key tapped:tapped]; });
    else
        [self up:key tapped:tapped];
}

- (void)up:(unsigned)key tapped:(BOOL)tapped {
    const uint8_t before = state.now.modifiers;
    [self send:touch_up(&state, key, tapped)];
    [self redraw:key from:before];
}

- (void)letGo {
    [keys forgetFingers];
    if (dragged && shown && !changing) panel.alphaValue = 1;
    dragged = NO;
    [self send:touch_release(&state)];
    [self relabel];
}

- (void)redraw:(unsigned)key from:(uint8_t)modifiers {
    if (modifiers != state.now.modifiers) {
        [self relabel];
        return;
    }
    const TouchRect r = touch_rect(key, (float)keys.bounds.size.width, (float)keys.bounds.size.height);
    [keys setNeedsDisplayInRect:NSMakeRect(r.x, r.y, r.w, r.h)];
}

- (void)relabel {
    const uint8_t down = state.now.modifiers;
    // Bits 1 and 5, 2 and 6: the left and right shift and option.
    legends = legendsWith((down & 0x22 ? shiftKey : 0) | (down & 0x44 ? optionKey : 0) | (capsLock ? alphaLock : 0));
    keys.needsDisplay = YES;
}

- (BOOL)isOn:(unsigned)key {
    return state.now.modifiers & touch_modifier(key) || (capsLock && kTouchKeys[key].usage == kTouchCapsLock);
}

- (BOOL)isDown:(unsigned)key {
    return state.fingers[key] != 0;
}

- (NSString *)legend:(unsigned)key {
    return legends[key];
}

#pragma mark Layout and place

- (unsigned)layout {
    return layout;
}

// The layout that floats has round corners and a shadow; the wide one is flush with the screen's edges.
- (void)dress {
    const BOOL floats = kTouchLayouts[layout].wide != 0;
    if (!floats) glass.layer.cornerRadius = 0;
    panel.hasShadow = floats;
}

// Glass behind a window does not move with a layer, and a window that changes its size draws every key again on the way: the
// keyboard comes, goes and changes its layout by its window's opacity, which only the window server has to work for.
- (void)fade:(BOOL)up for:(NSTimeInterval)duration then:(void (^)(void))after {
    [NSAnimationContext runAnimationGroup:^(NSAnimationContext *context) {
        context.duration = duration;
        context.timingFunction = [CAMediaTimingFunction functionWithName:up ? kCAMediaTimingFunctionEaseOut : kCAMediaTimingFunctionEaseIn];
        self->panel.animator.alphaValue = up ? 1 : 0;
    } completionHandler:after];
}

- (void)away {
    if (shown || changing) return;
    [panel orderOut:nil];
    [self letGo];
}

// Out quickly, in at ease: the eye follows what appears.
- (void)nextLayout {
    [self letGo];
    if (changing) return;
    void (^change)(void) = ^{
        self->layout = (self->layout + 1) % kTouchLayoutCount;
        [NSUserDefaults.standardUserDefaults setInteger:self->layout forKey:kLayoutKey];
        [self dress];
        NSScreen *screen = [self screen];
        if (screen) [self->panel setFrame:[self placeOn:screen] display:YES];
        self->keys.needsDisplay = YES;
        [self->panel displayIfNeeded];
        [self->panel invalidateShadow];
    };
    if (!shown || !panel.visible) {
        change();
        return;
    }
    changing = YES;
    [self fade:NO for:kLayoutOut then:^{
        change();
        [self fade:self->shown for:kLayoutIn then:^{
            self->changing = NO;
            [self away];
        }];
    }];
}

- (NSScreen *)screen {
    NSScreen *screen = nil;
    for (NSScreen *s in NSScreen.screens)
        if (CGDisplayIsBuiltin([s.deviceDescription[@"NSScreenNumber"] unsignedIntValue])) screen = s;
    return screen;
}

// A keyboard that floats, within the screen and against the edge it is nearest to: only its distance from that edge changes.
static NSRect atEdge(NSRect frame, NSRect within) {
    const CGFloat left = NSMinX(frame) - NSMinX(within), right = NSMaxX(within) - NSMaxX(frame);
    const CGFloat bottom = NSMinY(frame) - NSMinY(within), top = NSMaxY(within) - NSMaxY(frame);
    const CGFloat least = MIN(MIN(left, right), MIN(bottom, top));
    frame.origin.x = MAX(NSMinX(within) + kEdgeGap, MIN(frame.origin.x, NSMaxX(within) - frame.size.width - kEdgeGap));
    frame.origin.y = MAX(NSMinY(within) + kEdgeGap, MIN(frame.origin.y, NSMaxY(within) - frame.size.height - kEdgeGap));
    if (least == left) frame.origin.x = NSMinX(within) + kEdgeGap;
    else if (least == right) frame.origin.x = NSMaxX(within) - frame.size.width - kEdgeGap;
    else if (least == bottom) frame.origin.y = NSMinY(within) + kEdgeGap;
    else frame.origin.y = NSMaxY(within) - frame.size.height - kEdgeGap;
    return frame;
}

// Where the keyboard goes on SCREEN. The wide layout spans it at the bottom, or at the top when it was left there: it does not
// move by itself, since at the top the hands that type on it cover the screen. The other layout floats where it was left, at
// first in the lower right corner.
- (NSRect)placeOn:(NSScreen *)screen {
    const TouchLayout *shape = &kTouchLayouts[layout];
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    NSRect place = screen.frame;
    if (!shape->wide) {
        place.size.height = touch_height((float)place.size.width, (float)place.size.height);
        NSRect above = place;
        above.origin.y = NSMaxY(screen.visibleFrame) - place.size.height;
        atTop = [defaults boolForKey:kWideAtTopKey];
        return atTop ? above : place;
    }
    const CGDirectDisplayID display = [screen.deviceDescription[@"NSScreenNumber"] unsignedIntValue];
    const CGFloat millimetres = CGDisplayScreenSize(display).width;
    // A display that does not tell its size: 5.5 points to the millimetre, this tablet's.
    const CGFloat scale = millimetres > 0 ? screen.frame.size.width / millimetres : 5.5;
    const NSRect within = screen.visibleFrame;
    place.size = NSMakeSize(round(shape->wide * scale), round(shape->tall * scale));
    // Concentric with the caps: their radius and their distance from the rim.
    glass.layer.cornerRadius = round(place.size.height / shape->rows * 0.3);
    NSString *left = [defaults stringForKey:kFloatOriginKey];
    place.origin = left ? NSPointFromString(left) : NSMakePoint(NSMaxX(within) - place.size.width, NSMinY(within) + within.size.height / 4);
    place = atEdge(place, within);
    atTop = NSMidY(place) > NSMidY(within);
    return place;
}

// The wide layout only moves up and down.
- (void)dragTo:(NSPoint)origin {
    NSScreen *screen = [self screen];
    if (!screen) return;
    NSRect frame = panel.frame;
    if (kTouchLayouts[layout].wide) frame.origin.x = MAX(NSMinX(screen.frame), MIN(origin.x, NSMaxX(screen.frame) - frame.size.width));
    frame.origin.y = MAX(NSMinY(screen.frame), MIN(origin.y, NSMaxY(screen.visibleFrame) - frame.size.height));
    [panel setFrameOrigin:frame.origin];
    if (!dragged) panel.alphaValue = kDraggedAlpha;
    dragged = YES;
}

- (void)dropped {
    NSScreen *screen = [self screen];
    if (!screen) return;
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    if (kTouchLayouts[layout].wide) [defaults setObject:NSStringFromPoint(panel.frame.origin) forKey:kFloatOriginKey];
    else [defaults setBool:NSMidY(panel.frame) > NSMidY(screen.frame) forKey:kWideAtTopKey];
    dragged = NO;
    const NSRect place = [self placeOn:screen];
    [NSAnimationContext runAnimationGroup:^(NSAnimationContext *context) {
        context.duration = kSettle;
        context.timingFunction = [CAMediaTimingFunction functionWithControlPoints:0.23 :1 :0.32 :1];
        [self->panel.animator setFrame:place display:YES];
        // Not while it fades for another reason: that fade ends as the keyboard is to be.
        if (self->shown && !self->changing) self->panel.animator.alphaValue = 1;
    }];
}

#pragma mark Coming and going

// AppKit looks for a new text field after an event of the application's queue, and what a finger does never passes through that:
// a web page, one view with many fields, would keep the focus change to itself until the next key. An event without a meaning, the
// one a script launches a running application with, makes AppKit look. A tap ends before the press gesture takes it for more than
// a click, most of them long before that.
- (void)touchedElsewhere {
    for (NSNumber *after in @[@0.25, @(NSEvent.doubleClickInterval + 0.1)])
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(after.doubleValue * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            const pid_t front = NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier;
            NSAppleEventDescriptor *nothing = [NSAppleEventDescriptor
                appleEventWithEventClass:kASAppleScriptSuite eventID:kASLaunchEvent
                        targetDescriptor:[NSAppleEventDescriptor descriptorWithProcessIdentifier:front]
                                returnID:kAutoGenerateReturnID transactionID:kAnyTransactionID];
            [nothing sendEventWithOptions:NSAppleEventSendNoReply | NSAppleEventSendNeverInteract timeout:0 error:nil];
        });
}

- (void)enter:(id)controller client:(id<IMKTextInput>)client {
    focus = controller;
    // The client is still busy with the focus change it reports.
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self->focus != controller) return;
        // Without a field in the focus the length is INT_MAX. The Finder's icons take text too, to select a file by its name.
        self->takesText = client.length != INT_MAX &&
                          ![client.validAttributesForMarkedText containsObject:@"__NSUsesFloatingInputWindow"];
        self->choice = kNoChoice;
        [self settleAfter:0];
    });
}

- (void)leave:(id)controller {
    // The next client may enter before this one leaves.
    if (focus != controller) return;
    focus = nil;
    takesText = NO;
    [self settleAfter:kNextField];
}

// A click raises or lowers the keyboard; a secondary click, which a finger held on the icon makes, opens its one setting.
- (void)toggle {
    const NSEvent *event = NSApp.currentEvent;
    if (event.type == NSEventTypeRightMouseUp || event.modifierFlags & NSEventModifierFlagControl) {
        const BOOL chinese = [NSLocale.preferredLanguages.firstObject hasPrefix:@"zh"];
        NSMenu *menu = [NSMenu new];
        NSMenuItem *click = [menu addItemWithTitle:chinese ? @"按键音" : @"Key Click" action:@selector(toggleClick) keyEquivalent:@""];
        click.target = self;
        click.state = [NSUserDefaults.standardUserDefaults boolForKey:kSilentKey] ? NSControlStateValueOff : NSControlStateValueOn;
        [menu popUpMenuPositioningItem:nil atLocation:NSMakePoint(0, NSMaxY(item.button.bounds) + 4) inView:item.button];
        return;
    }
    choice = shown ? kLower : kRaise;
    [self settleAfter:0];
}

- (void)lock {
    locked = YES;
    [self letGo];
    [self settleAfter:0];
}

- (void)unlock {
    locked = NO;
    [self settleAfter:0];
}

- (void)screenChanged {
    [self letGo];
    [self settleAfter:0];
}

- (void)settleAfter:(NSTimeInterval)delay {
    NSScreen *screen = [self screen];
    const BOOL raise = screen && !locked && (choice == kNoChoice ? takesText : choice == kRaise);
    if (raise && !changing) [panel setFrame:[self placeOn:screen] display:YES];
    if (raise == shown) return;
    shown = raise;
    // The change of layout ends as the keyboard is by then.
    if (changing) return;
    if (shown && !panel.visible) {
        panel.alphaValue = 0;
        [panel orderFrontRegardless];
    }
    // It lowers after DELAY unless it was raised again by then: from one field to the next it stays as it is.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)((shown ? 0 : delay) * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (self->changing) return;
        [self fade:self->shown for:self->shown ? 0.2 : 0.14 then:^{ [self away]; }];
    });
}
@end

// Where the running keyboard has its keys, in points from the top left corner of the main display, for a test to touch them.
static int printLayout(void) {
    CGDirectDisplayID displays[8];
    uint32_t count = 0;
    CGGetActiveDisplayList(8, displays, &count);
    for (uint32_t i = 0; i < count; ++i) {
        const CGRect r = CGDisplayBounds(displays[i]);
        if (!CGDisplayIsBuiltin(displays[i])) continue;
        printf("display %g %g %g %g rotation %g\n", r.origin.x, r.origin.y, r.size.width, r.size.height,
               CGDisplayRotation(displays[i]));
    }
    NSArray *plain = legendsWith(0), *shifted = legendsWith(shiftKey);
    for (NSDictionary *window in CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly, kCGNullWindowID))) {
        const pid_t owner = [window[(__bridge id)kCGWindowOwnerPID] intValue];
        if ([window[(__bridge id)kCGWindowLayer] intValue] != kCGAssistiveTechHighWindowLevel ||
            ![[NSRunningApplication runningApplicationWithProcessIdentifier:owner].bundleIdentifier isEqual:@TOUCH_KEYBOARD_ID])
            continue;
        CGRect at = CGRectZero;
        CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)window[(__bridge id)kCGWindowBounds], &at);
        printf("keyboard %g %g %g %g\n", at.origin.x, at.origin.y, at.size.width, at.size.height);
        // The layout the keyboard was last changed to is the one it shows.
        const NSInteger last = [NSUserDefaults.standardUserDefaults integerForKey:kLayoutKey];
        const TouchLayout *shape = &kTouchLayouts[last > 0 && last < kTouchLayoutCount ? last : 0];
        printf("layout %s\n", shape->name);
        for (unsigned key = shape->first; key < (unsigned)shape->first + shape->count; ++key) {
            const TouchRect r = touch_rect(key, (float)at.size.width, (float)at.size.height);
            printf("key %#x %.1f %.1f %s %s\n", kTouchKeys[key].usage, at.origin.x + r.x + r.w / 2, at.origin.y + r.y + r.h / 2,
                   [plain[key] UTF8String], [shifted[key] UTF8String]);
        }
        return 0;
    }
    puts("keyboard hidden");
    return 1;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc == 2 && !strcmp(argv[1], "--layout")) return printLayout();
        [NSApplication sharedApplication];
        keyboard = [Keyboard new];
        [NSApp run];
    }
}
