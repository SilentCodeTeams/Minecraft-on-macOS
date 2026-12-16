#import <Cocoa/Cocoa.h>
#import <WebKit/WebKit.h>

// mcpelauncher-webview (macOS) - WKWebView based XAL webview helper
// usage: mcpelauncher-webview <starturl> <endurlprefix>
// prints the final URL starting with <endurlprefix> to stdout and exits 0.

@interface MCEWebViewDelegate : NSObject <WKNavigationDelegate, WKUIDelegate>
@property (copy) NSString *endPrefix;
@end

static void wvlog(NSString *msg) {
    FILE *f = fopen("/tmp/mc_webview.log", "a");
    if (f) { fprintf(f, "%s\n", msg.UTF8String ?: ""); fclose(f); }
}

@implementation MCEWebViewDelegate
- (void)webView:(WKWebView *)webView decidePolicyForNavigationAction:(WKNavigationAction *)navigationAction decisionHandler:(void (^)(WKNavigationActionPolicy))decisionHandler {
    NSURL *url = navigationAction.request.URL;
    NSString *s = url.absoluteString ?: @"";
    wvlog([NSString stringWithFormat:@"nav: %@", s]);
    if (self.endPrefix.length > 0 && [s.lowercaseString hasPrefix:self.endPrefix.lowercaseString]) {
        fprintf(stdout, "%s\n", s.UTF8String);
        fflush(stdout);
        decisionHandler(WKNavigationActionPolicyCancel);
        exit(0);
    }
    decisionHandler(WKNavigationActionPolicyAllow);
}
- (WKWebView *)webView:(WKWebView *)webView createWebViewWithConfiguration:(WKWebViewConfiguration *)configuration forNavigationAction:(WKNavigationAction *)navigationAction windowFeatures:(WKWindowFeatures *)windowFeatures {
    if (navigationAction.targetFrame == nil) {
        [webView loadRequest:navigationAction.request];
    }
    return nil;
}
- (void)webView:(WKWebView *)webView didFinishNavigation:(WKNavigation *)navigation {
    wvlog([NSString stringWithFormat:@"didFinish: %@", webView.URL.absoluteString ?: @""]);
}
- (void)webView:(WKWebView *)webView didFailNavigation:(WKNavigation *)navigation withError:(NSError *)error {
    wvlog([NSString stringWithFormat:@"didFail: %@ %@", error.localizedDescription ?: @"", webView.URL.absoluteString ?: @""]);
}
- (void)webView:(WKWebView *)webView didFailProvisionalNavigation:(WKNavigation *)navigation withError:(NSError *)error {
    wvlog([NSString stringWithFormat:@"didFailProvisional: %@ %@", error.localizedDescription ?: @"", error.userInfo[NSURLErrorFailingURLStringErrorKey] ?: @""]);
}
@end

@interface MCEWindowDelegate : NSObject <NSWindowDelegate>
@end
@implementation MCEWindowDelegate
- (void)windowWillClose:(NSNotification *)notification { exit(3); }
@end

int main(int argc, const char * argv[]) {
    @autoreleasepool {
        if (argc < 3) {
            fprintf(stderr, "usage: %s <starturl> <endurlprefix>\n", argv[0]);
            return 2;
        }
        NSString *start = [NSString stringWithUTF8String:argv[1]];
        NSString *endPrefix = [NSString stringWithUTF8String:argv[2]];
        wvlog([NSString stringWithFormat:@"start: %@ endPrefix: %@", start, endPrefix]);
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];

        NSRect frame = NSMakeRect(0, 0, 1000, 760);
        NSWindow *window = [[NSWindow alloc] initWithContentRect:frame
            styleMask:(NSWindowStyleMaskTitled|NSWindowStyleMaskClosable|NSWindowStyleMaskMiniaturizable|NSWindowStyleMaskResizable)
            backing:NSBackingStoreBuffered defer:NO];
        [window setTitle:@"Minecraft — Microsoft 登录"];
        [window setReleasedWhenClosed:NO];

        WKWebViewConfiguration *conf = [[WKWebViewConfiguration alloc] init];
        WKWebView *web = [[WKWebView alloc] initWithFrame:NSMakeRect(0, 0, 1000, 760) configuration:conf];
        web.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;

        MCEWebViewDelegate *wd = [[MCEWebViewDelegate alloc] init];
        wd.endPrefix = endPrefix;
        web.navigationDelegate = wd;
        web.UIDelegate = wd;
        MCEWindowDelegate *wind = [[MCEWindowDelegate alloc] init];
        window.delegate = wind;

        [window setContentView:web];
        [window center];
        [window makeKeyAndOrderFront:nil];
        [NSApp activateIgnoringOtherApps:YES];

        if (start.length > 0) {
            [web loadRequest:[NSURLRequest requestWithURL:[NSURL URLWithString:start]]];
        }
        [NSApp run];
    }
    return 0;
}
