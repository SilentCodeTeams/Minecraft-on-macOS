// macOS 原生窗口后端：NSWindow + NSView + CAMetalLayer
// 为什么需要它：ANGLE 在 macOS 上的 EGLNativeWindowType 必须是 CAMetalLayer*
// （Metal / MoltenVK surface 都只接受 NSView / CAMetalLayer），传 X11 Window 会崩溃。

#import <Cocoa/Cocoa.h>
#import <IOSurface/IOSurface.h>
#import <CoreFoundation/CoreFoundation.h>
#include <dispatch/dispatch.h>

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


// ---- 自定义 About 窗口 + 菜单处理 ----
static NSAttributedString* mceLinkTitle(NSString* str) {
    NSMutableAttributedString* a = [[NSMutableAttributedString alloc] initWithString:str];
    [a addAttribute:NSForegroundColorAttributeName value:[NSColor linkColor] range:NSMakeRange(0, a.length)];
    return a;
}

@interface MCEAppMenuHandler : NSObject
- (void)showAbout:(id)sender;
- (void)showPrivacy:(id)sender;
- (void)openGitHub:(id)sender;
@end

static const char* kMCEPrivacyTextCN = R"MCEPRIVACY(
Minecraft on macOS 隐私政策

更新日期：2026 年 12 月 16 日

SilentStudio（下称“我们”）是「Minecraft on macOS」（下称“本应用”）的开发者。我们重视您的个人信息保护。依据《中华人民共和国个人信息保护法》《中华人民共和国网络安全法》《中华人民共和国数据安全法》等法律法规，我们制定本政策，说明您在使用本应用时我们如何对待您的个人信息。

一、适用范围
本政策适用于本应用（Minecraft on macOS）的 macOS 版本。本应用是开源的第三方兼容层，与 Mojang Synergies AB 及 Microsoft 无关联。Minecraft 是 Mojang Synergies AB 的商标。

二、我们收集哪些信息
本应用本身不收集、不存储、不上传您的个人信息。
1. 本应用无需注册账号即可单机使用；
2. 本应用不接入广告、统计或崩溃上报类 SDK，不会获取设备标识符、位置、通讯录、相机或麦克风等信息；
3. 为运行游戏，本应用会在您的设备本地保存游戏设置、存档和日志（位于 ~/Library/Application Support/mcpelauncher/）。这些数据仅保存在您的设备上，我们无法访问。

三、使用统计
为统计本项目的使用情况，本应用会在您使用期间向我们的服务器发送以下不含个人身份信息的数据：随机生成的匿名安装标识符（与您的微软账号无关）、在线状态、累计使用时长及应用版本号。
我们仅将这些数据用于统计用户总量、当前在线人数和累计使用时长等，并可能在我们的网站上对外展示。我们不会读取或上传您的微软账号、游戏存档等任何游戏信息，也不会用上述数据识别您的身份。

四、微软账号登录
您可以选择登录 Microsoft 账号以使用 Xbox Live、商城或联机等功能。该登录由 Microsoft 提供并受 Microsoft 隐私声明约束。我们不会接触您的密码；登录产生的凭据由 Microsoft 的组件保存在本机。

五、对外提供
除您使用的 Microsoft / Mojang 官方服务外，我们不会向任何第三方提供您的个人信息。使用统计的汇总结果（如总用户数、当前在线人数）可能对外公布。

六、您的权利
依据《中华人民共和国个人信息保护法》，您对个人信息享有查阅、复制、更正、补充、删除等权利。由于我们本身不收集您的个人信息，您可以删除本地数据（~/Library/Application Support/mcpelauncher/）以行使删除权；您也可以联系我们，要求停止或删除与使用统计相关的匿名标识符及数据。

七、未成年人保护
如您是未满十四周岁的未成年人，请在监护人陪同下阅读本政策并使用本应用。

八、政策更新与联系方式
本政策如有更新，将在项目仓库（github.com/SilentCodeTeams/Minecraft-on-macOS）公布。如对本政策有任何疑问，请通过 GitHub Issues 与我们联系。
)MCEPRIVACY";

static const char* kMCEPrivacyTextIntl = R"MCEPRIVACY(
Minecraft on macOS Privacy Policy

Last updated: December 16, 2026

SilentStudio ("we") develops Minecraft on macOS ("the App"). The App is an open-source compatibility layer, not affiliated with Mojang Synergies AB or Microsoft. Minecraft is a trademark of Mojang Synergies AB.

1. Scope
This policy applies to the macOS version of the App for users outside mainland China.

2. What we collect
The App itself does not collect, store, or upload personal information.
1. The App can be used for single-player games without creating an account.
2. The App includes no advertising, analytics, or crash-reporting SDKs and does not access your device identifiers, location, contacts, camera, or microphone.
3. To run the game, the App stores settings, saves, and logs locally in ~/Library/Application Support/mcpelauncher/. These files stay on your device.

3. Usage statistics
To measure usage of the project, the App sends the following non-identifying data to our server while you use it: a randomly generated anonymous installation ID (not linked to your Microsoft account), online presence, cumulative usage time, and the App version.
We use this data only to count total users, players currently online, and total play time, and may display those aggregate figures on our website. We do not read or upload your Microsoft account, game saves, or any other game data, and we do not use this data to identify you.

4. Microsoft account sign-in
You may sign in with a Microsoft account to use Xbox Live, the Marketplace, or multiplayer features. That sign-in is provided by Microsoft and governed by Microsoft's privacy statement. We never see your password; sign-in credentials are stored locally by Microsoft's components.

5. Sharing
We do not provide personal information to third parties except through the Microsoft / Mojang services you use. Aggregate usage figures (e.g. total users, players online) may be published.

6. Your rights
You may request access to, correction of, or deletion of your personal information. Because we do not collect personal information, you can exercise deletion by removing local data (~/Library/Application Support/mcpelauncher/). You may also contact us to stop or delete the anonymous identifier and related usage data.

7. Minors
If you are a minor, please read this policy with your guardian.

8. Changes and contact
Updates to this policy will be posted in the project repository (github.com/SilentCodeTeams/Minecraft-on-macOS). Questions: GitHub Issues.
)MCEPRIVACY";

@implementation MCEAppMenuHandler
- (void)showAbout:(id)sender {
    NSBundle* b = [NSBundle mainBundle];
    NSString* name = [b objectForInfoDictionaryKey:@"CFBundleDisplayName"];
    if (!name) name = @"Minecraft Bedrock";
    NSString* ver = [b objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
    if (!ver) ver = @"";

    NSWindow* w = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 460, 390)
                                              styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable)
                                                backing:NSBackingStoreBuffered
                                                  defer:NO];
    [w setTitle:[NSString stringWithFormat:@"关于 %@", name]];
    [w setReleasedWhenClosed:NO];
    [w center];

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

    NSTextField* by = [NSTextField labelWithString:@"SilentStudio · SilentGameDev"];
    [by setFont:[NSFont systemFontOfSize:13 weight:NSFontWeightMedium]];
    [st addArrangedSubview:by];

    NSTextField* vline = [NSTextField labelWithString:[NSString stringWithFormat:@"版本 %@ · macOS · Apple Silicon", ver]];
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

    NSButton* link = [NSButton buttonWithTitle:@"项目仓库" target:self action:@selector(openGitHub:)];
    [link setBordered:NO];
    [link setAttributedTitle:mceLinkTitle(@"项目仓库")];
    [linkRow addArrangedSubview:link];

    NSButton* eula = [NSButton buttonWithTitle:@"Minecraft 官方 EULA" target:self action:@selector(openEULA:)];
    [eula setBordered:NO];
    [eula setAttributedTitle:mceLinkTitle(@"Minecraft 官方 EULA")];
    [linkRow addArrangedSubview:eula];

    NSButton* privacy = [NSButton buttonWithTitle:@"隐私政策" target:self action:@selector(showPrivacy:)];
    [privacy setBordered:NO];
    [privacy setAttributedTitle:mceLinkTitle(@"隐私政策")];
    [linkRow addArrangedSubview:privacy];
    [st addArrangedSubview:linkRow];

    NSTextField* disc = [NSTextField wrappingLabelWithString:@"本产品与 Mojang Synergies AB 及 Microsoft 无关。\nMinecraft 是 Mojang Synergies AB 的商标。"];
    [disc setFont:[NSFont systemFontOfSize:11]];
    [disc setTextColor:[NSColor secondaryLabelColor]];
    [disc setAlignment:NSTextAlignmentCenter];
    [disc.widthAnchor constraintEqualToConstant:410].active = YES;
    [st addArrangedSubview:disc];

    [cv addSubview:st];

    // 按内容实际高度自适应窗口，避免底部大片留白
    [st layoutSubtreeIfNeeded];
    NSSize fit = [st fittingSize];
    [w setContentSize:NSMakeSize(460, fit.height + 24)];
    [st setFrame:NSMakeRect((460 - fit.width) / 2.0, 12, fit.width, fit.height)];

    [w makeKeyAndOrderFront:nil];
}
- (void)openGitHub:(id)sender {
    [[NSWorkspace sharedWorkspace] openURL:[NSURL URLWithString:@"https://github.com/SilentCodeTeams/Minecraft-on-macOS"]];
}
- (void)openEULA:(id)sender {
    [[NSWorkspace sharedWorkspace] openURL:[NSURL URLWithString:@"https://www.minecraft.net/eula"]];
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

- (void)showPrivacy:(id)sender {
    const char* force = getenv("MCPE_PRIVACY_REGION");
    if (force) {
        g_mcePrivacyRegion = strcmp(force, "intl") == 0 ? 2 : 1;
    }
    if (g_mcePrivacyRegion != 0) {
        [self presentPrivacyWindow:(g_mcePrivacyRegion == 1)];
        return;
    }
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
        dispatch_async(dispatch_get_main_queue(), ^{
            [self presentPrivacyWindow:(region == 1)];
        });
    }];
    [task resume];
}
@end

static MCEAppMenuHandler* g_mceMenuHandler = nil;

static void mceInstallMainMenu(void) {
    NSMenu* menubar = [[NSMenu alloc] init];
    NSBundle* b = [NSBundle mainBundle];
    NSString* appName = [b objectForInfoDictionaryKey:@"CFBundleDisplayName"];
    if (!appName) appName = @"Minecraft Bedrock";

    g_mceMenuHandler = [[MCEAppMenuHandler alloc] init];

    NSMenuItem* appItem = [[NSMenuItem alloc] init];
    [menubar addItem:appItem];
    NSMenu* appMenu = [[NSMenu alloc] initWithTitle:appName];
    [appMenu addItemWithTitle:[@"关于 " stringByAppendingString:appName]
                       action:@selector(showAbout:)
                keyEquivalent:@""].target = g_mceMenuHandler;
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
        @try { [layer setValue:@3 forKey:@"maximumDrawableCount"]; } @catch (NSException* e) { }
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
                static const float verts[] = {
                    -1.0f, -1.0f, 0.0f, 1.0f,
                     1.0f, -1.0f, 1.0f, 1.0f,
                    -1.0f,  1.0f, 0.0f, 0.0f,
                     1.0f,  1.0f, 1.0f, 0.0f,
                };
                c.pBufferData(0x8892, (long)sizeof(verts), verts, 0x88E4 /*STATIC_DRAW*/);
                c.ready = true;
                fprintf(stderr, "CocoaGL: compositor program ready (prog=%u)\n", c.prog);
            } else {
                fprintf(stderr, "CocoaGL: compositor GL functions missing\n");
            }
        }

        int gameFbo = mcpe_last_offscreen_fbo();
        int vw = mcpe_last_offscreen_viewport(2);
        int vh = mcpe_last_offscreen_viewport(3);
        static unsigned long long composed2 = 0;

        int w = 0, h = 0;
        getWindowSize(w, h);

        static int noComp = -1;
        if (noComp < 0) noComp = getenv("MCPE_NO_COMPOSE") ? 1 : 0;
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
                if (pRP5 && c.pBindFramebuffer && (sn == 600 || sn == 1200)) {
                    fprintf(stderr, "CocoaGL: fbo-scan 开始 (frame %llu)\n", sn);
                    for (int f = 0; f <= 16; f++) {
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

            // 1) 从 FBO→纹理映射表取该 FBO 的颜色纹理；取不到时沿用上一次有效纹理，
            //    否则会画成黑屏（用户看到的一闪一闪的黑屏）
            unsigned int texObj = mcpe_fbo_texture(gameFbo);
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
            }

            // 不再 glFinish：每帧强制同步会导致主线程卡死（转圈）

            if (texObj != 0) composed2++;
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
    if (w <= 0 || h <= 0) return;
    width = w; height = h;
    // 1) 同步图层 drawable 尺寸（Metal 交换链跟着变）
    handleDrawableSizeChanged();
    // 2) 通知上层使用像素尺寸（游戏据此重建渲染目标）
    int pw = w, ph = h;
    getWindowSize(pw, ph);
    onWindowSizeChanged(pw, ph);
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
