#import "Update.h"
#import <AppKit/AppKit.h>
#import <Security/Security.h>
#include <string.h>

static BOOL checking;
static const NSUInteger maxArchiveSize = 16 * 1024 * 1024;

BOOL FluxUpdateInProgress(void) { return checking; }

// The ZIP comment carries the signature of the same ZIP with an empty comment.
// Finder can still expand the file as an ordinary update for older versions.
BOOL FluxVerifyUpdate(NSData *archive, NSData *publicKey) {
    NSData *prefix = [@"FluxPinyin-v1:" dataUsingEncoding:NSASCIIStringEncoding];
    const NSUInteger signatureLength = 344; // Base64 of a 2048-bit RSA signature.
    NSUInteger commentLength = prefix.length + signatureLength;
    if (!publicKey.length || archive.length < 22 + commentLength || archive.length > maxArchiveSize) return NO;
    NSUInteger comment = archive.length - commentLength;
    const uint8_t *bytes = archive.bytes;
    if (memcmp(bytes + comment - 22, "PK\005\006", 4) ||
        (NSUInteger)(bytes[comment - 2] | (bytes[comment - 1] << 8)) != commentLength ||
        memcmp(bytes + comment, prefix.bytes, prefix.length)) return NO;
    NSData *signature = [[NSData alloc] initWithBase64EncodedData:
        [archive subdataWithRange:NSMakeRange(comment + prefix.length, signatureLength)] options:0];
    if (signature.length != 256) return NO;
    NSDictionary *attributes = @{(__bridge id)kSecAttrKeyType:(__bridge id)kSecAttrKeyTypeRSA,
                                 (__bridge id)kSecAttrKeyClass:(__bridge id)kSecAttrKeyClassPublic};
    SecKeyRef key = SecKeyCreateWithData((__bridge CFDataRef)publicKey,
                                        (__bridge CFDictionaryRef)attributes, NULL);
    if (!key) return NO;
    NSMutableData *original = [[NSMutableData alloc] initWithBytes:bytes length:comment];
    [original resetBytesInRange:NSMakeRange(comment - 2, 2)];
    BOOL valid = SecKeyVerifySignature(key, kSecKeyAlgorithmRSASignatureMessagePKCS1v15SHA256,
                                       (__bridge CFDataRef)original, (__bridge CFDataRef)signature, NULL);
    CFRelease(key);
    return valid;
}

static void showUpdateResult(NSString *title, NSString *detail) {
    dispatch_async(dispatch_get_main_queue(), ^{
        NSAlert *alert = [NSAlert new];
        alert.messageText = title;
        alert.informativeText = detail ?: @"";
        [NSApp activateIgnoringOtherApps:YES];
        [alert runModal];
        checking = NO;
    });
}

static BOOL validBuild(NSString *build) {
    return [build isKindOfClass:NSString.class] && build.length > 0 && build.length <= 9 &&
        [build rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"0123456789"].invertedSet].location == NSNotFound;
}

static void prepareUpdate(NSData *data) {
    NSBundle *host = NSBundle.mainBundle;
    if (!FluxVerifyUpdate(data, [host objectForInfoDictionaryKey:@"FluxUpdatePublicKey"])) {
        showUpdateResult(@"无法验证更新包", @"下载内容未通过发布签名校验。请稍后再试。");
        return;
    }
    NSFileManager *files = NSFileManager.defaultManager;
    NSURL *dir = [files.temporaryDirectory URLByAppendingPathComponent:NSUUID.UUID.UUIDString isDirectory:YES];
    NSURL *archive = [dir URLByAppendingPathComponent:@"update.zip"];
    NSError *error = nil;
    if (![files createDirectoryAtURL:dir withIntermediateDirectories:NO attributes:@{NSFilePosixPermissions:@0700} error:&error]) {
        showUpdateResult(@"无法准备更新", error.localizedDescription);
        return;
    }
    NSTask *extract = [NSTask new];
    extract.executableURL = [NSURL fileURLWithPath:@"/usr/bin/ditto"];
    extract.arguments = @[@"-x", @"-k", archive.path, dir.path];
    BOOL extracted = [data writeToURL:archive options:NSDataWritingAtomic error:&error] && [extract launchAndReturnError:&error];
    if (extracted) [extract waitUntilExit];
    NSURL *updater = [dir URLByAppendingPathComponent:@"Update Flux Pinyin.app"];
    NSBundle *bundle = [NSBundle bundleWithURL:updater];
    NSString *build = [bundle objectForInfoDictionaryKey:@"CFBundleVersion"];
    NSString *installed = [host objectForInfoDictionaryKey:@"CFBundleVersion"];
    if (!extracted || extract.terminationStatus != 0 || ![bundle.bundleIdentifier isEqual:@"com.astkaasa.FluxPinyin.Updater"] ||
        !validBuild(build) || !validBuild(installed)) {
        [files removeItemAtURL:dir error:nil];
        showUpdateResult(@"无法读取更新包", error.localizedDescription);
        return;
    }
    if (build.integerValue <= installed.integerValue) {
        [files removeItemAtURL:dir error:nil];
        NSString *version = [host objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
        showUpdateResult(@"已是最新版本", [NSString stringWithFormat:@"本机已安装流式拼音 %@。", version]);
        return;
    }
    [files removeItemAtURL:archive error:nil];
    dispatch_async(dispatch_get_main_queue(), ^{
        NSWorkspaceOpenConfiguration *options = NSWorkspaceOpenConfiguration.configuration;
        options.createsNewApplicationInstance = YES;
        [NSWorkspace.sharedWorkspace openApplicationAtURL:updater configuration:options
              completionHandler:^(__unused NSRunningApplication *app, NSError *failure) {
            if (failure) {
                [files removeItemAtURL:dir error:nil];
                showUpdateResult(@"无法打开更新器", failure.localizedDescription);
            } else {
                // The installer needs its payload until it closes. macOS manages this temporary directory.
                dispatch_async(dispatch_get_main_queue(), ^{ checking = NO; });
            }
        }];
    });
}

@interface FluxUpdateDownload : NSObject <NSURLSessionDataDelegate>
@end

@implementation FluxUpdateDownload {
    NSMutableData *_data;
    NSString *_failure;
}

- (void)URLSession:(__unused NSURLSession *)session dataTask:(__unused NSURLSessionDataTask *)task
 didReceiveResponse:(NSURLResponse *)response completionHandler:(void (^)(NSURLSessionResponseDisposition))complete {
    NSHTTPURLResponse *http = (NSHTTPURLResponse *)response;
    if (http.statusCode != 200 || [http.MIMEType isEqual:@"text/html"]) {
        _failure = @"下载地址未返回更新包，请检查网络连接和更新文件的下载权限。";
    } else if (http.expectedContentLength > (int64_t)maxArchiveSize) {
        _failure = @"下载的文件超出轻量更新包大小限制。";
    }
    _data = [NSMutableData data];
    complete(_failure ? NSURLSessionResponseCancel : NSURLSessionResponseAllow);
}

- (void)URLSession:(__unused NSURLSession *)session dataTask:(NSURLSessionDataTask *)task didReceiveData:(NSData *)data {
    if (_failure) return;
    if (data.length > maxArchiveSize - _data.length) {
        _failure = @"下载的文件超出轻量更新包大小限制。";
        [task cancel];
    } else {
        [_data appendData:data];
    }
}

- (void)URLSession:(__unused NSURLSession *)session task:(__unused NSURLSessionTask *)task
 willPerformHTTPRedirection:(__unused NSHTTPURLResponse *)response newRequest:(NSURLRequest *)request
 completionHandler:(void (^)(NSURLRequest *))complete {
    complete([request.URL.scheme isEqual:@"https"] ? request : nil);
}

- (void)URLSession:(NSURLSession *)session task:(__unused NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    [session finishTasksAndInvalidate];
    if (_failure || error) showUpdateResult(@"无法检查更新", _failure ?: error.localizedDescription);
    else prepareUpdate(_data);
}
@end

NSURL *FluxUpdateDownloadURL(void) {
    NSString *address = [NSBundle.mainBundle objectForInfoDictionaryKey:@"FluxUpdateDownloadURL"];
    NSURL *url = address.length ? [NSURL URLWithString:address] : nil;
    return [url.scheme.lowercaseString isEqual:@"https"] && url.host.length ? url : nil;
}

void FluxCheckForUpdate(void) {
    NSURL *url = FluxUpdateDownloadURL();
    if (checking || !url) return;
    checking = YES;
    NSURLSessionConfiguration *config = NSURLSessionConfiguration.ephemeralSessionConfiguration;
    config.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
    config.HTTPCookieStorage = nil;
    config.URLCredentialStorage = nil;
    config.timeoutIntervalForRequest = 20;
    config.timeoutIntervalForResource = 60;
    NSURLSession *session = [NSURLSession sessionWithConfiguration:config delegate:[FluxUpdateDownload new] delegateQueue:nil];
    [[session dataTaskWithURL:url] resume];
}
