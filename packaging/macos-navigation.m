#import <WebKit/WebKit.h>
#include <stdio.h>
#include <stdlib.h>

// Werb adds its window and navigation callbacks to a subclass of this delegate.
@interface FaqiehNavigationDelegate : NSObject <WKNavigationDelegate>
@end

@implementation FaqiehNavigationDelegate
- (void)webView:(WKWebView *)webView decidePolicyForNavigationResponse:(WKNavigationResponse *)navigation
    decisionHandler:(void (^)(WKNavigationResponsePolicy))decide {
    NSURLResponse *response = navigation.response;
    // A superseded sign-in leaves the current form in place. Older WebKit
    // versions can commit an empty document instead (WebKit bug 296574).
    if (navigation.isForMainFrame && [response isKindOfClass:NSHTTPURLResponse.class] &&
        ((NSHTTPURLResponse *)response).statusCode == 204) {
        if (getenv("WERB_DEBUG")) fprintf(stderr, "[shell] cancelling empty HTTP 204 navigation\n");
        decide(WKNavigationResponsePolicyCancel);
        return;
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
