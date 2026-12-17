// macOS 原生窗口后端：NSWindow + NSView + CAMetalLayer
// 为什么需要它：ANGLE 在 macOS 上的 EGLNativeWindowType 必须是 CAMetalLayer*
// （Metal / MoltenVK surface 都只接受 NSView / CAMetalLayer），传 X11 Window 会崩溃。

#include <sys/sysctl.h>
#include <string>
#import <Cocoa/Cocoa.h>
#import <IOSurface/IOSurface.h>
#import <CoreFoundation/CoreFoundation.h>
#include <CommonCrypto/CommonDigest.h>
#include <dispatch/dispatch.h>
static void* gFpsOverlayView = nullptr;

// ---- 跨版本共享配置：~/Library/Caches/MinecraftonmacOS/clientversion/settings.plist ----
static std::string readSavedBackend();
static void saveBackend(const std::string& backend);
static NSString* g_mceSharedNotice = nil;
static bool g_mceSharedNoticeShown = false;
static bool g_mceStartupNoticesDone = false;

static NSArray* mceSharedSettingKeys(void) {
    return @[@"MCELanguage", @"MCESeenPrivacyVersion", @"MCESideCell",
             @"MCEFpsEnabled", @"MCEFpsBgAlpha", @"MCEFpsFontSize", @"MCEFpsFontKind",
             @"MCEFpsColorR", @"MCEFpsColorG", @"MCEFpsColorB",
             @"MCEFpsPosXRatio", @"MCEFpsPosYRatio",
             @"MCEUsageStatsEnabled", @"MCEUsageStatsConsentTime"];
}
static NSString* mceSharedSettingsPath(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Caches/MinecraftonmacOS/clientversion/settings.plist"];
}
static void mceSharedSettingsWrite(void) {
    NSUserDefaults* d = [NSUserDefaults standardUserDefaults];
    NSMutableDictionary* m = [NSMutableDictionary dictionary];
    for (NSString* k in mceSharedSettingKeys()) { id v = [d objectForKey:k]; if (v) m[k] = v; }
    NSString* cur = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
    if (cur) m[@"__writer"] = cur;
    NSString* path = mceSharedSettingsPath();
    [[NSFileManager defaultManager] createDirectoryAtPath:[path stringByDeletingLastPathComponent]
                              withIntermediateDirectories:YES attributes:nil error:nil];
    [m writeToFile:path atomically:YES];
}
static void mceSharedSettingsAdopt(void) {
    NSUserDefaults* d = [NSUserDefaults standardUserDefaults];
    NSFileManager* fm = [NSFileManager defaultManager];
    BOOL fresh = ([d objectForKey:@"MCEFpsEnabled"] == nil && [d objectForKey:@"MCELanguage"] == nil);
    NSDictionary* shared = [NSDictionary dictionaryWithContentsOfFile:mceSharedSettingsPath()];
    if (shared.count) {
        for (NSString* k in mceSharedSettingKeys()) { if (shared[k]) [d setObject:shared[k] forKey:k]; }
        [d synchronize];
        if (fresh) g_mceSharedNotice = [[NSString stringWithFormat:@"已自动沿用 %@ 版本的配置（语言、帧率显示等）。", shared[@"__writer"] ?: @"其它"] copy];
        return;
    }
    NSString* prefs = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Preferences"];
    NSString* selfId = [[NSBundle mainBundle] bundleIdentifier];
    NSDictionary* best = nil; NSDate* bestDate = nil; NSString* bestVer = nil;
    for (NSString* f in [fm contentsOfDirectoryAtPath:prefs error:nil]) {
        if (![f hasPrefix:@"cn.silentstudio.minecraftbedrock.mac."] || ![f hasSuffix:@".plist"]) continue;
        NSString* dom = [f substringToIndex:f.length - 6];
        if (selfId && [dom isEqualToString:selfId]) continue;
        NSString* fp = [prefs stringByAppendingPathComponent:f];
        NSDictionary* pd = [NSDictionary dictionaryWithContentsOfFile:fp];
        if (!pd[@"MCEFpsEnabled"] && !pd[@"MCELanguage"]) continue;
        NSDate* date = [[fm attributesOfItemAtPath:fp error:nil] objectForKey:NSFileModificationDate];
        if (!bestDate || [date compare:bestDate] == NSOrderedDescending) { best = pd; bestDate = date; bestVer = [dom lastPathComponent]; }
    }
    if (best) {
        for (NSString* k in mceSharedSettingKeys()) { if (best[k]) [d setObject:best[k] forKey:k]; }
        [d synchronize];
        mceSharedSettingsWrite();
        g_mceSharedNotice = [[NSString stringWithFormat:@"已自动沿用其它版本的配置（来自 %@ 的偏好设置：语言、帧率显示等）。", bestVer ?: @"?"] copy];
    }
}


// 由 mcpelauncher-core（minecraft_utils.cpp）提供：游戏最后渲染的离屏 FBO 及尺寸
extern "C" int mcpe_last_offscreen_fbo();
extern "C" int mcpe_last_offscreen_viewport(int idx);
extern "C" unsigned int mcpe_last_offscreen_texture();
extern "C" unsigned int mcpe_fbo_texture(int fbo);
static unsigned int g_compositorLastTex = 0;   // 上一次有效的合成纹理
#import <QuartzCore/CAMetalLayer.h>
#import <CoreGraphics/CGEventSource.h>
#import <CoreGraphics/CGColor.h>

#include "window_cocoa.h"

#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <dlfcn.h>
#include <cstring>
#include <cstdio>
#include <pthread.h>
#include <cstdlib>
#include <vector>
#include <set>
#include <string>

// ---- ANGLE 平台枚举（Khronos 头里没有，手动定义）----
#ifndef EGL_PLATFORM_ANGLE_ANGLE
#define EGL_PLATFORM_ANGLE_TYPE_OPENGL_ANGLE      0x3207
#define EGL_PLATFORM_ANGLE_ANGLE                 0x3202
#define EGL_PLATFORM_ANGLE_TYPE_ANGLE            0x3203
#define EGL_PLATFORM_ANGLE_TYPE_DEFAULT_ANGLE    0x3204
#define EGL_PLATFORM_ANGLE_TYPE_METAL_ANGLE      0x3489
#define EGL_PLATFORM_ANGLE_TYPE_VULKAN_ANGLE     0x3450
#endif

namespace {

// macOS 虚拟键码 -> mcpelauncher KeyCode
KeyCode macKeyToKeyCode(unsigned short kc) {
    switch (kc) {
        case 0x00: return KeyCode::A;
        case 0x0B: return KeyCode::B;
        case 0x08: return KeyCode::C;
        case 0x02: return KeyCode::D;
        case 0x0E: return KeyCode::E;
        case 0x03: return KeyCode::F;
        case 0x05: return KeyCode::G;
        case 0x04: return KeyCode::H;
        case 0x22: return KeyCode::I;
        case 0x26: return KeyCode::J;
        case 0x28: return KeyCode::K;
        case 0x25: return KeyCode::L;
        case 0x2E: return KeyCode::M;
        case 0x2D: return KeyCode::N;
        case 0x1F: return KeyCode::O;
        case 0x23: return KeyCode::P;
        case 0x0C: return KeyCode::Q;
        case 0x0F: return KeyCode::R;
        case 0x01: return KeyCode::S;
        case 0x11: return KeyCode::T;
        case 0x20: return KeyCode::U;
        case 0x09: return KeyCode::V;
        case 0x0D: return KeyCode::W;
        case 0x07: return KeyCode::X;
        case 0x10: return KeyCode::Y;
        case 0x06: return KeyCode::Z;

        case 0x1D: return KeyCode::NUM_0;
        case 0x12: return KeyCode::NUM_1;
        case 0x13: return KeyCode::NUM_2;
        case 0x14: return KeyCode::NUM_3;
        case 0x15: return KeyCode::NUM_4;
        case 0x17: return KeyCode::NUM_5;
        case 0x16: return KeyCode::NUM_6;
        case 0x1A: return KeyCode::NUM_7;
        case 0x1C: return KeyCode::NUM_8;
        case 0x19: return KeyCode::NUM_9;

        case 0x24: return KeyCode::ENTER;
        case 0x30: return KeyCode::TAB;
        case 0x31: return KeyCode::SPACE;
        case 0x33: return KeyCode::BACKSPACE;
        case 0x35: return KeyCode::ESCAPE;
        case 0x75: return KeyCode::DELETE;
        case 0x7B: return KeyCode::LEFT;
        case 0x7C: return KeyCode::RIGHT;
        case 0x7D: return KeyCode::DOWN;
        case 0x7E: return KeyCode::UP;
        case 0x73: return KeyCode::HOME;
        case 0x77: return KeyCode::END;
        case 0x74: return KeyCode::PAGE_UP;
        case 0x79: return KeyCode::PAGE_DOWN;
        case 0x39: return KeyCode::CAPS_LOCK;

        case 0x7A: return KeyCode::FN1;
        case 0x78: return KeyCode::FN2;
        case 0x63: return KeyCode::FN3;
        case 0x76: return KeyCode::FN4;
        case 0x60: return KeyCode::FN5;
        case 0x61: return KeyCode::FN6;
        case 0x62: return KeyCode::FN7;
        case 0x64: return KeyCode::FN8;
        case 0x65: return KeyCode::FN9;
        case 0x6D: return KeyCode::FN10;
        case 0x67: return KeyCode::FN11;
        case 0x6F: return KeyCode::FN12;

        case 0x38: return KeyCode::LEFT_SHIFT;
        case 0x3C: return KeyCode::RIGHT_SHIFT;
        case 0x3B: return KeyCode::LEFT_CTRL;
        case 0x3E: return KeyCode::RIGHT_CTRL;
        case 0x3A: return KeyCode::LEFT_ALT;
        case 0x3D: return KeyCode::RIGHT_ALT;
        case 0x37: return KeyCode::LEFT_SUPER;
        case 0x36: return KeyCode::RIGHT_SUPER;

        case 0x52: return KeyCode::NUMPAD_0;
        case 0x53: return KeyCode::NUMPAD_1;
        case 0x54: return KeyCode::NUMPAD_2;
        case 0x55: return KeyCode::NUMPAD_3;
        case 0x56: return KeyCode::NUMPAD_4;
        case 0x57: return KeyCode::NUMPAD_5;
        case 0x58: return KeyCode::NUMPAD_6;
        case 0x59: return KeyCode::NUMPAD_7;
        case 0x5B: return KeyCode::NUMPAD_8;
        case 0x5C: return KeyCode::NUMPAD_9;
        case 0x43: return KeyCode::NUMPAD_MULTIPLY;
        case 0x45: return KeyCode::NUMPAD_ADD;
        case 0x4E: return KeyCode::NUMPAD_SUBTRACT;
        case 0x4B: return KeyCode::NUMPAD_DIVIDE;
        case 0x41: return KeyCode::NUMPAD_DECIMAL;
        case 0x4C: return KeyCode::ENTER;

        case 0x1B: return KeyCode::MINUS;
        case 0x18: return KeyCode::EQUAL;
        case 0x21: return KeyCode::LEFT_BRACKET;
        case 0x1E: return KeyCode::RIGHT_BRACKET;
        case 0x2A: return KeyCode::BACKSLASH;
        case 0x29: return KeyCode::SEMICOLON;
        case 0x27: return KeyCode::APOSTROPHE;
        case 0x2B: return KeyCode::COMMA;
        case 0x2F: return KeyCode::PERIOD;
        case 0x2C: return KeyCode::SLASH;
        case 0x32: return KeyCode::GRAVE;
        default:   return KeyCode::UNKNOWN;
    }
}

int modsFromFlags(NSEventModifierFlags flags) {
    int mods = 0;
    if (flags & NSEventModifierFlagShift)   mods |= KEY_MOD_SHIFT;
    if (flags & NSEventModifierFlagControl) mods |= KEY_MOD_CTRL;
    if (flags & NSEventModifierFlagOption)  mods |= KEY_MOD_ALT;
    if (flags & NSEventModifierFlagCommand) mods |= KEY_MOD_SUPER;
    if (flags & NSEventModifierFlagCapsLock)mods |= KEY_MOD_CAPSLOCK;
    return mods;
}

} // namespace

// ============================ ContentView ============================
@interface MCPEContentView : NSView <NSTextInputClient> {
    CocoaGameWindow* owner;
    NSTrackingArea* tracking;
    NSMutableAttributedString* markedText;
}
- (instancetype)initWithOwner:(CocoaGameWindow*)o frame:(NSRect)frame;
- (void)setOwner:(CocoaGameWindow*)o;
@end

@implementation MCPEContentView

- (instancetype)initWithOwner:(CocoaGameWindow*)o frame:(NSRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        owner = o;
        markedText = [[NSMutableAttributedString alloc] init];
        [self setWantsLayer:YES];
        [self registerForDraggedTypes:@[NSPasteboardTypeFileURL]];
    }
    return self;
}

- (void)setOwner:(CocoaGameWindow*)o { owner = o; }

- (BOOL)isFlipped { return YES; }          // 左上角原点，符合游戏坐标
- (BOOL)acceptsFirstResponder { return YES; }
- (BOOL)acceptsFirstMouse:(NSEvent*)event { return YES; }
- (BOOL)canBecomeKeyView { return YES; }

- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    if (tracking) [self removeTrackingArea:tracking];
    tracking = [[NSTrackingArea alloc]
        initWithRect:[self bounds]
             options:(NSTrackingMouseMoved | NSTrackingActiveAlways | NSTrackingInVisibleRect)
               owner:self
            userInfo:nil];
    [self addTrackingArea:tracking];
}

- (void)viewDidChangeBackingProperties {
    [super viewDidChangeBackingProperties];
    if (owner) owner->handleDrawableSizeChanged();
}

- (void)setFrameSize:(NSSize)newSize {
    [super setFrameSize:newSize];
    if (owner) {
        owner->handleResize((int)newSize.width, (int)newSize.height);
        owner->handleDrawableSizeChanged();
    }
}

// ---------- 键盘 ----------
- (void)keyDown:(NSEvent*)event {
    if (owner) owner->handleKeyboard((int)[event keyCode], true, [event isARepeat],
                                     ([event modifierFlags] & NSEventModifierFlagCapsLock) != 0);
    if (owner && owner->isTextInputActive()) {
        [self interpretKeyEvents:@[event]];
    }
}

- (void)keyUp:(NSEvent*)event {
    if (owner) owner->handleKeyboard((int)[event keyCode], false, false,
                                     ([event modifierFlags] & NSEventModifierFlagCapsLock) != 0);
}

- (void)flagsChanged:(NSEvent*)event {
    if (owner) owner->handleFlagsChanged((int)[event keyCode],
                                         ([event modifierFlags] & NSEventModifierFlagCapsLock) != 0);
}

// ---------- 鼠标 ----------
- (NSPoint)localPoint:(NSEvent*)event {
    NSPoint p = [self convertPoint:[event locationInWindow] fromView:nil];
    // 游戏用「像素」坐标（drawable 尺寸 = point * backingScale），鼠标事件是 point
    CGFloat sc = self.window ? self.window.backingScaleFactor : 1.0;
    return NSMakePoint(p.x * sc, p.y * sc);
}

// Android 按钮号：左=1 右=2 中=3（与 SDL3 窗口一致）；Cocoa buttonNumber 是 0 基
- (int)androidButton:(NSEvent*)e {
    NSInteger b = [e buttonNumber];
    if (b == 0) return 1;
    if (b == 1) return 2;
    if (b == 2) return 3;
    return 8 + (int)b - 3;
}
- (void)mouseDown:(NSEvent*)e        { if (owner) { NSPoint p=[self localPoint:e]; owner->handleMouseButton(p.x,p.y,1,true);} }
- (void)mouseUp:(NSEvent*)e          { if (owner) { NSPoint p=[self localPoint:e]; owner->handleMouseButton(p.x,p.y,1,false);} }
- (void)rightMouseDown:(NSEvent*)e   { if (owner) { NSPoint p=[self localPoint:e]; owner->handleMouseButton(p.x,p.y,2,true);} }
- (void)rightMouseUp:(NSEvent*)e     { if (owner) { NSPoint p=[self localPoint:e]; owner->handleMouseButton(p.x,p.y,2,false);} }
- (void)otherMouseDown:(NSEvent*)e   { if (owner) { NSPoint p=[self localPoint:e]; owner->handleMouseButton(p.x,p.y,[self androidButton:e],true);} }
- (void)otherMouseUp:(NSEvent*)e     { if (owner) { NSPoint p=[self localPoint:e]; owner->handleMouseButton(p.x,p.y,[self androidButton:e],false);} }

- (void)mouseMoved:(NSEvent*)e {
    if (!owner) return;
    if (owner->getCursorDisabled()) {
        // 光标锁定时：用相对位移（NSEvent delta），游戏转视角用 onMouseRelativePosition
        CGFloat sc = self.window ? self.window.backingScaleFactor : 1.0;
        owner->handleMouseMove([e deltaX] * sc, [e deltaY] * sc, true);
        return;
    }
    NSPoint p = [self localPoint:e];
    owner->handleMouseMove(p.x, p.y, false);
}
- (void)mouseDragged:(NSEvent*)e      { [self mouseMoved:e]; }
- (void)rightMouseDragged:(NSEvent*)e { [self mouseMoved:e]; }
- (void)otherMouseDragged:(NSEvent*)e { [self mouseMoved:e]; }

- (void)scrollWheel:(NSEvent*)e {
    if (!owner) return;
    NSPoint p = [self localPoint:e];
    owner->handleMouseScroll(p.x, p.y, [e scrollingDeltaX], [e scrollingDeltaY]);
}

// ---------- 拖放 ----------
- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)sender { return NSDragOperationCopy; }

- (BOOL)performDragOperation:(id<NSDraggingInfo>)sender {
    NSPasteboard* pb = [sender draggingPasteboard];
    NSArray* urls = [pb readObjectsForClasses:@[NSURL.class]
                                      options:@{NSPasteboardURLReadingFileURLsOnlyKey: @YES}];
    if (owner && urls.count > 0) {
        for (NSURL* u in urls) {
            if (u.isFileURL) owner->handleDrop(std::string([[u path] UTF8String]));
        }
        return YES;
    }
    return NO;
}

// ---------- NSTextInputClient（输入法）----------
- (BOOL)hasMarkedText { return [markedText length] > 0; }

- (NSRange)markedRange {
    if ([markedText length] > 0) return NSMakeRange(0, [markedText length]);
    return NSMakeRange(NSNotFound, 0);
}

- (NSRange)selectedRange { return NSMakeRange(NSNotFound, 0); }

- (void)setMarkedText:(id)string selectedRange:(NSRange)selRange replacementRange:(NSRange)replaceRange {
    [markedText setAttributedString:string];
}

- (void)unmarkText { [markedText setAttributedString:[[NSAttributedString alloc] init]]; }

- (void)insertText:(id)string replacementRange:(NSRange)replaceRange {
    NSString* s = nil;
    if ([string isKindOfClass:[NSAttributedString class]]) s = [string string];
    else s = (NSString*)string;
    if (owner && s) owner->handleText(std::string([s UTF8String]));
    [self unmarkText];
}

- (void)doCommandBySelector:(SEL)selector { }

- (NSArray*)validAttributesForMarkedText { return @[]; }

- (NSAttributedString*)attributedSubstringForProposedRange:(NSRange)range actualRange:(NSRange*)actualRange {
    return nil;
}

- (NSUInteger)characterIndexForPoint:(NSPoint)point { return 0; }

- (NSRect)firstRectForCharacterRange:(NSRange)range actualRange:(NSRange*)actualRange {
    NSRect r = [self frame];
    r.origin = [self.window convertPointToScreen:r.origin];
    return r;
}

@end

// ---- FPS 悬浮层（右上角，可拖动） ----
@interface MCEFlippedView : NSView
@end
@implementation MCEFlippedView
- (BOOL)isFlipped { return YES; }
@end

@interface MCEFpsOverlayView : NSView {
    double fpsValue;
}
- (void)setFps:(double)fps;
- (void)refreshStyle;
- (void)saveFpsPosition;
@end
@implementation MCEFpsOverlayView
- (instancetype)initWithFrame:(NSRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        fpsValue = 0;
        [self setAutoresizingMask:NSViewNotSizable];
        NSPanGestureRecognizer* pan = [[NSPanGestureRecognizer alloc] initWithTarget:self action:@selector(handlePan:)];
        [self addGestureRecognizer:pan];
        [self refreshStyle];
    }
    return self;
}
- (BOOL)acceptsFirstMouse:(NSEvent*)ev { (void)ev; return YES; }
- (void)refreshStyle {
    NSUserDefaults* d = [NSUserDefaults standardUserDefaults];
    BOOL en = [d objectForKey:@"MCEFpsEnabled"] ? [d boolForKey:@"MCEFpsEnabled"] : NO;
    double fs = [d objectForKey:@"MCEFpsFontSize"] ? [d doubleForKey:@"MCEFpsFontSize"] : 12.0;
    CGFloat nh = fs + 12.0, nw = fs * 5.5;
    NSView* pv = [self superview];
    CGFloat nx = self.frame.origin.x, ny = self.frame.origin.y;
    if (pv) {
        CGFloat maxx = pv.bounds.size.width - nw, maxy = pv.bounds.size.height - nh;
        if (maxx < 0) maxx = 0; if (maxy < 0) maxy = 0;
        double rx = [d objectForKey:@"MCEFpsPosXRatio"] ? [d doubleForKey:@"MCEFpsPosXRatio"] : -1.0;
        double ry = [d objectForKey:@"MCEFpsPosYRatio"] ? [d doubleForKey:@"MCEFpsPosYRatio"] : -1.0;
        if (rx < 0 || ry < 0) { nx = maxx - 8; ny = 8; }   // 默认 右上角（flipped 坐标）
        else { nx = rx * maxx; ny = ry * maxy; }
    }
    [self setFrame:NSMakeRect(nx, ny, nw, nh)];
    [self setHidden:!en];
    [self setNeedsDisplay:YES];
}
- (void)saveFpsPosition {
    NSView* pv = [self superview];
    if (!pv) return;
    CGFloat maxx = pv.bounds.size.width - self.frame.size.width;
    CGFloat maxy = pv.bounds.size.height - self.frame.size.height;
    double rx = maxx > 0 ? self.frame.origin.x / maxx : 0.0;
    double ry = maxy > 0 ? self.frame.origin.y / maxy : 0.0;
    [[NSUserDefaults standardUserDefaults] setDouble:rx forKey:@"MCEFpsPosXRatio"];
    [[NSUserDefaults standardUserDefaults] setDouble:ry forKey:@"MCEFpsPosYRatio"];
    [[NSUserDefaults standardUserDefaults] synchronize];
        mceSharedSettingsWrite();
}
- (void)setFps:(double)fps {
    if (fabs(fps - fpsValue) < 0.3) return;
    fpsValue = fps;
    [self setNeedsDisplay:YES];
}
- (void)handlePan:(NSPanGestureRecognizer*)g {
    NSView* pv = [self superview];
    if (!pv) return;
    NSPoint t = [g translationInView:pv];
    NSRect f = [self frame];
    f.origin.x += t.x; f.origin.y += t.y;
    if (f.origin.x < 0) f.origin.x = 0;
    if (f.origin.y < 0) f.origin.y = 0;
    if (f.origin.x > pv.bounds.size.width - f.size.width) f.origin.x = pv.bounds.size.width - f.size.width;
    if (f.origin.y > pv.bounds.size.height - f.size.height) f.origin.y = pv.bounds.size.height - f.size.height;
    [self setFrame:f];
    [g setTranslation:NSZeroPoint inView:pv];
    if (g.state == NSGestureRecognizerStateEnded) [self saveFpsPosition];
}
- (void)drawRect:(NSRect)dirty {
    (void)dirty;
    NSUserDefaults* d = [NSUserDefaults standardUserDefaults];
    double bgA = [d objectForKey:@"MCEFpsBgAlpha"] ? [d doubleForKey:@"MCEFpsBgAlpha"] : 0.55;
    double fs = [d objectForKey:@"MCEFpsFontSize"] ? [d doubleForKey:@"MCEFpsFontSize"] : 12.0;
    double cr = [d objectForKey:@"MCEFpsColorR"] ? [d doubleForKey:@"MCEFpsColorR"] : 1.0;
    double cg = [d objectForKey:@"MCEFpsColorG"] ? [d doubleForKey:@"MCEFpsColorG"] : 1.0;
    double cb = [d objectForKey:@"MCEFpsColorB"] ? [d doubleForKey:@"MCEFpsColorB"] : 1.0;
    BOOL sysFont = [[d stringForKey:@"MCEFpsFontKind"] isEqualToString:@"system"];
    [[NSColor colorWithCalibratedWhite:0.0 alpha:bgA] setFill];
    [[NSBezierPath bezierPathWithRoundedRect:[self bounds] xRadius:6.0 yRadius:6.0] fill];
    NSString* s = [NSString stringWithFormat:@"%.0f FPS", fpsValue];
    NSColor* tc = [NSColor colorWithCalibratedRed:cr green:cg blue:cb alpha:1.0];
    NSFont* font = sysFont ? [NSFont systemFontOfSize:fs weight:NSFontWeightSemibold]
                           : [NSFont monospacedDigitSystemFontOfSize:fs weight:NSFontWeightSemibold];
    NSDictionary* attrs = @{ NSFontAttributeName: font, NSForegroundColorAttributeName: tc };
    NSSize sz = [s sizeWithAttributes:attrs];
    NSPoint pt = NSMakePoint((self.bounds.size.width - sz.width) / 2.0, (self.bounds.size.height - sz.height) / 2.0);
    [s drawAtPoint:pt withAttributes:attrs];
}
@end

// ============================ NSWindow 委托 ============================
@interface MCPEWindowDelegate : NSObject <NSWindowDelegate> {
    CocoaGameWindow* owner;
}
- (instancetype)initWithOwner:(CocoaGameWindow*)o;
@end


// ---- 自定义 About 窗口 + 菜单处理 ----
static NSAttributedString* mceLinkTitle(NSString* str) {
    NSMutableAttributedString* a = [[NSMutableAttributedString alloc] initWithString:str];
    [a addAttribute:NSForegroundColorAttributeName value:[NSColor linkColor] range:NSMakeRange(0, a.length)];
    return a;
}

@interface MCESettingsSidebarDS : NSObject <NSTableViewDataSource, NSTableViewDelegate>
@property (nonatomic, copy) NSArray* titles;
@property (nonatomic, copy) NSArray* symbols;
@property (nonatomic, copy) void (^onSelect)(NSInteger row);
@end

@implementation MCESettingsSidebarDS
- (NSInteger)numberOfRowsInTableView:(NSTableView*)tv { return (NSInteger)self.titles.count; }
- (NSView*)tableView:(NSTableView*)tv viewForTableColumn:(NSTableColumn*)col row:(NSInteger)row {
    NSTableCellView* cell = [tv makeViewWithIdentifier:@"MCESideCell" owner:self];
    if (!cell) {
        cell = [[NSTableCellView alloc] initWithFrame:NSMakeRect(0, 0, 160, 28)];
        [cell setIdentifier:@"MCESideCell"];
        NSImageView* iv = [[NSImageView alloc] initWithFrame:NSMakeRect(2, 4, 18, 18)];
        [iv setImageScaling:NSImageScaleProportionallyDown];
        [cell addSubview:iv];
        [cell setImageView:iv];
        NSTextField* tf = [NSTextField labelWithString:@""];
        [tf setFrame:NSMakeRect(26, 3, 120, 20)];
        [tf setFont:[NSFont systemFontOfSize:13]];
        [tf setLineBreakMode:NSLineBreakByTruncatingTail];
        [cell addSubview:tf];
        [cell setTextField:tf];
    }
    cell.textField.stringValue = (row < (NSInteger)self.titles.count) ? self.titles[row] : @"";
    cell.imageView.image = (row < (NSInteger)self.symbols.count) ? [NSImage imageWithSystemSymbolName:self.symbols[row] accessibilityDescription:nil] : nil;
    return cell;
}
- (void)tableViewSelectionDidChange:(NSNotification*)note {
    NSTableView* tv = (NSTableView*)note.object;
    if (self.onSelect) self.onSelect(tv.selectedRow);
}
@end

@interface MCEAppMenuHandler : NSObject
- (void)showAbout:(id)sender;
- (void)showPrivacy:(id)sender;
- (void)showLicenses:(id)sender;
- (void)showSettings:(id)sender;
- (void)promptStatsIfNeeded;
- (void)selectSettingsPageByIndex:(NSInteger)sel;
- (void)openGitHub:(id)sender;
@end

static const char* kMCEPrivacyTextCN = R"MCEPRIVACY(
Minecraft on macOS 隐私政策
更新日期：2026 年 12 月 16 日
生效日期：2026 年 12 月 16 日

SilentStudio（下称“我们”）是“Minecraft on macOS”（下称“本应用”）的开源开发者团队。本应用是面向 macOS 的第三方兼容层，与 Mojang Synergies AB 及 Microsoft 无任何关联，也未获得其认可或授权。Minecraft 是 Mojang Synergies AB 的商标。

我们依据《中华人民共和国个人信息保护法》（下称“PIPL”）、《中华人民共和国网络安全法》《中华人民共和国数据安全法》等法律法规制定本政策，说明您在使用本应用时，我们如何对待您的个人信息。

本政策仅适用于中国大陆用户，且仅适用于本应用 macOS 版本。
如果您位于中国大陆以外，请参阅我们的英文版隐私政策。项目网站、代码仓库及您主动使用的 Microsoft / Mojang 服务，适用其各自的规则，不适用本政策。

一、我们处理哪些信息
本应用的单机功能无需注册账号即可使用。我们不接入广告、统计或崩溃上报类第三方 SDK，不会获取系统设备标识符（如 IDFA、MAC 地址）、位置、通讯录、相机或麦克风等信息。我们仅处理以下信息：

（一）本地游戏数据（不离开您的设备）
为运行游戏，本应用会在您的设备本地保存游戏设置、存档和日志，路径为：
~/Library/Application Support/MinecraftonmacOS/
这些数据仅保存在您的设备上，我们无法访问、读取或上传。

（二）使用统计数据（去标识化信息，需您主动开启）
为统计开源项目的使用情况，在您主动开启“使用统计”功能后，本应用会向位于中华人民共和国大陆境内的统计服务器发送以下信息：
• 随机生成的安装标识符（由本应用随机生成，并非系统设备标识符，与您的 Microsoft 账号无关）；
• 在线状态；
• 累计使用时长；
• 本应用版本号。
我们仅将上述信息用于统计用户总量、当前在线人数和累计使用时长，并可能在项目网站或代码仓库中展示汇总结果。我们不会读取或上传您的 Microsoft 账号、游戏存档或其他游戏内容。
特别说明：该安装标识符具有持续性，可与同一设备上的多次使用记录相关联，因此属于去标识化信息，而非匿名化信息。我们不会将其与您的 Microsoft 账号关联，也不会用于识别您的真实身份，但依据 PIPL，我们仍按个人信息保护标准对其进行管理，并为您提供本政策第四部分所述的控制方式。
使用统计功能默认关闭。在您未主动开启前，我们不会生成或发送安装标识符及上述统计数据。

（三）服务器访问日志（安全与故障排查）
统计服务器在接收请求时，会记录访问日志，包括 IP 地址、请求时间、User-Agent、请求路径。我们仅将这些日志用于服务器安全审计、故障排查和防止滥用，不用于用户画像、统计展示或识别用户身份。日志按《中华人民共和国网络安全法》要求留存不少于六个月，期限届满后删除或脱敏处理。

二、处理使用统计数据的合法性基础与简化安排
我们处理使用统计数据的合法性基础是PIPL 第十三条第（一）项规定的“取得个人的同意”。
本项目为开源非商业项目。在我们处理个人信息数量不足 10 万人时，我们依据《小型个人信息处理者个人信息保护简化措施规定》采取简化告知与响应安排，但不会降低对您基本权利的保护标准。如未来处理规模发生重大变化，我们将相应调整本政策。
拒绝或关闭使用统计，不会影响本应用的单机功能，也不会导致任何功能降级。

三、Microsoft 账号登录
您可以选择登录 Microsoft 账号，以使用 Xbox Live、商城或联机等功能。该登录由 Microsoft 提供，并受 Microsoft 隐私声明约束。
• 我们不会接触您的密码；
• 登录产生的凭据由 Microsoft 的组件保存在您的本机；
• 我们的使用统计服务器不接收您的 Microsoft 账号标识符或登录凭据；
• 您使用 Microsoft / Mojang 服务时产生的数据处理，由 Microsoft 按其隐私声明处理，可能涉及境外，请同时参阅其隐私声明。

四、您的权利与控制方式
依据 PIPL，您对个人信息享有查阅、复制、更正、补充、删除、撤回同意以及要求解释说明等权利。具体行使方式如下：
1. 开启与关闭使用统计：您可以在应用设置中随时开启或关闭“使用统计”。关闭后，我们将立即停止后续收集，应用端同时停止心跳并删除或停用本地安装标识符。
2. 撤回同意：关闭使用统计即视为撤回同意。对于关闭前已收集的安装标识符及关联使用记录，您可通过本政策第九部分的联系方式要求删除。
3. 删除本地数据：您可以直接删除 ~/Library/Application Support/MinecraftonmacOS/ 路径下的文件，以清除本地设置、存档和日志。
4. 服务器端数据的查阅、更正、删除：您可通过第九部分的非公开联系方式提出请求。我们将在收到请求后 15 个工作日内完成核验并处理，不收取费用。核验时我们不会要求您提供超出必要范围的身份信息。
5. 解释说明：如您对本政策或我们的处理规则有疑问，可通过第九部分联系方式要求我们作出解释说明。

五、对外提供、转让与公开披露
除您主动使用的 Microsoft / Mojang 官方服务外，我们不会向任何第三方提供您的个人信息。
我们不会出售您的个人信息。使用统计的汇总结果（如总用户数、当前在线人数）可能在项目网站或代码仓库展示，但当汇总样本过小（例如当前在线人数低于 5 人）时，我们仅展示“少于 5 人”或区间，不展示精确数值，避免通过汇总结果识别特定设备或个人。
如未来发生合并、分立、解散或项目移交，涉及个人信息转移的，我们将告知您接收方信息，并要求接收方继续受本政策约束；变更处理目的的，将重新取得您的同意。

六、数据存储地点与期限
存储地点：我们的使用统计服务器由 SilentStudio 运营，位于中华人民共和国大陆境内；如使用境内云服务商提供基础设施，其仅按我们的指令处理，不用于其他目的。本应用自身收集的使用统计数据仅存储于中国大陆，不向境外传输。本地游戏数据始终保存在您的设备上。您主动使用 Microsoft / Mojang 服务时，相关数据由 Microsoft 处理，不属本政策所述我方统计处理。
存储期限：
• 本地游戏数据：由您自行控制，直至您在设备上删除；
• 安装标识符及关联的使用统计数据：服务器端保留 12 个月，期限届满后删除或进行不可逆聚合处理，使其无法再与特定设备关联；
• 服务器访问日志：按《网络安全法》要求留存不少于六个月，期限届满后删除或脱敏。
我们不会在实现上述目的所必需的最短时间之外保留信息。

七、数据安全
我们采取传输加密、服务器访问权限控制、将安装标识符与 Microsoft 账号隔离处理等措施，防止使用统计数据被未经授权访问、泄露、篡改或丢失。
如发生个人信息安全事件，我们将按 PIPL 要求及时告知您事件基本情况、可能影响、已采取的处置措施及您可采取的补救措施，并按规定向主管部门报告。

八、未成年人保护
本应用不面向不满十四周岁的未成年人，我们不会主动收集其个人信息。单机使用本应用不需要进行年龄确认，也不需要开启使用统计。
使用统计功能默认关闭。当您主动开启使用统计功能时，即表示您确认：您已年满十四周岁，或已获得父母或其他监护人的同意。该确认通过开启统计时的弹窗完成，我们不会进行实名认证，也不会因此额外收集您的身份信息。
如监护人发现未成年人未经同意开启使用统计，可通过第九部分联系方式要求我们删除相关数据，我们将在核验后及时处理。

九、政策更新与联系方式
本政策如有更新，将在项目仓库（github.com/SilentCodeTeams/Minecraft-on-macOS）公布。
如更新涉及处理目的、数据类型或同意范围的实质性变化，我们将通过应用内通知等可触达方式告知您，并在必要时重新取得您的同意。
隐私请求、撤回同意、删除数据及其他个人信息相关问题，请通过以下非公开渠道联系我们：
• 邮箱：SilentStudio@Feedback.email.cn
• 项目仓库：https://github.com/SilentCodeTeams/Minecraft-on-macOS
公开的 GitHub Issues 仅用于一般性问题，请勿在 Issues 中提交包含个人信息或敏感内容的请求。
如您认为我们的处理行为侵犯了您的合法权益，也可以向网信部门等监管机构投诉或举报。
)MCEPRIVACY";

static const char* kMCEPrivacyTextIntl = R"MCEPRIVACY(
Minecraft on macOS Privacy Policy
For users outside mainland China
Last updated: December 16, 2026
Effective date: December 16, 2026

SilentStudio ("we", "us", "our") develops Minecraft on macOS (the "App"). The App is an open-source compatibility layer for macOS. The App is not affiliated with, endorsed by, or authorized by Mojang Synergies AB or Microsoft. Minecraft is a trademark of Mojang Synergies AB.

This policy explains how we handle information when you use the App. It applies to users outside mainland China. If you are located in mainland China, please refer to our Simplified Chinese privacy policy.

Depending on where you live, you may have rights under the EU General Data Protection Regulation ("GDPR"), the UK GDPR as amended by the Data (Use and Access) Act 2025 ("UK GDPR"), the ePrivacy Directive and its UK equivalent, the California Consumer Privacy Act as amended by the CPRA ("CCPA/CPRA"), Brazil's LGPD, Canada's PIPEDA, Australia's Privacy Act, Singapore's PDPA, or other applicable laws. Where this policy does not specifically address a right available under your local law, you may exercise that right through the contact channel in Section 11.

1. Controller and scope
The controller responsible for the processing described in this policy is SilentStudio, an open-source developer team. We do not have a registered company entity. You can reach us at the contact details in Section 11.
This policy applies to the macOS version of the App and to the usage-statistics processing described below. It does not apply to:
• the project website, code repository, or any third-party website;
• Microsoft / Mojang services you choose to use (those are governed by Microsoft's privacy statement);
• local game data that never leaves your device.

2. What we process
The App's single-player functionality does not require an account and does not collect your name, phone number, contacts, location, camera, or microphone data. We do not include advertising, analytics, or crash-reporting SDKs. We process the following categories of information.

(a) Local game data — stays on your device
Settings, saves, and logs are stored locally at:
~/Library/Application Support/MinecraftonmacOS/
These files remain on your device. We cannot access, read, or upload them.

(b) Pseudonymous usage data — sent to our server only if you opt in
If you actively enable "Usage Statistics", the App sends the following to our statistics server located in mainland China:
• a randomly generated installation identifier (generated by the App, not a system device identifier such as IDFA or MAC address, and not linked to your Microsoft account);
• online presence status;
• cumulative usage time;
• App version number.
We use this data solely to count total users, players currently online, and total play time, and we may display aggregate figures on our website or repository. We do not read or upload your Microsoft account, game saves, or any other game content.
The installation identifier is persistent and can associate multiple sessions with the same installation. We therefore classify it and the associated usage records as pseudonymous data, not anonymous data. It does not directly identify you and is not linked to your Microsoft account, but under the GDPR and similar laws, pseudonymous data that can be attributed to an individual by additional information is treated as personal data. We handle it accordingly and provide the controls described in this policy.
Usage statistics is disabled by default. Before you actively enable it, we do not generate or send the installation identifier or any of the data listed above.

(c) Server access logs — security and troubleshooting
When our statistics server receives a request, it records access logs including IP address, request time, User-Agent, and request path. We use these logs only for server security auditing, troubleshooting, and abuse prevention. We do not use them for user profiling, statistical display, or identifying users. Logs are retained for at least six months as required by applicable security regulations in mainland China, and are deleted or redacted after that period.

3. Lawful basis (GDPR / UK GDPR)
For users in the EEA, the UK, and Switzerland, we rely on the following lawful bases:
Sending pseudonymous usage data after you enable Usage Statistics — Consent — GDPR Art. 6(1)(a); UK GDPR Art. 6(1)(a)
Generating and storing the installation identifier on your device — Consent under ePrivacy Art. 5(3) / UK ePrivacy — see Section 4
Server access logs for security and troubleshooting — Legitimate interests — GDPR Art. 6(1)(f); UK GDPR Art. 6(1)(f)
Our legitimate interest for server logs is to maintain the security and integrity of our infrastructure. The logs are limited to technical data, are not used for profiling, and are retained only for the period described in Section 7. We consider that these safeguards keep the impact on your rights and freedoms limited. You have the right to object to this processing at any time (see Section 8).
Refusing or disabling Usage Statistics does not affect the App's single-player functionality and does not lead to any service degradation.

4. Device storage and ePrivacy consent
The installation identifier is generated and stored on your device. Under Article 5(3) of the ePrivacy Directive and its UK equivalent, storing or accessing information on your terminal equipment requires your consent unless it is strictly necessary for a service you have requested.
We therefore ask for your consent before generating or using the installation identifier for Usage Statistics. The consent prompt appears before any usage data is sent, and you can withdraw consent at any time through the App settings. Refusing consent leaves the App fully functional for single-player use.
If you withdraw consent, we immediately stop further collection and delete or deactivate the local installation identifier. You may also contact us to request deletion of the server-side identifier and associated usage records collected before withdrawal.

5. Microsoft account sign-in
You may sign in with a Microsoft account to use Xbox Live, the Marketplace, or multiplayer features. That sign-in is provided by Microsoft and governed by Microsoft's privacy statement.
• We never see your password.
• Sign-in credentials are stored locally by Microsoft's components.
• Our usage-statistics server does not receive your Microsoft account identifier or sign-in credentials.
• When you use Microsoft / Mojang services, Microsoft processes your data under its own privacy statement. That processing may involve transfers outside your country and is not covered by this policy.

6. Sharing, sale, and disclosure
We do not sell your personal information, and we do not share it for cross-context behavioral advertising as those terms are defined under the CCPA/CPRA.
We do not provide personal information to third parties except:
• through the Microsoft / Mojang services you choose to use;
• to infrastructure providers located in mainland China that host our statistics server, acting only on our instructions and not for their own purposes;
• where required by law, regulation, or valid legal process.
Aggregate usage figures (e.g., total users, players currently online) may be published. When the sample is too small (for example, fewer than 5 players currently online), we display only "fewer than 5" or a range, not an exact number, to avoid identifying a specific installation or user through the aggregate.
If we are involved in a merger, reorganization, dissolution, or transfer of the project, and personal information is transferred, we will inform you of the recipient and require the recipient to continue to be bound by this policy. If the purposes of processing change, we will seek fresh consent where required.

7. Retention
Local game data — Until you delete it on your device
Installation identifier and associated usage records — 12 months on our server, then deleted or irreversibly aggregated so that it can no longer be associated with a specific device
Server access logs — At least 6 months as required by applicable security regulations in mainland China, then deleted or redacted
We do not retain information longer than necessary for the purposes described in this policy. Where a longer period is required by law, we retain only what is necessary for that legal requirement.

8. Your rights
Depending on your location, you may have the following rights:
• Access — to obtain confirmation of whether we process your personal data and a copy of it;
• Correction — to rectify inaccurate personal data;
• Deletion — to erase personal data where the legal conditions are met;
• Restriction — to restrict processing (GDPR Art. 18 / UK GDPR Art. 18);
• Data portability — to receive your data in a structured, commonly used, machine-readable format (GDPR Art. 20 / UK GDPR Art. 20);
• Objection — to object to processing based on legitimate interests (GDPR Art. 21 / UK GDPR Art. 21); you may object at any time to our processing of server access logs;
• Withdrawal of consent — where processing is based on consent, including ePrivacy consent, you may withdraw it at any time without affecting the lawfulness of processing before withdrawal;
• Lodge a complaint — with your local supervisory authority.
How to exercise your rights:
• Local data: delete ~/Library/Application Support/MinecraftonmacOS/ on your device.
• Usage statistics: disable "Usage Statistics" in the App settings to stop further collection immediately. To request deletion of server-side identifier and usage records, contact us at silentstudio@feedback.email.cn.
• Server logs: to object to or request deletion of server logs, contact us at the same address.
We will respond within 30 days of receiving a verified request, or within the shorter period required by applicable law. We do not charge a fee for exercising your rights. When verifying a request, we will not ask you to provide more identity information than is necessary.
EU / UK representative: We have determined that we are not required to designate a representative under Article 27 GDPR / UK GDPR because our processing is occasional, low-risk, does not involve large-scale special category data, and is unlikely to result in a risk to your rights and freedoms. We nevertheless respond to all requests through the contact channel above.

9. Children
The App is not directed to children below the age of digital consent applicable in their jurisdiction. We do not knowingly process personal data of children below that age.
The applicable age varies:
• EEA: generally 16, or 13 where a Member State has lowered the threshold under GDPR Art. 8(1);
• UK: 13 under UK GDPR Art. 8;
• California and some other US states: 13 under the Children's Online Privacy Protection Act (COPPA);
• Other jurisdictions: the age set by local law.
Usage Statistics is disabled by default. When you actively enable Usage Statistics, you confirm that you are at least the applicable age of digital consent in your jurisdiction, or that you have obtained consent from your parent or guardian. This confirmation is made through the in-App prompt and does not involve real-name verification or additional identity collection. This confirmation is made through the in-App prompt at the point you actively enable Usage Statistics, without geo-locating you or collecting identity documents. For low-risk processing such as aggregate usage statistics, a just-in-time self-declaration of this kind is proportionate to the risk and consistent with the “reasonable efforts” standard under GDPR Art. 8(2) and UK GDPR Art. 8(3), and with the neutral age-screening expectations of COPPA.
Parents or guardians who believe a child has enabled Usage Statistics without consent may contact us at silentstudio@feedback.email.cn to request deletion. We will verify and act promptly.

10. International transfers
Our usage-statistics server is located in mainland China. If you are in the EEA, the UK, or Switzerland and enable Usage Statistics, your pseudonymous usage data will be transferred to and stored in mainland China. This is a transfer to a third country under GDPR Chapter V / UK GDPR Chapter V.
Transfer mechanism:
• For EEA users: we rely on the European Commission's Standard Contractual Clauses (SCCs) for transfers to third-country controllers.
• For UK users: we rely on the UK International Data Transfer Addendum to the SCCs.
• For Swiss users: we rely on the SCCs as adapted for Switzerland.
Because the data is pseudonymous, limited to aggregate statistics, and does not include your Microsoft account, game saves, or direct identifiers, we consider that the transfer does not involve large-scale or high-risk processing. We have implemented encryption in transit and access controls on the server. You can obtain a copy of the relevant safeguards by contacting us. You can disable Usage Statistics at any time to stop further transfers. Server access logs are generated in mainland China and are not transferred to other countries by us.

11. Changes and contact
Updates to this policy will be posted in the project repository:
https://github.com/SilentCodeTeams/Minecraft-on-macOS
If a change materially affects the purposes, categories, or consent scope, we will provide a prominent notice in the App and, where required, seek fresh consent.
Privacy requests, consent withdrawal, deletion, and objections:
• Email: silentstudio@feedback.email.cn
• Project repository: https://github.com/SilentCodeTeams/Minecraft-on-macOS
Public GitHub Issues are for general questions only. Do not submit requests containing personal information or sensitive content through GitHub Issues.

12. Additional disclosures by region
This section supplements the rights described above. It does not limit those rights.
EEA and UK
• Supervisory authority: you may lodge a complaint with your local data protection authority.
• Automated decision-making: we do not make decisions based solely on automated processing, including profiling, that produce legal or similarly significant effects.
• UK DUAA 2025: the UK GDPR as amended by the Data (Use and Access) Act 2025 continues to provide the core rights described in Section 8. Where the DUAA changes procedural or transfer rules, we will apply the amended UK GDPR.
California (CCPA/CPRA)
We do not meet the CCPA's "business" thresholds at present, but we voluntarily provide the following disclosures:
• Categories collected: unique identifier (installation identifier), internet or network activity information (online presence, cumulative usage time, App version).
• Purposes: counting total users, online players, and play time.
• Sale/Sharing: we do not sell personal information and do not share it for cross-context behavioral advertising.
• Retention: as described in Section 7.
• Rights: you may request to know, delete, or correct your personal information, and you may designate an authorized agent. We will not discriminate against you for exercising these rights.
Brazil (LGPD)
You may exercise the rights in Art. 18 LGPD, including confirmation, access, correction, anonymization, portability, deletion, and information about sharing. Our legal basis for Usage Statistics is consent (Art. 7, I LGPD). You may contact the ANPD as the supervisory authority.
Canada (PIPEDA)
We rely on your consent for Usage Statistics. You may withdraw consent at any time. You may contact the Office of the Privacy Commissioner of Canada if you are not satisfied with our response.
Australia (Privacy Act)
We handle personal information in accordance with the Australian Privacy Principles. You may access and correct your personal information, and you may complain to the OAIC.
Singapore (PDPA)
We rely on your consent for Usage Statistics. You may withdraw consent and request access or correction. You may contact the PDPC.
)MCEPRIVACY";

static const char* kMCELicenseTextCN = R"MCELICENSE(开源许可与致谢

Minecraft on macOS 是一个开源的非官方 macOS 兼容层。本应用不包含任何 Minecraft 游戏文件——游戏本体来自您自有的 Minecraft 正版授权。

本应用离不开下面这些开源项目：

mcpelauncher-manifest — GPL-3.0
  Android bionic ELF loader（linker）、libc-shim、FakeJni / jnivm、FakeAndroid 框架层与启动核心。
  https://github.com/minecraft-linux/mcpelauncher-manifest

ANGLE — BSD-3-Clause
  OpenGL ES → Metal 的图形翻译层。
  https://chromium.googlesource.com/angle/angle

Cocoa 窗口后端 — MIT
  本仓库自研：NSWindow + CAMetalLayer 窗口、输入事件、FBO 合成器、设置窗口与隐私弹窗等。
  https://github.com/SilentCodeTeams/Minecraft-on-macOS

还有：
• libc-shim / fakejnivm / fake_egl 等（来自 mcpelauncher 及本项目的修改，GPL-3.0）
• Apple 系统框架（AppKit、Metal、CoreFoundation 等），依 Apple SDK 许可使用

致谢
感谢 mcpelauncher 项目及其贡献者；感谢 ANGLE 与 Chromium 社区；感谢所有为本项目提交 issue、测试和反馈的人。

许可声明
• 本仓库对 mcpelauncher-manifest 的补丁以 GPL-3.0 发布。
• ANGLE 的版权归其作者所有，按 BSD-3-Clause 使用（保留版权声明）。
• 自研 Cocoa 后端代码以 MIT 许可发布。
• Minecraft 是 Mojang Synergies AB 的商标。本应用与 Mojang Synergies AB 及 Microsoft 无任何关联，也未获其认可或授权。
• 完整许可文本见仓库中的 LICENSE-NOTES.md 和各自源码文件头部的声明。

GitHub: https://github.com/SilentCodeTeams/Minecraft-on-macOS)MCELICENSE";
static const char* kMCELicenseTextEN = R"MCELICENSE(Open Source Licenses & Credits

Minecraft on macOS is an open-source, unofficial compatibility layer for macOS. It does not include any Minecraft game files — the game comes from your own licensed copy of Minecraft.

This app exists thanks to these open-source projects:

mcpelauncher-manifest — GPL-3.0
  Android bionic ELF loader (linker), libc-shim, FakeJni / jnivm, the FakeAndroid framework layer and the launch core.
  https://github.com/minecraft-linux/mcpelauncher-manifest

ANGLE — BSD-3-Clause
  The OpenGL ES → Metal translation layer.
  https://chromium.googlesource.com/angle/angle

Cocoa window backend — MIT
  Written for this repository: the NSWindow + CAMetalLayer window, input handling, FBO compositor, settings window and privacy dialogs.
  https://github.com/SilentCodeTeams/Minecraft-on-macOS

Also:
• libc-shim / fakejnivm / fake_egl, etc. (from mcpelauncher and modified in this project, GPL-3.0)
• Apple system frameworks (AppKit, Metal, CoreFoundation, …), used under the Apple SDK license.

Credits
Thanks to the mcpelauncher project and its contributors, the ANGLE and Chromium communities, and everyone who reported issues, tested or gave feedback.

License notes
• Patches to mcpelauncher-manifest in this repository are licensed under GPL-3.0.
• ANGLE is copyright its authors and used under BSD-3-Clause (copyright notices retained).
• The Cocoa backend code in this repository is released under the MIT License.
• Minecraft is a trademark of Mojang Synergies AB. This app is not affiliated with, endorsed by, or authorized by Mojang Synergies AB or Microsoft.
• Full license texts are in LICENSE-NOTES.md in the repository and in the headers of the respective source files.

GitHub: https://github.com/SilentCodeTeams/Minecraft-on-macOS)MCELICENSE";

struct MceLangStr { const char* lang; const char* key; const char* val; };
static const MceLangStr kMceLangStr[] = {
    { "zh-Hans", "about_win", "关于 %@" },
    { "zh-Hant", "about_win", "關於 %@" },
    { "en", "about_win", "About %@" },
    { "ja", "about_win", "%@ について" },
    { "fr", "about_win", "À propos de %@" },
    { "de", "about_win", "Über %@" },
    { "ru", "about_win", "О %@" },
    { "es", "about_win", "Acerca de %@" },
    { "it", "about_win", "Informazioni su %@" },
    { "zh-Hans", "version_line", "游戏版本 %@ · macOS · Apple Silicon" },
    { "zh-Hant", "version_line", "版本 %@ · macOS · Apple Silicon" },
    { "en", "version_line", "Game version %@ · macOS · Apple Silicon" },
    { "ja", "version_line", "バージョン %@ · macOS · Apple Silicon" },
    { "fr", "version_line", "Version %@ · macOS · Apple Silicon" },
    { "de", "version_line", "Version %@ · macOS · Apple Silicon" },
    { "ru", "version_line", "Версия %@ · macOS · Apple Silicon" },
    { "es", "version_line", "Versión %@ · macOS · Apple Silicon" },
    { "it", "version_line", "Versione %@ · macOS · Apple Silicon" },
    { "zh-Hans", "repo", "项目仓库" },
    { "zh-Hant", "repo", "專案倉庫" },
    { "en", "repo", "Project repository" },
    { "ja", "repo", "リポジトリ" },
    { "fr", "repo", "Dépôt" },
    { "de", "repo", "Repository" },
    { "ru", "repo", "Репозиторий" },
    { "es", "repo", "Repositorio" },
    { "it", "repo", "Repository" },
    { "zh-Hans", "eula", "Minecraft 官方 EULA" },
    { "zh-Hant", "eula", "Minecraft 官方 EULA" },
    { "en", "eula", "Minecraft Official EULA" },
    { "ja", "eula", "Minecraft 公式 EULA" },
    { "fr", "eula", "EULA officiel de Minecraft" },
    { "de", "eula", "Offizielle Minecraft-EULA" },
    { "ru", "eula", "Официальная лицензия Minecraft (EULA)" },
    { "es", "eula", "EULA oficial de Minecraft" },
    { "it", "eula", "EULA ufficiale di Minecraft" },
    { "zh-Hans", "privacy", "隐私政策" },
    { "zh-Hant", "privacy", "隱私權政策" },
    { "en", "privacy", "Privacy Policy" },
    { "ja", "privacy", "プライバシーポリシー" },
    { "fr", "privacy", "Politique de confidentialité" },
    { "de", "privacy", "Datenschutzerklärung" },
    { "ru", "privacy", "Политика конфиденциальности" },
    { "es", "privacy", "Política de privacidad" },
    { "it", "privacy", "Informativa sulla privacy" },
    { "zh-Hans", "unofficial_credit", "非官方 macOS 兼容层 · SilentStudio" },
    { "en", "unofficial_credit", "Unofficial macOS compatibility layer · SilentStudio" },
    { "zh-Hans", "disclaimer", "本应用是 SilentStudio 开发的非官方 macOS 兼容层，与 Mojang Synergies AB 及 Microsoft 无任何关联，亦未获授权。\nMinecraft 是 Mojang Synergies AB 的商标。" },
    { "zh-Hant", "disclaimer", "本產品與 Mojang Synergies AB 及 Microsoft 無關。\nMinecraft 是 Mojang Synergies AB 的商標。" },
    { "en", "disclaimer", "This app is an unofficial macOS compatibility layer by SilentStudio. Not affiliated with, endorsed by, or authorized by Mojang Synergies AB or Microsoft.\nMinecraft is a trademark of Mojang Synergies AB." },
    { "ja", "disclaimer", "本製品は Mojang Synergies AB および Microsoft とは無関係です。\nMinecraft は Mojang Synergies AB の商標です。" },
    { "fr", "disclaimer", "Ce produit n'est ni affilié à Mojang Synergies AB ni à Microsoft.\nMinecraft est une marque de Mojang Synergies AB." },
    { "de", "disclaimer", "Dieses Produkt steht in keiner Verbindung zu Mojang Synergies AB oder Microsoft.\nMinecraft ist eine Marke von Mojang Synergies AB." },
    { "ru", "disclaimer", "Этот продукт не связан с Mojang Synergies AB и Microsoft.\nMinecraft — товарный знак Mojang Synergies AB." },
    { "es", "disclaimer", "Este producto no está afiliado a Mojang Synergies AB ni a Microsoft.\nMinecraft es una marca de Mojang Synergies AB." },
    { "it", "disclaimer", "Questo prodotto non è affiliato a Mojang Synergies AB né a Microsoft.\nMinecraft è un marchio di Mojang Synergies AB." },
    { "zh-Hans", "language", "语言" },
    { "zh-Hant", "language", "語言" },
    { "en", "language", "Language" },
    { "ja", "language", "言語" },
    { "fr", "language", "Langue" },
    { "de", "language", "Sprache" },
    { "ru", "language", "Язык" },
    { "es", "language", "Idioma" },
    { "it", "language", "Lingua" },
    { "zh-Hans", "settings_title", "设置" },
    { "zh-Hant", "settings_title", "設定" },
    { "en", "settings_title", "Settings" },
    { "ja", "settings_title", "設定" },
    { "fr", "settings_title", "Réglages" },
    { "de", "settings_title", "Einstellungen" },
    { "ru", "settings_title", "Настройки" },
    { "es", "settings_title", "Configuración" },
    { "it", "settings_title", "Impostazioni" },
    { "zh-Hans", "stats", "使用统计" },
    { "zh-Hant", "stats", "使用統計" },
    { "en", "stats", "Usage Statistics" },
    { "ja", "stats", "利用統計" },
    { "fr", "stats", "Statistiques d'utilisation" },
    { "de", "stats", "Nutzungsstatistiken" },
    { "ru", "stats", "Статистика использования" },
    { "es", "stats", "Estadísticas de uso" },
    { "it", "stats", "Statistiche di utilizzo" },
    { "zh-Hans", "stats_desc", "开启后，本应用会向我们的统计服务器发送随机安装标识符、在线状态、累计使用时长和版本号。我们不会读取您的微软账号、存档或游戏内容。您可以随时关闭此开关。" },
    { "zh-Hant", "stats_desc", "開啟後，本應用會向我們的統計伺服器傳送隨機產生的安裝識別碼、上線狀態、累計使用時長和版本號。我們不會讀取您的 Microsoft 帳號、存檔或遊戲內容。您可以隨時關閉此事項。" },
    { "en", "stats_desc", "When enabled, this app sends a randomly generated installation identifier, online status, cumulative usage time and version number to our statistics server. We do not read your Microsoft account, saves, or game content. You can turn this off at any time." },
    { "ja", "stats_desc", "有効にすると、ランダムに生成されたインストール識別子、オンライン状態、累計利用時間、バージョン番号を統計サーバーに送信します。Microsoft アカウント、セーブデータ、ゲーム内容は読み取りません。いつでもオフにできます。" },
    { "fr", "stats_desc", "Lorsque cette option est activée, l'application envoie un identifiant d'installation aléatoire, le statut en ligne, la durée d'utilisation cumulée et le numéro de version à notre serveur de statistiques. Nous ne lisons pas votre compte Microsoft, vos sauvegardes ni le contenu du jeu. Vous pouvez désactiver cette option à tout moment." },
    { "de", "stats_desc", "Wenn aktiviert, sendet die App eine zufällig erzeugte Installationskennung, den Online-Status, die kumulierte Nutzungszeit und die Versionsnummer an unseren Statistikserver. Wir lesen nicht dein Microsoft-Konto, deine Spielstände oder Spielinhalte. Du kannst dies jederzeit ausschalten." },
    { "ru", "stats_desc", "При включении приложение отправляет на наш сервер статистики случайный идентификатор установки, статус (в сети), суммарное время использования и номер версии. Мы не читаем ваш аккаунт Microsoft, сохранения или содержимое игры. Вы можете отключить это в любой момент." },
    { "es", "stats_desc", "Al activarse, la aplicación envía un identificador de instalación aleatorio, el estado en línea, el tiempo de uso acumulado y la versión a nuestro servidor de estadísticas. No leemos tu cuenta de Microsoft, partidas guardadas ni contenido del juego. Puedes desactivarlo en cualquier momento." },
    { "it", "stats_desc", "Se attivate, l'app invia al nostro server statistiche un identificativo di installazione casuale, lo stato online, il tempo di utilizzo cumulato e il numero di versione. Non leggiamo il tuo account Microsoft, i salvataggi o i contenuti del gioco. Puoi disattivarle in qualsiasi momento." },
    { "zh-Hans", "email_line", "联系邮箱：SilentStudio@Feedback.email.cn" },
    { "zh-Hant", "email_line", "聯絡信箱：SilentStudio@Feedback.email.cn" },
    { "en", "email_line", "Contact email: SilentStudio@Feedback.email.cn" },
    { "ja", "email_line", "連絡先メール：SilentStudio@Feedback.email.cn" },
    { "fr", "email_line", "E-mail de contact : SilentStudio@Feedback.email.cn" },
    { "de", "email_line", "Kontakt-E-Mail: SilentStudio@Feedback.email.cn" },
    { "ru", "email_line", "Контактный адрес: SilentStudio@Feedback.email.cn" },
    { "es", "email_line", "Correo de contacto: SilentStudio@Feedback.email.cn" },
    { "it", "email_line", "Email di contatto: SilentStudio@Feedback.email.cn" },
    { "zh-Hans", "issues_note", "GitHub Issues 仅用于一般性问题，请勿在 Issues 中提交包含个人信息或敏感内容的请求。" },
    { "zh-Hant", "issues_note", "GitHub Issues 僅供一般問題使用，請勿在 Issues 中提交包含個人資訊或敏感內容的請求。" },
    { "en", "issues_note", "GitHub Issues are for general questions only. Please do not submit requests containing personal or sensitive information in Issues." },
    { "ja", "issues_note", "GitHub Issues は一般的な質問専用です。個人情報や機密情報を含むリクエストは投稿しないでください。" },
    { "fr", "issues_note", "GitHub Issues est réservé aux questions générales. N'y soumettez pas de demandes contenant des informations personnelles ou sensibles." },
    { "de", "issues_note", "GitHub Issues ist nur für allgemeine Fragen gedacht. Bitte keine persönlichen oder sensiblen Informationen in Issues posten." },
    { "ru", "issues_note", "GitHub Issues — только для общих вопросов. Не публикуйте там запросы с личной или конфиденциальной информацией." },
    { "es", "issues_note", "GitHub Issues es solo para preguntas generales. No publiques solicitudes con información personal o sensible." },
    { "it", "issues_note", "GitHub Issues è solo per domande generali. Non inviare richieste con informazioni personali o sensibili." },
    { "zh-Hans", "consent_body", "开启使用统计即表示您确认：您已年满 14 周岁，或已获得父母/监护人的同意。我们仅发送随机安装标识符、在线状态、累计使用时长和版本号，不会读取您的微软账号、存档或游戏内容。" },
    { "zh-Hant", "consent_body", "開啟使用統計即表示您確認：您已達到所在地區的數位同意年齡，或已取得父母／監護人的同意。我們僅傳送隨機安裝識別碼、上線狀態、累計使用時長及版本號，不會讀取您的 Microsoft 帳號、存檔或遊戲內容。" },
    { "en", "consent_body", "By enabling Usage Statistics, you confirm that you are at least the applicable age of digital consent in your jurisdiction, or that you have obtained consent from your parent or guardian. We only send a randomly generated installation identifier, online status, cumulative usage time and version number. We do not read your Microsoft account, saves, or game content." },
    { "ja", "consent_body", "利用統計を有効にすると、あなたが居住地のデジタル同意年齢に達しているか、保護者の同意を得ていることを確認したものとみなされます。送信するのはランダムなインストール識別子、オンライン状態、累計利用時間、バージョン番号のみで、Microsoft アカウント、セーブデータ、ゲーム内容は読み取りません。" },
    { "fr", "consent_body", "En activant les statistiques d'utilisation, vous confirmez avoir atteint l'âge du consentement numérique applicable dans votre juridiction ou avoir obtenu le consentement de votre parent ou tuteur. Nous n'envoyons qu'un identifiant d'installation aléatoire, le statut en ligne, la durée d'utilisation cumulée et le numéro de version. Nous ne lisons pas votre compte Microsoft, vos sauvegardes ni le contenu du jeu." },
    { "de", "consent_body", "Mit dem Aktivieren der Nutzungsstatistiken bestätigst du, dass du das geltende Mindestalter für die Einwilligung in deiner Gerichtsbarkeit erreicht hast oder die Zustimmung deiner Eltern bzw. deines Vormunds vorliegt. Wir senden nur eine zufällige Installationskennung, Online-Status, kumulierte Nutzungszeit und Versionsnummer. Wir lesen nicht dein Microsoft-Konto, deine Spielstände oder Spielinhalte." },
    { "ru", "consent_body", "Включая статистику использования, вы подтверждаете, что достигли применимого в вашей юрисдикции возраста цифрового согласия или получили согласие родителей/опекуна. Мы отправляем только случайный идентификатор установки, статус (в сети), суммарное время использования и номер версии. Мы не читаем ваш аккаунт Microsoft, сохранения или содержимое игры." },
    { "es", "consent_body", "Al activar las estadísticas de uso, confirmas que has alcanzado la edad de consentimiento digital aplicable en tu jurisdicción o que has obtenido el consentimiento de tu padre, madre o tutor. Solo enviamos un identificador de instalación aleatorio, estado en línea, tiempo de uso acumulado y número de versión. No leemos tu cuenta de Microsoft, partidas guardadas ni contenido del juego." },
    { "it", "consent_body", "Attivando le statistiche di utilizzo, confermi di aver raggiunto l'età del consenso digitale applicabile nella tua giurisdizione o di aver ottenuto il consenso di un genitore o tutore. Inviamo solo un identificativo di installazione casuale, stato online, tempo di utilizzo cumulato e numero di versione. Non leggiamo il tuo account Microsoft, i salvataggi o i contenuti del gioco." },
    { "zh-Hans", "enable", "确认开启" },
    { "zh-Hant", "enable", "確認開啟" },
    { "en", "enable", "Enable" },
    { "ja", "enable", "有効にする" },
    { "fr", "enable", "Activer" },
    { "de", "enable", "Aktivieren" },
    { "ru", "enable", "Включить" },
    { "es", "enable", "Activar" },
    { "it", "enable", "Attiva" },
    { "zh-Hans", "cancel", "取消" },
    { "zh-Hant", "cancel", "取消" },
    { "en", "cancel", "Cancel" },
    { "ja", "cancel", "キャンセル" },
    { "fr", "cancel", "Annuler" },
    { "de", "cancel", "Abbrechen" },
    { "ru", "cancel", "Отмена" },
    { "es", "cancel", "Cancelar" },
    { "it", "cancel", "Annulla" },
    { "zh-Hans", "stopped_title", "已停止统计" },
    { "zh-Hant", "stopped_title", "已停止統計" },
    { "en", "stopped_title", "Usage statistics stopped" },
    { "ja", "stopped_title", "利用統計を停止しました" },
    { "fr", "stopped_title", "Statistiques d'utilisation désactivées" },
    { "de", "stopped_title", "Nutzungsstatistiken deaktiviert" },
    { "ru", "stopped_title", "Статистика использования отключена" },
    { "es", "stopped_title", "Estadísticas de uso desactivadas" },
    { "it", "stopped_title", "Statistiche di utilizzo disattivate" },
    { "zh-Hans", "stopped_body", "已停止统计，关闭前数据可联系邮箱删除：SilentStudio@Feedback.email.cn" },
    { "zh-Hant", "stopped_body", "已停止統計，關閉前資料可聯絡信箱刪除：SilentStudio@Feedback.email.cn" },
    { "en", "stopped_body", "Usage statistics is now off. To delete data collected before you turned it off, contact silentstudio@feedback.email.cn." },
    { "ja", "stopped_body", "統計を停止しました。停止前のデータの削除は silentstudio@feedback.email.cn までご連絡ください。" },
    { "fr", "stopped_body", "Les statistiques sont désactivées. Pour supprimer les données collectées avant la désactivation, écrivez à silentstudio@feedback.email.cn." },
    { "de", "stopped_body", "Die Statistik ist jetzt aus. Um vor dem Ausschalten erhobene Daten zu löschen, schreibe an silentstudio@feedback.email.cn." },
    { "ru", "stopped_body", "Статистика отключена. Чтобы удалить данные, собранные до отключения, напишите на silentstudio@feedback.email.cn." },
    { "es", "stopped_body", "Las estadísticas están desactivadas. Para eliminar los datos recogidos antes, escribe a silentstudio@feedback.email.cn." },
    { "it", "stopped_body", "Le statistiche sono disattivate. Per eliminare i dati raccolti prima, scrivi a silentstudio@feedback.email.cn." },
    { "zh-Hans", "ok", "好" },
    { "zh-Hant", "ok", "好" },
    { "en", "ok", "OK" },
    { "ja", "ok", "OK" },
    { "fr", "ok", "OK" },
    { "de", "ok", "OK" },
    { "ru", "ok", "ОК" },
    { "es", "ok", "OK" },
    { "it", "ok", "OK" },
    { "zh-Hans", "tab_general", "通用" },
    { "en", "tab_general", "General" },
    { "zh-Hans", "tab_data", "数据" },
    { "en", "tab_data", "Data" },
    { "zh-Hans", "tab_about", "关于" },
    { "en", "tab_about", "About" },
    { "zh-Hans", "open_data_folder", "打开数据文件夹" },
    { "en", "open_data_folder", "Open Data Folder" },
    { "zh-Hans", "data_folder_desc", "存档、设置和日志都保存在这里：" },
    { "en", "data_folder_desc", "Saves, settings and logs are stored here:" },
    { "zh-Hans", "check_updates", "检查更新" },
    { "en", "check_updates", "Check for Updates" },
    { "zh-Hans", "report_issue", "报告问题" },
    { "en", "report_issue", "Report an Issue" },
    { "zh-Hans", "open_source_licenses", "开源许可与致谢" },
    { "zh-Hant", "open_source_licenses", "開源授權與致謝" },
    { "en", "open_source_licenses", "Open Source Licenses" },
    { "zh-Hans", "tab_fps", "帧率" },
    { "zh-Hant", "tab_fps", "幀率" },
    { "en", "tab_fps", "FPS" },
    { "zh-Hans", "fps_show", "显示帧率" },
    { "en", "fps_show", "Show FPS" },
    { "zh-Hans", "fps_bg", "背景不透明度" },
    { "en", "fps_bg", "Background opacity" },
    { "zh-Hans", "fps_size", "字号" },
    { "en", "fps_size", "Font size" },
    { "zh-Hans", "fps_font", "字体" },
    { "en", "fps_font", "Font" },
    { "zh-Hans", "fps_font_mono", "等宽数字" },
    { "en", "fps_font_mono", "Monospaced digits" },
    { "zh-Hans", "fps_font_system", "系统字体" },
    { "en", "fps_font_system", "System font" },
    { "zh-Hans", "fps_color", "文字颜色" },
    { "en", "fps_color", "Text color" },
    { "zh-Hans", "fps_hint", "在游戏画面上拖动帧率框可以换位置。" },
    { "en", "fps_hint", "Drag the FPS box on the game view to move it." },
    { "zh-Hans", "tab_accessibility", "辅助功能" },
    { "zh-Hant", "tab_accessibility", "輔助功能" },
    { "en", "tab_accessibility", "Accessibility" },
    { "zh-Hans", "fps_row_title", "帧率显示" },
    { "zh-Hant", "fps_row_title", "幀率顯示" },
    { "en", "fps_row_title", "FPS display" },
    { "zh-Hans", "render_route", "渲染路线" },
    { "en", "render_route", "Render route" },
    { "zh-Hans", "render_route_stable", "稳定" },
    { "en", "render_route_stable", "Stable" },
    { "zh-Hans", "render_route_perf", "实验性" },
    { "en", "render_route_perf", "Experimental" },
    { "zh-Hans", "render_route_saved", "渲染路线已保存，下次启动生效。" },
    { "en", "render_route_saved", "Render route saved. Takes effect next launch." },
};

static NSString* mceLangFromCountryCode(NSString* cc) {
    // 中英优先：其余地区默认英文，其他语言交给社区翻译（见 docs/TRANSLATIONS.md）
    if (!cc.length) return nil;
    cc = [cc uppercaseString];
    if ([cc isEqualToString:@"CN"]) return @"zh-Hans";
    if ([cc isEqualToString:@"TW"] || [cc isEqualToString:@"HK"] || [cc isEqualToString:@"MO"]) return @"zh-Hant";
    return @"en";
}

static NSString* mceFetchCountryFromIP(void) {
    __block NSString* cc = nil;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    NSMutableURLRequest* req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:@"https://www.cloudflare.com/cdn-cgi/trace"]];
    [req setTimeoutInterval:2];
    [[[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData* d, NSURLResponse* r, NSError* e) {
        if (d) {
            NSString* txt = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
            for (NSString* line in [txt componentsSeparatedByString:@"\n"]) {
                if ([line hasPrefix:@"loc="] && line.length >= 6) { cc = [line substringFromIndex:4]; break; }
            }
        }
        dispatch_semaphore_signal(sem);
    }] resume];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)));
    if (cc.length) return cc;
    dispatch_semaphore_t sem2 = dispatch_semaphore_create(0);
    NSMutableURLRequest* req2 = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:@"https://ipapi.co/json/"]];
    [req2 setTimeoutInterval:2];
    [[[NSURLSession sharedSession] dataTaskWithRequest:req2 completionHandler:^(NSData* d, NSURLResponse* r2, NSError* e) {
        if (d) {
            id j = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
            if ([j isKindOfClass:[NSDictionary class]]) cc = ((NSDictionary*)j)[@"country_code"];
        }
        dispatch_semaphore_signal(sem2);
    }] resume];
    dispatch_semaphore_wait(sem2, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)));
    return cc;
}

static void mceDetectLanguageFromIP(void) {
    fprintf(stderr, "MCE: IP detect begin\n");
    NSUserDefaults* ud = [NSUserDefaults standardUserDefaults];
    if ([ud stringForKey:@"MCELanguageAuto"].length) return;
    NSString* cc = mceFetchCountryFromIP();
    fprintf(stderr, "MCE: IP detect cc=%s\n", cc.length ? [cc UTF8String] : "(none)");
    if (!cc.length) return;
    NSString* lang = mceLangFromCountryCode(cc);
    [ud setObject:lang forKey:@"MCELanguageAuto"];
    fprintf(stderr, "MCE: IP locale %s -> language %s\n", [cc UTF8String], [lang UTF8String]);
}

static const char* mceLangCode(void) {
    static bool ipTried = false;
    NSUserDefaults* ud = [NSUserDefaults standardUserDefaults];
    NSString* pref = [ud stringForKey:@"MCELanguage"];
    if (pref.length) return [pref UTF8String];
    if (!ipTried) { ipTried = true; mceDetectLanguageFromIP(); }
    NSString* autoL = [ud stringForKey:@"MCELanguageAuto"];
    if (autoL.length) return [autoL UTF8String];
    NSArray* langs = [NSLocale preferredLanguages];
    NSString* l = langs.count ? langs[0] : @"en";
    if ([l hasPrefix:@"zh-Hant"] || [l hasPrefix:@"zh-TW"] || [l hasPrefix:@"zh-HK"] || [l hasPrefix:@"zh-MO"]) return "zh-Hant";
    if ([l hasPrefix:@"zh"]) return "zh-Hans";
    if ([l hasPrefix:@"ja"]) return "ja";
    if ([l hasPrefix:@"fr"]) return "fr";
    if ([l hasPrefix:@"de"]) return "de";
    if ([l hasPrefix:@"ru"]) return "ru";
    if ([l hasPrefix:@"es"]) return "es";
    if ([l hasPrefix:@"it"]) return "it";
    return "en";
}

static NSString* mceL(const char* key) {
    const char* lang = mceLangCode();
    const char* en = nullptr;
    for (const auto& e : kMceLangStr) {
        if (strcmp(e.key, key) != 0) continue;
        if (strcmp(e.lang, lang) == 0) return [NSString stringWithUTF8String:e.val];
        if (!en && strcmp(e.lang, "en") == 0) en = e.val;
    }
    return en ? [NSString stringWithUTF8String:en] : [NSString stringWithUTF8String:key];
}


// ---- update download controller (multi-range + cancel) ----
@interface MCEUpdateDownloadCtl : NSObject
@property (nonatomic, strong) NSWindow* win;
@property (nonatomic, strong) NSProgressIndicator* bar;
@property (nonatomic, strong) NSTextField* spd;
@property (nonatomic, strong) NSMutableArray* tasks;
@property (nonatomic, strong) NSArray* parts;
@property (nonatomic, strong) NSDictionary* info;
@property (nonatomic, copy) NSString* urlStr;
@property (nonatomic, assign) long long total;
@property (nonatomic, assign) int doneCount;
@property (nonatomic, assign) BOOL cancelled;
@property (nonatomic, strong) NSTimer* timer;
- (void)cancel:(id)sender;
@end

@implementation MCEUpdateDownloadCtl
- (void)cancel:(id)sender {
    if (self.cancelled) return;
    self.cancelled = YES;
    for (NSURLSessionTask* t in self.tasks) [t cancel];
    [self.timer invalidate]; self.timer = nil;
    if (self.parts.count) [[NSFileManager defaultManager] removeItemAtPath:[(NSString*)self.parts[0] stringByDeletingLastPathComponent] error:nil];
    [self.win orderOut:nil];
}
@end

static NSMutableArray* g_mceUpdateCtls = nil;

// ===== 壳（启动器）更新 =====
// 壳 = 启动器本体（mcpelauncher-client 二进制及其 UI/调度代码），与游戏数据分开。
// 内部壳版本（用户不可见）：改壳代码时 +1；index/shell.json 的 "shell" 更大 → 「启动器有可用更新」。
static const int kMceShellVersion = 4;

@implementation MCEAppMenuHandler
- (void)showAbout:(id)sender {
    static NSWindow* aboutWin = nil;   // 只能有一个关于窗口
    if (aboutWin) { [aboutWin makeKeyAndOrderFront:nil]; return; }
    NSBundle* b = [NSBundle mainBundle];
    NSString* name = [b objectForInfoDictionaryKey:@"CFBundleDisplayName"];
    if (!name) name = @"Minecraft Bedrock";
    NSString* ver = [b objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
    if (!ver) ver = @"";

    NSWindow* w = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 460, 390)
                                              styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable)
                                                backing:NSBackingStoreBuffered
                                                  defer:NO];
    [w setTitle:[NSString stringWithFormat:mceL("about_win"), name]];
    [w setReleasedWhenClosed:NO];
    [w center];
    aboutWin = w;

    NSView* cv = [w contentView];
    NSStackView* st = [[NSStackView alloc] initWithFrame:NSMakeRect(20, 20, 420, 352)];
    [st setOrientation:NSUserInterfaceLayoutOrientationVertical];
    [st setAlignment:NSLayoutAttributeCenterX];
    [st setSpacing:4];

    NSImageView* iv = [[NSImageView alloc] initWithFrame:NSMakeRect(0, 0, 96, 96)];
    [iv setImage:[NSApp applicationIconImage]];
    [iv setImageScaling:NSImageScaleProportionallyUpOrDown];
    [iv.widthAnchor constraintEqualToConstant:96].active = YES;
    [iv.heightAnchor constraintEqualToConstant:96].active = YES;
    [st addArrangedSubview:iv];

    NSTextField* title = [NSTextField labelWithString:name];
    [title setFont:[NSFont systemFontOfSize:22 weight:NSFontWeightSemibold]];
    [st addArrangedSubview:title];

    NSTextField* by = [NSTextField labelWithString:mceL("unofficial_credit")];
    [by setFont:[NSFont systemFontOfSize:13 weight:NSFontWeightMedium]];
    [st addArrangedSubview:by];

    NSTextField* vline = [NSTextField labelWithString:[NSString stringWithFormat:mceL("version_line"), ver]];
    [vline setFont:[NSFont systemFontOfSize:12]];
    [vline setTextColor:[NSColor secondaryLabelColor]];
    [st addArrangedSubview:vline];

    NSTextField* copy = [NSTextField labelWithString:@"(C) SilentStudio / SilentGameDev."];
    [copy setFont:[NSFont systemFontOfSize:12]];
    [copy setTextColor:[NSColor secondaryLabelColor]];
    [st addArrangedSubview:copy];

    NSStackView* linkRow = [[NSStackView alloc] initWithFrame:NSMakeRect(0, 0, 400, 24)];
    [linkRow setOrientation:NSUserInterfaceLayoutOrientationHorizontal];
    [linkRow setSpacing:18];
    [linkRow setAlignment:NSLayoutAttributeCenterY];

    NSButton* link = [NSButton buttonWithTitle:mceL("repo") target:self action:@selector(openGitHub:)];
    [link setBordered:NO];
    [link setAttributedTitle:mceLinkTitle(mceL("repo"))];
    [linkRow addArrangedSubview:link];

    NSButton* eula = [NSButton buttonWithTitle:mceL("eula") target:self action:@selector(openEULA:)];
    [eula setBordered:NO];
    [eula setAttributedTitle:mceLinkTitle(mceL("eula"))];
    [linkRow addArrangedSubview:eula];

    NSButton* privacy = [NSButton buttonWithTitle:mceL("privacy") target:self action:@selector(showPrivacy:)];
    [privacy setBordered:NO];
    [privacy setAttributedTitle:mceLinkTitle(mceL("privacy"))];
    [linkRow addArrangedSubview:privacy];
    [st addArrangedSubview:linkRow];

    NSTextField* disc = [NSTextField wrappingLabelWithString:mceL("disclaimer")];
    [disc setFont:[NSFont systemFontOfSize:11]];
    [disc setTextColor:[NSColor secondaryLabelColor]];
    [disc setAlignment:NSTextAlignmentCenter];
    [disc.widthAnchor constraintEqualToConstant:410].active = YES;
    [st addArrangedSubview:disc];

    [cv addSubview:st];

    // 按内容实际高度自适应窗口，避免底部大片留白
    [st layoutSubtreeIfNeeded];
    NSSize fit = [st fittingSize];
    CGFloat ww = fit.width + 24;
    if (ww < 460) ww = 460;
    [w setContentSize:NSMakeSize(ww, fit.height + 24)];
    [st setFrame:NSMakeRect((ww - fit.width) / 2.0, 12, fit.width, fit.height)];

    [w makeKeyAndOrderFront:nil];
}
- (void)openGitHub:(id)sender {
    [[NSWorkspace sharedWorkspace] openURL:[NSURL URLWithString:@"https://github.com/SilentCodeTeams/Minecraft-on-macOS"]];
}
- (void)openEULA:(id)sender {
    [[NSWorkspace sharedWorkspace] openURL:[NSURL URLWithString:@"https://www.minecraft.net/eula"]];
}
static void mceStatsSaveConsent(BOOL enabled) {
    NSDictionary* st;
    if (enabled) {
        st = @{ @"enabled": @YES,
                @"consentAt": [[NSISO8601DateFormatter new] stringFromDate:[NSDate date]],
                @"installId": [[NSUUID UUID] UUIDString] };
    } else {
        st = @{ @"enabled": @NO,
                @"decidedAt": [[NSISO8601DateFormatter new] stringFromDate:[NSDate date]] };
    }
    mceUsageStatsSave(st);
}

static int g_mcePrivacyRegion = 0;   // 0=unknown, 1=CN, 2=INTL

static BOOL mcePrivacyLocaleGuessCN(void) {
    NSString* cc = [[NSLocale currentLocale] countryCode];
    if (cc && [cc caseInsensitiveCompare:@"CN"] == NSOrderedSame) return YES;
    NSString* tz = [NSTimeZone localTimeZone].name;
    if (tz && ([tz containsString:@"Shanghai"] || [tz containsString:@"Chongqing"] ||
               [tz containsString:@"Harbin"] || [tz containsString:@"Urumqi"])) return YES;
    NSString* lang = [NSLocale preferredLanguages].firstObject;
    if (lang && [lang hasPrefix:@"zh-Hans"]) return YES;
    return NO;
}

static const char* kMCEPrivacyPolicyVersion = "2026-12-16";
static NSString* g_mcePendingPolicyVersion = nil;

static BOOL g_mcePolicyStartupMode = YES;
static NSString* g_mcePendingPolicySig = nil;

static NSString* mceSHA256Hex(const char* str) {
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(str, (CC_LONG)strlen(str), digest);
    NSMutableString* out = [NSMutableString stringWithCapacity:64];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) [out appendFormat:@"%02x", digest[i]];
    return out;
}

- (void)checkPrivacyPolicyUpdateMode:(BOOL)startup {
    g_mcePolicyStartupMode = startup;
    NSUserDefaults* d = [NSUserDefaults standardUserDefaults];
    NSString* seen = [d stringForKey:@"MCESeenPrivacyVersion"];
    NSURL* url = [NSURL URLWithString:[NSString stringWithFormat:@"https://raw.githubusercontent.com/SilentCodeTeams/Minecraft-on-macOS/main/docs/privacy-version.json?t=%ld", (long)time(NULL)]];
    NSMutableURLRequest* req = [NSMutableURLRequest requestWithURL:url];
    [req setTimeoutInterval:10];
    [req setValue:@"Minecraft-on-macOS" forHTTPHeaderField:@"User-Agent"];
    NSURLSessionDataTask* t = [[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData* data, NSURLResponse* resp, NSError* err) {
        if (err || !data) return;
        id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if (![obj isKindOfClass:[NSDictionary class]]) return;
        id vv = ((NSDictionary*)obj)[@"version"];
        id zs = ((NSDictionary*)obj)[@"zh_sha256"];
        id es = ((NSDictionary*)obj)[@"en_sha256"];
        if (![vv isKindOfClass:[NSString class]]) return;
        NSString* v = (NSString*)vv;
        BOOL changed;
        NSString* sig;
        if ([zs isKindOfClass:[NSString class]] && [es isKindOfClass:[NSString class]]) {
            changed = (![zs isEqualToString:mceSHA256Hex(kMCEPrivacyTextCN)] || ![es isEqualToString:mceSHA256Hex(kMCEPrivacyTextIntl)]);
            sig = [NSString stringWithFormat:@"%@|%@", v, zs];
        } else {
            changed = ![v isEqualToString:[NSString stringWithUTF8String:kMCEPrivacyPolicyVersion]];
            sig = v;
        }
        fprintf(stderr, "POLDBG: v=%s changed=%d\n", [v UTF8String], (int)changed);
        if (!changed) return;
        if (seen && [seen isEqualToString:sig]) return;
        g_mcePendingPolicySig = [sig copy];
        dispatch_async(dispatch_get_main_queue(), ^{ [self showPolicyUpdateConsent:v]; });
    }];
    [t resume];
}

- (void)checkPrivacyPolicyUpdate {
    [self checkPrivacyPolicyUpdateMode:YES];
}


- (void)showPolicyUpdateConsent:(NSString*)newVer {
    g_mcePendingPolicyVersion = [newVer copy];
    BOOL cn = [[NSString stringWithUTF8String:mceLangCode()] hasPrefix:@"zh"];
    NSWindow* w = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 560, 560)
                                              styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable)
                                                backing:NSBackingStoreBuffered
                                                  defer:NO];
    [w setTitle:(cn ? @"隐私政策更新" : @"Privacy Policy Update")];
    [w setReleasedWhenClosed:NO];
    [w center];

    NSTextField* h = [NSTextField labelWithString:(cn ? @"隐私政策已更新" : @"Privacy Policy Updated")];
    [h setFont:[NSFont systemFontOfSize:18 weight:NSFontWeightSemibold]];
    [h setFrame:NSMakeRect(24, 500, 500, 28)];
    [[w contentView] addSubview:h];
    NSTextField* sub = [NSTextField labelWithString:(cn ? @"在继续使用前，请阅读更新后的隐私政策。" : @"Please review the updated privacy policy before continuing.")];
    [sub setFont:[NSFont systemFontOfSize:12]];
    [sub setTextColor:[NSColor secondaryLabelColor]];
    [sub setFrame:NSMakeRect(24, 474, 500, 18)];
    [[w contentView] addSubview:sub];

    NSScrollView* sv = [[NSScrollView alloc] initWithFrame:NSMakeRect(24, 70, 512, 390)];
    [sv setHasVerticalScroller:YES];
    [sv setDrawsBackground:YES];
    NSTextView* tv = [[NSTextView alloc] initWithFrame:NSMakeRect(0, 0, 512, 390)];
    [tv setEditable:NO];
    [tv setSelectable:YES];
    [tv setFont:[NSFont systemFontOfSize:12]];
    [tv setString:[NSString stringWithUTF8String:(cn ? kMCEPrivacyTextCN : kMCEPrivacyTextIntl)]];
    [[w contentView] addSubview:sv];
    [sv setDocumentView:tv];

    NSButton* decline = [NSButton buttonWithTitle:(cn ? @"不同意" : @"Decline") target:self action:@selector(policyUpdateDecline:)];
    [decline setFrame:NSMakeRect(318, 20, 110, 30)];
    [[w contentView] addSubview:decline];
    NSButton* agree = [NSButton buttonWithTitle:(cn ? @"同意" : @"Agree") target:self action:@selector(policyUpdateAgree:)];
    [agree setFrame:NSMakeRect(436, 20, 100, 30)];
    [agree setKeyEquivalent:@"\r"];
    [[w contentView] addSubview:agree];

    [w makeKeyAndOrderFront:nil];
}

- (void)policyUpdateAgree:(id)sender {
    NSString* sig = g_mcePendingPolicySig ?: g_mcePendingPolicyVersion;
    if (sig) {
        [[NSUserDefaults standardUserDefaults] setObject:sig forKey:@"MCESeenPrivacyVersion"];
        [[NSUserDefaults standardUserDefaults] synchronize];
        mceSharedSettingsWrite();
    }
    [(NSWindow*)[(NSButton*)sender window] orderOut:nil];
}

- (void)policyUpdateDecline:(id)sender {
    [(NSWindow*)[(NSButton*)sender window] orderOut:nil];
    if (g_mcePolicyStartupMode) {
        exit(0);
    } else {
        NSAlert* a = [[NSAlert alloc] init];
        [a setMessageText:@"您不同意新的隐私政策"];
        [a setInformativeText:@"当前会话可以继续。下次启动时会再次要求确认；届时不同意将退出游戏。"];
        [a addButtonWithTitle:@"好"];
        [a runModal];
    }
}

static void mceResolveRegion(void (^cb)(int region)) {
    fprintf(stderr, "REGDBG: mceResolveRegion called, cached=%d\n", g_mcePrivacyRegion);
    const char* force = getenv("MCPE_PRIVACY_REGION");
    if (force) {
        g_mcePrivacyRegion = strcmp(force, "intl") == 0 ? 2 : 1;
    }
    if (g_mcePrivacyRegion != 0) { cb(g_mcePrivacyRegion); return; }
    // 先按 IP 归属地判定（ipapi.co），失败则回退到系统 locale / 时区
    NSMutableURLRequest* req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:@"https://ipapi.co/json/"]];
    [req setTimeoutInterval:2.0];
    NSURLSessionDataTask* task = [[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData* data, NSURLResponse* resp, NSError* err) {
        int region = 0;
        if (data && !err) {
            id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            if ([obj isKindOfClass:[NSDictionary class]]) {
                id cc = ((NSDictionary*)obj)[@"country_code"];
                if ([cc isKindOfClass:[NSString class]])
                    region = [cc caseInsensitiveCompare:@"CN"] == NSOrderedSame ? 1 : 2;
            }
        }
        if (region == 0) region = mcePrivacyLocaleGuessCN() ? 1 : 2;
        g_mcePrivacyRegion = region;
        fprintf(stderr, "REGDBG: completion region=%d err=%s data=%lu\n", region, err ? [[err localizedDescription] UTF8String] : "none", data ? (unsigned long)data.length : 0ul);
        dispatch_async(dispatch_get_main_queue(), ^{
            fprintf(stderr, "REGDBG: calling cb on main (region=%d)\n", region);
            cb(region);
        });
    }];
    [task resume];
}

- (void)presentPrivacyWindow:(BOOL)isCN {
    NSWindow* w = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 540, 500)
                                              styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable)
                                                backing:NSBackingStoreBuffered
                                                  defer:NO];
    [w setTitle:@"隐私政策"];
    [w setReleasedWhenClosed:NO];
    [w center];

    NSScrollView* sv = [[NSScrollView alloc] initWithFrame:NSMakeRect(16, 16, 508, 468)];
    [sv setHasVerticalScroller:YES];
    [sv setDrawsBackground:YES];
    NSTextView* tv = [[NSTextView alloc] initWithFrame:NSMakeRect(0, 0, 508, 468)];
    [tv setEditable:NO];
    [tv setSelectable:YES];
    [tv setFont:[NSFont systemFontOfSize:12]];
    [tv setString:[NSString stringWithUTF8String:(isCN ? kMCEPrivacyTextCN : kMCEPrivacyTextIntl)]];
    [[w contentView] addSubview:sv];
    [sv setDocumentView:tv];
    [w makeKeyAndOrderFront:nil];
}

static NSArray* mceLicenseEntries(BOOL cn) {
    if (cn) return @[
        @{@"name": @"mcpelauncher-manifest", @"lic": @"GPL-3.0",
          @"link": @"github.com/minecraft-linux/mcpelauncher-manifest",
          @"url": @"https://github.com/minecraft-linux/mcpelauncher-manifest",
          @"detail": @"Android bionic 兼容层：ELF loader（linker）、libc-shim、FakeJni / jnivm、FakeAndroid 框架层与启动核心。\n\n本仓库对 mcpelauncher-manifest 的补丁以 GPL-3.0 发布。版权归 mcpelauncher 项目及其贡献者所有。"},
        @{@"name": @"ANGLE", @"lic": @"BSD-3-Clause",
          @"link": @"chromium.googlesource.com/angle/angle",
          @"url": @"https://chromium.googlesource.com/angle/angle",
          @"detail": @"OpenGL ES → Metal 的图形翻译层，由 Google 与 Chromium 社区开发。\n\nANGLE 的版权归其作者所有，按 BSD-3-Clause 许可使用（保留版权声明）。"},
        @{@"name": @"Cocoa 窗口后端", @"lic": @"MIT",
          @"link": @"github.com/SilentCodeTeams/Minecraft-on-macOS",
          @"url": @"https://github.com/SilentCodeTeams/Minecraft-on-macOS",
          @"detail": @"本仓库自研：NSWindow + CAMetalLayer 窗口、输入事件、FBO 合成器、设置窗口与隐私弹窗。\n\n以 MIT 许可发布。"},
        @{@"name": @"Apple 系统框架", @"lic": @"Apple SDK License",
          @"link": @"developer.apple.com",
          @"url": @"https://developer.apple.com/",
          @"detail": @"AppKit、Metal、CoreFoundation、IOSurface 等系统框架。\n\n依 Apple SDK 许可使用。"},
        @{@"name": @"Minecraft 本体", @"lic": @"Mojang EULA",
          @"link": @"minecraft.net/eula",
          @"url": @"https://www.minecraft.net/eula",
          @"detail": @"本应用不包含任何 Minecraft 游戏文件。游戏本体来自您自有的 Minecraft 正版授权。\n\nMinecraft 是 Mojang Synergies AB 的商标。本应用与 Mojang Synergies AB 及 Microsoft 无任何关联，也未获其认可或授权。"}
    ];
    return @[
        @{@"name": @"mcpelauncher-manifest", @"lic": @"GPL-3.0",
          @"link": @"github.com/minecraft-linux/mcpelauncher-manifest",
          @"url": @"https://github.com/minecraft-linux/mcpelauncher-manifest",
          @"detail": @"Android bionic compatibility layer: ELF loader (linker), libc-shim, FakeJni / jnivm, the FakeAndroid framework layer and the launch core.\n\nPatches to mcpelauncher-manifest in this repository are licensed under GPL-3.0. Copyright belongs to the mcpelauncher project and its contributors."},
        @{@"name": @"ANGLE", @"lic": @"BSD-3-Clause",
          @"link": @"chromium.googlesource.com/angle/angle",
          @"url": @"https://chromium.googlesource.com/angle/angle",
          @"detail": @"The OpenGL ES → Metal translation layer, developed by Google and the Chromium community.\n\nANGLE is copyright its authors and used under BSD-3-Clause (copyright notices retained)."},
        @{@"name": @"Cocoa window backend", @"lic": @"MIT",
          @"link": @"github.com/SilentCodeTeams/Minecraft-on-macOS",
          @"url": @"https://github.com/SilentCodeTeams/Minecraft-on-macOS",
          @"detail": @"Written for this repository: the NSWindow + CAMetalLayer window, input handling, FBO compositor, settings window and privacy dialogs.\n\nReleased under the MIT License."},
        @{@"name": @"Apple system frameworks", @"lic": @"Apple SDK License",
          @"link": @"developer.apple.com",
          @"url": @"https://developer.apple.com/",
          @"detail": @"AppKit, Metal, CoreFoundation, IOSurface and other system frameworks.\n\nUsed under the Apple SDK license."},
        @{@"name": @"Minecraft", @"lic": @"Mojang EULA",
          @"link": @"minecraft.net/eula",
          @"url": @"https://www.minecraft.net/eula",
          @"detail": @"This app does not include any Minecraft game files. The game comes from your own licensed copy of Minecraft.\n\nMinecraft is a trademark of Mojang Synergies AB. This app is not affiliated with, endorsed by, or authorized by Mojang Synergies AB or Microsoft."}
    ];
}

static NSView* g_mceLicList = nil;
static NSView* g_mceLicDetail = nil;
static NSWindow* g_mceLicWindow = nil;
static NSArray* g_mceLicEntries = nil;
static BOOL g_mceLicCN = YES;

- (void)showLicenseDetail:(id)sender {
    if (!g_mceLicWindow || !g_mceLicList) return;
    NSInteger idx = [[(NSButton*)sender identifier] integerValue];
    if (idx < 0 || idx >= (NSInteger)g_mceLicEntries.count) return;
    NSDictionary* e = g_mceLicEntries[idx];
    CGFloat W = 560, H = 520;

    NSView* d = [[NSView alloc] initWithFrame:NSMakeRect(W, 0, W, H)];

    NSButton* back = [NSButton buttonWithTitle:(g_mceLicCN ? @"返回" : @"Back")
                                        target:self action:@selector(closeLicenseDetail:)];
    [back setBordered:NO];
    [back setImage:[NSImage imageWithSystemSymbolName:@"chevron.left" accessibilityDescription:nil]];
    [back setImagePosition:NSImageLeft];
    [back setFont:[NSFont systemFontOfSize:13]];
    [back setFrame:NSMakeRect(24, 434, 120, 28)];
    [d addSubview:back];

    NSTextField* dn = [NSTextField labelWithString:e[@"name"]];
    [dn setFont:[NSFont systemFontOfSize:22 weight:NSFontWeightBold]];
    [dn setFrame:NSMakeRect(24, 370, 500, 30)];
    [d addSubview:dn];

    NSTextField* dl = [NSTextField labelWithString:[NSString stringWithFormat:(g_mceLicCN ? @"许可证：%@  ·  链接见下" : @"License: %@  ·  link below"), e[@"lic"]]];
    [dl setFont:[NSFont systemFontOfSize:12]];
    [dl setTextColor:[NSColor secondaryLabelColor]];
    [dl setFrame:NSMakeRect(24, 342, 500, 18)];
    [d addSubview:dl];

    NSTextField* dt = [NSTextField wrappingLabelWithString:e[@"detail"]];
    [dt setFont:[NSFont systemFontOfSize:13]];
    [dt setFrame:NSMakeRect(24, 190, 512, 130)];
    [d addSubview:dt];

    NSButton* lu = [NSButton buttonWithTitle:e[@"link"] target:self action:@selector(openLicenseURL:)];
    [lu setBordered:NO];
    [lu setAttributedTitle:mceLinkTitle(e[@"link"])];
    [lu setAlignment:NSTextAlignmentLeft];
    [lu setFrame:NSMakeRect(24, 120, 512, 24)];
    [lu setIdentifier:e[@"url"]];
    [d addSubview:lu];

    NSButton* notes = [NSButton buttonWithTitle:(g_mceLicCN ? @"查看完整许可文本（LICENSE-NOTES.md）" : @"Read the full license notes (LICENSE-NOTES.md)")
                                         target:self action:@selector(openLicenseNotes:)];
    [notes setBordered:NO];
    [notes setAttributedTitle:mceLinkTitle((g_mceLicCN ? @"查看完整许可文本（LICENSE-NOTES.md）" : @"Read the full license notes (LICENSE-NOTES.md)"))];
    [notes setAlignment:NSTextAlignmentLeft];
    [notes setFrame:NSMakeRect(24, 80, 512, 24)];
    [d addSubview:notes];

    NSView* root = [[g_mceLicWindow contentView] superview] ? [g_mceLicWindow contentView] : [g_mceLicWindow contentView];
    [root addSubview:d];
    g_mceLicDetail = d;

    [NSAnimationContext runAnimationGroup:^(NSAnimationContext* ctx) {
        ctx.duration = 0.22;
        [[g_mceLicList animator] setFrameOrigin:NSMakePoint(-W, 0)];
        [[d animator] setFrameOrigin:NSMakePoint(0, 0)];
    } completionHandler:^{
        [g_mceLicList setHidden:YES];
    }];
}

- (void)closeLicenseDetail:(id)sender {
    if (!g_mceLicDetail || !g_mceLicList) return;
    NSView* d = g_mceLicDetail;
    [g_mceLicList setHidden:NO];
    [NSAnimationContext runAnimationGroup:^(NSAnimationContext* ctx) {
        ctx.duration = 0.22;
        [[d animator] setFrameOrigin:NSMakePoint(560, 0)];
        [[g_mceLicList animator] setFrameOrigin:NSMakePoint(0, 0)];
    } completionHandler:^{
        [d removeFromSuperview];
        g_mceLicDetail = nil;
    }];
}

- (void)openLicenseURL:(id)sender {
    NSString* u = [(NSButton*)sender identifier];
    if (u.length) [[NSWorkspace sharedWorkspace] openURL:[NSURL URLWithString:u]];
}

- (void)presentLicensesWindow:(BOOL)isCN {
    if (g_mceLicWindow && [g_mceLicWindow isVisible]) {
        [g_mceLicWindow makeKeyAndOrderFront:nil];
        return;
    }
    g_mceLicCN = isCN;
    g_mceLicEntries = mceLicenseEntries(isCN);

    NSWindow* w = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 560, 520)
                                              styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskFullSizeContentView)
                                                backing:NSBackingStoreBuffered
                                                  defer:NO];
    [w setTitle:(isCN ? @"开源许可与致谢" : @"Open Source Licenses & Credits")];
    [w setTitleVisibility:NSWindowTitleHidden];
    [w setTitlebarAppearsTransparent:YES];
    [w setMovableByWindowBackground:YES];
    [w setReleasedWhenClosed:NO];
    [w center];

    NSVisualEffectView* bg = [[NSVisualEffectView alloc] initWithFrame:NSMakeRect(0, 0, 560, 520)];
    [bg setMaterial:NSVisualEffectMaterialUnderWindowBackground];
    [bg setBlendingMode:NSVisualEffectBlendingModeBehindWindow];
    [bg setState:NSVisualEffectStateActive];
    [w setContentView:bg];

    NSView* list = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 560, 520)];
    g_mceLicWindow = w;
    g_mceLicList = list;
    g_mceLicDetail = nil;
    [bg addSubview:list];

    NSTextField* h = [NSTextField labelWithString:(isCN ? @"开源许可与致谢" : @"Open Source Licenses & Credits")];
    [h setFont:[NSFont systemFontOfSize:24 weight:NSFontWeightBold]];
    [h setFrame:NSMakeRect(24, 434, 500, 32)];
    [list addSubview:h];

    NSTextField* sub = [NSTextField labelWithString:(isCN ? @"Minecraft on macOS 使用的开源组件与致谢" : @"Open-source components and credits used by Minecraft on macOS")];
    [sub setFont:[NSFont systemFontOfSize:12]];
    [sub setTextColor:[NSColor secondaryLabelColor]];
    [sub setFrame:NSMakeRect(24, 410, 500, 18)];
    [list addSubview:sub];

    for (NSUInteger k = 0; k < g_mceLicEntries.count; k++) {
        NSDictionary* e = g_mceLicEntries[k];
        CGFloat ry = 396 - 62 - (CGFloat)k * 62;

        NSTextField* nm = [NSTextField labelWithString:e[@"name"]];
        [nm setFont:[NSFont systemFontOfSize:15 weight:NSFontWeightSemibold]];
        [nm setFrame:NSMakeRect(30, ry + 30, 400, 22)];
        [list addSubview:nm];
        NSTextField* lk = [NSTextField labelWithString:e[@"link"]];
        [lk setFont:[NSFont systemFontOfSize:11]];
        [lk setTextColor:[NSColor linkColor]];
        [lk setFrame:NSMakeRect(30, ry + 8, 440, 18)];
        [list addSubview:lk];

        NSImageView* ch = [[NSImageView alloc] initWithFrame:NSMakeRect(520, ry + 23, 16, 16)];
        [ch setImage:[NSImage imageWithSystemSymbolName:@"chevron.right" accessibilityDescription:nil]];
        [ch setContentTintColor:[NSColor tertiaryLabelColor]];
        [list addSubview:ch];

        NSButton* hit = [NSButton buttonWithTitle:@"" target:self action:@selector(showLicenseDetail:)];
        [hit setBordered:NO];
        [hit setIdentifier:[NSString stringWithFormat:@"%lu", (unsigned long)k]];
        [hit setFrame:NSMakeRect(0, ry, 560, 58)];
        [list addSubview:hit];

        if (k + 1 < g_mceLicEntries.count) {
            NSBox* sep = [[NSBox alloc] initWithFrame:NSMakeRect(24, ry - 2, 512, 1)];
            [sep setBoxType:NSBoxSeparator];
            [list addSubview:sep];
        }
    }

    NSTextField* foot = [NSTextField labelWithString:(isCN ? @"完整许可文本见仓库中的 LICENSE-NOTES.md" : @"Full license texts are in LICENSE-NOTES.md in the repository")];
    [foot setFont:[NSFont systemFontOfSize:11]];
    [foot setTextColor:[NSColor tertiaryLabelColor]];
    [foot setFrame:NSMakeRect(24, 36, 500, 18)];
    [list addSubview:foot];

    [w setDelegate:self];
    [w makeKeyAndOrderFront:nil];
    [NSApp runModalForWindow:w];
}

- (void)windowWillClose:(NSNotification*)note {
    if (note.object == g_mceLicWindow) {
        [NSApp stopModal];
        g_mceLicWindow = nil;
        g_mceLicList = nil;
        g_mceLicDetail = nil;
    }
}

- (void)openLicenseNotes:(id)sender {
    [[NSWorkspace sharedWorkspace] openURL:[NSURL URLWithString:@"https://github.com/SilentCodeTeams/Minecraft-on-macOS/blob/main/LICENSE-NOTES.md"]];
}


static NSString* mceFindInstalledVersion(NSString* version) {
    NSString* cur = [[[NSBundle mainBundle] bundlePath] stringByStandardizingPath];
    NSMutableArray* dirs = [NSMutableArray array];
    [dirs addObject:[cur stringByDeletingLastPathComponent]];
    [dirs addObject:@"/Applications"];
    [dirs addObject:[NSHomeDirectory() stringByAppendingPathComponent:@"Applications"]];
    NSFileManager* fm = [NSFileManager defaultManager];
    for (NSString* dir in dirs) {
        NSArray* items = [fm contentsOfDirectoryAtPath:dir error:nil];
        for (NSString* it in items) {
            if (![[it lowercaseString] hasSuffix:@".app"]) continue;
            NSString* p = [[dir stringByAppendingPathComponent:it] stringByStandardizingPath];
            if ([p isEqualToString:cur]) continue;
            NSDictionary* pl = [NSDictionary dictionaryWithContentsOfFile:[p stringByAppendingPathComponent:@"Contents/Info.plist"]];
            NSString* v = pl[@"CFBundleShortVersionString"];
            if ([v isKindOfClass:[NSString class]] && mceCompareVersion(v, version) == NSOrderedSame) return p;
        }
    }
    return nil;
}

static NSString* mceFileSHA256(NSString* path) {
    NSFileHandle* fh = [NSFileHandle fileHandleForReadingAtPath:path];
    if (!fh) return nil;
    CC_SHA256_CTX ctx;
    CC_SHA256_Init(&ctx);
    for (;;) {
        @autoreleasepool {
            NSData* d = [fh readDataOfLength:(1u << 20)];
            if (!d || d.length == 0) break;
            CC_SHA256_Update(&ctx, d.bytes, (CC_LONG)d.length);
        }
    }
    [fh closeFile];
    unsigned char md[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256_Final(md, &ctx);
    NSMutableString* out = [NSMutableString stringWithCapacity:64];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) [out appendFormat:@"%02x", md[i]];
    return out;
}

static NSComparisonResult mceCompareVersion(NSString* a, NSString* b) {
    NSArray* pa = [a componentsSeparatedByString:@"."];
    NSArray* pb = [b componentsSeparatedByString:@"."];
    NSUInteger n = MAX(pa.count, pb.count);
    for (NSUInteger i = 0; i < n; i++) {
        NSInteger va = i < pa.count ? [pa[i] integerValue] : 0;
        NSInteger vb = i < pb.count ? [pb[i] integerValue] : 0;
        if (va < vb) return NSOrderedAscending;
        if (va > vb) return NSOrderedDescending;
    }
    return NSOrderedSame;
}

static NSArray* mceParseVersionsYAML(NSString* text) {
    NSMutableArray* out = [NSMutableArray array];
    NSArray* lines = [text componentsSeparatedByString:@"\n"];
    NSMutableDictionary* cur = nil;
    NSMutableArray* curDownloadList = nil;
    NSUInteger curIndent = 0;
    BOOL inVersions = NO;
    for (NSString* raw in lines) {
        NSUInteger ind = 0;
        while (ind < raw.length) { unichar ch = [raw characterAtIndex:ind]; if (ch == ' ' || ch == '\t') ind++; else break; }
        NSString* line = [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (line.length == 0 || [line hasPrefix:@"#"]) continue;
        if ([line hasPrefix:@"versions:"]) { inVersions = YES; continue; }
        if (!inVersions) continue;
        if ([line hasPrefix:@"- "]) {
            if (curDownloadList && ind > curIndent) {
                NSString* dv = [[line substringFromIndex:2] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
                if (dv.length >= 2 && [dv hasPrefix:@"\""] && [dv hasSuffix:@"\""])
                    dv = [dv substringWithRange:NSMakeRange(1, dv.length - 2)];
                if (dv.length) [curDownloadList addObject:dv];
                continue;
            }
            cur = [NSMutableDictionary dictionary];
            [out addObject:cur];
            curDownloadList = nil;
            curIndent = ind;
            line = [line substringFromIndex:2];
        }
        if (!cur) continue;
        NSRange c = [line rangeOfString:@":"];
        if (c.location == NSNotFound) continue;
        NSString* k = [[line substringToIndex:c.location] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        NSString* v = [[line substringFromIndex:c.location + 1] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        if (v.length >= 2 && [v hasPrefix:@"\""] && [v hasSuffix:@"\""])
            v = [v substringWithRange:NSMakeRange(1, v.length - 2)];
        if ([k isEqualToString:@"downloads"] && v.length == 0) {
            curDownloadList = [NSMutableArray array];
            cur[k] = curDownloadList;
            continue;
        }
        curDownloadList = nil;
        if (k.length) cur[k] = v;
    }
    return out;
}

- (void)checkForUpdates:(id)sender {
    NSWindow* w = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 380, 130)
                                              styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable)
                                                backing:NSBackingStoreBuffered defer:NO];
    [w setTitle:@"检查更新"];
    [w setReleasedWhenClosed:NO];
    [w center];
    NSProgressIndicator* sp = [[NSProgressIndicator alloc] initWithFrame:NSMakeRect(24, 76, 24, 24)];
    [sp setStyle:NSProgressIndicatorStyleSpinning];
    [sp setControlSize:NSControlSizeSmall];
    [sp setIndeterminate:YES];
    [sp startAnimation:nil];
    [[w contentView] addSubview:sp];
    NSTextField* lbl = [NSTextField labelWithString:@"正在检查更新…"];
    [lbl setFont:[NSFont systemFontOfSize:13]];
    [lbl setFrame:NSMakeRect(56, 78, 300, 20)];
    [[w contentView] addSubview:lbl];
    [w makeKeyAndOrderFront:nil];

    NSTimeInterval t0 = [NSDate timeIntervalSinceReferenceDate];
    NSArray* urls = @[
        @"https://gitee.com/SilentStudio/Minecraft-on-macOS/raw/main/index/versions.yaml",
        @"https://raw.githubusercontent.com/SilentCodeTeams/Minecraft-on-macOS/main/index/versions.yaml"
    ];
    [self mceTryUpdateIndex:urls at:0 window:w t0:t0 lastError:nil];
}

- (void)mceTryUpdateIndex:(NSArray*)urls at:(NSUInteger)idx window:(NSWindow*)w t0:(NSTimeInterval)t0 lastError:(NSString*)lastErr {
    if (idx >= urls.count) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [w orderOut:nil];
            [self updateCheckResult:nil error:(lastErr.length ? lastErr : @"网络错误")];
            g_mcePolicyStartupMode = NO;
            [self checkPrivacyPolicyUpdateMode:NO];
        });
        return;
    }
    NSString* us = [NSString stringWithFormat:@"%@?t=%ld", urls[idx], (long)time(NULL)];
    NSMutableURLRequest* req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:us]];
    [req setTimeoutInterval:15];
    [req setValue:@"Minecraft-on-macOS" forHTTPHeaderField:@"User-Agent"];
    NSURLSessionDataTask* task = [[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData* data, NSURLResponse* resp, NSError* err) {
        NSString* em = nil;
        NSArray* vs = nil;
        if (err) em = [err localizedDescription];
        else if (data) {
            NSString* text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
            vs = mceParseVersionsYAML(text);
            if (!vs.count) em = @"版本索引为空，或解析失败";
        } else em = @"无响应";
        if (!vs.count) {
            [self mceTryUpdateIndex:urls at:idx + 1 window:w t0:t0 lastError:em];
            return;
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            dispatch_block_t work = ^{
                [w orderOut:nil];
                [self updateCheckResult:vs error:nil];
                g_mcePolicyStartupMode = NO;
                [self checkPrivacyPolicyUpdateMode:NO];
            };
            NSTimeInterval dt = [NSDate timeIntervalSinceReferenceDate] - t0;
            if (dt < 2.0)
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)((2.0 - dt) * NSEC_PER_SEC)), dispatch_get_main_queue(), work);
            else
                work();
        });
    }];
    [task resume];
}

- (void)updateCheckResult:(NSArray*)vs error:(NSString*)err {
    NSAlert* a = [[NSAlert alloc] init];
    if (err.length) {
        [a setMessageText:@"检查更新失败"];
        [a setInformativeText:err];
        [a addButtonWithTitle:@"好"];
        [a runModal];
        return;
    }
    NSString* cur = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
    if (!cur) cur = @"0";
    NSDictionary* best = nil;
    for (NSDictionary* v in vs) {
        if (!v[@"version"]) continue;
        if (!best || mceCompareVersion(v[@"version"], best[@"version"]) == NSOrderedDescending) best = v;
    }
    if (!best) {
        [a setMessageText:@"没有可用的版本信息"];
        [a addButtonWithTitle:@"好"];
        [a runModal];
        return;
    }
    if (mceCompareVersion(best[@"version"], cur) != NSOrderedDescending) {
        NSArray* surls = @[
            @"https://gitee.com/SilentStudio/Minecraft-on-macOS/raw/main/index/shell.json",
            @"https://raw.githubusercontent.com/SilentCodeTeams/Minecraft-on-macOS/main/index/shell.json"
        ];
        [self mceShellCheckReply:surls at:0 cur:cur];
        return;
    }
    NSString* installed = mceFindInstalledVersion(best[@"version"]);
    if (installed) {
        [a setMessageText:[NSString stringWithFormat:@"本机已安装 %@", best[@"version"]]];
        [a setInformativeText:[NSString stringWithFormat:@"当前运行的是 %@。要关闭它，并启动本机已有的 %@ 吗？\n%@", cur, best[@"version"], installed]];
        [a addButtonWithTitle:@"启动新版本"];
        [a addButtonWithTitle:@"取消"];
        if ([a runModal] == NSAlertFirstButtonReturn) {
            [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:installed]];
            exit(0);
        }
        return;
    }
    [a setMessageText:[NSString stringWithFormat:@"发现新版本 %@", best[@"version"]]];
    [a setInformativeText:[NSString stringWithFormat:@"当前版本 %@。是否下载并更新？", cur]];
    [a addButtonWithTitle:@"下载并更新"];
    [a addButtonWithTitle:@"取消"];
    if ([a runModal] == NSAlertFirstButtonReturn) [self startUpdateDownload:best];
}

- (NSArray*)mceUpdateCandidateURLs:(NSDictionary*)info {
    NSMutableArray* urls = [NSMutableArray array];
    id dls = info[@"downloads"];
    if ([dls isKindOfClass:[NSArray class]]) {
        for (id u in (NSArray*)dls)
            if ([u isKindOfClass:[NSString class]] && [u length] && ![urls containsObject:u]) [urls addObject:u];
    }
    id one = info[@"download"];
    if ([one isKindOfClass:[NSString class]] && [one length] && ![urls containsObject:one]) [urls addObject:one];
    return urls;
}

- (void)startUpdateDownload:(NSDictionary*)info {
    NSArray* urls = [self mceUpdateCandidateURLs:info];
    if (!urls.count) {
        NSAlert* a = [[NSAlert alloc] init];
        [a setMessageText:@"该版本没有提供下载地址"];
        [a setInformativeText:@"请稍后重试，或前往项目仓库查看。"];
        [a addButtonWithTitle:@"好"];
        [a runModal];
        return;
    }
    if (urls.count == 1) { [self mceBeginUpdateDownload:urls[0] info:info]; return; }

    NSWindow* w = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 380, 130)
                                              styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable)
                                                backing:NSBackingStoreBuffered defer:NO];
    [w setTitle:@"选择下载源"];
    [w setReleasedWhenClosed:NO];
    [w center];
    NSProgressIndicator* sp = [[NSProgressIndicator alloc] initWithFrame:NSMakeRect(24, 76, 24, 24)];
    [sp setStyle:NSProgressIndicatorStyleSpinning];
    [sp setControlSize:NSControlSizeSmall];
    [sp setIndeterminate:YES];
    [sp startAnimation:nil];
    [[w contentView] addSubview:sp];
    NSTextField* lbl = [NSTextField labelWithString:[NSString stringWithFormat:@"正在同时测试 %lu 个下载源的速度…", (unsigned long)urls.count]];
    [lbl setFont:[NSFont systemFontOfSize:13]];
    [lbl setFrame:NSMakeRect(56, 78, 300, 20)];
    [[w contentView] addSubview:lbl];
    [w makeKeyAndOrderFront:nil];

    __block NSInteger pending = (NSInteger)urls.count;
    __block BOOL picked = NO;
    for (NSString* u in urls) {
        NSMutableURLRequest* req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:u]];
        [req setHTTPMethod:@"HEAD"];
        [req setTimeoutInterval:8];
        NSURLSessionDataTask* pt = [[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData* data, NSURLResponse* resp, NSError* err) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (picked) return;
                NSInteger code = [resp isKindOfClass:[NSHTTPURLResponse class]] ? ((NSHTTPURLResponse*)resp).statusCode : 0;
                if (!err && code >= 200 && code < 400) {
                    picked = YES;
                    [w orderOut:nil];
                    [self mceBeginUpdateDownload:u info:info];
                    return;
                }
                if (--pending <= 0) {
                    [w orderOut:nil];
                    NSAlert* a = [[NSAlert alloc] init];
                    [a setMessageText:@"所有下载源都不可用"];
                    [a setInformativeText:@"请检查网络后重试。"];
                    [a addButtonWithTitle:@"好"];
                    [a runModal];
                }
            });
        }];
        [pt resume];
    }
}

- (void)mceBeginUpdateDownload:(NSString*)urlStr info:(NSDictionary*)info {
    NSWindow* w = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 460, 150)
                                              styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable)
                                                backing:NSBackingStoreBuffered defer:NO];
    [w setTitle:@"正在下载更新"];
    [w setReleasedWhenClosed:NO];
    [w center];
    NSTextField* lbl = [NSTextField labelWithString:@"正在下载更新…"];
    [lbl setFont:[NSFont systemFontOfSize:13]];
    [lbl setFrame:NSMakeRect(24, 112, 412, 20)];
    [[w contentView] addSubview:lbl];
    NSProgressIndicator* bar = [[NSProgressIndicator alloc] initWithFrame:NSMakeRect(24, 72, 412, 18)];
    [bar setStyle:NSProgressIndicatorStyleBar];
    [bar setIndeterminate:NO];
    [bar setMinValue:0];
    [bar setMaxValue:100];
    [bar setDoubleValue:0];
    [[w contentView] addSubview:bar];
    NSTextField* spd = [NSTextField labelWithString:@"正在连接…"];
    [spd setFont:[NSFont systemFontOfSize:11]];
    [spd setTextColor:[NSColor secondaryLabelColor]];
    [spd setFrame:NSMakeRect(24, 36, 412, 16)];
    [[w contentView] addSubview:spd];
    NSButton* cancelBtn = [NSButton buttonWithTitle:@"取消" target:nil action:nil];
    [cancelBtn setFrame:NSMakeRect(366, 10, 70, 26)];
    [[w contentView] addSubview:cancelBtn];

    MCEUpdateDownloadCtl* ctl = [[MCEUpdateDownloadCtl alloc] init];
    ctl.win = w; ctl.bar = bar; ctl.spd = spd; ctl.info = info; ctl.urlStr = urlStr;
    ctl.tasks = [NSMutableArray array];
    ctl.parts = @[];
    cancelBtn.target = ctl;
    cancelBtn.action = @selector(cancel:);
    if (!g_mceUpdateCtls) g_mceUpdateCtls = [NSMutableArray array];
    [g_mceUpdateCtls addObject:ctl];
    [w makeKeyAndOrderFront:nil];

    NSMutableURLRequest* hreq = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:urlStr]];
    [hreq setHTTPMethod:@"HEAD"];
    [hreq setTimeoutInterval:20];
    [hreq setValue:@"Minecraft-on-macOS" forHTTPHeaderField:@"User-Agent"];
    NSURLSessionDataTask* ht = [[NSURLSession sharedSession] dataTaskWithRequest:hreq completionHandler:^(NSData* d, NSURLResponse* r, NSError* e) {
        long long total = (long long)r.expectedContentLength;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (ctl.cancelled) return;
            if (e || total <= 0) {
                [ctl.win orderOut:nil];
                NSAlert* a = [[NSAlert alloc] init];
                [a setMessageText:@"下载失败"];
                [a setInformativeText:e ? [e localizedDescription] : @"无法获取文件大小"];
                [a addButtonWithTitle:@"好"];
                [a runModal];
                return;
            }
            ctl.total = total;
            int n = 4;
            long long chunk = (total + n - 1) / n;
            NSString* partDir = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"mceupdate-%@", [[NSUUID UUID] UUIDString]]];
            [[NSFileManager defaultManager] createDirectoryAtPath:partDir withIntermediateDirectories:YES attributes:nil error:nil];
            NSMutableArray* parts = [NSMutableArray array];
            for (int i = 0; i < n; i++) {
                [parts addObject:[partDir stringByAppendingPathComponent:[NSString stringWithFormat:@"part%d", i]]];
            }
            ctl.parts = parts;
            for (int i = 0; i < n; i++) {
                long long a = (long long)i * chunk;
                long long b = a + chunk - 1;
                if (b >= total) b = total - 1;
                NSMutableURLRequest* rq = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:urlStr]];
                [rq setValue:[NSString stringWithFormat:@"bytes=%lld-%lld", a, b] forHTTPHeaderField:@"Range"];
                [rq setTimeoutInterval:120];
                [rq setValue:@"Minecraft-on-macOS" forHTTPHeaderField:@"User-Agent"];
                NSURLSessionDownloadTask* t = [[NSURLSession sharedSession] downloadTaskWithRequest:rq completionHandler:^(NSURL* loc, NSURLResponse* resp, NSError* err) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        if (ctl.cancelled) return;
                        NSHTTPURLResponse* hr = [resp isKindOfClass:[NSHTTPURLResponse class]] ? (NSHTTPURLResponse*)resp : nil;
                        if (err || !loc || (hr && hr.statusCode != 206)) {
                            ctl.cancelled = YES;
                            for (NSURLSessionTask* tt in ctl.tasks) [tt cancel];
                            [ctl.timer invalidate]; ctl.timer = nil;
                            [ctl.win orderOut:nil];
                            if (ctl.parts.count) [[NSFileManager defaultManager] removeItemAtPath:[(NSString*)ctl.parts[0] stringByDeletingLastPathComponent] error:nil];
                            NSAlert* a = [[NSAlert alloc] init];
                            [a setMessageText:@"下载失败"];
                            if (hr && hr.statusCode != 206)
                                [a setInformativeText:[NSString stringWithFormat:@"服务器返回 HTTP %ld（该下载源可能不支持分段下载）。", (long)hr.statusCode]];
                            else
                                [a setInformativeText:err ? [err localizedDescription] : @"未知错误"];
                            [a addButtonWithTitle:@"好"];
                            [a runModal];
                            return;
                        }
                        NSString* pp = ctl.parts[i];
                        [[NSFileManager defaultManager] removeItemAtPath:pp error:nil];
                        [[NSFileManager defaultManager] moveItemAtURL:loc toURL:[NSURL fileURLWithPath:pp] error:nil];
                        ctl.doneCount += 1;
                        if (ctl.doneCount >= n) {
                            [ctl.timer invalidate]; ctl.timer = nil;
                            [self mceFinishUpdateChunks:ctl];
                        }
                    });
                }];
                [ctl.tasks addObject:t];
                [t resume];
            }
            __block long long lastBytes = 0;
            __block double lastSpeed = 0;
            __block NSTimeInterval lastT = [NSDate timeIntervalSinceReferenceDate];
            ctl.timer = [NSTimer scheduledTimerWithTimeInterval:0.5 repeats:YES block:^(NSTimer* tt) {
                long long got = 0, exp = 0;
                for (NSURLSessionTask* t in ctl.tasks) { got += t.countOfBytesReceived; exp += t.countOfBytesExpectedToReceive; }
                if (exp <= 0) exp = ctl.total;
                double pct = exp > 0 ? 100.0 * (double)got / (double)exp : 0;
                [ctl.bar setDoubleValue:pct];
                NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
                double dt = now - lastT;
                if (dt >= 0.25) { lastSpeed = ((double)got - lastBytes) / dt; lastT = now; lastBytes = got; }
                [ctl.spd setStringValue:[NSString stringWithFormat:@"%.1f / %.1f MB · %.1f MB/s · %.0f%%",
                    (double)got / 1048576.0, (double)exp / 1048576.0, lastSpeed / 1048576.0, pct]];
            }];
        });
    }];
    [ht resume];
}

- (void)mceFinishUpdateChunks:(MCEUpdateDownloadCtl*)ctl {
    NSString* dir = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Caches/MinecraftonmacOS/updates"];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    NSString* name = [ctl.urlStr lastPathComponent];
    if (!name.length) name = @"update.dmg";
    NSString* dest = [dir stringByAppendingPathComponent:name];
    [[NSFileManager defaultManager] removeItemAtPath:dest error:nil];
    [[NSFileManager defaultManager] createFileAtPath:dest contents:nil attributes:nil];
    NSFileHandle* out = [NSFileHandle fileHandleForWritingAtPath:dest];
    if (out) {
        for (NSString* pp in ctl.parts) {
            NSFileHandle* in = [NSFileHandle fileHandleForReadingAtPath:pp];
            if (!in) continue;
            while (YES) {
                @autoreleasepool {
                    NSData* d = [in readDataOfLength:4 * 1024 * 1024];
                    if (!d.length) break;
                    [out writeData:d];
                }
            }
            [in closeFile];
        }
        [out closeFile];
    }
    for (NSString* pp in ctl.parts) [[NSFileManager defaultManager] removeItemAtPath:pp error:nil];
    if (ctl.parts.count) [[NSFileManager defaultManager] removeItemAtPath:[(NSString*)ctl.parts[0] stringByDeletingLastPathComponent] error:nil];

    NSString* want = ctl.info[@"sha256"];
    if ([want isKindOfClass:[NSString class]] && want.length == 64) {
        NSString* got = mceFileSHA256(dest);
        if (!got || [[got lowercaseString] compare:[want lowercaseString]] != NSOrderedSame) {
            NSAlert* a = [[NSAlert alloc] init];
            [a setMessageText:@"更新包校验失败"];
            [a setInformativeText:@"下载的文件 sha256 与索引不一致，已中止更新。"];
            [a addButtonWithTitle:@"好"];
            [a runModal];
            return;
        }
    }
    [self installUpdateFile:dest info:ctl.info];
}

static NSString* mceShQuote(NSString* s) {
    return [NSString stringWithFormat:@"'%@'", [s stringByReplacingOccurrencesOfString:@"'" withString:@"'\\''"]];
}

- (void)installUpdateFile:(NSString*)file info:(NSDictionary*)info {
    if (info[@"shellPatch"]) { [self installShellPatch:file]; return; }
    NSString* cur = [[NSBundle mainBundle] bundlePath];
    NSString* parent = [cur stringByDeletingLastPathComponent];
    if (![[NSFileManager defaultManager] isWritableFileAtPath:parent]) {
        NSAlert* a = [[NSAlert alloc] init];
        [a setMessageText:@"已下载，但无法自动替换"];
        [a setInformativeText:[NSString stringWithFormat:@"没有写入权限。更新包已保存到：%@", file]];
        [a addButtonWithTitle:@"好"];
        [a runModal];
        return;
    }
    if ([[file lowercaseString] hasSuffix:@".dmg"]) {
        NSString* destApp = [[cur stringByDeletingLastPathComponent] stringByAppendingPathComponent:
            [NSString stringWithFormat:@"Minecraft Bedrock %@.app", info[@"version"] ?: @"new"]];
        NSString* script = [NSString stringWithFormat:
            @"set -e\nMOUNT=$(/usr/bin/hdiutil attach -nobrowse -readonly %@ | tail -1 | cut -f3-)\nAPPSRC=$(/bin/ls -d \"$MOUNT\"/*.app | head -1)\nDEST=%@\nrm -rf \"$DEST\"\n/usr/bin/ditto \"$APPSRC\" \"$DEST\"\n/usr/bin/hdiutil detach \"$MOUNT\" >/dev/null 2>&1 || true\necho \"INSTALL_PATH=$DEST\"\necho INSTALL_OK\n",
            mceShQuote(file), mceShQuote(destApp)];
        NSTask* t = [[NSTask alloc] init];
        [t setLaunchPath:@"/bin/bash"];
        [t setArguments:@[@"-c", script]];
        NSPipe* pipe = [NSPipe pipe];
        [t setStandardOutput:pipe];
        [t setStandardError:pipe];
        @try { [t launch]; } @catch (NSException* ex) {
            NSAlert* a = [[NSAlert alloc] init];
            [a setMessageText:@"自动更新失败"];
            [a setInformativeText:[ex reason]];
            [a addButtonWithTitle:@"好"];
            [a runModal];
            return;
        }
        [t waitUntilExit];
        NSData* outData = [[pipe fileHandleForReading] readDataToEndOfFile];
        NSString* out = [[NSString alloc] initWithData:outData encoding:NSUTF8StringEncoding];
        if ([t terminationStatus] == 0 && [out containsString:@"INSTALL_OK"]) {
            NSString* instPath = nil;
            for (NSString* line in [out componentsSeparatedByString:@"\n"]) {
                if ([line hasPrefix:@"INSTALL_PATH="]) instPath = [line substringFromIndex:12];
            }
            NSAlert* a = [[NSAlert alloc] init];
            [a setMessageText:@"新版本已安装"];
            [a setInformativeText:[NSString stringWithFormat:@"%@ 已安装。要关闭当前版本并启动它吗？", info[@"version"] ?: @""]];
            [a addButtonWithTitle:@"启动新版本"];
            [a addButtonWithTitle:@"稍后"];
            if ([a runModal] == NSAlertFirstButtonReturn && instPath.length) {
                NSTask* t2 = [[NSTask alloc] init];
                [t2 setLaunchPath:@"/bin/bash"];
                [t2 setArguments:@[@"-c", [NSString stringWithFormat:@"sleep 1; /usr/bin/open %@", mceShQuote(instPath)]]];
                @try { [t2 launch]; } @catch (NSException* ex) {}
                exit(0);
            }
        } else {
            NSAlert* a = [[NSAlert alloc] init];
            [a setMessageText:@"自动更新失败"];
            [a setInformativeText:[NSString stringWithFormat:@"未能替换应用。更新包已保存到：%@\n%@", file, out]];
            [a addButtonWithTitle:@"好"];
            [a runModal];
        }
        return;
    }
    NSAlert* a = [[NSAlert alloc] init];
    [a setMessageText:@"不支持的更新包格式"];
    [a setInformativeText:file];
    [a addButtonWithTitle:@"好"];
    [a runModal];
}

// ===== 壳（启动器）更新流程 =====
- (void)mceShellCheckReply:(NSArray*)urls at:(NSUInteger)idx cur:(NSString*)cur {
    if (idx >= urls.count) {
        NSAlert* a = [[NSAlert alloc] init];
        [a setMessageText:@"已是最新版本"];
        [a setInformativeText:[NSString stringWithFormat:@"当前版本 %@。", cur]];
        [a addButtonWithTitle:@"好"];
        [a runModal];
        return;
    }
    NSMutableURLRequest* req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:urls[idx]]];
    [req setTimeoutInterval:12];
    [req setValue:@"Minecraft-on-macOS" forHTTPHeaderField:@"User-Agent"];
    [[[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData* data, NSURLResponse* resp, NSError* err) {
        id j = nil;
        if (data) j = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if (![j isKindOfClass:[NSDictionary class]] || !j[@"shell"]) {
            dispatch_async(dispatch_get_main_queue(), ^{ [self mceShellCheckReply:urls at:idx + 1 cur:cur]; });
            return;
        }
        dispatch_async(dispatch_get_main_queue(), ^{ [self mceShellUpdateResult:j cur:cur]; });
    }] resume];
}

- (void)mceShellUpdateResult:(NSDictionary*)j cur:(NSString*)cur {
    if ([j[@"shell"] intValue] <= kMceShellVersion) {
        NSAlert* a = [[NSAlert alloc] init];
        [a setMessageText:@"已是最新版本"];
        [a setInformativeText:[NSString stringWithFormat:@"当前版本 %@。", cur]];
        [a addButtonWithTitle:@"好"];
        [a runModal];
        return;
    }
    NSAlert* a = [[NSAlert alloc] init];
    [a setMessageText:@"启动器有可用更新"];
    [a setInformativeText:@"启动器组件有更新（小补丁，不用重新下载整个游戏）。是否现在下载并更新？"];
    [a addButtonWithTitle:@"下载并更新"];
    [a addButtonWithTitle:@"取消"];
    if ([a runModal] != NSAlertFirstButtonReturn) return;
    NSDictionary* info = @{ @"version": cur ?: @"",
                            @"shellPatch": @YES,
                            @"downloads": j[@"urls"] ?: @[],
                            @"sha256": j[@"sha256"] ?: @"" };
    [self startUpdateDownload:info];
}

- (void)installShellPatch:(NSString*)file {
    NSString* app = [[NSBundle mainBundle] bundlePath];
    NSFileManager* fm = [NSFileManager defaultManager];
    NSString* tmp = [NSTemporaryDirectory() stringByAppendingPathComponent:@"mce_shell_patch"];
    [fm removeItemAtPath:tmp error:nil];
    [fm createDirectoryAtPath:tmp withIntermediateDirectories:YES attributes:nil error:nil];

    NSTask* uz = [[NSTask alloc] init];
    [uz setLaunchPath:@"/usr/bin/unzip"];
    [uz setArguments:@[@"-o", @"-q", file, @"-d", tmp]];
    [uz launch];
    [uz waitUntilExit];
    if ([uz terminationStatus] != 0) {
        NSAlert* a = [[NSAlert alloc] init];
        [a setMessageText:@"启动器更新包解压失败"];
        [a addButtonWithTitle:@"好"];
        [a runModal];
        return;
    }

    int n = 0;
    for (NSString* rel in [fm enumeratorAtPath:tmp]) {
        NSString* src = [tmp stringByAppendingPathComponent:rel];
        BOOL isDir = NO;
        [fm fileExistsAtPath:src isDirectory:&isDir];
        if (isDir) continue;
        if ([rel containsString:@".."]) continue;
        NSString* dst = [app stringByAppendingPathComponent:rel];
        [fm createDirectoryAtPath:[dst stringByDeletingLastPathComponent] withIntermediateDirectories:YES attributes:nil error:nil];
        [fm removeItemAtPath:dst error:nil];
        if ([fm copyItemAtPath:src toPath:dst error:nil]) {
            n++;
            [fm setAttributes:@{NSFilePosixPermissions: @(0755)} ofItemAtPath:dst error:nil];
        }
    }
    if (n == 0) {
        NSAlert* a = [[NSAlert alloc] init];
        [a setMessageText:@"启动器更新包为空"];
        [a addButtonWithTitle:@"好"];
        [a runModal];
        return;
    }

    NSTask* cs = [[NSTask alloc] init];
    [cs setLaunchPath:@"/usr/bin/codesign"];
    [cs setArguments:@[@"--force", @"--sign", @"-", app]];
    [cs launch];
    [cs waitUntilExit];

    [fm removeItemAtPath:tmp error:nil];

    NSAlert* a = [[NSAlert alloc] init];
    [a setMessageText:@"启动器已更新"];
    [a setInformativeText:@"需要重启应用才能生效。要现在重启吗？"];
    [a addButtonWithTitle:@"立即重启"];
    [a addButtonWithTitle:@"稍后"];
    if ([a runModal] == NSAlertFirstButtonReturn) {
        NSTask* op = [[NSTask alloc] init];
        [op setLaunchPath:@"/usr/bin/open"];
        [op setArguments:@[@"-n", app]];
        [op launch];
        exit(0);
    }
}

- (void)showLicenses:(id)sender {
    NSString* lang = [NSString stringWithUTF8String:mceLangCode()];
    [self presentLicensesWindow:[lang hasPrefix:@"zh"]];
}

- (void)showPrivacy:(id)sender {
    mceResolveRegion(^(int region) {
        [self presentPrivacyWindow:(region == 1)];
    });
}

static NSString* const kMCEStatEnabledKey = @"MCEUsageStatsEnabled";
static NSString* const kMCEStatConsentKey = @"MCEUsageStatsConsentTime";
static NSString* const kMCEStatInstallIDKey = @"MCEUsageStatsInstallID";

static NSString* mceUsageStatsPath(void) {
    NSString* dir = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/MinecraftonmacOS"];
    return [dir stringByAppendingPathComponent:@"usage-stats.json"];
}

static NSDictionary* mceUsageStatsLoad(void) {
    NSData* d = [NSData dataWithContentsOfFile:mceUsageStatsPath()];
    if (!d) return nil;
    id obj = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
    return [obj isKindOfClass:[NSDictionary class]] ? obj : nil;
}

static BOOL mceUsageStatsEnabled(void) {
    NSDictionary* st = mceUsageStatsLoad();
    return st && [st[@"enabled"] boolValue];
}

static BOOL mceUsageStatsSave(NSDictionary* st) {
    NSString* path = mceUsageStatsPath();
    [[NSFileManager defaultManager] createDirectoryAtPath:[path stringByDeletingLastPathComponent]
                              withIntermediateDirectories:YES attributes:nil error:nil];
    NSData* d = [NSJSONSerialization dataWithJSONObject:st options:NSJSONWritingPrettyPrinted error:nil];
    return d && [d writeToFile:path atomically:YES];
}

- (void)changeLanguage:(id)sender {
    NSPopUpButton* pop = (NSPopUpButton*)sender;
    NSArray* codes = @[@"zh-Hans", @"zh-Hant", @"en", @"ja", @"fr", @"de", @"ru", @"es", @"it"];
    NSInteger idx = [pop indexOfSelectedItem];
    if (idx >= 0 && idx < (NSInteger)codes.count) {
        [[NSUserDefaults standardUserDefaults] setObject:codes[idx] forKey:@"MCELanguage"];
        [[NSUserDefaults standardUserDefaults] synchronize];
        mceSharedSettingsWrite();
    }
}

- (void)changeRenderRoute:(id)sender {
    NSPopUpButton* pop = (NSPopUpButton*)sender;
    NSInteger idx = [pop indexOfSelectedItem];
    fprintf(stderr, "RR: changeRenderRoute idx=%ld\n", (long)idx);
    saveBackend(idx == 1 ? "metal" : "vulkan");
    NSAlert* a = [[NSAlert alloc] init];
    [a setMessageText:mceL("render_route_saved")];
    [a setInformativeText:(idx == 1) ? @"实验性（ANGLE Metal）—— 如遇黑屏请切回稳定。" : @"稳定（ANGLE Vulkan）"];
    [a addButtonWithTitle:@"好"];
    [a runModal];
}


static NSView* g_mceSettingsHolder = nil;
static id g_mceSettingsSidebarDS = nil;
static NSView* g_mceAccessPane = nil;
static NSView* g_mceFpsDetailHost = nil;
static NSWindow* g_mceSettingsWindow = nil;

- (void)selectSettingsPageByIndex:(NSInteger)sel {
    NSView* holder = g_mceSettingsHolder;
    if (!holder) return;
    NSArray* panes = holder.subviews;
    for (NSUInteger k = 0; k < panes.count; k++)
        [(NSView*)panes[k] setHidden:((NSInteger)k != sel)];
}

- (void)selectSettingsPage:(id)sender {
    [self selectSettingsPageByIndex:[[(NSButton*)sender identifier] integerValue]];
}

- (void)openDataFolder:(id)sender {
    NSString* dir = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/MinecraftonmacOS"];
    [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:dir]];
}
- (void)openReleases:(id)sender {
    [[NSWorkspace sharedWorkspace] openURL:[NSURL URLWithString:@"https://github.com/SilentCodeTeams/Minecraft-on-macOS/releases"]];
}
- (void)openIssuesPage:(id)sender {
    NSString* ver = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
    if (!ver) ver = @"";
    NSOperatingSystemVersion ov = [[NSProcessInfo processInfo] operatingSystemVersion];
    NSString* u = [NSString stringWithFormat:@"https://silentcodeteams.github.io/Minecraft-on-macOS/report.html?lang=%s#bug-%@-mac%ld.%ld", mceLangCode(), ver, (long)ov.majorVersion, (long)ov.minorVersion];
    [[NSWorkspace sharedWorkspace] openURL:[NSURL URLWithString:u]];
}
- (void)fpsDetailOpen:(id)sender {
    NSView* host = g_mceFpsDetailHost;
    if (!host) return;
    if (g_mceAccessPane) [g_mceAccessPane setHidden:YES];
    host.hidden = NO;
    NSRect f = host.frame; f.origin.x = 501; host.frame = f;
    [NSAnimationContext runAnimationGroup:^(NSAnimationContext* ctx) {
        ctx.duration = 0.25;
        ctx.allowsImplicitAnimation = YES;
        [[host animator] setFrame:NSMakeRect(0, 0, 501, 470)];
    } completionHandler:nil];
}
- (void)fpsDetailBack:(id)sender {
    NSView* host = g_mceFpsDetailHost;
    if (!host) return;
    [NSAnimationContext runAnimationGroup:^(NSAnimationContext* ctx) {
        ctx.duration = 0.25;
        ctx.allowsImplicitAnimation = YES;
        [[host animator] setFrame:NSMakeRect(501, 0, 501, 470)];
    } completionHandler:^{
        host.hidden = YES;
        if (g_mceAccessPane) [g_mceAccessPane setHidden:NO];
    }];
}
- (void)fpsToggleChanged:(id)sender {
    [[NSUserDefaults standardUserDefaults] setBool:(((NSSwitch*)sender).state == NSControlStateValueOn) forKey:@"MCEFpsEnabled"];
    [[NSUserDefaults standardUserDefaults] synchronize];
        mceSharedSettingsWrite();
    if (gFpsOverlayView) [(MCEFpsOverlayView*)gFpsOverlayView refreshStyle];
}
- (void)fpsBgChanged:(id)sender {
    [[NSUserDefaults standardUserDefaults] setDouble:((NSSlider*)sender).doubleValue forKey:@"MCEFpsBgAlpha"];
    [[NSUserDefaults standardUserDefaults] synchronize];
        mceSharedSettingsWrite();
    if (gFpsOverlayView) [(MCEFpsOverlayView*)gFpsOverlayView refreshStyle];
}
- (void)fpsSizeChanged:(id)sender {
    [[NSUserDefaults standardUserDefaults] setDouble:((NSSlider*)sender).doubleValue forKey:@"MCEFpsFontSize"];
    [[NSUserDefaults standardUserDefaults] synchronize];
        mceSharedSettingsWrite();
    if (gFpsOverlayView) [(MCEFpsOverlayView*)gFpsOverlayView refreshStyle];
}
- (void)fpsFontChanged:(id)sender {
    NSString* kind = (((NSPopUpButton*)sender).indexOfSelectedItem == 1) ? @"system" : @"mono";
    [[NSUserDefaults standardUserDefaults] setObject:kind forKey:@"MCEFpsFontKind"];
    [[NSUserDefaults standardUserDefaults] synchronize];
        mceSharedSettingsWrite();
    if (gFpsOverlayView) [(MCEFpsOverlayView*)gFpsOverlayView refreshStyle];
}
- (void)fpsColorChanged:(id)sender {
    NSColor* c = [((NSColorWell*)sender).color colorUsingColorSpace:[NSColorSpace sRGBColorSpace]];
    if (c) {
        [[NSUserDefaults standardUserDefaults] setDouble:c.redComponent forKey:@"MCEFpsColorR"];
        [[NSUserDefaults standardUserDefaults] setDouble:c.greenComponent forKey:@"MCEFpsColorG"];
        [[NSUserDefaults standardUserDefaults] setDouble:c.blueComponent forKey:@"MCEFpsColorB"];
        [[NSUserDefaults standardUserDefaults] synchronize];
        mceSharedSettingsWrite();
    }
    if (gFpsOverlayView) [(MCEFpsOverlayView*)gFpsOverlayView refreshStyle];
}
- (void)showSettings:(id)sender {
    @try { [self showSettingsImpl:sender]; }
    @catch (NSException* e) { fprintf(stderr, "SETEXC: %s | %s\n", [[e name] UTF8String], [[e reason] UTF8String]); }
}
- (void)showSettingsImpl:(id)sender {
    if (g_mceSettingsWindow) { [g_mceSettingsWindow makeKeyAndOrderFront:nil]; return; }
    NSWindow* w = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 680, 470)
                                              styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                                                         NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskFullSizeContentView)
                                                backing:NSBackingStoreBuffered defer:NO];
    [w setTitle:@""];
    [w setTitleVisibility:NSWindowTitleHidden];
    [w setTitlebarAppearsTransparent:YES];
    [w setMovableByWindowBackground:YES];
    [w setReleasedWhenClosed:NO];
    [w center];
    g_mceSettingsWindow = w;
    [[NSNotificationCenter defaultCenter] addObserverForName:NSWindowWillCloseNotification object:w queue:nil usingBlock:^(NSNotification* note) {
        (void)note;
        g_mceSettingsWindow = nil;
    }];

    NSVisualEffectView* bg = [[NSVisualEffectView alloc] initWithFrame:NSMakeRect(0, 0, 680, 470)];
    [bg setMaterial:NSVisualEffectMaterialUnderWindowBackground];
    [bg setBlendingMode:NSVisualEffectBlendingModeBehindWindow];
    [bg setState:NSVisualEffectStateActive];
    [w setContentView:bg];

    NSVisualEffectView* sidebar = [[NSVisualEffectView alloc] initWithFrame:NSMakeRect(0, 0, 178, 470)];
    [sidebar setMaterial:NSVisualEffectMaterialSidebar];
    [sidebar setBlendingMode:NSVisualEffectBlendingModeBehindWindow];
    [sidebar setState:NSVisualEffectStateActive];
    [bg addSubview:sidebar];

    NSTextField* sbTitle = [NSTextField labelWithString:mceL("settings_title")];
    [sbTitle setFont:[NSFont systemFontOfSize:13 weight:NSFontWeightSemibold]];
    [sbTitle setTextColor:[NSColor secondaryLabelColor]];
    [sbTitle setFrameOrigin:NSMakePoint(20, 470 - 78)];
    [sidebar addSubview:sbTitle];

    NSArray* tabTitles = @[mceL("tab_general"), mceL("tab_accessibility"), mceL("tab_data"), mceL("tab_about")];
    NSArray* tabSymbols = @[@"gearshape", @"accessibility", @"folder", @"info.circle"];

    MCESettingsSidebarDS* ds = [[MCESettingsSidebarDS alloc] init];
    ds.titles = tabTitles;
    ds.symbols = tabSymbols;
    ds.onSelect = ^(NSInteger row) { [self selectSettingsPageByIndex:row]; };
    g_mceSettingsSidebarDS = ds;

    NSTableView* tv = [[NSTableView alloc] initWithFrame:NSMakeRect(0, 0, 178, 384)];
    NSTableColumn* tc = [[NSTableColumn alloc] initWithIdentifier:@"main"];
    [tc setResizingMask:NSTableColumnAutoresizingMask];
    [tc setWidth:170];
    [tv addTableColumn:tc];
    [tv setHeaderView:nil];
    [tv setBackgroundColor:[NSColor clearColor]];
    [tv setRowHeight:28];
    [tv setIntercellSpacing:NSMakeSize(0, 2)];
    if (@available(macOS 11.0, *)) [tv setStyle:NSTableViewStyleSourceList];
    [tv setSelectionHighlightStyle:NSTableViewSelectionHighlightStyleSourceList];
    [tv setDataSource:ds];
    [tv setDelegate:ds];
    [tv setFocusRingType:NSFocusRingTypeNone];

    NSScrollView* sv = [[NSScrollView alloc] initWithFrame:NSMakeRect(0, 0, 178, 384)];
    [sv setDrawsBackground:NO];
    [sv setBorderType:NSNoBorder];
    [sv setHasVerticalScroller:NO];
    [sv setDocumentView:tv];
    [sidebar addSubview:sv];

    NSBox* vline = [[NSBox alloc] initWithFrame:NSMakeRect(178, 0, 1, 470)];
    [vline setBoxType:NSBoxSeparator];
    [bg addSubview:vline];

    NSView* holder = [[NSView alloc] initWithFrame:NSMakeRect(179, 0, 501, 470)];
    g_mceSettingsHolder = holder;
    [bg addSubview:holder];

    // ---------- 通用 ----------
    NSView* pGeneral = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 501, 470)];
    NSTextField* gtitle = [NSTextField labelWithString:mceL("tab_general")];
    [gtitle setFont:[NSFont systemFontOfSize:24 weight:NSFontWeightBold]];
    [gtitle setFrame:NSMakeRect(24, 414, 300, 32)];
    [pGeneral addSubview:gtitle];

    NSTextField* langLbl = [NSTextField labelWithString:mceL("language")];
    [langLbl setFont:[NSFont systemFontOfSize:13]];
    [langLbl setFrame:NSMakeRect(24, 372, 200, 22)];
    [pGeneral addSubview:langLbl];
    NSPopUpButton* langPop = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(348, 366, 126, 30) pullsDown:NO];
    NSArray* langCodes = @[@"zh-Hans", @"zh-Hant", @"en", @"ja", @"fr", @"de", @"ru", @"es", @"it"];
    [langPop addItemsWithTitles:@[@"简体中文", @"繁體中文", @"English", @"日本語", @"Français", @"Deutsch", @"Русский", @"Español", @"Italiano"]];
    NSUInteger curIdx = [langCodes indexOfObject:[NSString stringWithUTF8String:mceLangCode()]];
    if (curIdx != NSNotFound) [langPop selectItemAtIndex:(NSInteger)curIdx];
    [langPop setTarget:self]; [langPop setAction:@selector(changeLanguage:)];
    [pGeneral addSubview:langPop];

    NSBox* sep1 = [[NSBox alloc] initWithFrame:NSMakeRect(24, 354, 450, 1)];
    [sep1 setBoxType:NSBoxSeparator]; [pGeneral addSubview:sep1];

    NSTextField* rrLbl = [NSTextField labelWithString:mceL("render_route")];
    [rrLbl setFont:[NSFont systemFontOfSize:13]];
    [rrLbl setFrame:NSMakeRect(24, 320, 200, 22)];
    [pGeneral addSubview:rrLbl];
    NSPopUpButton* rrPop = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(348, 314, 126, 30) pullsDown:NO];
    [rrPop addItemsWithTitles:@[mceL("render_route_stable"), mceL("render_route_perf")]];
    { std::string cr = readSavedBackend(); if (cr == "metal") [rrPop selectItemAtIndex:1]; else [rrPop selectItemAtIndex:0]; }
    [rrPop setTarget:self]; [rrPop setAction:@selector(changeRenderRoute:)];
    [pGeneral addSubview:rrPop];
    NSBox* sepRR = [[NSBox alloc] initWithFrame:NSMakeRect(24, 306, 450, 1)];
    [sepRR setBoxType:NSBoxSeparator]; [pGeneral addSubview:sepRR];

    NSTextField* statsLbl = [NSTextField labelWithString:mceL("stats")];
    [statsLbl setFont:[NSFont systemFontOfSize:13]];
    [statsLbl setFrame:NSMakeRect(24, 256, 200, 22)];
    [pGeneral addSubview:statsLbl];
    NSSwitch* sw = [[NSSwitch alloc] initWithFrame:NSMakeRect(430, 254, 44, 24)];
    [sw setState:mceUsageStatsEnabled() ? NSControlStateValueOn : NSControlStateValueOff];
    [sw setTarget:self]; [sw setAction:@selector(toggleStats:)];
    [pGeneral addSubview:sw];
    NSTextField* expl = [NSTextField wrappingLabelWithString:mceL("stats_desc")];
    [expl setFont:[NSFont systemFontOfSize:12]];
    [expl setTextColor:[NSColor secondaryLabelColor]];
    [expl setFrame:NSMakeRect(24, 190, 450, 60)];
    [pGeneral addSubview:expl];

    NSBox* sep2 = [[NSBox alloc] initWithFrame:NSMakeRect(24, 182, 450, 1)];
    [sep2 setBoxType:NSBoxSeparator]; [pGeneral addSubview:sep2];

    NSButton* pv = [NSButton buttonWithTitle:mceL("privacy") target:self action:@selector(showPrivacy:)];
    [pv setBordered:NO];
    [pv setAttributedTitle:mceLinkTitle(mceL("privacy"))];
    [pv setAlignment:NSTextAlignmentLeft];
    [pv setFrame:NSMakeRect(24, 144, 200, 24)];
    [pGeneral addSubview:pv];
    NSImageView* pchev = [[NSImageView alloc] initWithFrame:NSMakeRect(450, 148, 16, 16)];
    [pchev setImage:[NSImage imageWithSystemSymbolName:@"chevron.right" accessibilityDescription:nil]];
    [pchev setContentTintColor:[NSColor tertiaryLabelColor]];
    [pGeneral addSubview:pchev];

    NSTextField* mail = [NSTextField labelWithString:mceL("email_line")];
    [mail setFont:[NSFont systemFontOfSize:12]];
    [mail setTextColor:[NSColor secondaryLabelColor]];
    [mail setFrame:NSMakeRect(24, 112, 450, 20)];
    [pGeneral addSubview:mail];

    NSTextField* ghNote = [NSTextField wrappingLabelWithString:mceL("issues_note")];
    [ghNote setFont:[NSFont systemFontOfSize:11]];
    [ghNote setTextColor:[NSColor secondaryLabelColor]];
    [ghNote setFrame:NSMakeRect(24, 58, 450, 44)];
    [pGeneral addSubview:ghNote];
    // ---------- 数据 ----------
    NSView* pData = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 501, 470)];
    NSTextField* dtitle = [NSTextField labelWithString:mceL("tab_data")];
    [dtitle setFont:[NSFont systemFontOfSize:24 weight:NSFontWeightBold]];
    [dtitle setFrame:NSMakeRect(24, 414, 300, 32)];
    [pData addSubview:dtitle];

    NSButton* odf = [NSButton buttonWithTitle:mceL("open_data_folder") target:self action:@selector(openDataFolder:)];
    [odf setBordered:NO]; [odf setAlignment:NSTextAlignmentLeft];
    [odf setFont:[NSFont systemFontOfSize:13]];
    [odf setFrame:NSMakeRect(24, 356, 420, 30)];
    [pData addSubview:odf];
    NSImageView* chev = [[NSImageView alloc] initWithFrame:NSMakeRect(450, 363, 16, 16)];
    [chev setImage:[NSImage imageWithSystemSymbolName:@"chevron.right" accessibilityDescription:nil]];
    [chev setContentTintColor:[NSColor tertiaryLabelColor]];
    [pData addSubview:chev];

    NSBox* dsep = [[NSBox alloc] initWithFrame:NSMakeRect(24, 346, 450, 1)];
    [dsep setBoxType:NSBoxSeparator]; [pData addSubview:dsep];

    NSTextField* dfdesc = [NSTextField labelWithString:mceL("data_folder_desc")];
    [dfdesc setFont:[NSFont systemFontOfSize:12]];
    [dfdesc setTextColor:[NSColor secondaryLabelColor]];
    [dfdesc setFrame:NSMakeRect(24, 310, 450, 20)];
    [pData addSubview:dfdesc];
    NSTextField* dfd = [NSTextField labelWithString:@"~/Library/Application Support/MinecraftonmacOS/"];
    [dfd setFont:[NSFont monospacedSystemFontOfSize:11 weight:NSFontWeightRegular]];
    [dfd setTextColor:[NSColor secondaryLabelColor]];
    [dfd setFrame:NSMakeRect(24, 286, 450, 20)];
    [pData addSubview:dfd];

    // ---------- 关于 ----------
    NSView* pAbout = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 501, 470)];
    NSTextField* atitle = [NSTextField labelWithString:mceL("tab_about")];
    [atitle setFont:[NSFont systemFontOfSize:24 weight:NSFontWeightBold]];
    [atitle setFrame:NSMakeRect(24, 414, 300, 32)];
    [pAbout addSubview:atitle];

    NSBundle* b = [NSBundle mainBundle];
    NSString* name = [b objectForInfoDictionaryKey:@"CFBundleDisplayName"];
    if (!name) name = @"Minecraft";
    NSString* ver = [b objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
    if (!ver) ver = @"";

    NSImageView* aicon = [[NSImageView alloc] initWithFrame:NSMakeRect(24, 340, 56, 56)];
    [aicon setImage:[NSApp applicationIconImage]];
    [aicon setImageScaling:NSImageScaleProportionallyUpOrDown];
    [pAbout addSubview:aicon];

    NSTextField* aname = [NSTextField labelWithString:name];
    [aname setFont:[NSFont systemFontOfSize:18 weight:NSFontWeightSemibold]];
    [aname setFrame:NSMakeRect(92, 368, 380, 24)];
    [pAbout addSubview:aname];
    NSTextField* astudio = [NSTextField labelWithString:mceL("unofficial_credit")];
    [astudio setFont:[NSFont systemFontOfSize:12 weight:NSFontWeightMedium]];
    [astudio setFrame:NSMakeRect(92, 346, 380, 18)];
    [pAbout addSubview:astudio];
    NSTextField* aver = [NSTextField labelWithString:[NSString stringWithFormat:mceL("version_line"), ver]];
    [aver setFont:[NSFont systemFontOfSize:11]];
    [aver setTextColor:[NSColor secondaryLabelColor]];
    [aver setFrame:NSMakeRect(92, 326, 380, 16)];
    [pAbout addSubview:aver];

    NSOperatingSystemVersion ov = [[NSProcessInfo processInfo] operatingSystemVersion];
    NSString* osnum = [NSString stringWithFormat:@"%ld.%ld.%ld", (long)ov.majorVersion, (long)ov.minorVersion, (long)ov.patchVersion];
    char chipbuf[256] = {0};
    size_t chipsz = sizeof(chipbuf);
    if (sysctlbyname("machdep.cpu.brand_string", chipbuf, &chipsz, NULL, 0) != 0) chipbuf[0] = 0;
    NSString* chip = chipbuf[0] ? [NSString stringWithUTF8String:chipbuf] : @"Apple Silicon";
    NSTextField* aenv = [NSTextField labelWithString:[NSString stringWithFormat:@"macOS %@ · %@", osnum, chip]];
    [aenv setFont:[NSFont systemFontOfSize:11]];
    [aenv setTextColor:[NSColor secondaryLabelColor]];
    [aenv setFrame:NSMakeRect(92, 308, 380, 16)];
    [pAbout addSubview:aenv];
    NSTextField* acopy = [NSTextField labelWithString:@"(C) SilentStudio / SilentGameDev."];
    [acopy setFont:[NSFont systemFontOfSize:11]];
    [acopy setTextColor:[NSColor secondaryLabelColor]];
    [acopy setFrame:NSMakeRect(92, 290, 380, 16)];
    [pAbout addSubview:acopy];

    NSBox* asep0 = [[NSBox alloc] initWithFrame:NSMakeRect(24, 276, 450, 1)];
    [asep0 setBoxType:NSBoxSeparator]; [pAbout addSubview:asep0];

    NSArray* rowTitles = @[mceL("check_updates"), mceL("repo"), mceL("report_issue")];
    SEL rowSels[3] = {@selector(checkForUpdates:), @selector(openGitHub:), @selector(openIssuesPage:)};
    for (int k = 0; k < 3; k++) {
        NSButton* rb = [NSButton buttonWithTitle:rowTitles[k] target:self action:rowSels[k]];
        [rb setBordered:NO]; [rb setAlignment:NSTextAlignmentLeft];
        [rb setFont:[NSFont systemFontOfSize:13]];
        [rb setFrame:NSMakeRect(24, 239 - k * 44, 400, 30)];
        [pAbout addSubview:rb];
        NSImageView* c2 = [[NSImageView alloc] initWithFrame:NSMakeRect(450, 246 - k * 44, 16, 16)];
        [c2 setImage:[NSImage imageWithSystemSymbolName:@"chevron.right" accessibilityDescription:nil]];
        [c2 setContentTintColor:[NSColor tertiaryLabelColor]];
        [pAbout addSubview:c2];
        if (k < 2) {
            NSBox* sep = [[NSBox alloc] initWithFrame:NSMakeRect(24, 232 - k * 44, 450, 1)];
            [sep setBoxType:NSBoxSeparator];
            [pAbout addSubview:sep];
        }
    }

    NSBox* asep1 = [[NSBox alloc] initWithFrame:NSMakeRect(24, 144, 450, 1)];
    [asep1 setBoxType:NSBoxSeparator]; [pAbout addSubview:asep1];

    NSStackView* alinks = [[NSStackView alloc] initWithFrame:NSMakeRect(24, 110, 450, 24)];
    [alinks setOrientation:NSUserInterfaceLayoutOrientationHorizontal];
    [alinks setSpacing:18];
    [alinks setAlignment:NSLayoutAttributeCenterY];

    NSButton* aeula = [NSButton buttonWithTitle:mceL("eula") target:self action:@selector(openEULA:)];
    [aeula setBordered:NO]; [aeula setAttributedTitle:mceLinkTitle(mceL("eula"))];
    [alinks addArrangedSubview:aeula];
    NSButton* apriv = [NSButton buttonWithTitle:mceL("privacy") target:self action:@selector(showPrivacy:)];
    [apriv setBordered:NO]; [apriv setAttributedTitle:mceLinkTitle(mceL("privacy"))];
    [alinks addArrangedSubview:apriv];
    NSButton* alic = [NSButton buttonWithTitle:mceL("open_source_licenses") target:self action:@selector(showLicenses:)];
    [alic setBordered:NO]; [alic setAttributedTitle:mceLinkTitle(mceL("open_source_licenses"))];
    [alinks addArrangedSubview:alic];
    [pAbout addSubview:alinks];

    NSTextField* adisc = [NSTextField wrappingLabelWithString:mceL("disclaimer")];
    [adisc setFont:[NSFont systemFontOfSize:11]];
    [adisc setTextColor:[NSColor tertiaryLabelColor]];
    [adisc setFrame:NSMakeRect(24, 40, 450, 46)];
    [pAbout addSubview:adisc];

    // ---------- 辅助功能 ----------
    {
        NSUserDefaults* fud = [NSUserDefaults standardUserDefaults];

        NSView* pAccess = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 501, 470)];
        NSScrollView* ascroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(0, 0, 501, 470)];
        [ascroll setDrawsBackground:NO];
        [ascroll setBorderType:NSNoBorder];
        [ascroll setHasVerticalScroller:YES];
        [ascroll setAutohidesScrollers:YES];
        MCEFlippedView* adoc = [[MCEFlippedView alloc] initWithFrame:NSMakeRect(0, 0, 501, 470)];
        NSTextField* atitle = [NSTextField labelWithString:mceL("tab_accessibility")];
        [atitle setFont:[NSFont systemFontOfSize:24 weight:NSFontWeightBold]];
        [atitle setFrame:NSMakeRect(24, 20, 300, 32)];
        [adoc addSubview:atitle];
        NSButton* fpsRow = [NSButton buttonWithTitle:mceL("fps_row_title") target:self action:@selector(fpsDetailOpen:)];
        [fpsRow setBordered:NO];
        [fpsRow setAlignment:NSTextAlignmentLeft];
        [fpsRow setFont:[NSFont systemFontOfSize:13]];
        [fpsRow setFrame:NSMakeRect(24, 76, 420, 30)];
        [adoc addSubview:fpsRow];
        NSImageView* achev = [[NSImageView alloc] initWithFrame:NSMakeRect(450, 83, 16, 16)];
        [achev setImage:[NSImage imageWithSystemSymbolName:@"chevron.right" accessibilityDescription:nil]];
        [achev setContentTintColor:[NSColor tertiaryLabelColor]];
        [adoc addSubview:achev];
        [ascroll setDocumentView:adoc];
        [pAccess addSubview:ascroll];
        g_mceAccessPane = pAccess;

        NSView* dhost = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 501, 470)];
        NSButton* fback = [NSButton buttonWithImage:[NSImage imageWithSystemSymbolName:@"chevron.left" accessibilityDescription:nil] target:self action:@selector(fpsDetailBack:)];
        [fback setBordered:NO];
        [fback setFrame:NSMakeRect(16, 412, 32, 32)];
        [dhost addSubview:fback];
        NSTextField* ftitle = [NSTextField labelWithString:mceL("fps_row_title")];
        [ftitle setFont:[NSFont systemFontOfSize:24 weight:NSFontWeightBold]];
        [ftitle setFrame:NSMakeRect(56, 414, 300, 32)];
        [dhost addSubview:ftitle];

        NSTextField* flbl = [NSTextField labelWithString:mceL("fps_show")];
        [flbl setFont:[NSFont systemFontOfSize:13]];
        [flbl setFrame:NSMakeRect(24, 360, 250, 22)];
        [dhost addSubview:flbl];
        NSSwitch* fsw = [[NSSwitch alloc] initWithFrame:NSMakeRect(430, 358, 44, 24)];
        [fsw setState:([fud objectForKey:@"MCEFpsEnabled"] && [fud boolForKey:@"MCEFpsEnabled"]) ? NSControlStateValueOn : NSControlStateValueOff];
        [fsw setTarget:self]; [fsw setAction:@selector(fpsToggleChanged:)];
        [dhost addSubview:fsw];

        NSTextField* fbg = [NSTextField labelWithString:mceL("fps_bg")];
        [fbg setFont:[NSFont systemFontOfSize:13]];
        [fbg setFrame:NSMakeRect(24, 305, 250, 22)];
        [dhost addSubview:fbg];
        NSSlider* fbgS = [[NSSlider alloc] initWithFrame:NSMakeRect(280, 300, 200, 26)];
        [fbgS setMinValue:0.0]; [fbgS setMaxValue:1.0];
        [fbgS setDoubleValue:[fud objectForKey:@"MCEFpsBgAlpha"] ? [fud doubleForKey:@"MCEFpsBgAlpha"] : 0.55];
        [fbgS setTarget:self]; [fbgS setAction:@selector(fpsBgChanged:)];
        [dhost addSubview:fbgS];

        NSTextField* fsz = [NSTextField labelWithString:mceL("fps_size")];
        [fsz setFont:[NSFont systemFontOfSize:13]];
        [fsz setFrame:NSMakeRect(24, 250, 250, 22)];
        [dhost addSubview:fsz];
        NSSlider* fszS = [[NSSlider alloc] initWithFrame:NSMakeRect(280, 245, 200, 26)];
        [fszS setMinValue:8.0]; [fszS setMaxValue:24.0];
        [fszS setDoubleValue:[fud objectForKey:@"MCEFpsFontSize"] ? [fud doubleForKey:@"MCEFpsFontSize"] : 12.0];
        [fszS setTarget:self]; [fszS setAction:@selector(fpsSizeChanged:)];
        [dhost addSubview:fszS];

        NSTextField* ffn = [NSTextField labelWithString:mceL("fps_font")];
        [ffn setFont:[NSFont systemFontOfSize:13]];
        [ffn setFrame:NSMakeRect(24, 195, 250, 22)];
        [dhost addSubview:ffn];
        NSPopUpButton* ffp = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(280, 190, 200, 30) pullsDown:NO];
        [ffp addItemsWithTitles:@[mceL("fps_font_mono"), mceL("fps_font_system")]];
        [ffp selectItemAtIndex:[[fud stringForKey:@"MCEFpsFontKind"] isEqualToString:@"system"] ? 1 : 0];
        [ffp setTarget:self]; [ffp setAction:@selector(fpsFontChanged:)];
        [dhost addSubview:ffp];

        NSTextField* fcol = [NSTextField labelWithString:mceL("fps_color")];
        [fcol setFont:[NSFont systemFontOfSize:13]];
        [fcol setFrame:NSMakeRect(24, 140, 250, 22)];
        [dhost addSubview:fcol];
        NSColorWell* fcw = [[NSColorWell alloc] initWithFrame:NSMakeRect(404, 130, 76, 32)];
        [fcw setColor:[NSColor colorWithCalibratedRed:([fud objectForKey:@"MCEFpsColorR"] ? [fud doubleForKey:@"MCEFpsColorR"] : 1.0)
                                                 green:([fud objectForKey:@"MCEFpsColorG"] ? [fud doubleForKey:@"MCEFpsColorG"] : 1.0)
                                                  blue:([fud objectForKey:@"MCEFpsColorB"] ? [fud doubleForKey:@"MCEFpsColorB"] : 1.0)
                                                 alpha:1.0]];
        [fcw setTarget:self]; [fcw setAction:@selector(fpsColorChanged:)];
        [dhost addSubview:fcw];

        NSTextField* fhint = [NSTextField wrappingLabelWithString:mceL("fps_hint")];
        [fhint setFont:[NSFont systemFontOfSize:11]];
        [fhint setTextColor:[NSColor secondaryLabelColor]];
        [fhint setFrame:NSMakeRect(24, 90, 450, 30)];
        [dhost addSubview:fhint];

        g_mceFpsDetailHost = dhost;
        [dhost setHidden:YES];
    }

    [holder addSubview:pGeneral];
    [holder addSubview:g_mceAccessPane];
    [holder addSubview:pData];
    [holder addSubview:pAbout];
    [holder setWantsLayer:YES];
    holder.layer.masksToBounds = YES;
    if (g_mceFpsDetailHost) { [holder addSubview:g_mceFpsDetailHost]; [g_mceFpsDetailHost setHidden:YES]; }
    [pData setHidden:YES];
    [pAbout setHidden:YES];
    [g_mceAccessPane setHidden:YES];

    if (tv.numberOfRows > 0) [tv selectRowIndexes:[NSIndexSet indexSetWithIndex:0] byExtendingSelection:NO];
    [w makeKeyAndOrderFront:nil];
}

static NSString* mceStatsTitle(int region) {
    return region == 1 ? @"使用统计" : @"Usage Statistics";
}
static NSString* mceStatsBody(int region) {
    if (region == 1)
        return @"开启使用统计即表示您确认：您已年满 14 周岁，或已获得父母/监护人的同意。我们仅发送随机安装标识符、在线状态、累计使用时长和版本号，不会读取您的微软账号、存档或游戏内容。";
    return @"By enabling Usage Statistics, you confirm that you are at least the applicable age of digital consent in your jurisdiction, or that you have obtained consent from your parent or guardian. We only send a randomly generated installation identifier, online status, cumulative usage time and version number. We do not read your Microsoft account, saves, or game content.";
}
static NSString* mceStatsEnableButton(int region) { return region == 1 ? @"确认开启" : @"Enable"; }
static NSString* mceStatsCancelButton(int region) { return region == 1 ? @"取消" : @"Cancel"; }

- (void)toggleStats:(id)sender {
    NSButton* cb = (NSButton*)sender;
    if (cb.state == NSControlStateValueOn) {
        mceResolveRegion(^(int region) {
            NSAlert* alert = [[NSAlert alloc] init];
            [alert setMessageText:mceL("stats")];
            [alert setInformativeText:mceL("consent_body")];
            [alert addButtonWithTitle:mceL("enable")];
            [alert addButtonWithTitle:mceL("cancel")];
            if ([alert runModal] != NSAlertFirstButtonReturn) {
                cb.state = NSControlStateValueOff;
                return;
            }
            mceStatsSaveConsent(YES);
        });
    } else {
        [[NSFileManager defaultManager] removeItemAtPath:mceUsageStatsPath() error:nil];
        mceResolveRegion(^(int region) {
            NSAlert* done = [[NSAlert alloc] init];
            if (region == 1) {
                [done setMessageText:mceL("stopped_title")];
                [done setInformativeText:mceL("stopped_body")];
                [done addButtonWithTitle:mceL("ok")];
            } else {
                [done setMessageText:@"Usage statistics stopped"];
                [done setInformativeText:@"Usage statistics is now off. To delete data collected before you turned it off, contact silentstudio@feedback.email.cn."];
                [done addButtonWithTitle:@"OK"];
            }
            [done runModal];
        });
    }
}

- (void)promptStatsIfNeeded {
    if ([[NSFileManager defaultManager] fileExistsAtPath:mceUsageStatsPath()]) return;
    mceResolveRegion(^(int region) {
        fprintf(stderr, "REGDBG: prompt block region=%d, showing alert\n", region);
        NSAlert* alert = [[NSAlert alloc] init];
        [alert setMessageText:mceL("stats")];
        [alert setInformativeText:mceL("consent_body")];
        [alert addButtonWithTitle:mceL("enable")];
        [alert addButtonWithTitle:mceL("cancel")];
        NSModalResponse res = [alert runModal];
        fprintf(stderr, "REGDBG: runModal returned %ld\n", (long)res);
        if (res == NSAlertFirstButtonReturn) {
            mceStatsSaveConsent(YES);
        } else {
            mceStatsSaveConsent(NO);
        }
    });
}

@end

static MCEAppMenuHandler* g_mceMenuHandler = nil;

static void mceInstallMainMenu(void) {
    NSMenu* menubar = [[NSMenu alloc] init];
    NSBundle* b = [NSBundle mainBundle];
    NSString* appName = [b objectForInfoDictionaryKey:@"CFBundleDisplayName"];
    if (!appName) appName = @"Minecraft Bedrock";

    g_mceMenuHandler = [[MCEAppMenuHandler alloc] init];
    (void)mceLangCode();   // 提前触发 IP 语言探测（首次 mceL 前先定下语言）
    if (getenv("MCE_AUTO_CHECK_UPDATE")) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [g_mceMenuHandler checkForUpdates:nil];
        });
    }

    NSMenuItem* appItem = [[NSMenuItem alloc] init];
    [menubar addItem:appItem];
    NSMenu* appMenu = [[NSMenu alloc] initWithTitle:appName];
    [appMenu addItemWithTitle:[@"关于 " stringByAppendingString:appName]
                       action:@selector(showAbout:)
                keyEquivalent:@""].target = g_mceMenuHandler;
    NSMenuItem* settingsItem = [appMenu addItemWithTitle:@"设置…" action:@selector(showSettings:) keyEquivalent:@","];
    settingsItem.target = g_mceMenuHandler;
    [appMenu addItem:[NSMenuItem separatorItem]];
    [appMenu addItemWithTitle:@"隐藏 Minecraft" action:@selector(hide:) keyEquivalent:@"h"];
    NSMenuItem* hideOthers = [appMenu addItemWithTitle:@"隐藏其他" action:@selector(hideOtherApplications:) keyEquivalent:@"h"];
    hideOthers.keyEquivalentModifierMask = NSEventModifierFlagCommand | NSEventModifierFlagOption;
    [appMenu addItemWithTitle:@"全部显示" action:@selector(unhideAllApplications:) keyEquivalent:@""];
    [appMenu addItem:[NSMenuItem separatorItem]];
    [appMenu addItemWithTitle:[@"退出 " stringByAppendingString:appName] action:@selector(terminate:) keyEquivalent:@"q"];
    [appItem setSubmenu:appMenu];

    // Edit 菜单（文本输入用：复制粘贴、全选）
    NSMenuItem* editItem = [[NSMenuItem alloc] init];
    [menubar addItem:editItem];
    NSMenu* editMenu = [[NSMenu alloc] initWithTitle:@"编辑"];
    [editMenu addItemWithTitle:@"撤销" action:@selector(undo:) keyEquivalent:@"z"];
    NSMenuItem* redo = [editMenu addItemWithTitle:@"重做" action:@selector(redo:) keyEquivalent:@"z"];
    redo.keyEquivalentModifierMask = NSEventModifierFlagCommand | NSEventModifierFlagShift;
    [editMenu addItem:[NSMenuItem separatorItem]];
    [editMenu addItemWithTitle:@"剪切" action:@selector(cut:) keyEquivalent:@"x"];
    [editMenu addItemWithTitle:@"拷贝" action:@selector(copy:) keyEquivalent:@"c"];
    [editMenu addItemWithTitle:@"粘贴" action:@selector(paste:) keyEquivalent:@"v"];
    [editMenu addItemWithTitle:@"全选" action:@selector(selectAll:) keyEquivalent:@"a"];
    [editItem setSubmenu:editMenu];

    // Window 菜单
    NSMenuItem* winItem = [[NSMenuItem alloc] init];
    [menubar addItem:winItem];
    NSMenu* winMenu = [[NSMenu alloc] initWithTitle:@"窗口"];
    [winMenu addItemWithTitle:@"最小化" action:@selector(performMiniaturize:) keyEquivalent:@"m"];
    [winMenu addItemWithTitle:@"缩放" action:@selector(performZoom:) keyEquivalent:@""];
    [winMenu addItem:[NSMenuItem separatorItem]];
    [winMenu addItemWithTitle:@"关闭窗口" action:@selector(performClose:) keyEquivalent:@"w"];
    [winItem setSubmenu:winMenu];
    [NSApp setWindowsMenu:winMenu];

    [NSApp setMainMenu:menubar];
}

@implementation MCPEWindowDelegate
- (instancetype)initWithOwner:(CocoaGameWindow*)o {
    self = [super init];
    if (self) owner = o;
    return self;
}
- (BOOL)windowShouldClose:(NSWindow*)sender {
    if (owner) owner->handleClose();
    return NO;
}
- (void)windowDidResize:(NSNotification*)note {
    if (!owner) return;
    NSWindow* w = (NSWindow*)[note object];
    NSSize s = [[w contentView] bounds].size;
    owner->handleResize((int)s.width, (int)s.height);
    owner->handleDrawableSizeChanged();
}
@end

// ============================ CocoaGameWindow ============================
// ---------- 渲染后端持久化 ----------
// 记录“上次真正渲染成功”的后端，下次启动优先使用；可用环境变量覆盖。
static std::string renderBackendConfigPath() {
    const char* home = getenv("HOME");
    std::string dir = std::string(home ? home : ".") + "/Library/Application Support/MinecraftonmacOS";
    return dir + "/render-backend.txt";
}

static std::string readSavedBackend() {
    FILE* f = fopen(renderBackendConfigPath().c_str(), "r");
    if (!f) return "";
    char buf[32] = {0};
    if (fgets(buf, sizeof(buf), f) == nullptr) { fclose(f); return ""; }
    fclose(f);
    std::string s(buf);
    while (!s.empty() && (s.back() == '\n' || s.back() == '\r' || s.back() == ' ')) s.pop_back();
    if (s == "metal" || s == "egl" || s == "vulkan") return s;
    return "";
}

static void saveBackend(const std::string& backend) {
    fprintf(stderr, "RR: saveBackend(%s)\n", backend.c_str());
    std::string dir = renderBackendConfigPath();
    std::string::size_type pos = dir.find_last_of('/');
    if (pos != std::string::npos) {
        std::string mk = "mkdir -p '" + dir.substr(0, pos) + "'";
        if (system(mk.c_str()) != 0) { /* 忽略 */ }
    }
    FILE* f = fopen(dir.c_str(), "w");
    if (f) { fprintf(f, "%s\n", backend.c_str()); fclose(f); }
}

CocoaGameWindow::CocoaGameWindow(std::string const& title, int width, int height, GraphicsApi api)
    : GameWindow(title, width, height, api),
      title(title), width(width), height(height), graphicsApi(api) {

    pthread_threadid_np(nullptr, &mainThreadId);   // 记录主线程，其他线程各建共享上下文

    @autoreleasepool {
        mceSharedSettingsAdopt();
        [NSApplication sharedApplication];
        // 非 bundle 可执行文件默认是 prohibited 策略，窗口不会前置、也没有 Dock 图标
        [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
        [NSApp finishLaunching];

        // 自定义 mainMenu（About / Edit / Window）
        mceInstallMainMenu();   // 无条件覆盖 AppKit 的默认空菜单

        NSRect rect = NSMakeRect(0, 0, width, height);
        NSWindowStyleMask style = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                                  NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable;
        NSWindow* win = [[NSWindow alloc] initWithContentRect:rect
                                                   styleMask:style
                                                     backing:NSBackingStoreBuffered
                                                       defer:NO];
        NSString* bundleName = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleDisplayName"];
        NSString* winTitle = bundleName ? bundleName : [NSString stringWithUTF8String:title.c_str()];
        [win setTitle:winTitle];
        [win setBackgroundColor:[NSColor blackColor]];   // 避免未出图时白底
        [win setReleasedWhenClosed:NO];
        [win setAcceptsMouseMovedEvents:YES];
        [win setRestorable:NO];

        MCPEContentView* view = [[MCPEContentView alloc] initWithOwner:this frame:rect];
        [win setContentView:view];

        MCPEWindowDelegate* del = [[MCPEWindowDelegate alloc] initWithOwner:this];
        [win setDelegate:del];

        // 关联 CAMetalLayer
        [view setWantsLayer:YES];                 // 顺序很重要：必须先 wantsLayer
        CAMetalLayer* layer = [CAMetalLayer layer];
        layer.opaque = YES;
        layer.framebufferOnly = YES;
        layer.backgroundColor = CGColorGetConstantColor(kCGColorBlack);
        NSRect bounds = [view bounds];
        layer.frame = bounds;
        CGFloat scale = [win backingScaleFactor];
        layer.contentsScale = scale;
        layer.drawableSize = CGSizeMake(bounds.size.width * scale, bounds.size.height * scale);
        // 限制 in-flight drawable 数量，降低池耗尽后 nextDrawable 永久阻塞的风险
        @try { [layer setValue:@8 forKey:@"maximumDrawableCount"]; } @catch (NSException* e) { }
        [view setLayer:layer];

        // ---- FPS overlay (右上角, 可拖动) ----
        {
            NSRect f = NSMakeRect(bounds.size.width - 92, bounds.size.height - 30, 84, 24);
            MCEFpsOverlayView* fv = [[MCEFpsOverlayView alloc] initWithFrame:f];
            [view addSubview:fv];
            [fv refreshStyle];
            gFpsOverlayView = (void*)fv;
        }

        [win makeFirstResponder:view];

        // 必须 retain：view.layer 被替换后，autorelease 的 CAMetalLayer 会被释放
        nsWindow = (void*)[win retain];
        nsView = (void*)[view retain];
        metalLayer = (void*)[layer retain];
    }
}

CocoaGameWindow::~CocoaGameWindow() {
    destroyEgl();
}

void CocoaGameWindow::initEgl() {
    // 依次尝试多个 ANGLE 后端：默认 -> Metal -> 直接 eglGetDisplay
    // 注意：绝不能用 dlopen("/opt/homebrew/lib/libEGL.dylib")
    // 二进制链接的是 ./libEGL.dylib（相对路径），再 dlopen 绝对路径会加载出第二个 ANGLE 实例，
    // 导致状态错乱最终 SIGSEGV。这里全部使用已链接的符号。
    typedef void* (*PFN_GETPLATFORMDISPLAYEXT_LOCAL)(unsigned int, void*, const int*);
    static PFN_GETPLATFORMDISPLAYEXT_LOCAL p_getPlatformDisplay = nullptr;
    static bool resolved = false;
    if (!resolved) {
        resolved = true;
        p_getPlatformDisplay = (PFN_GETPLATFORMDISPLAYEXT_LOCAL)(void*)eglGetProcAddress("eglGetPlatformDisplayEXT");
        if (!p_getPlatformDisplay)
            p_getPlatformDisplay = (PFN_GETPLATFORMDISPLAYEXT_LOCAL)(void*)eglGetProcAddress("eglGetPlatformDisplay");
    }

    EGLDisplay dpy = EGL_NO_DISPLAY;
    EGLint major = 0, minor = 0;
    const char* usedPath = "none";

    // 后端偏好优先级：环境变量 > 上次成功记录 > 默认
    //   "egl"   = ANGLE OpenGL/CGL 后端（最稳，但离屏）
    //   "metal" = ANGLE Metal 后端（可零拷贝，当前会崩）
    std::string pref;
    if (const char* envPref = getenv("MCPE_EGL_BACKEND")) pref = envPref;
    else pref = readSavedBackend();
    if (pref.empty()) pref = "vulkan";   // 默认=稳定路线（ANGLE Vulkan）

    struct BackendChoice { EGLint type; const char* name; };
    BackendChoice backends[3] = {
        { EGL_PLATFORM_ANGLE_TYPE_DEFAULT_ANGLE, "default" },
        { EGL_PLATFORM_ANGLE_TYPE_METAL_ANGLE,   "metal"   },
        { EGL_PLATFORM_ANGLE_TYPE_VULKAN_ANGLE,  "vulkan"  },
    };
    int backendCount = 3;

    const bool preferMetal = (pref == "metal");
    if (preferMetal) {
        backends[0] = backends[1];
        backendCount = 1;
    }
    if (pref == "vulkan") {
        backends[0] = backends[2];
        backendCount = 1;
    }
    if (!pref.empty()) {
        fprintf(stderr, "CocoaGL: backend preference = %s (%s)\n",
                pref.c_str(), getenv("MCPE_EGL_BACKEND") ? "env" : "saved");
    }

    bool forcePlatform = (backendCount == 1);

    // 1) 默认首选：eglGetDisplay(EGL_DEFAULT_DISPLAY)（ANGLE OpenGL/CGL）
    if (!forcePlatform) {
        EGLDisplay d = eglGetDisplay((EGLNativeDisplayType)EGL_DEFAULT_DISPLAY);
        if (d != EGL_NO_DISPLAY && eglInitialize(d, &major, &minor)) {
            dpy = d;
            usedPath = "eglGetDisplay";
        } else {
            fprintf(stderr, "CocoaGL: eglGetDisplay init failed 0x%x\n", eglGetError());
        }
    }

    // 2) 回退：ANGLE platform display（Metal / Vulkan / 默认）
    for (int pass = 0; pass < 2 && dpy == EGL_NO_DISPLAY; pass++) {
        int limit = (pass == 0) ? backendCount : 3;
        for (int i = 0; i < limit && dpy == EGL_NO_DISPLAY; i++) {
            if (!p_getPlatformDisplay) break;
            const EGLint platAttribs[] = {
                EGL_PLATFORM_ANGLE_TYPE_ANGLE, backends[i].type,
                EGL_NONE
            };
            EGLDisplay d = (EGLDisplay)p_getPlatformDisplay(EGL_PLATFORM_ANGLE_ANGLE, nullptr, platAttribs);
            if (d == EGL_NO_DISPLAY) { fprintf(stderr, "CocoaGL: platform display %s -> NO_DISPLAY err=0x%x\n", backends[i].name, eglGetError()); continue; }
            if (eglInitialize(d, &major, &minor)) {
                dpy = d;
                usedPath = backends[i].name;
            } else {
                fprintf(stderr, "CocoaGL: backend %s init failed 0x%x\n", backends[i].name, eglGetError());
            }
        }
    }

    if (dpy == EGL_NO_DISPLAY) {
        fprintf(stderr, "CocoaGL: all EGL backends failed\n");
        return;
    }

    // ===== 呈现模式选择 =====
    // 首选 IOSurface 零拷贝：ANGLE 直接渲染进 IOSurface（显存），CALayer.contents 直接指向它，
    // 由 WindowServer 合成。全程不经过 CPU，也不额外拷贝。
    const char* exts = eglQueryString(dpy, EGL_EXTENSIONS);
    bool hasIosurfaceExt = exts && strstr(exts, "EGL_ANGLE_iosurface_client_buffer");

    const char* wantMode = getenv("MCPE_PRESENT");
    bool wantReadback = (wantMode && strcmp(wantMode, "readback") == 0);
    iosurfaceMode = hasIosurfaceExt && !wantReadback;
    if (iosurfaceMode) fprintf(stderr, "CocoaGL: IOSurface zero-copy present mode\n");

    std::vector<EGLint> cfgV = {
        EGL_RENDERABLE_TYPE, EGL_OPENGL_ES2_BIT,
        EGL_SURFACE_TYPE, (iosurfaceMode ? EGL_PBUFFER_BIT : EGL_WINDOW_BIT),
        EGL_RED_SIZE, 8, EGL_GREEN_SIZE, 8, EGL_BLUE_SIZE, 8, EGL_ALPHA_SIZE, 8,
        EGL_DEPTH_SIZE, 24, EGL_STENCIL_SIZE, 8,
    };
    if (iosurfaceMode) {
        cfgV.push_back(EGL_BIND_TO_TEXTURE_RGBA);
        cfgV.push_back(EGL_TRUE);
    }
    cfgV.push_back(EGL_NONE);
    EGLConfig cfg = nullptr;
    EGLint numCfg = 0;
    if (!eglChooseConfig(dpy, cfgV.data(), &cfg, 1, &numCfg) || numCfg < 1) {
        const EGLint cfgAttribs2[] = {
            EGL_RENDERABLE_TYPE, EGL_OPENGL_ES2_BIT,
            EGL_SURFACE_TYPE, (iosurfaceMode ? EGL_PBUFFER_BIT : EGL_WINDOW_BIT),
            EGL_NONE
        };
        if (!eglChooseConfig(dpy, cfgAttribs2, &cfg, 1, &numCfg) || numCfg < 1) {
            fprintf(stderr, "CocoaGL: eglChooseConfig failed 0x%x\n", eglGetError());
            return;
        }
    }

    EGLSurface surf = EGL_NO_SURFACE;

    if (iosurfaceMode) {
        // 建立 IOSurface（BGRA8）
        int32_t iw = width, ih = height;
        CFMutableDictionaryRef props = CFDictionaryCreateMutable(kCFAllocatorDefault, 4,
            &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
        CFNumberRef nw = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &iw);
        CFNumberRef nh = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &ih);
        int32_t bpe = 4, bpr = width * 4;
        CFNumberRef nBpe = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &bpe);
        CFNumberRef nBpr = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &bpr);
        int32_t pixfmt = 0x42475241; // 'BGRA'
        CFNumberRef nFmt = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt32Type, &pixfmt);
        CFDictionarySetValue(props, kIOSurfaceWidth, nw);
        CFDictionarySetValue(props, kIOSurfaceHeight, nh);
        CFDictionarySetValue(props, kIOSurfaceBytesPerElement, nBpe);
        CFDictionarySetValue(props, kIOSurfaceBytesPerRow, nBpr);
        CFDictionarySetValue(props, kIOSurfacePixelFormat, nFmt);
        IOSurfaceRef io = IOSurfaceCreate(props);
        CFRelease(props); CFRelease(nw); CFRelease(nh); CFRelease(nBpe); CFRelease(nBpr); CFRelease(nFmt);

        if (io) {
            const EGLint pbAttribs[] = {
                EGL_WIDTH, (EGLint)width,
                EGL_HEIGHT, (EGLint)height,
                0x345A /*EGL_IOSURFACE_PLANE_ANGLE*/, 0,
                0x3081 /*EGL_TEXTURE_TARGET*/, 0x345B /*EGL_TEXTURE_RECTANGLE_ANGLE*/,
                0x345D /*EGL_TEXTURE_INTERNAL_FORMAT_ANGLE*/, 0x1908 /*GL_RGBA*/,
                0x345C /*EGL_TEXTURE_TYPE_ANGLE*/, 0x1401 /*GL_UNSIGNED_BYTE*/,
                0x348A /*EGL_IOSURFACE_USAGE_HINT_ANGLE*/, 0x0002 /*WRITE*/,
                EGL_NONE
            };
            surf = eglCreatePbufferFromClientBuffer(dpy, 0x3454 /*EGL_IOSURFACE_ANGLE*/,
                                                    (EGLClientBuffer)io, cfg, pbAttribs);
            if (surf == EGL_NO_SURFACE) {
                fprintf(stderr, "CocoaGL: iosurface pbuffer failed 0x%x, fallback\n", eglGetError());
                CFRelease(io);
                iosurfaceMode = false;
            } else {
                iosurface = (void*)io;
            }
        } else {
            fprintf(stderr, "CocoaGL: IOSurfaceCreate failed, fallback\n");
            iosurfaceMode = false;
        }
    }

    if (surf == EGL_NO_SURFACE) {
        const char* nativeKind = getenv("MCPE_METAL_NATIVE");
        bool useView = (nativeKind && strcmp(nativeKind, "view") == 0);
        EGLNativeWindowType nativeWin = useView ? (EGLNativeWindowType)nsView
                                                : (EGLNativeWindowType)metalLayer;
        if (useView) fprintf(stderr, "CocoaGL: using NSView as native window\n");
        const EGLint surfAttribs[] = { EGL_NONE };
        surf = eglCreateWindowSurface(dpy, cfg, nativeWin, surfAttribs);
        if (surf == EGL_NO_SURFACE) {
            nativeWin = (EGLNativeWindowType)nsView;
            surf = eglCreateWindowSurface(dpy, cfg, nativeWin, surfAttribs);
            if (surf == EGL_NO_SURFACE) {
                fprintf(stderr, "CocoaGL: eglCreateWindowSurface failed 0x%x\n", eglGetError());
                return;
            }
        }
    }

    const EGLint ctxAttribs[] = { EGL_CONTEXT_CLIENT_VERSION, 2, EGL_NONE };
    EGLContext ctx = eglCreateContext(dpy, cfg, EGL_NO_CONTEXT, ctxAttribs);
    if (ctx == EGL_NO_CONTEXT) {
        fprintf(stderr, "CocoaGL: eglCreateContext failed 0x%x\n", eglGetError());
        return;
    }

    if (!eglMakeCurrent(dpy, surf, surf, ctx)) {
        fprintf(stderr, "CocoaGL: eglMakeCurrent failed 0x%x\n", eglGetError());
        return;
    }

    eglSwapInterval(dpy, swapInterval);
    if (getenv("MCPE_MTLTEST")) {
        typedef void (*PFN_C4)(float,float,float,float);
        typedef void (*PFN_C)(unsigned int);
        PFN_C4 pcc = (PFN_C4)eglGetProcAddress("glClearColor");
        PFN_C pcl = (PFN_C)eglGetProcAddress("glClear");
        fprintf(stderr, "MTLTEST: pcc=%p pcl=%p\n", (void*)pcc, (void*)pcl);
        if (pcc && pcl) { pcc(1.0f, 0.0f, 0.0f, 1.0f); pcl(0x4000); }
        EGLBoolean sw = eglSwapBuffers(dpy, surf);
        fprintf(stderr, "MTLTEST: swap=%d err=0x%x\n", (int)sw, eglGetError());
        fprintf(stderr, "MTLTEST sleep\n");
        usleep(5000000);
    }

    eglDisplay = dpy;
    eglSurface = surf;
    eglContext = ctx;
    eglConfig  = cfg;

    usedBackend = (strcmp(usedPath, "eglGetDisplay") == 0) ? "egl" : usedPath;
    fprintf(stderr, "CocoaGL: EGL %d.%d ready via %s (backend=%s), layer=%p\n",
            major, minor, usedPath, usedBackend.c_str(), metalLayer);

    // OpenGL/CGL 后端渲染到离屏，不会进 CAMetalLayer：
    // 换一个普通 CALayer 作为呈现目标，由 swapBuffers 回读填充

    if (wantReadback || (iosurfaceMode && (strcmp(usedPath, "eglGetDisplay") == 0 || strcmp(usedPath, "egl") == 0))) {
        readbackMode = wantReadback && !iosurfaceMode;
        void (^setupLayer)(void) = ^{
            @autoreleasepool {
                NSView* v = (NSView*)nsView;
                CALayer* present = [CALayer layer];
                present.frame = [v bounds];
                present.contentsGravity = kCAGravityResize;
                present.magnificationFilter = kCAFilterNearest;
                present.backgroundColor = CGColorGetConstantColor(kCGColorBlack);
                [v setWantsLayer:YES];
                [v setLayer:present];
                presentLayer = (void*)[present retain];
            }
        };
        if ([NSThread isMainThread]) setupLayer();
        else dispatch_sync(dispatch_get_main_queue(), setupLayer);
        fprintf(stderr, "CocoaGL: readback present mode enabled\n");
    }
}

void CocoaGameWindow::destroyEgl() {
    if (eglDisplay) {
        eglMakeCurrent((EGLDisplay)eglDisplay, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT);
        if (eglSurface) eglDestroySurface((EGLDisplay)eglDisplay, (EGLSurface)eglSurface);
        if (eglContext) eglDestroyContext((EGLDisplay)eglDisplay, (EGLContext)eglContext);
        eglTerminate((EGLDisplay)eglDisplay);
    }
    eglDisplay = eglSurface = eglContext = eglConfig = nullptr;
}

void CocoaGameWindow::makeCurrent(bool c) {
    if (!eglDisplay) return;
    // 每个线程有独立上下文，无需全局锁（加锁会在游戏持锁时形成锁反转死锁）

    uint64_t tid = 0;
    pthread_threadid_np(nullptr, &tid);

    if (!c) {
        eglMakeCurrent((EGLDisplay)eglDisplay, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT);
        return;
    }

    // MCPE_SINGLE_CTX=1：所有线程共用同一个上下文（对照实验，排除多上下文死锁）
    static int singleCtx = -1;
    if (singleCtx < 0) singleCtx = getenv("MCPE_SINGLE_CTX") ? 1 : 0;
    if (singleCtx) {
        eglMakeCurrent((EGLDisplay)eglDisplay, (EGLSurface)eglSurface,
                       (EGLSurface)eglSurface, (EGLContext)eglContext);
        return;
    }

    EGLContext ctx = EGL_NO_CONTEXT;
    auto it = threadContexts.find(tid);
    if (it != threadContexts.end()) {
        ctx = (EGLContext)it->second;
    } else {
        // 主线程直接用初始上下文；渲染线程各建一个与主上下文共享资源的上下文
        if (tid == mainThreadId) {
            ctx = (EGLContext)eglContext;
        } else {
            const EGLint ctxAttribs[] = { EGL_CONTEXT_CLIENT_VERSION, 2, EGL_NONE };
            ctx = eglCreateContext((EGLDisplay)eglDisplay, (EGLConfig)eglConfig,
                                   (EGLContext)eglContext, ctxAttribs);
            if (ctx == EGL_NO_CONTEXT) {
                fprintf(stderr, "CocoaGL: share context create failed 0x%x tid=%llu\n",
                        eglGetError(), (unsigned long long)tid);
                ctx = (EGLContext)eglContext;   // 退化为共享同一上下文
            } else {
                fprintf(stderr, "CocoaGL: created share context for tid=%llu\n", (unsigned long long)tid);
            }
        }
        threadContexts[tid] = (void*)ctx;
    }

    if (!eglMakeCurrent((EGLDisplay)eglDisplay, (EGLSurface)eglSurface,
                        (EGLSurface)eglSurface, ctx)) {
        fprintf(stderr, "CocoaGL: eglMakeCurrent failed 0x%x tid=%llu\n", eglGetError(), (unsigned long long)tid);
    }
}

void CocoaGameWindow::setIcon(std::string const& iconPath) {
    @autoreleasepool {
        NSImage* img = [[NSImage alloc] initWithContentsOfFile:[NSString stringWithUTF8String:iconPath.c_str()]];
        if (img) [[NSApplication sharedApplication] setApplicationIconImage:img];
    }
}


// ---- 跨版本存档检测：读 level.dat 的 lastOpenedWithVersion / InventoryVersion ----
static bool mceNbtU16(const unsigned char* d, size_t n, size_t& p, uint16_t& out) {
    if (p + 2 > n) return false;
    out = (uint16_t)(d[p] | (d[p+1] << 8)); p += 2; return true;
}
static bool mceNbtI32(const unsigned char* d, size_t n, size_t& p, int& out) {
    if (p + 4 > n) return false;
    uint32_t v = (uint32_t)d[p] | ((uint32_t)d[p+1] << 8) | ((uint32_t)d[p+2] << 16) | ((uint32_t)d[p+3] << 24);
    out = (int)v; p += 4; return true;
}
static bool mceNbtSkip(const unsigned char* d, size_t n, size_t& p, int t) {
    uint16_t l16; int i32v;
    switch (t) {
        case 0: return true;
        case 1: if (p+1 > n) return false; p += 1; return true;
        case 2: if (p+2 > n) return false; p += 2; return true;
        case 3: if (p+4 > n) return false; p += 4; return true;
        case 4: if (p+8 > n) return false; p += 8; return true;
        case 5: if (p+4 > n) return false; p += 4; return true;
        case 6: if (p+8 > n) return false; p += 8; return true;
        case 7: if (!mceNbtI32(d,n,p,i32v)) return false; if (i32v < 0 || p + (size_t)i32v > n) return false; p += i32v; return true;
        case 8: if (!mceNbtU16(d,n,p,l16)) return false; if (p + l16 > n) return false; p += l16; return true;
        case 9: {
            if (p + 5 > n) return false;
            int et = d[p]; uint32_t cnt = (uint32_t)d[p+1] | ((uint32_t)d[p+2] << 8) | ((uint32_t)d[p+3] << 16) | ((uint32_t)d[p+4] << 24);
            p += 5;
            for (uint32_t i = 0; i < cnt; i++) if (!mceNbtSkip(d,n,p,et)) return false;
            return true;
        }
        case 10: {
            for (;;) {
                if (p >= n) return false;
                int tt = d[p++];
                if (tt == 0) return true;
                if (!mceNbtU16(d,n,p,l16)) return false;
                if (p + l16 > n) return false; p += l16;
                if (!mceNbtSkip(d,n,p,tt)) return false;
            }
        }
        case 11: { if (!mceNbtI32(d,n,p,i32v)) return false; if (i32v < 0 || p + (size_t)i32v*4 > n) return false; p += (size_t)i32v*4; return true; }
        case 12: { if (!mceNbtI32(d,n,p,i32v)) return false; if (i32v < 0 || p + (size_t)i32v*8 > n) return false; p += (size_t)i32v*8; return true; }
    }
    return false;
}
static NSString* mceWorldVerString3(const std::vector<int>& v) {
    if (v.size() < 3) return nil;
    return [NSString stringWithFormat:@"%d.%d.%d", v[0], v[1], v[2]];
}
// returns the "world data version" if it is higher than cur, else nil
static NSString* mceWorldHigherVersion(NSString* levelDat, NSString* cur) {
    NSData* data = [NSData dataWithContentsOfFile:levelDat];
    if (!data || data.length < 16) return nil;
    const unsigned char* d = (const unsigned char*)data.bytes; size_t n = data.length;
    size_t p = 8;
    if (n < 12 || d[p] != 10) return nil;
    p++; uint16_t nameLen;
    if (!mceNbtU16(d,n,p,nameLen) || p + nameLen > n) return nil; p += nameLen;
    std::vector<int> lastVer; NSString* invVer = nil;
    for (;;) {
        if (p >= n) break;
        int t = d[p++];
        if (t == 0) break;
        if (!mceNbtU16(d,n,p,nameLen) || p + nameLen > n) return nil;
        NSString* key = [[NSString alloc] initWithBytes:d+p length:nameLen encoding:NSUTF8StringEncoding];
        p += nameLen;
        if (t == 8) {
            uint16_t sl; if (!mceNbtU16(d,n,p,sl) || p+sl > n) return nil;
            if ([key isEqualToString:@"InventoryVersion"]) invVer = [[NSString alloc] initWithBytes:d+p length:sl encoding:NSUTF8StringEncoding];
            p += sl;
        } else if (t == 9) {
            if (p + 5 > n) return nil;
            int et = d[p];
            uint32_t cnt = (uint32_t)d[p+1] | ((uint32_t)d[p+2] << 8) | ((uint32_t)d[p+3] << 16) | ((uint32_t)d[p+4] << 24);
            p += 5;
            if ([key isEqualToString:@"lastOpenedWithVersion"] && et == 3) {
                for (uint32_t i = 0; i < cnt && i < 8; i++) { int v; if (!mceNbtI32(d,n,p,v)) return nil; lastVer.push_back(v); }
            } else {
                for (uint32_t i = 0; i < cnt; i++) if (!mceNbtSkip(d,n,p,et)) return nil;
            }
        } else {
            if (!mceNbtSkip(d,n,p,t)) return nil;
        }
    }
    NSString* wv = mceWorldVerString3(lastVer);
    if (wv && mceCompareVersion(wv, cur) == NSOrderedDescending) return wv;
    if (invVer.length && mceCompareVersion(invVer, cur) == NSOrderedDescending) return invVer;
    return nil;
}
static bool g_mceWorldWarnShown = false;
static void mceCheckWorldVersions(void) {
    if (g_mceWorldWarnShown) return;
    g_mceWorldWarnShown = true;
    if ([[NSUserDefaults standardUserDefaults] boolForKey:@"MCEWorldVersionWarnMuted"]) return;
    NSString* cur = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"0";
    NSString* wd = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/MinecraftonmacOS/games/com.mojang/minecraftWorlds"];
    NSArray* items = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:wd error:nil];
    NSMutableArray* hits = [NSMutableArray array];
    for (NSString* it in items) {
        NSString* base = [wd stringByAppendingPathComponent:it];
        NSString* ld = [base stringByAppendingPathComponent:@"level.dat"];
        NSString* hv = mceWorldHigherVersion(ld, cur);
        if (!hv) continue;
        NSString* nm = [NSString stringWithContentsOfFile:[base stringByAppendingPathComponent:@"levelname.txt"] encoding:NSUTF8StringEncoding error:nil];
        if (!nm.length) nm = it;
        [hits addObject:[NSString stringWithFormat:@"%@（%@）", [nm stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]], hv]];
    }
    if (!hits.count) return;
    NSAlert* a = [[NSAlert alloc] init];
    [a setMessageText:@"检测到跨版本存档"];
    NSString* list = [[hits subarrayWithRange:NSMakeRange(0, MIN(hits.count, 5))] componentsJoinedByString:@"\n"];
    if (hits.count > 5) list = [list stringByAppendingFormat:@"\n… 等 %lu 个", (unsigned long)hits.count];
    [a setInformativeText:[NSString stringWithFormat:@"当前版本 %@。以下存档是由更高版本保存/打开过的：\n%@\n\n用较低版本打开较高版本的存档，可能有数据损坏或崩溃的风险。建议先备份存档。", cur, list]];
    [a addButtonWithTitle:@"我知道了"];
    [a addButtonWithTitle:@"不再提示"];
    if ([a runModal] == NSAlertSecondButtonReturn)
        [[NSUserDefaults standardUserDefaults] setBool:YES forKey:@"MCEWorldVersionWarnMuted"];
}

void CocoaGameWindow::show() {
    if (!eglDisplay) initEgl();
    @autoreleasepool {
        // 视图进入窗口后，确认 CAMetalLayer 仍是它的图层（AppKit 可能替换过）
        if (!readbackMode && !iosurfaceMode && metalLayer) {
            NSView* v = (NSView*)nsView;
            CAMetalLayer* l = (CAMetalLayer*)metalLayer;
            if (v.layer != l) {
                [v setWantsLayer:YES];
                [v setLayer:l];
                fprintf(stderr, "CocoaGL: re-attached CAMetalLayer in show()\n");
            }
            NSRect b = [v bounds];
            CGFloat scale = v.window ? [v.window backingScaleFactor] : 1.0;
            l.frame = b;
            l.contentsScale = scale;
            l.drawableSize = CGSizeMake(b.size.width * scale, b.size.height * scale);
        }
        NSWindow* win = (NSWindow*)nsWindow;
        [win makeKeyAndOrderFront:nil];
        [win orderFrontRegardless];
        [NSApp activateIgnoringOtherApps:YES];
        [NSApp arrangeInFront:nil];
        [win makeFirstResponder:(NSView*)nsView];
        [win setLevel:NSNormalWindowLevel];
        if (!g_mceStartupNoticesDone) {
            g_mceStartupNoticesDone = true;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                if (g_mceSharedNotice && !g_mceSharedNoticeShown) {
                    g_mceSharedNoticeShown = true;
                    NSAlert* a = [[NSAlert alloc] init];
                    [a setMessageText:@"已自动沿用其它版本的配置"];
                    [a setInformativeText:g_mceSharedNotice];
                    [a addButtonWithTitle:@"好"];
                    [a runModal];
                }
                mceCheckWorldVersions();
            });
        }
    }
    shown = true;
    onWindowSizeChanged(width, height);
    {
        static bool startupPromptShown = false;
        if (!startupPromptShown) {
            startupPromptShown = true;
            if (g_mceMenuHandler) [g_mceMenuHandler promptStatsIfNeeded];
            if (g_mceMenuHandler) [g_mceMenuHandler checkPrivacyPolicyUpdate];
        }
    }
}

void CocoaGameWindow::close() {
    if (closed) return;
    closed = true;
    @autoreleasepool {
        if (nsWindow) [(NSWindow*)nsWindow close];
    }
    onClose();
}

void CocoaGameWindow::pollEvents() {
    {
        static int plog = 0;
        if (plog < 5) {
            plog++;
            uint64_t tid = 0; pthread_threadid_np(nullptr, &tid);
            fprintf(stderr, "CocoaGL: pollEvents tid=%llu (main=%llu) isMain=%d\n",
                    (unsigned long long)tid, (unsigned long long)mainThreadId, (int)[NSThread isMainThread]);
        }
    }
    @autoreleasepool {
        for (;;) {
            NSEvent* e = [NSApp nextEventMatchingMask:NSEventMaskAny
                                            untilDate:[NSDate distantPast]
                                               inMode:NSDefaultRunLoopMode
                                              dequeue:YES];
            if (!e) break;
            [NSApp sendEvent:e];
        }
    }
}

void CocoaGameWindow::setCursorDisabled(bool disabled) {
    if (cursorDisabled == disabled) return;
    cursorDisabled = disabled;
    if (disabled) {
        CGDisplayHideCursor(CGMainDisplayID());
        CGAssociateMouseAndMouseCursorPosition(false);
    } else {
        CGAssociateMouseAndMouseCursorPosition(true);
        CGDisplayShowCursor(CGMainDisplayID());
    }
}

bool CocoaGameWindow::getCursorDisabled() { return cursorDisabled; }

bool CocoaGameWindow::getFullscreen() { return fullscreen; }

void CocoaGameWindow::setFullscreen(bool fs) {
    if (fullscreen == fs) return;
    fullscreen = fs;
    @autoreleasepool {
        NSWindow* win = (NSWindow*)nsWindow;
        NSWindowStyleMask mask = fs
            ? (NSWindowStyleMaskBorderless | NSWindowStyleMaskResizable)
            : (NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
               NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable);
        [win setStyleMask:mask];
        [win setLevel:fs ? NSMainMenuWindowLevel : NSNormalWindowLevel];
        [win setHidesOnDeactivate:NO];
    }
}

void CocoaGameWindow::setFullscreenMode(const FullscreenMode&) {}
FullscreenMode CocoaGameWindow::getFullscreenMode() { return FullscreenMode{0, "Borderless"}; }
std::vector<FullscreenMode> CocoaGameWindow::getFullscreenModes() {
    return { FullscreenMode{0, "Borderless"} };
}

void CocoaGameWindow::getWindowSize(int& w, int& h) const {
    // 返回 backing 像素（Retina 下为点数的 2 倍）：游戏与合成器都应使用像素尺寸
    CGFloat scale = 1.0;
    if (nsView) {
        NSView* v = (NSView*)nsView;
        scale = v.window ? [v.window backingScaleFactor] : 1.0;
    }
    w = (int)(width * scale);
    h = (int)(height * scale);
}

void CocoaGameWindow::setClipboardText(std::string const& text) {
    @autoreleasepool {
        NSPasteboard* pb = [NSPasteboard generalPasteboard];
        [pb clearContents];
        [pb setString:[NSString stringWithUTF8String:text.c_str()] forType:NSPasteboardTypeString];
    }
}

void CocoaGameWindow::swapBuffers() {
    if (!eglDisplay) return;
    std::lock_guard<std::recursive_mutex> lock(eglMutex);
    {
        static int logged = 0;
        if (logged < 3) {
            logged++;
            EGLContext cur = eglGetCurrentContext();
            EGLSurface curS = eglGetCurrentSurface(EGL_DRAW);
            uint64_t tid = 0;
            pthread_threadid_np(nullptr, &tid);
            fprintf(stderr, "CocoaGL: swap ctx=%p(ours=%p) drawSurface=%p(ours=%p) threadid=%llu\n",
                    (void*)cur, eglContext, (void*)curS, eglSurface, (unsigned long long)tid);
        }
    }

    // fb0-pre-capture：合成前抓 FB0 + 扫描 0..64 号 FBO 是否有内容
    {
        static unsigned long long capN = 0;
        capN++;
        if (capN == 900) {
            typedef void (*PFN_RP9)(int,int,int,int,unsigned int,unsigned int,void*);
            static PFN_RP9 pRP9 = (PFN_RP9)(void*)eglGetProcAddress("glReadPixels");
            int ww = 0, hh = 0; getWindowSize(ww, hh);
            if (pRP9 && ww > 0 && hh > 0) {
                size_t need = (size_t)ww * hh * 4;
                unsigned char* full = (unsigned char*)malloc(need);
                if (full) {
                    pRP9(0, 0, ww, hh, 0x1908, 0x1401, full);
                    FILE* f = fopen("/tmp/fb0_pre.rgba", "wb");
                    if (f) { fwrite(full, 1, need, f); fclose(f); }
                    fprintf(stderr, "CocoaGL: fb0-pre-capture 已保存 %dx%d\n", ww, hh);
                    free(full);
                }
                // 扫描所有 FBO（含高位 id）—— 必须先绑定！
                typedef void (*PFN_B9)(unsigned int, unsigned int);
                static PFN_B9 pB9 = (PFN_B9)(void*)eglGetProcAddress("glBindFramebuffer");
                fprintf(stderr, "CocoaGL: 全量 FBO 扫描\n");
                for (int f = 0; f <= 64; f++) {
                    unsigned char px[4] = {0};
                    if (pB9) pB9(0x8CA8, (unsigned int)f);
                    pRP9(ww/2, hh/2, 1, 1, 0x1908, 0x1401, px);
                    if (px[0] || px[1] || px[2])
                        fprintf(stderr, "CocoaGL: FBO %d 有内容 px=%d,%d,%d\n", f, px[0], px[1], px[2]);
                }
                if (pB9) pB9(0x8D40, 0);
                fprintf(stderr, "CocoaGL: 扫描结束\n");
            }
        }
    }

    // 自动按键注入（诊断：判断游戏是否停在可交互界面）
    {
        static int sent = 0;
        static unsigned long long compFrames = 0;
        static const char* autoKey = getenv("MCPE_AUTOKEY");
        compFrames++;
        if (autoKey && sent == 0 && compFrames > 400) {
            sent = 1;
            fprintf(stderr, "CocoaGL: 注入按键 Return\n");
            // 用 macOS 键码走完整映射路径（36 = Return）
            handleKeyboard(36, true, false, false);
            handleKeyboard(36, false, false, false);
            // 再补一次鼠标点击（窗口中心）
            handleMouseButton(720.0f, 480.0f, 0, true);
            handleMouseButton(720.0f, 480.0f, 0, false);
        }
    }

    // swap 时刻探测：当前上下文绑定的绘制 FBO 与像素
    {
        typedef void (*PFN_GI)(unsigned int, int*);
        typedef void (*PFN_RP6)(int,int,int,int,unsigned int,unsigned int,void*);
        static PFN_GI pGetInt = (PFN_GI)(void*)eglGetProcAddress("glGetIntegerv");
        static PFN_RP6 pRP6 = (PFN_RP6)(void*)eglGetProcAddress("glReadPixels");
        static unsigned long long sw = 0;
        sw++;
        if (pGetInt && pRP6 && (sw == 400 || sw == 800 || sw == 1600)) {
            int drawFbo = -1;
            pGetInt(0x8CA6 /*DRAW_FRAMEBUFFER_BINDING*/, &drawFbo);
            unsigned char px6[4] = {0};
            pRP6(320, 240, 1, 1, 0x1908, 0x1401, px6);
            fprintf(stderr, "CocoaGL: swap-probe #%llu drawFbo=%d px=%d,%d,%d,%d\n",
                    sw, drawFbo, px6[0], px6[1], px6[2], px6[3]);
        }
    }

    // ===== 合成器：把游戏离屏 FBO 的颜色纹理画成全屏四边形 =====
    // ANGLE 的 Metal 窗口表面不允许作为 blit 目标，所以走正常绘制路径。
    {
        typedef unsigned int GLuint;
        typedef int GLint;
        typedef void (*PFN_UseProgram)(GLuint);
        typedef GLuint (*PFN_CreateShader)(unsigned int);
        typedef void (*PFN_ShaderSource)(GLuint, int, const char* const*, const int*);
        typedef void (*PFN_CompileShader)(GLuint);
        typedef GLuint (*PFN_CreateProgram)(void);
        typedef void (*PFN_AttachShader)(GLuint, GLuint);
        typedef void (*PFN_BindAttribLocation)(GLuint, GLuint, const char*);
        typedef void (*PFN_LinkProgram)(GLuint);
        typedef GLint (*PFN_GetAttribLocation)(GLuint, const char*);
        typedef GLint (*PFN_GetUniformLocation)(GLuint, const char*);
        typedef void (*PFN_GenBuffers)(int, GLuint*);
        typedef void (*PFN_BindBuffer)(unsigned int, GLuint);
        typedef void (*PFN_BufferData)(unsigned int, long, const void*, unsigned int);
        typedef void (*PFN_EnableVertexAttribArray)(GLuint);
        typedef void (*PFN_VertexAttribPointer)(GLuint, int, unsigned int, unsigned char, int, const void*);
        typedef void (*PFN_ActiveTexture)(unsigned int);
        typedef void (*PFN_BindTexture)(unsigned int, GLuint);
        typedef void (*PFN_Uniform1i)(GLint, int);
        typedef void (*PFN_DrawArrays)(unsigned int, int, int);
        typedef void (*PFN_Viewport)(int, int, int, int);

        struct Comp {
            bool tried=false, ready=false;
            GLuint prog=0, vbo=0;
            GLint aPos=-1, aUV=-1, uTex=-1;
            PFN_UseProgram pUseProgram=nullptr;
            PFN_GenBuffers pGenBuffers=nullptr;
            PFN_BindBuffer pBindBuffer=nullptr;
            PFN_BufferData pBufferData=nullptr;
            PFN_EnableVertexAttribArray pEnableAttrib=nullptr;
            PFN_VertexAttribPointer pVertexAttrib=nullptr;
            PFN_ActiveTexture pActiveTexture=nullptr;
            PFN_BindTexture pBindTexture=nullptr;
            PFN_Uniform1i pUniform1i=nullptr;
            PFN_DrawArrays pDrawArrays=nullptr;
            PFN_Viewport pViewport=nullptr;
            // 自建 FBO + 纹理（用于接收游戏 FBO 的拷贝）
            void (*pGenFramebuffers)(int, unsigned int*) = nullptr;
            void (*pGenTextures)(int, unsigned int*) = nullptr;
            void (*pBindFramebuffer)(unsigned int, unsigned int) = nullptr;
            void (*pFramebufferTexture2D)(unsigned int, unsigned int, unsigned int, unsigned int, int) = nullptr;
            void (*pTexImage2D)(unsigned int, int, int, int, int, int, unsigned int, unsigned int, const void*) = nullptr;
            void (*pTexParameteri)(unsigned int, unsigned int, int) = nullptr;
            void (*pBlitFramebuffer)(int,int,int,int,int,int,int,int,unsigned int,unsigned int) = nullptr;
            void (*pGetFBAttach)(unsigned int, unsigned int, unsigned int, int*) = nullptr;
            unsigned int myFbo = 0, myTex = 0;
            int myW = 0, myH = 0;
        };
        static Comp c;

        if (!c.tried) {
            c.tried = true;
            auto proc = [](const char* n) { return (void*)eglGetProcAddress(n); };
            auto pCreateShader = (PFN_CreateShader)proc("glCreateShader");
            auto pShaderSource = (PFN_ShaderSource)proc("glShaderSource");
            auto pCompileShader = (PFN_CompileShader)proc("glCompileShader");
            auto pCreateProgram = (PFN_CreateProgram)proc("glCreateProgram");
            auto pAttachShader = (PFN_AttachShader)proc("glAttachShader");
            auto pBindAttrib = (PFN_BindAttribLocation)proc("glBindAttribLocation");
            auto pLinkProgram = (PFN_LinkProgram)proc("glLinkProgram");
            auto pGetAttrib = (PFN_GetAttribLocation)proc("glGetAttribLocation");
            auto pGetUniform = (PFN_GetUniformLocation)proc("glGetUniformLocation");
            c.pUseProgram = (PFN_UseProgram)proc("glUseProgram");
            c.pGenBuffers = (PFN_GenBuffers)proc("glGenBuffers");
            c.pBindBuffer = (PFN_BindBuffer)proc("glBindBuffer");
            c.pBufferData = (PFN_BufferData)proc("glBufferData");
            c.pEnableAttrib = (PFN_EnableVertexAttribArray)proc("glEnableVertexAttribArray");
            c.pVertexAttrib = (PFN_VertexAttribPointer)proc("glVertexAttribPointer");
            c.pActiveTexture = (PFN_ActiveTexture)proc("glActiveTexture");
            c.pBindTexture = (PFN_BindTexture)proc("glBindTexture");
            c.pUniform1i = (PFN_Uniform1i)proc("glUniform1i");
            c.pDrawArrays = (PFN_DrawArrays)proc("glDrawArrays");
            c.pViewport = (PFN_Viewport)proc("glViewport");
            c.pGenFramebuffers = (void (*)(int, unsigned int*))proc("glGenFramebuffers");
            c.pGenTextures = (void (*)(int, unsigned int*))proc("glGenTextures");
            c.pBindFramebuffer = (void (*)(unsigned int, unsigned int))proc("glBindFramebuffer");
            c.pFramebufferTexture2D = (void (*)(unsigned int, unsigned int, unsigned int, unsigned int, int))proc("glFramebufferTexture2D");
            c.pTexImage2D = (void (*)(unsigned int, int, int, int, int, int, unsigned int, unsigned int, const void*))proc("glTexImage2D");
            c.pTexParameteri = (void (*)(unsigned int, unsigned int, int))proc("glTexParameteri");
            c.pBlitFramebuffer = (void (*)(int,int,int,int,int,int,int,int,unsigned int,unsigned int))proc("glBlitFramebuffer");
            c.pGetFBAttach = (void (*)(unsigned int, unsigned int, unsigned int, int*))proc("glGetFramebufferAttachmentParameteriv");

            const char* vs =
                "attribute vec2 aPos; attribute vec2 aUV; varying vec2 vUV;\n"
                "void main(){ vUV = aUV; gl_Position = vec4(aPos, 0.0, 1.0); }\n";
            const char* fs =
                "precision mediump float; varying vec2 vUV; uniform sampler2D uTex;\n"
                "void main(){ gl_FragColor = texture2D(uTex, vUV); }\n";

            if (pCreateShader && pShaderSource && pCompileShader && pCreateProgram &&
                pAttachShader && pLinkProgram && c.pUseProgram && c.pGenBuffers &&
                c.pBufferData && c.pDrawArrays) {
                GLuint vsh = pCreateShader(0x8B31 /*VERTEX_SHADER*/);
                pShaderSource(vsh, 1, &vs, nullptr);
                pCompileShader(vsh);
                GLuint fsh = pCreateShader(0x8B30 /*FRAGMENT_SHADER*/);
                pShaderSource(fsh, 1, &fs, nullptr);
                pCompileShader(fsh);
                c.prog = pCreateProgram();
                pAttachShader(c.prog, vsh);
                pAttachShader(c.prog, fsh);
                if (pBindAttrib) { pBindAttrib(c.prog, 0, "aPos"); pBindAttrib(c.prog, 1, "aUV"); }
                pLinkProgram(c.prog);
                c.aPos = pGetAttrib ? pGetAttrib(c.prog, "aPos") : 0;
                c.aUV = pGetAttrib ? pGetAttrib(c.prog, "aUV") : 1;
                c.uTex = pGetUniform ? pGetUniform(c.prog, "uTex") : 0;

                c.pGenBuffers(1, &c.vbo);
                c.pBindBuffer(0x8892 /*ARRAY_BUFFER*/, c.vbo);
                // 全屏四边形：位置 + UV（UV 上下翻转，GL 纹理原点在左下）
                // 注意 UV 方向：GL 纹理原点在左下，屏幕坐标向上，故 V 反向
                static const float vertsGL[] = {
                    -1.0f, -1.0f, 0.0f, 1.0f,
                     1.0f, -1.0f, 1.0f, 1.0f,
                    -1.0f,  1.0f, 0.0f, 0.0f,
                     1.0f,  1.0f, 1.0f, 0.0f,
                };
                // Vulkan (MoltenVK) 的 FBO 纹理 Y 方向与 GL/Metal 相反，UV 不再翻转
                static const float vertsVK[] = {
                    -1.0f, -1.0f, 0.0f, 0.0f,
                     1.0f, -1.0f, 1.0f, 0.0f,
                    -1.0f,  1.0f, 0.0f, 1.0f,
                     1.0f,  1.0f, 1.0f, 1.0f,
                };
                const bool isVk = (usedBackend == "vulkan");
                const float* vv = isVk ? vertsVK : vertsGL;
                fprintf(stderr, "CocoaGL: compositor UV mode = %s\n", isVk ? "vulkan(no-flip)" : "gl(flip)");
                c.pBufferData(0x8892, (long)(isVk ? sizeof(vertsVK) : sizeof(vertsGL)), vv, 0x88E4 /*STATIC_DRAW*/);
                c.ready = true;
                fprintf(stderr, "CocoaGL: compositor program ready (prog=%u)\n", c.prog);
            } else {
                fprintf(stderr, "CocoaGL: compositor GL functions missing\n");
            }
        }

        int gameFbo = mcpe_last_offscreen_fbo();
        int vw = mcpe_last_offscreen_viewport(2);
        int vh = mcpe_last_offscreen_viewport(3);
        {
            static int ovr = -2;
            FILE *of = fopen("/tmp/mc_use_fbo", "r");
            if (of) { int v = 0; if (fscanf(of, "%d", &v) == 1 && v != ovr) { ovr = v; fprintf(stderr, "CocoaGL: use_fbo override = %d\n", v); } fclose(of); }
            if (ovr > 0) gameFbo = ovr;
        }
        static unsigned long long composed2 = 0;

        int w = 0, h = 0;
        getWindowSize(w, h);

        static int noComp = -1;
        if (noComp < 0) { const char* cenv = getenv("MCPE_COMPOSE"); if (cenv) noComp = (strcmp(cenv, "0") == 0) ? 1 : 0; else noComp = (usedBackend == "metal") ? 0 : 1; } // metal 后端默认走合成器；vulkan 默认不合成
        if (!noComp && c.ready && gameFbo > 0 && vw > 0 && vh > 0 && w > 0 && h > 0 &&
            c.pGenFramebuffers && c.pGenTextures && c.pBindFramebuffer &&
            c.pFramebufferTexture2D && c.pTexImage2D && c.pBlitFramebuffer) {

            // 自建接收用的 FBO/纹理（尺寸变化时重建）
            if (c.myFbo == 0 || c.myW != w || c.myH != h) {
                if (c.myFbo) { unsigned int f = c.myFbo; /* 简化：不删除，避免函数指针缺失 */ (void)f; }
                c.pGenTextures(1, &c.myTex);
                c.pBindTexture(0x0DE1, c.myTex);
                if (c.pTexParameteri) {
                    c.pTexParameteri(0x0DE1, 0x2801 /*MIN_FILTER*/, 0x2601 /*LINEAR*/);
                    c.pTexParameteri(0x0DE1, 0x2800 /*MAG_FILTER*/, 0x2601);
                    c.pTexParameteri(0x0DE1, 0x2802 /*WRAP_S*/, 0x812F /*CLAMP_TO_EDGE*/);
                    c.pTexParameteri(0x0DE1, 0x2803 /*WRAP_T*/, 0x812F);
                }
                c.pTexImage2D(0x0DE1, 0, 0x1908 /*RGBA*/, w, h, 0, 0x1908, 0x1401, nullptr);
                c.pGenFramebuffers(1, &c.myFbo);
                c.pBindFramebuffer(0x8D40, c.myFbo);
                c.pFramebufferTexture2D(0x8D40, 0x8CE0, 0x0DE1, c.myTex, 0);
                c.myW = w; c.myH = h;
                fprintf(stderr, "CocoaGL: compositor target %dx%d fbo=%u tex=%u\n", w, h, c.myFbo, c.myTex);
            }

            // tex-scan：把每个 FBO 的纹理附到私有 FBO 上读取，找出有内容的纹理
            {
                extern unsigned int mcpe_fbo_texture(int fbo);
                typedef void (*PFN_RP7)(int,int,int,int,unsigned int,unsigned int,void*);
                static PFN_RP7 pRP7 = (PFN_RP7)(void*)eglGetProcAddress("glReadPixels");
                static unsigned long long tn = 0;
                tn++;
                if (pRP7 && c.pFramebufferTexture2D && c.pGenTextures && c.pBindFramebuffer &&
                    c.myFbo != 0 && (tn == 500 || tn == 1100)) {
                    fprintf(stderr, "CocoaGL: tex-scan 开始 (frame %llu)\n", tn);
                    for (int f = 1; f <= 24; f++) {
                        unsigned int t = mcpe_fbo_texture(f);
                        if (!t) continue;
                        c.pBindFramebuffer(0x8D40, c.myFbo);
                        c.pFramebufferTexture2D(0x8D40, 0x8CE0, 0x0DE1, t, 0);
                        unsigned char px7[4] = {0};
                        pRP7(w / 2, h / 2, 1, 1, 0x1908, 0x1401, px7);
                        fprintf(stderr, "CocoaGL: tex-scan fbo=%d tex=%u px=%d,%d,%d,%d\n",
                                f, t, px7[0], px7[1], px7[2], px7[3]);
                    }
                    c.pBindFramebuffer(0x8D40, 0);
                    fprintf(stderr, "CocoaGL: tex-scan 结束\n");
                }
            }

            // fbo-scan：扫描所有 FBO，找出真正有画面的那个
            {
                typedef void (*PFN_RP5)(int,int,int,int,unsigned int,unsigned int,void*);
                static PFN_RP5 pRP5 = (PFN_RP5)(void*)eglGetProcAddress("glReadPixels");
                static unsigned long long sn = 0;
                sn++;
                if (pRP5 && c.pBindFramebuffer && (sn == 600 || sn == 1200 || sn == 6000 || sn == 12000)) {
                    fprintf(stderr, "CocoaGL: fbo-scan 开始 (frame %llu)\n", sn);
                    int maxf = (sn >= 6000) ? 1200 : 16;
                    for (int f = 0; f <= maxf; f++) {
                        unsigned char px5[4] = {0};
                        c.pBindFramebuffer(0x8CA8, (unsigned int)f);
                        pRP5(vw / 2, vh / 2, 1, 1, 0x1908, 0x1401, px5);
                        if (px5[0] || px5[1] || px5[2]) {
                            fprintf(stderr, "CocoaGL: fbo-scan fbo=%d 有内容 px=%d,%d,%d,%d\n",
                                    f, px5[0], px5[1], px5[2], px5[3]);
                        }
                    }
                    fprintf(stderr, "CocoaGL: fbo-scan 结束\n");
                    c.pBindFramebuffer(0x8D40, 0);
                }
            }

            // fbo-content-probe：读游戏 FBO 中心像素，判断内容是否随帧变化
            {
                typedef void (*PFN_RP4)(int,int,int,int,unsigned int,unsigned int,void*);
                static PFN_RP4 pRP4 = (PFN_RP4)(void*)eglGetProcAddress("glReadPixels");
                if (pRP4 && c.pBindFramebuffer && gameFbo > 0 && vw > 0 && vh > 0) {
                    static unsigned long long pn4 = 0;
                    pn4++;
                    if (pn4 == 1 || pn4 % 60 == 0) {
                        unsigned char px4[16] = {0};
                        c.pBindFramebuffer(0x8CA8, (unsigned int)gameFbo);
                        pRP4(vw / 2, vh / 2, 2, 2, 0x1908, 0x1401, px4);
                        unsigned sum = 0;
                        for (int k = 0; k < 16; k++) sum += px4[k];
                        fprintf(stderr, "CocoaGL: fbo-content-probe fbo=%d sum=%u px=%d,%d,%d,%d\n",
                                gameFbo, sum, px4[0], px4[1], px4[2], px4[3]);
                    }
                }
            }

            // attach-probe：确认该 FBO 的颜色附件到底是纹理还是 renderbuffer
            {
                typedef void (*PFN_GI3)(unsigned int, int*);
                typedef void (*PFN_FBQ)(unsigned int, unsigned int, unsigned int, int*);
                static PFN_GI3 pGI3 = (PFN_GI3)(void*)eglGetProcAddress("glGetIntegerv");
                static PFN_FBQ pFBQ = (PFN_FBQ)(void*)eglGetProcAddress("glGetFramebufferAttachmentParameteriv");
                static unsigned long long pn = 0;
                pn++;
                if (pGI3 && pFBQ && c.pBindFramebuffer && (pn == 600 || pn == 1800 || pn == 3000)) {
                    c.pBindFramebuffer(0x8CA8, (unsigned int)gameFbo);
                    int type = -1, name = -1;
                    pFBQ(0x8CA8, 0x8CE0, 0x8CD0 /*OBJECT_TYPE*/, &type);
                    pFBQ(0x8CA8, 0x8CE0, 0x8CD1 /*OBJECT_NAME*/, &name);
                    fprintf(stderr, "CocoaGL: attach-probe fbo=%d type=%d name=%d (1=texture,2=renderbuffer)\n",
                            gameFbo, type, name);
                    c.pBindFramebuffer(0x8D40, 0);
                }
            }

            if (gameFbo > 0 && vw > 0 && vh > 0 && access("/tmp/mc_dumptex", F_OK) == 0) {
                remove("/tmp/mc_dumptex");
                typedef void (*PFN_RPX)(int,int,int,int,unsigned int,unsigned int,void*);
                static PFN_RPX pRPX = (PFN_RPX)(void*)eglGetProcAddress("glReadPixels");
                if (pRPX) {
                    unsigned char *buf = (unsigned char*)malloc((size_t)vw * vh * 4);
                    c.pBindFramebuffer(0x8CA8, (unsigned int)gameFbo);
                    pRPX(0, 0, vw, vh, 0x1908, 0x1401, buf);
                    FILE *ff = fopen("/tmp/fbo_dump.raw", "wb");
                    if (ff) { fwrite(buf, 1, (size_t)vw * vh * 4, ff); fclose(ff); }
                    FILE *fd = fopen("/tmp/fbo_dump.txt", "w");
                    if (fd) { fprintf(fd, "%d %d %d\n", vw, vh, gameFbo); fclose(fd); }
                    free(buf);
                    fprintf(stderr, "CocoaGL: dumped fbo %d (%dx%d) to /tmp/fbo_dump.raw\n", gameFbo, vw, vh);
                }
            }
            // 1) 从 FBO→纹理映射表取该 FBO 的颜色纹理；取不到时沿用上一次有效纹理，
            //    否则会画成黑屏（用户看到的一闪一闪的黑屏）
            unsigned int texObj = mcpe_fbo_texture(gameFbo);
            {
                static unsigned long long txn = 0;
                if (++txn % 120 == 0)
                    fprintf(stderr, "CocoaGL: fbotext fbo=%d lookup=%u last=%u\n", gameFbo, texObj, g_compositorLastTex);
            }
            if (texObj != 0) g_compositorLastTex = texObj;
            else texObj = g_compositorLastTex;
            if (texObj == 0) {
                static int warn = 0;
                if (warn < 3) { warn++; fprintf(stderr, "CocoaGL: 无可用纹理，跳过本帧\n"); }
            }

            // 2) 有纹理才画全屏四边形（没有就保留上一帧，避免黑屏闪烁）
            if (texObj != 0) {
                c.pBindFramebuffer(0x8D40, 0);
                if (c.pViewport) c.pViewport(0, 0, w, h);
                c.pUseProgram(c.prog);
                c.pBindBuffer(0x8892, c.vbo);
                c.pEnableAttrib(0);
                c.pVertexAttrib(0, 2, 0x1406, 0, 16, (const void*)0);
                c.pEnableAttrib(1);
                c.pVertexAttrib(1, 2, 0x1406, 0, 16, (const void*)8);
                if (c.pActiveTexture) c.pActiveTexture(0x84C0);
                c.pBindTexture(0x0DE1, texObj);
                if (c.pUniform1i) c.pUniform1i(c.uTex, 0);
                c.pDrawArrays(0x0005, 0, 4);
                if (composed2 % 120 == 1) {
                    typedef void (*PFN_GTQP)(unsigned int, int, unsigned int, int*);
                    static PFN_GTQP pGTQP = (PFN_GTQP)(void*)eglGetProcAddress("glGetTexLevelParameteriv");
                    if (pGTQP) { int tw=0, th=0; pGTQP(0x0DE1, 0, 0x1001, &tw); pGTQP(0x0DE1, 0, 0x1002, &th);
                        fprintf(stderr, "CocoaGL: texsize tex=%u %dx%d\n", texObj, tw, th); }
                }
            }

            // 不再 glFinish：每帧强制同步会导致主线程卡死（转圈）

            if (texObj != 0) composed2++;
            if (vw == 1024 && vh == 512) {
                static int autoDump = 0;
                if (autoDump == 0) { autoDump = 1; FILE *df = fopen("/tmp/mc_dumpframe", "w"); if (df) fclose(df); fprintf(stderr, "CocoaGL: auto-dump triggered at first 1024x512 composite\n"); }
            }
            if (composed2 == 1 || composed2 % 120 == 0)
                fprintf(stderr, "CocoaGL: composed quad fbo=%d tex=%u (%dx%d -> %dx%d) #%llu\n",
                        gameFbo, texObj, vw, vh, w, h, composed2);
        }
    }

    // 探测：swap 之前读取一次，判断 ANGLE 是否在 swap 后清空后备缓冲
    if (readbackMode && readbackBuf) {
        typedef void (*PFN_RP)(int,int,int,int,unsigned int,unsigned int,void*);
        static PFN_RP rp = nullptr;
        if (!rp) rp = (PFN_RP)(void*)eglGetProcAddress("glReadPixels");
        if (rp) {
            int w = 0, h = 0; getWindowSize(w, h);
            if (w > 0 && h > 0 && (size_t)w * h * 4 <= (size_t)readbackW * readbackH * 4) {
                rp(0, 0, w, h, 0x1908, 0x1401, readbackBuf);
                unsigned char* px = (unsigned char*)readbackBuf;
                size_t n = (size_t)w * h * 4;
                unsigned long long nz = 0;
                for (size_t i = 0; i < n; i += 4096) if (px[i]) nz++;
                static unsigned long long preCnt = 0;
                preCnt++;
                if (preCnt == 1 || preCnt % 60 == 0)
                    fprintf(stderr, "CocoaGL: PRE-swap #%llu sample=%d,%d,%d,%d nonzero=%llu\n",
                            preCnt, px[0], px[1], px[2], px[3], nz);
            }
        }
    }

    // 合成后读取 FB0，确认四边形确实画上去了、且内容在变
    {
        typedef void (*PFN_GI2)(unsigned int, int*);
        typedef void (*PFN_RP8)(int,int,int,int,unsigned int,unsigned int,void*);
        static PFN_GI2 pGetInt2 = (PFN_GI2)(void*)eglGetProcAddress("glGetIntegerv");
        static PFN_RP8 pRP8 = (PFN_RP8)(void*)eglGetProcAddress("glReadPixels");
        static unsigned long long bn = 0;
        bn++;
        if (pRP8 && (bn == 1200 || bn == 3600 || bn == 6000)) {
            // 抓整帧到文件，便于帧间对比
            {
                int ww = 0, hh = 0; getWindowSize(ww, hh);
                size_t need = (size_t)ww * hh * 4;
                unsigned char* full = (unsigned char*)malloc(need);
                if (full) {
                    pRP8(0, 0, ww, hh, 0x1908, 0x1401, full);
                    char path[128];
                    snprintf(path, sizeof(path), "/tmp/mc_frame_%llu.rgba", bn);
                    FILE* f = fopen(path, "wb");
                    if (f) { fwrite(full, 1, need, f); fclose(f); }
                    free(full);
                }
            }
        }
        if (pRP8 && (bn == 300 || bn == 600 || bn == 1200 || bn == 2400)) {
            int fbo = -1;
            if (pGetInt2) pGetInt2(0x8CA6, &fbo);
            unsigned char px8[4] = {0};
            pRP8(100, 100, 1, 1, 0x1908, 0x1401, px8);
            fprintf(stderr, "CocoaGL: after-compose #%llu fbo=%d px=%d,%d,%d,%d\n",
                    bn, fbo, px8[0], px8[1], px8[2], px8[3]);
        }
    }

    EGLBoolean ok = eglSwapBuffers((EGLDisplay)eglDisplay, (EGLSurface)eglSurface);

    if (readbackMode && presentLayer) {
        typedef void (*PFN_READPIXELS)(int, int, int, int, unsigned int, unsigned int, void*);
        typedef void (*PFN_PIXELSTOREI)(unsigned int, int);
        static PFN_READPIXELS p_glReadPixels = nullptr;
        static PFN_PIXELSTOREI p_glPixelStorei = nullptr;
        static bool glResolved = false;
        static void (*p_glGetIntegerv)(unsigned int, int*) = nullptr;
        static unsigned int (*p_glGetError)(void) = nullptr;
        if (!glResolved) {
            glResolved = true;
            p_glReadPixels = (PFN_READPIXELS)(void*)eglGetProcAddress("glReadPixels");
            p_glPixelStorei = (PFN_PIXELSTOREI)(void*)eglGetProcAddress("glPixelStorei");
            p_glGetIntegerv = (void (*)(unsigned int, int*))(void*)eglGetProcAddress("glGetIntegerv");
            p_glGetError = (unsigned int (*)(void))(void*)eglGetProcAddress("glGetError");
        }
        int w = 0, h = 0;
        getWindowSize(w, h);
        if (p_glReadPixels && w > 0 && h > 0) {
            size_t need = (size_t)w * h * 4;
            if (!readbackBuf || readbackW != w || readbackH != h) {
                free(readbackBuf); free(flipBuf);
                readbackBuf = malloc(need); flipBuf = malloc(need);
                readbackW = w; readbackH = h;
            }
            if (readbackBuf && flipBuf) {
                if (p_glPixelStorei) p_glPixelStorei(0x0D05 /*GL_PACK_ALIGNMENT*/, 1);
                p_glReadPixels(0, 0, w, h, 0x1908 /*GL_RGBA*/, 0x1401 /*GL_UNSIGNED_BYTE*/, readbackBuf);
                int fboBinding = -2, viewport[4] = {0,0,0,0};
                if (p_glGetIntegerv) {
                    p_glGetIntegerv(0x8CA6 /*GL_FRAMEBUFFER_BINDING*/, &fboBinding);
                    p_glGetIntegerv(0x0BA2 /*GL_VIEWPORT*/, viewport);
                }
                unsigned int glerr = p_glGetError ? p_glGetError() : 0;

                static unsigned long long rbFrames = 0;
                rbFrames++;
                if (rbFrames == 1 || rbFrames % 60 == 0) {
                    unsigned char* px = (unsigned char*)readbackBuf;
                    size_t n = (size_t)w * h * 4;
                    unsigned long long nonzero = 0;
                    for (size_t i = 0; i < n; i += 4096) if (px[i]) nonzero++;
                    fprintf(stderr, "CocoaGL: readback #%llu %dx%d fbo=%d vp=%d,%d,%d,%d err=0x%x sample=%d,%d,%d,%d nonzero=%llu\n",
                            rbFrames, w, h, fboBinding, viewport[0], viewport[1], viewport[2], viewport[3],
                            glerr, px[0], px[1], px[2], px[3], nonzero);
                }
                // GL 原点在左下，CGImage 期望左上：逐行翻转
                unsigned char* src = (unsigned char*)readbackBuf;
                unsigned char* dst = (unsigned char*)flipBuf;
                size_t stride = (size_t)w * 4;
                for (int y = 0; y < h; y++)
                    memcpy(dst + (size_t)y * stride, src + (size_t)(h - 1 - y) * stride, stride);

                @autoreleasepool {
                    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
                    CGContextRef ctx = CGBitmapContextCreate(flipBuf, w, h, 8, stride, cs,
                        kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
                    if (ctx) {
                        CGImageRef img = CGBitmapContextCreateImage(ctx);
                        if (img) {
                            // CALayer.contents 必须在主线程赋值，否则抛 NSException 直接崩
                            CALayer* target = (CALayer*)presentLayer;
                            CGImageRetain(img);
                            dispatch_async(dispatch_get_main_queue(), ^{
                                @autoreleasepool {
                                    [target setContents:(__bridge id)img];
                                    CGImageRelease(img);
                                }
                            });
                        }
                        CGContextRelease(ctx);
                    }
                    CGColorSpaceRelease(cs);
                }
            }
        }
    }
    static unsigned long long frames = 0;
    static unsigned long long failCount = 0;
    static bool persisted = false;
    frames++;
    if (!ok) failCount++;
    {
        static struct timespec fpsLast = {0,0};
        static unsigned long long fpsCnt = 0;
        fpsCnt++;
        struct timespec fpsNow; clock_gettime(CLOCK_MONOTONIC, &fpsNow);
        if (fpsLast.tv_sec == 0) fpsLast = fpsNow;
        double fpsDt = (fpsNow.tv_sec - fpsLast.tv_sec) + (fpsNow.tv_nsec - fpsLast.tv_nsec) / 1e9;
        if (fpsDt >= 0.5) {
            double fps = fpsCnt / fpsDt;
            fpsCnt = 0; fpsLast = fpsNow;
            if (gFpsOverlayView) {
                void* vp = gFpsOverlayView;
                dispatch_async(dispatch_get_main_queue(), ^{ [(MCEFpsOverlayView*)vp setFps:fps]; });
            }
        }
    }
    if (frames == 120) {
        @autoreleasepool {
            NSView* v = (NSView*)nsView;
            CAMetalLayer* l = (CAMetalLayer*)metalLayer;
            CALayer* cur = v.layer;
            CALayer* present = (CALayer*)presentLayer;
            fprintf(stderr, "CocoaGL: layerself view=%p view.layer=%p metal=%p present=%p super=%p win=%p size=%.0fx%.0f drawable=%.0fx%.0f hidden=%d\n",
                    v, cur, l, present, l ? l.superlayer : nullptr, v.window,
                    (double)v.bounds.size.width, (double)v.bounds.size.height,
                    l ? (double)l.drawableSize.width : 0.0, l ? (double)l.drawableSize.height : 0.0,
                    l ? (int)l.hidden : -1);
        }
    }
    if (frames == 1 || frames % 120 == 0) {
        fprintf(stderr, "CocoaGL: swap #%llu ok=%d fails=%llu drawable=%.0fx%.0f\n", frames, (int)ok, failCount,
                ((CAMetalLayer*)metalLayer).drawableSize.width,
                ((CAMetalLayer*)metalLayer).drawableSize.height);
    }
}

void CocoaGameWindow::setSwapInterval(int interval) {
    swapInterval = interval;
    if (eglDisplay) eglSwapInterval((EGLDisplay)eglDisplay, interval);
}

void CocoaGameWindow::startTextInput() { textInputActive = true; }
void CocoaGameWindow::stopTextInput() { textInputActive = false; }


// ---------- 事件回调 ----------
void CocoaGameWindow::handleClose() { close(); }

void CocoaGameWindow::handleResize(int w, int h) {
    if (w <= 0 || h <= 0) return;
    width = w; height = h;
    // 1) 同步图层 drawable 尺寸（Metal 交换链跟着变）
    handleDrawableSizeChanged();
    // 2) 通知上层使用像素尺寸（游戏据此重建渲染目标）
    int pw = w, ph = h;
    getWindowSize(pw, ph);
    onWindowSizeChanged(pw, ph);
    if (gFpsOverlayView) [(MCEFpsOverlayView*)gFpsOverlayView refreshStyle];
}

void CocoaGameWindow::handleDrawableSizeChanged() {
    @autoreleasepool {
        if (!nsView) return;
        NSView* v = (NSView*)nsView;
        NSRect b = [v bounds];
        CGFloat scale = v.window ? [v.window backingScaleFactor] : 1.0;

        void (^apply)(void) = ^{
            if (readbackMode) {
                CALayer* pl = (CALayer*)presentLayer;
                if (pl) { pl.frame = b; pl.contentsScale = scale; }
            } else {
                CAMetalLayer* layer = (CAMetalLayer*)metalLayer;
                if (layer) {
                    layer.contentsScale = scale;
                    layer.frame = b;
                    layer.drawableSize = CGSizeMake(b.size.width * scale, b.size.height * scale);
                    if (v.window) [v.window setContentMinSize:NSMakeSize(320, 240)];
                }
            }
            width = (int)b.size.width;
            height = (int)b.size.height;
        };
        if ([NSThread isMainThread]) apply();
        else dispatch_async(dispatch_get_main_queue(), apply);
    }
}

void CocoaGameWindow::handleKeyboard(int keyCode, bool isDown, bool isRepeat, bool) {
    KeyCode kc = macKeyToKeyCode((unsigned short)keyCode);
    fprintf(stderr, "KDBG: handleKeyboard keyCode=%d -> kc=%d down=%d\n", keyCode, (int)kc, (int)isDown);
    if (kc == KeyCode::UNKNOWN) return;
    // 与上游 GLFW 一致：文本类按键也要走 onKeyboardText（TextInputHandler 的 \x08 退格分支）
    if (isDown) {
        if (kc == KeyCode::BACKSPACE) onKeyboardText(std::string("\x08", 1));
        else if (kc == KeyCode::DELETE) onKeyboardText(std::string("\x7f", 1));
        else if (kc == KeyCode::ENTER) onKeyboardText(std::string("\n", 1));
    }
    NSEventModifierFlags flags = [NSEvent modifierFlags];
    int mods = modsFromFlags(flags);
    KeyAction action = isDown ? (isRepeat ? KeyAction::REPEAT : KeyAction::PRESS) : KeyAction::RELEASE;
    onKeyboard(kc, action, mods);
}

void CocoaGameWindow::handleFlagsChanged(int keyCode, bool) {
    KeyCode kc = macKeyToKeyCode((unsigned short)keyCode);
    if (kc == KeyCode::UNKNOWN) return;
    NSEventModifierFlags flags = [NSEvent modifierFlags];
    bool down = false;
    switch (kc) {
        case KeyCode::LEFT_SHIFT:
        case KeyCode::RIGHT_SHIFT:  down = (flags & NSEventModifierFlagShift) != 0; break;
        case KeyCode::LEFT_CTRL:
        case KeyCode::RIGHT_CTRL:   down = (flags & NSEventModifierFlagControl) != 0; break;
        case KeyCode::LEFT_ALT:
        case KeyCode::RIGHT_ALT:    down = (flags & NSEventModifierFlagOption) != 0; break;
        case KeyCode::LEFT_SUPER:
        case KeyCode::RIGHT_SUPER:  down = (flags & NSEventModifierFlagCommand) != 0; break;
        case KeyCode::CAPS_LOCK:    down = (flags & NSEventModifierFlagCapsLock) != 0; break;
        default: return;
    }
    onKeyboard(kc, down ? KeyAction::PRESS : KeyAction::RELEASE, modsFromFlags(flags));
}

void CocoaGameWindow::handleText(std::string const& text) {
    if (text.empty()) return;
    onKeyboardText(text);
}

void CocoaGameWindow::handleMouseButton(double x, double y, int button, bool pressed) {
    onMouseButton(x, y, button, pressed ? MouseButtonAction::PRESS : MouseButtonAction::RELEASE);
}

void CocoaGameWindow::handleMouseMove(double x, double y, bool relative) {
    if (relative) onMouseRelativePosition(x, y);
    else onMousePosition(x, y);
}

void CocoaGameWindow::handleMouseScroll(double x, double y, double dx, double dy) {
    onMouseScroll(x, y, dx, dy);
}

void CocoaGameWindow::handleDrop(std::string const& path) { onDrop(path); }
void CocoaGameWindow::handlePaste(std::string const& text) { onPaste(text); }
