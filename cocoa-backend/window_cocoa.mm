// macOS 原生窗口后端：NSWindow + NSView + CAMetalLayer
// 为什么需要它：ANGLE 在 macOS 上的 EGLNativeWindowType 必须是 CAMetalLayer*
// （Metal / MoltenVK surface 都只接受 NSView / CAMetalLayer），传 X11 Window 会崩溃。

#import <Cocoa/Cocoa.h>
#import <IOSurface/IOSurface.h>
#import <CoreFoundation/CoreFoundation.h>
#include <dispatch/dispatch.h>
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
    return p;
}

- (void)mouseDown:(NSEvent*)e        { if (owner) { NSPoint p=[self localPoint:e]; owner->handleMouseButton(p.x,p.y,0,true);} }
- (void)mouseUp:(NSEvent*)e          { if (owner) { NSPoint p=[self localPoint:e]; owner->handleMouseButton(p.x,p.y,0,false);} }
- (void)rightMouseDown:(NSEvent*)e   { if (owner) { NSPoint p=[self localPoint:e]; owner->handleMouseButton(p.x,p.y,1,true);} }
- (void)rightMouseUp:(NSEvent*)e     { if (owner) { NSPoint p=[self localPoint:e]; owner->handleMouseButton(p.x,p.y,1,false);} }
- (void)otherMouseDown:(NSEvent*)e   { if (owner) { NSPoint p=[self localPoint:e]; owner->handleMouseButton(p.x,p.y,(int)[e buttonNumber],true);} }
- (void)otherMouseUp:(NSEvent*)e     { if (owner) { NSPoint p=[self localPoint:e]; owner->handleMouseButton(p.x,p.y,(int)[e buttonNumber],false);} }

- (void)mouseMoved:(NSEvent*)e {
    if (!owner) return;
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

// ============================ NSWindow 委托 ============================
@interface MCPEWindowDelegate : NSObject <NSWindowDelegate> {
    CocoaGameWindow* owner;
}
- (instancetype)initWithOwner:(CocoaGameWindow*)o;
@end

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
    std::string dir = std::string(home ? home : ".") + "/Library/Application Support/mcpelauncher";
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
    if (s == "metal" || s == "egl") return s;
    return "";
}

static void saveBackend(const std::string& backend) {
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
        [NSApplication sharedApplication];
        // 非 bundle 可执行文件默认是 prohibited 策略，窗口不会前置、也没有 Dock 图标
        [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
        [NSApp finishLaunching];

        // 菜单栏（让 About 面板可显示版权信息）
        if ([NSApp mainMenu] == nil) {
            NSMenu* menubar = [[NSMenu alloc] init];
            NSMenuItem* appItem = [[NSMenuItem alloc] init];
            [menubar addItem:appItem];
            [NSApp setMainMenu:menubar];
            NSMenu* appMenu = [[NSMenu alloc] init];
            NSString* appName = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleDisplayName"];
            if (!appName) appName = @"Minecraft Bedrock";
            [appMenu addItemWithTitle:[@"关于 " stringByAppendingString:appName]
                               action:@selector(orderFrontStandardAboutPanel:)
                        keyEquivalent:@""];
            [appMenu addItem:[NSMenuItem separatorItem]];
            [appMenu addItemWithTitle:[@"退出 " stringByAppendingString:appName]
                               action:@selector(terminate:)
                        keyEquivalent:@"q"];
            [appItem setSubmenu:appMenu];
        }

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
        layer.framebufferOnly = NO;   // Metal 后端做最终呈现/blit 时需要可写
        layer.backgroundColor = CGColorGetConstantColor(kCGColorBlack);
        NSRect bounds = [view bounds];
        layer.frame = bounds;
        CGFloat scale = [win backingScaleFactor];
        layer.contentsScale = scale;
        layer.drawableSize = CGSizeMake(bounds.size.width * scale, bounds.size.height * scale);
        [view setLayer:layer];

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
            if (d == EGL_NO_DISPLAY) continue;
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

    eglDisplay = dpy;
    eglSurface = surf;
    eglContext = ctx;
    eglConfig  = cfg;

    usedBackend = (strcmp(usedPath, "eglGetDisplay") == 0) ? "egl" : "metal";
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
    std::lock_guard<std::recursive_mutex> lock(eglMutex);

    uint64_t tid = 0;
    pthread_threadid_np(nullptr, &tid);

    if (!c) {
        eglMakeCurrent((EGLDisplay)eglDisplay, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT);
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
    }
    shown = true;
    onWindowSizeChanged(width, height);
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
    w = width;
    h = height;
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
    if (!persisted && frames >= 120 && !usedBackend.empty()) {
        persisted = true;
        saveBackend(usedBackend);
        fprintf(stderr, "CocoaGL: backend '%s' confirmed working, saved\n", usedBackend.c_str());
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
    width = w; height = h;
    onWindowSizeChanged(w, h);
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
    if (kc == KeyCode::UNKNOWN) return;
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
