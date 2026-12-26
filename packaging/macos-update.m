#import <AppKit/AppKit.h>
#import <Sparkle/Sparkle.h>
#include <arpa/inet.h>
#include <sys/socket.h>
#include <unistd.h>

// Sparkle consumes an appcast over HTTP. Serve just the two verified inputs on loopback.
static NSString *appcast(NSString *path, NSString *version, NSString *signature) {
    NSData *archive = [NSData dataWithContentsOfFile:path options:NSDataReadingMappedIfSafe error:NULL];
    if (!archive.length) return nil;
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in local = { .sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK) };
    socklen_t length = sizeof(local);
    if (fd < 0 || bind(fd, (struct sockaddr *)&local, length) || listen(fd, 4) ||
        getsockname(fd, (struct sockaddr *)&local, &length)) return nil;
    NSString *url = [NSString stringWithFormat:@"http://127.0.0.1:%u", ntohs(local.sin_port)];
    NSString *xml = [NSString stringWithFormat:
        @"<?xml version=\"1.0\"?><rss version=\"2.0\" xmlns:sparkle=\"http://www.andymatuschak.org/xml-namespaces/sparkle\">"
        "<channel><title>Faqieh</title><item><title>Faqieh %@</title>"
        "<enclosure type=\"application/x-apple-diskimage\" url=\"%@/Faqieh.dmg\" length=\"%lu\" "
        "sparkle:version=\"%@\" sparkle:shortVersionString=\"%@\" sparkle:edSignature=\"%@\"/>"
        "</item></channel></rss>", version, url, (unsigned long)archive.length, version, version, signature];
    NSData *feed = [xml dataUsingEncoding:NSUTF8StringEncoding];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        for (;;) {
            int client = accept(fd, NULL, NULL);
            if (client < 0) break;
            @autoreleasepool {
                struct timeval timeout = { 10, 0 };
                setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof(timeout));
                setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout));
                FILE *io = fdopen(client, "r+");
                if (!io) { close(client); continue; }
                char line[4096] = {0};
                fgets(line, sizeof(line), io);
                BOOL isFeed = strncmp(line, "GET /appcast.xml ", 17) == 0;
                BOOL isFile = strncmp(line, "GET /Faqieh.dmg ", 16) == 0;
                while (fgets(line, sizeof(line), io) && line[0] != '\r' && line[0] != '\n') {}
                if (isFeed || isFile) {
                    NSData *data = isFeed ? feed : archive;
                    fprintf(io, "HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: %lu\r\nContent-Type: %s\r\n\r\n",
                        (unsigned long)data.length, isFeed ? "application/xml" : "application/x-apple-diskimage");
                    fwrite(data.bytes, 1, data.length, io);
                } else {
                    fputs("HTTP/1.1 404 Not Found\r\nConnection: close\r\nContent-Length: 0\r\n\r\n", io);
                }
                fclose(io);
            }
        }
    });
    return [url stringByAppendingString:@"/appcast.xml"];
}

@interface Installer : NSObject <SPUUserDriver, SPUUpdaterDelegate>
@property(nonatomic, strong) SPUUpdater *updater;
@property(nonatomic, copy) NSString *feedURL;
@property(nonatomic, copy) NSString *app;
@end

@implementation Installer
- (void)finish:(BOOL)success {
    NSLog(@"Faqieh update %@", success ? @"completed" : @"failed");
    [[NSWorkspace sharedWorkspace] openApplicationAtURL:[NSURL fileURLWithPath:self.app]
        configuration:[NSWorkspaceOpenConfiguration configuration] completionHandler:^(NSRunningApplication *app, NSError *error) {
            exit(success && !error ? 0 : 1);
        }];
}
- (NSString *)feedURLStringForUpdater:(SPUUpdater *)updater { return self.feedURL; }
- (BOOL)updaterShouldPromptForPermissionToCheckForUpdates:(SPUUpdater *)updater { return NO; }
- (void)updater:(SPUUpdater *)updater didFinishUpdateCycleForUpdateCheck:(SPUUpdateCheck)check error:(NSError *)error {
    if (error) NSLog(@"%@", error);
    [self finish:error == nil];
}
- (void)showUpdatePermissionRequest:(SPUUpdatePermissionRequest *)request reply:(void (^)(SUUpdatePermissionResponse *))reply {
    reply([[SUUpdatePermissionResponse alloc] initWithAutomaticUpdateChecks:NO sendSystemProfile:NO]);
}
- (void)showUpdateFoundWithAppcastItem:(SUAppcastItem *)item state:(SPUUserUpdateState *)state reply:(void (^)(SPUUserUpdateChoice))reply {
    reply(SPUUserUpdateChoiceInstall);
}
- (void)showReadyToInstallAndRelaunch:(void (^)(SPUUserUpdateChoice))reply { reply(SPUUserUpdateChoiceInstall); }
- (void)showUpdaterError:(NSError *)error acknowledgement:(void (^)(void))ack { NSLog(@"%@", error); ack(); }
- (void)showUpdateNotFoundWithError:(NSError *)error acknowledgement:(void (^)(void))ack { ack(); }
- (void)showUpdateInstalledAndRelaunched:(BOOL)relaunched acknowledgement:(void (^)(void))ack { ack(); }
- (void)showUserInitiatedUpdateCheckWithCancellation:(void (^)(void))cancel {}
- (void)showUpdateReleaseNotesWithDownloadData:(SPUDownloadData *)data {}
- (void)showUpdateReleaseNotesFailedToDownloadWithError:(NSError *)error {}
- (void)showDownloadInitiatedWithCancellation:(void (^)(void))cancel {}
- (void)showDownloadDidReceiveExpectedContentLength:(uint64_t)size {}
- (void)showDownloadDidReceiveDataOfLength:(uint64_t)length {}
- (void)showDownloadDidStartExtractingUpdate {}
- (void)showExtractionReceivedProgress:(double)value {}
- (void)showInstallingUpdateWithApplicationTerminated:(BOOL)terminated retryTerminatingApplication:(void (^)(void))retry {}
- (void)showUpdateInFocus {}
- (void)dismissUpdateInstallation {}
@end

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc != 7) return 2;
        signal(SIGPIPE, SIG_IGN);
        Installer *installer = [Installer new];
        installer.app = @(argv[1]);
        installer.feedURL = appcast(@(argv[2]), @(argv[3]), @(argv[4]));
        if (!installer.feedURL) return 3;
        pid_t window = atoi(argv[5]), server = atoi(argv[6]);
        NSRunningApplication *running = [NSRunningApplication runningApplicationWithProcessIdentifier:window];
        if (running && ![running.bundleURL.path isEqualToString:installer.app]) return 4;
        [running terminate];
        for (int i = 0; (window > 0 && !kill(window, 0)) || (server > 0 && !kill(server, 0)); i++) {
            if (i == 600) return 5;
            usleep(100000);
        }
        NSBundle *bundle = [NSBundle bundleWithPath:installer.app];
        installer.updater = [[SPUUpdater alloc] initWithHostBundle:bundle applicationBundle:bundle userDriver:installer delegate:installer];
        NSError *error = nil;
        if (![installer.updater startUpdater:&error]) {
            NSLog(@"%@", error);
            [installer finish:NO];
        } else {
            [installer.updater checkForUpdates];
        }
        [[NSRunLoop currentRunLoop] run];
    }
    return 1;
}
