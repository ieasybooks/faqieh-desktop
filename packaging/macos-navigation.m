#import <AppKit/AppKit.h>
#import <WebKit/WebKit.h>
#include <stdio.h>
#include <stdlib.h>

// Werb adds its window and navigation callbacks to a subclass of this delegate.
@interface FaqiehNavigationDelegate : NSObject <WKNavigationDelegate>
- (void)maximizeWindow:(NSWindow *)window;
@end

@implementation FaqiehNavigationDelegate
- (void)maximizeWindow:(NSWindow *)window {
    if (!window) return;
    NSScreen *screen = window.screen ?: NSScreen.mainScreen ?: NSScreen.screens.firstObject;
    if (!screen) return;
    NSRect frame = screen.visibleFrame;
    if (frame.size.width > 0 && frame.size.height > 0) {
        [window setFrame:frame display:NO];
    }
}

- (void)webView:(WKWebView *)webView decidePolicyForNavigationResponse:(WKNavigationResponse *)navigation
    decisionHandler:(void (^)(WKNavigationResponsePolicy))decide {
    NSURLResponse *response = navigation.response;
    // A superseded sign-in leaves the current form in place. Older WebKit
    // versions can commit an empty document instead (WebKit bug 296574).
    if (navigation.isForMainFrame && [response isKindOfClass:NSHTTPURLResponse.class]) {
        NSInteger status = ((NSHTTPURLResponse *)response).statusCode;
        if (status == 204 || status == 205) {
            if (getenv("WERB_DEBUG")) fprintf(stderr, "[shell] cancelling empty HTTP %ld navigation\n", (long)status);
            decide(WKNavigationResponsePolicyCancel);
            return;
        }
    }

    // Implementing this callback takes over WebKit's normal MIME and file checks.
    BOOL display = navigation.canShowMIMEType;
    if (display && response.URL.isFileURL) {
        BOOL directory = NO;
        display = [[NSFileManager defaultManager] fileExistsAtPath:response.URL.path isDirectory:&directory] && !directory;
    }
    decide(display ? WKNavigationResponsePolicyAllow : WKNavigationResponsePolicyCancel);
}
@end
