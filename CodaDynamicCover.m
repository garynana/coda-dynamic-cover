#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreGraphics/CoreGraphics.h>
#import <MediaPlayer/MediaPlayer.h>
#import <CommonCrypto/CommonCrypto.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dlfcn.h>
#import <math.h>

#pragma mark - 全局状态与缓存

static const unsigned long long kMaxVideoCacheBytes = 200ULL * 1024ULL * 1024ULL;
static const unsigned long long kTargetVideoCacheBytes = 150ULL * 1024ULL * 1024ULL;

static NSMutableDictionary<NSString *, id> *gAnimatedArtworkCache = nil;
static NSMutableSet<NSString *> *gInFlightSongs = nil;
static NSMutableSet<NSString *> *gNoOfficialVideoSongs = nil;
static NSString *gCapturedMusicU = nil;
static NSString *gLastObservedSongKey = nil;
static NSUInteger gPlaybackGeneration = 0;
static NSDictionary *gLastNowPlayingInfo = nil;
static dispatch_queue_t gWorkQueue = nil;
static NSObject *gStateLock = nil;
static NSTimeInterval gLastCacheCleanupTime = 0;
static BOOL gCacheCleanupRunning = NO;

// v1.0.6-mod: 合成动效样式设置 + 合成视频延长到 24 秒（官方动态封面获取逻辑不变）
static NSString *const kCDCStyleModeKey = @"CodaDynamicCoverStyleMode";       // 0随机 1固定 2关闭合成
static NSString *const kCDCFixedStyleKey = @"CodaDynamicCoverFixedStyle";     // 0-7
static NSString *const kCDCEnabledMaskKey = @"CodaDynamicCoverEnabledMask";   // bitmask, 默认全开
static const NSInteger kCDCStyleCount = 8;
static NSArray<NSString *> *CDCStyleNames(void) {
    return @[@"呼吸缩放", @"微倾摇摆", @"悬浮卡片", @"极光流光", @"柔光光晕", @"全景平移", @"胶片暗角", @"全屏静态"];
}
static NSInteger CDCStyleMode(void) {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    return [d objectForKey:kCDCStyleModeKey] ? [d integerForKey:kCDCStyleModeKey] : 0;
}
static NSInteger CDCFixedStyle(void) {
    NSInteger v = [[NSUserDefaults standardUserDefaults] integerForKey:kCDCFixedStyleKey];
    return (v >= 0 && v < kCDCStyleCount) ? v : 0;
}
static NSInteger CDCEnabledMask(void) {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    if (![d objectForKey:kCDCEnabledMaskKey]) return (1 << 7) - 1; // 默认随机池不含全屏静态
    return [d integerForKey:kCDCEnabledMaskKey] & ((1 << kCDCStyleCount) - 1);
}
// 返回 -1 表示不合成
static NSInteger CDCSelectStyle(void) {
    NSInteger mode = CDCStyleMode();
    if (mode == 2) return -1;
    if (mode == 1) return CDCFixedStyle();
    NSInteger mask = CDCEnabledMask();
    NSMutableArray<NSNumber *> *pool = [NSMutableArray array];
    for (NSInteger i = 0; i < kCDCStyleCount; i++) {
        if (mask & (1 << i)) [pool addObject:@(i)];
    }
    if (pool.count == 0) return -1;
    return pool[arc4random_uniform((uint32_t)pool.count)].integerValue;
}
static NSString *CDCStyleConfigSignature(void) {
    return [NSString stringWithFormat:@"m%ld_f%ld_k%ld",
            (long)CDCStyleMode(), (long)CDCFixedStyle(), (long)CDCEnabledMask()];
}

#pragma mark - 日志与路径工具

static NSString *LogFilePath(void) {
    NSArray<NSString *> *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
    NSString *docDir = docs.firstObject ?: NSTemporaryDirectory();
    return [docDir stringByAppendingPathComponent:@"CodaCoverLog.txt"];
}

static void WriteLog(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);
static void WriteLog(NSString *format, ...) {
    if (!format) return;
    va_list args;
    va_start(args, format);
    NSString *msg = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);

    static NSDateFormatter *df = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        df = [[NSDateFormatter alloc] init];
        df.dateFormat = @"HH:mm:ss";
    });

    NSString *line = [NSString stringWithFormat:@"[%@] %@\n", [df stringFromDate:[NSDate date]], msg];
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_LOW, 0), ^{
        @try {
            NSString *path = LogFilePath();
            NSFileManager *fm = [NSFileManager defaultManager];
            if (![fm fileExistsAtPath:path]) {
                [line writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
            } else {
                NSDictionary *attrs = [fm attributesOfItemAtPath:path error:nil];
                unsigned long long size = [attrs[NSFileSize] unsignedLongLongValue];
                if (size > 512 * 1024) {
                    [line writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
                } else {
                    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
                    if (fh) {
                        [fh seekToEndOfFile];
                        [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
                        [fh closeFile];
                    }
                }
            }
        } @catch (__unused NSException *e) {}
    });
}

static NSString *CacheDirectoryPath(void) {
    NSArray<NSString *> *caches = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES);
    NSString *base = caches.firstObject ?: NSTemporaryDirectory();
    NSString *dir = [base stringByAppendingPathComponent:@"CodaDynamicCoverCache"];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return dir;
}

static void TouchCacheFile(NSString *path) {
    if (path.length == 0) return;
    [[NSFileManager defaultManager] setAttributes:@{NSFileModificationDate: [NSDate date]} ofItemAtPath:path error:nil];
}

static void CleanupVideoCacheIfNeeded(BOOL force) {
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    @synchronized(gStateLock) {
        if (gCacheCleanupRunning) return;
        if (!force && (now - gLastCacheCleanupTime) < 30.0) return;
        gCacheCleanupRunning = YES;
        gLastCacheCleanupTime = now;
    }

    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_BACKGROUND, 0), ^{
        @try {
            NSString *dir = CacheDirectoryPath();
            NSFileManager *fm = [NSFileManager defaultManager];
            NSArray<NSString *> *names = [fm contentsOfDirectoryAtPath:dir error:nil];

            NSMutableArray<NSDictionary *> *files = [NSMutableArray array];
            unsigned long long totalBytes = 0;

            for (NSString *name in names) {
                if (![name hasSuffix:@".mp4"] || [name containsString:@".tmp."]) continue;
                NSString *fullPath = [dir stringByAppendingPathComponent:name];
                NSDictionary *attrs = [fm attributesOfItemAtPath:fullPath error:nil];
                if (!attrs) continue;
                unsigned long long size = [attrs[NSFileSize] unsignedLongLongValue];
                NSDate *modDate = attrs[NSFileModificationDate] ?: [NSDate distantPast];
                totalBytes += size;
                [files addObject:@{
                    @"path": fullPath,
                    @"size": @(size),
                    @"date": modDate
                }];
            }

            if (totalBytes > kMaxVideoCacheBytes) {
                [files sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
                    return [(NSDate *)a[@"date"] compare:(NSDate *)b[@"date"]];
                }];

                NSUInteger removedCount = 0;
                unsigned long long freedBytes = 0;
                for (NSDictionary *entry in files) {
                    if (totalBytes <= kTargetVideoCacheBytes) break;
                    NSString *p = entry[@"path"];
                    unsigned long long sz = [entry[@"size"] unsignedLongLongValue];
                    if ([fm removeItemAtPath:p error:nil]) {
                        totalBytes -= sz;
                        freedBytes += sz;
                        removedCount++;
                    }
                }

                if (removedCount > 0) {
                    WriteLog(@"视频缓存清理完成: 删除 %lu 个旧文件, 释放 %.1f MB (当前剩余 %.1f MB)",
                             (unsigned long)removedCount,
                             (double)freedBytes / (1024.0 * 1024.0),
                             (double)totalBytes / (1024.0 * 1024.0));
                }
            }
        } @catch (__unused NSException *e) {}

        @synchronized(gStateLock) {
            gCacheCleanupRunning = NO;
        }
    });
}

static NSString *MD5Hex(NSString *input) {
    if (!input) return @"empty";
    NSData *data = [input dataUsingEncoding:NSUTF8StringEncoding];
    unsigned char digest[CC_MD5_DIGEST_LENGTH];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    CC_MD5(data.bytes, (CC_LONG)data.length, digest);
#pragma clang diagnostic pop
    NSMutableString *hex = [NSMutableString stringWithCapacity:CC_MD5_DIGEST_LENGTH * 2];
    for (int i = 0; i < CC_MD5_DIGEST_LENGTH; i++) {
        [hex appendFormat:@"%02x", digest[i]];
    }
    return hex;
}

#pragma mark - MUSIC_U 捕获

static void TryExtractMusicUFromCookieString(NSString *cookieStr, NSString *source) {
    if (![cookieStr isKindOfClass:[NSString class]] || cookieStr.length == 0) return;
    NSRange r = [cookieStr rangeOfString:@"MUSIC_U="];
    if (r.location == NSNotFound) return;

    NSString *sub = [cookieStr substringFromIndex:r.location + r.length];
    NSRange semi = [sub rangeOfString:@";"];
    if (semi.location != NSNotFound) {
        sub = [sub substringToIndex:semi.location];
    }
    sub = [sub stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (sub.length < 10) return;

    BOOL changed = NO;
    @synchronized(gStateLock) {
        if (![gCapturedMusicU isEqualToString:sub]) {
            gCapturedMusicU = [sub copy];
            changed = YES;
            NSMutableArray *keysToRemove = [NSMutableArray array];
            for (NSString *k in gAnimatedArtworkCache) {
                if (gAnimatedArtworkCache[k] == [NSNull null]) {
                    [keysToRemove addObject:k];
                }
            }
            [gAnimatedArtworkCache removeObjectsForKeys:keysToRemove];
            [gNoOfficialVideoSongs removeAllObjects];
        }
    }
    if (changed) {
        WriteLog(@"成功获取 MUSIC_U (来源:%@, 长度:%lu)", source ?: @"unknown", (unsigned long)sub.length);
    }
}

static NSString *CurrentMusicU(void) {
    @synchronized(gStateLock) {
        if (gCapturedMusicU.length > 0) return gCapturedMusicU;
    }
    NSArray<NSHTTPCookie *> *cookies = [[NSHTTPCookieStorage sharedHTTPCookieStorage] cookies];
    for (NSHTTPCookie *c in cookies) {
        if ([c.name isEqualToString:@"MUSIC_U"] && c.value.length > 10) {
            TryExtractMusicUFromCookieString([NSString stringWithFormat:@"MUSIC_U=%@", c.value], @"CookieStorage");
            return c.value;
        }
    }
    NSDictionary *defaults = [[NSUserDefaults standardUserDefaults] dictionaryRepresentation];
    for (id key in defaults) {
        id val = defaults[key];
        if ([val isKindOfClass:[NSString class]] && [val containsString:@"MUSIC_U="]) {
            TryExtractMusicUFromCookieString((NSString *)val, @"UserDefaults");
            @synchronized(gStateLock) {
                if (gCapturedMusicU.length > 0) return gCapturedMusicU;
            }
        }
    }
    return nil;
}

static IMP orig_setValueForHTTPHeaderField = NULL;
static void hooked_setValueForHTTPHeaderField(id self, SEL _cmd, NSString *value, NSString *field) {
    if ([field isKindOfClass:[NSString class]] && [field.lowercaseString isEqualToString:@"cookie"]) {
        TryExtractMusicUFromCookieString(value, @"MutableReqSetValue");
    }
    if (orig_setValueForHTTPHeaderField) {
        ((void (*)(id, SEL, NSString *, NSString *))orig_setValueForHTTPHeaderField)(self, _cmd, value, field);
    }
}

static IMP orig_setAllHTTPHeaderFields = NULL;
static void hooked_setAllHTTPHeaderFields(id self, SEL _cmd, NSDictionary<NSString *, NSString *> *fields) {
    if ([fields isKindOfClass:[NSDictionary class]]) {
        for (NSString *k in fields) {
            if ([k.lowercaseString isEqualToString:@"cookie"]) {
                TryExtractMusicUFromCookieString(fields[k], @"MutableReqSetAll");
            }
        }
    }
    if (orig_setAllHTTPHeaderFields) {
        ((void (*)(id, SEL, NSDictionary *))orig_setAllHTTPHeaderFields)(self, _cmd, fields);
    }
}

#pragma mark - 同步网络辅助

@interface CodaRedirectGuardDelegate : NSObject <NSURLSessionTaskDelegate>
@end

@implementation CodaRedirectGuardDelegate
- (void)URLSession:(NSURLSession *)session
              task:(NSURLSessionTask *)task
willPerformHTTPRedirection:(NSHTTPURLResponse *)response
        newRequest:(NSURLRequest *)request
 completionHandler:(void (^)(NSURLRequest * _Nullable))completionHandler {
    NSString *scheme = request.URL.scheme.lowercaseString ?: @"";
    if (![scheme isEqualToString:@"http"] && ![scheme isEqualToString:@"https"]) {
        WriteLog(@"[HTTP] 拦截非网页重定向: %@ (来源: %@)",
                 request.URL.absoluteString ?: @"nil",
                 task.originalRequest.URL.host ?: @"unknown");
        if (completionHandler) completionHandler(nil);
        return;
    }
    if (completionHandler) completionHandler(request);
}
@end

static NSURLSession *CodaCleanSession(void) {
    static NSURLSession *session = nil;
    static CodaRedirectGuardDelegate *delegate = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSURLSessionConfiguration *config = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        config.protocolClasses = @[];
        config.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
        config.URLCache = nil;
        delegate = [[CodaRedirectGuardDelegate alloc] init];
        session = [NSURLSession sessionWithConfiguration:config delegate:delegate delegateQueue:nil];
    });
    return session;
}

static NSData *SyncHTTPGetURL(NSURL *url, NSDictionary<NSString *, NSString *> *headers, NSTimeInterval timeout, NSInteger *outStatus, NSError **outError) {
    if (!url) {
        if (outError) *outError = [NSError errorWithDomain:@"CodaCover" code:-1 userInfo:@{NSLocalizedDescriptionKey: @"nil NSURL"}];
        return nil;
    }
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:timeout];
    [req setValue:@"Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15" forHTTPHeaderField:@"User-Agent"];
    for (NSString *k in headers) {
        [req setValue:headers[k] forHTTPHeaderField:k];
    }

    __block NSData *resData = nil;
    __block NSInteger status = 0;
    __block NSError *resErr = nil;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [[CodaCleanSession() dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        resData = data;
        if ([response isKindOfClass:[NSHTTPURLResponse class]]) {
            status = ((NSHTTPURLResponse *)response).statusCode;
        }
        resErr = error;
        dispatch_semaphore_signal(sem);
    }] resume];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)((timeout + 2.0) * NSEC_PER_SEC)));

    if (outStatus) *outStatus = status;
    if (outError) *outError = resErr;
    return resData;
}

static NSData *SyncHTTPGet(NSString *urlString, NSDictionary<NSString *, NSString *> *headers, NSTimeInterval timeout, NSInteger *outStatus, NSError **outError) {
    NSURL *url = urlString.length > 0 ? [NSURL URLWithString:urlString] : nil;
    if (!url) {
        if (outError) *outError = [NSError errorWithDomain:@"CodaCover" code:-1 userInfo:@{NSLocalizedDescriptionKey: @"invalid URL string"}];
        return nil;
    }
    return SyncHTTPGetURL(url, headers, timeout, outStatus, outError);
}

static NSData *SyncHTTPPostForm(NSString *urlString, NSString *bodyString, NSDictionary<NSString *, NSString *> *headers, NSTimeInterval timeout) {
    NSURL *url = [NSURL URLWithString:urlString];
    if (!url) return nil;
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:timeout];
    req.HTTPMethod = @"POST";
    req.HTTPBody = [bodyString dataUsingEncoding:NSUTF8StringEncoding];
    [req setValue:@"application/x-www-form-urlencoded" forHTTPHeaderField:@"Content-Type"];
    for (NSString *k in headers) {
        [req setValue:headers[k] forHTTPHeaderField:k];
    }

    __block NSData *resData = nil;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [[[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        resData = data;
        dispatch_semaphore_signal(sem);
    }] resume];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)((timeout + 2.0) * NSEC_PER_SEC)));
    return resData;
}

#pragma mark - 文本与 JSON 安全辅助

static NSString *NormalizeForMatch(NSString *s) {
    if (![s isKindOfClass:[NSString class]]) return @"";
    NSString *lower = s.lowercaseString;
    NSMutableString *out = [NSMutableString string];
    for (NSUInteger i = 0; i < lower.length; i++) {
        unichar c = [lower characterAtIndex:i];
        if ([[NSCharacterSet alphanumericCharacterSet] characterIsMember:c] || (c >= 0x4E00 && c <= 0x9FFF)) {
            [out appendFormat:@"%C", c];
        }
    }
    return out;
}

static NSString *CleanTitleForSearch(NSString *s) {
    if (![s isKindOfClass:[NSString class]] || s.length == 0) return @"";
    NSString *result = s;
    NSRegularExpression *rx = [NSRegularExpression regularExpressionWithPattern:@"\\s*[\\(\\[（【][^\\)\\]）】]*[\\)\\]）】]" options:0 error:nil];
    if (rx) {
        result = [rx stringByReplacingMatchesInString:result options:0 range:NSMakeRange(0, result.length) withTemplate:@""];
    }
    NSRegularExpression *rx2 = [NSRegularExpression regularExpressionWithPattern:@"\\s*-\\s*(Single|EP)\\s*$" options:NSRegularExpressionCaseInsensitive error:nil];
    if (rx2) {
        result = [rx2 stringByReplacingMatchesInString:result options:0 range:NSMakeRange(0, result.length) withTemplate:@""];
    }
    result = [result stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return result.length > 0 ? result : s;
}

static NSString *PrimaryArtistName(NSString *s) {
    if (![s isKindOfClass:[NSString class]] || s.length == 0) return @"";
    NSString *result = s;
    NSArray<NSString *> *seps = @[@"/", @"、", @",", @" feat.", @" ft.", @" & "];
    for (NSString *sep in seps) {
        NSRange r = [result rangeOfString:sep options:NSCaseInsensitiveSearch];
        if (r.location != NSNotFound && r.location > 0) {
            result = [result substringToIndex:r.location];
        }
    }
    return [result stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

static NSString *FindM3U8Recursively(id obj, BOOL preferTall) {
    if (!obj) return nil;
    if ([obj isKindOfClass:[NSString class]]) {
        NSString *str = (NSString *)obj;
        if ([str hasPrefix:@"http"] && [str containsString:@".m3u8"]) {
            return str;
        }
        return nil;
    }
    if ([obj isKindOfClass:[NSDictionary class]]) {
        NSDictionary *dict = (NSDictionary *)obj;
        NSArray<NSString *> *priorityKeys = preferTall
            ? @[@"tall", @"motionDetailTall", @"3x4", @"3:4", @"portrait", @"vertical", @"square", @"motionDetailSquare", @"1x1", @"url", @"video", @"hls"]
            : @[@"square", @"motionDetailSquare", @"1x1", @"tall", @"motionDetailTall", @"3x4", @"url", @"video", @"hls"];

        for (NSString *pk in priorityKeys) {
            for (id k in dict) {
                if ([k isKindOfClass:[NSString class]] && [((NSString *)k).lowercaseString containsString:pk.lowercaseString]) {
                    NSString *found = FindM3U8Recursively(dict[k], preferTall);
                    if (found) return found;
                }
            }
        }
        for (id k in dict) {
            NSString *found = FindM3U8Recursively(dict[k], preferTall);
            if (found) return found;
        }
    } else if ([obj isKindOfClass:[NSArray class]]) {
        for (id item in (NSArray *)obj) {
            NSString *found = FindM3U8Recursively(item, preferTall);
            if (found) return found;
        }
    }
    return nil;
}

#pragma mark - Apple Music 动态封面解析

static NSString *CleanAppleAlbumURL(NSString *rawUrl) {
    if (![rawUrl isKindOfClass:[NSString class]] || rawUrl.length == 0) return nil;
    NSURLComponents *comp = [NSURLComponents componentsWithString:rawUrl];
    if (!comp) return rawUrl;
    comp.query = nil;
    comp.fragment = nil;
    return comp.string ?: rawUrl;
}

static NSString *FetchM3U8ViaM8tecURL(NSString *cleanAlbumUrl) {
    if (cleanAlbumUrl.length == 0) return nil;
    NSURLComponents *comp = [NSURLComponents componentsWithString:@"https://artwork.m8tec.top/api/v1/artwork/url"];
    comp.queryItems = @[[NSURLQueryItem queryItemWithName:@"url" value:cleanAlbumUrl]];
    if (!comp.URL) return nil;

    NSInteger status = 0;
    NSData *data = SyncHTTPGetURL(comp.URL, nil, 8.0, &status, nil);
    if (status != 200 || data.length == 0) return nil;

    @try {
        id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if (!json) return nil;
        NSString *tall = FindM3U8Recursively(json, YES);
        if (tall.length > 0) return tall;
        return FindM3U8Recursively(json, NO);
    } @catch (__unused NSException *e) {
        return nil;
    }
}

static NSString *FetchM3U8ViaM8tecSearch(NSString *artist, NSString *album) {
    if (artist.length == 0 || album.length == 0) return nil;
    NSURLComponents *comp = [NSURLComponents componentsWithString:@"https://artwork.m8tec.top/api/v1/artwork/search"];
    comp.queryItems = @[
        [NSURLQueryItem queryItemWithName:@"artist" value:artist],
        [NSURLQueryItem queryItemWithName:@"album" value:album]
    ];
    if (!comp.URL) return nil;

    NSInteger status = 0;
    NSError *err = nil;
    NSData *data = SyncHTTPGetURL(comp.URL, nil, 8.0, &status, &err);
    if (status != 200 || data.length == 0) {
        WriteLog(@"[AMSearch] m8tec(%@ | %@) status=%ld err=%@",
                 artist, album, (long)status, err.localizedDescription ?: @"none");
        return nil;
    }

    @try {
        id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if (!json) return nil;
        NSString *tall = FindM3U8Recursively(json, YES);
        if (tall.length > 0) return tall;
        return FindM3U8Recursively(json, NO);
    } @catch (__unused NSException *e) {
        return nil;
    }
}

static NSString *FetchM3U8FromAppleWebHTML(NSString *cleanAlbumUrl) {
    if (cleanAlbumUrl.length == 0) return nil;
    NSInteger status = 0;
    NSData *data = SyncHTTPGet(cleanAlbumUrl, nil, 8.0, &status, nil);
    if (status != 200 || data.length == 0) return nil;

    NSString *html = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (html.length == 0) return nil;

    NSRegularExpression *regex = [NSRegularExpression regularExpressionWithPattern:@"https://mvod\\.itunes\\.apple\\.com/[^\"'\\\\\\s<>]+\\.m3u8" options:0 error:nil];
    NSArray<NSTextCheckingResult *> *matches = [regex matchesInString:html options:0 range:NSMakeRange(0, html.length)];
    NSString *fallback = nil;
    for (NSTextCheckingResult *m in matches) {
        NSString *url = [html substringWithRange:m.range];
        if ([url containsString:@"Tall"] || [url containsString:@"3x4"] || [url containsString:@"Portrait"]) {
            return url;
        }
        if (!fallback) fallback = url;
    }
    return fallback;
}

static NSString *ResolveSingleMP4FromMasterM3U8(NSString *m3u8Url) {
    if (m3u8Url.length == 0) return nil;
    NSInteger status = 0;
    NSData *data = SyncHTTPGet(m3u8Url, nil, 8.0, &status, nil);
    if (status != 200 || data.length == 0) return nil;

    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (text.length == 0) return nil;

    NSURL *baseURL = [NSURL URLWithString:m3u8Url];
    NSArray<NSString *> *lines = [text componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]];

    NSString *bestChildUrl = nil;
    NSInteger bestBandwidth = -1;
    NSInteger pendingBandwidth = 0;
    BOOL pendingPreferredCodec = NO;

    for (NSString *rawLine in lines) {
        NSString *line = [rawLine stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (line.length == 0) continue;

        if ([line hasPrefix:@"#EXT-X-STREAM-INF:"]) {
            pendingBandwidth = 0;
            pendingPreferredCodec = ([line containsString:@"avc1"] || [line containsString:@"hvc1"]);
            NSRegularExpression *bwRegex = [NSRegularExpression regularExpressionWithPattern:@"BANDWIDTH=(\\d+)" options:0 error:nil];
            NSTextCheckingResult *bwMatch = [bwRegex firstMatchInString:line options:0 range:NSMakeRange(0, line.length)];
            if (bwMatch && bwMatch.numberOfRanges > 1) {
                pendingBandwidth = [[line substringWithRange:[bwMatch rangeAtIndex:1]] integerValue];
            }
        } else if (![line hasPrefix:@"#"]) {
            NSURL *resolved = [NSURL URLWithString:line relativeToURL:baseURL];
            NSString *abs = resolved.absoluteString;
            if ([abs containsString:@".m3u8"]) {
                NSInteger score = pendingBandwidth + (pendingPreferredCodec ? 100000000 : 0);
                if (score > bestBandwidth) {
                    bestBandwidth = score;
                    bestChildUrl = abs;
                }
            }
        }
    }

    if (bestChildUrl.length > 0 && ![bestChildUrl isEqualToString:m3u8Url]) {
        return ResolveSingleMP4FromMasterM3U8(bestChildUrl);
    }

    for (NSString *rawLine in lines) {
        NSString *line = [rawLine stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if ([line hasPrefix:@"#EXT-X-MAP:"]) {
            NSRegularExpression *uriRegex = [NSRegularExpression regularExpressionWithPattern:@"URI=\"([^\"]+)\"" options:0 error:nil];
            NSTextCheckingResult *m = [uriRegex firstMatchInString:line options:0 range:NSMakeRange(0, line.length)];
            if (m && m.numberOfRanges > 1) {
                NSString *rel = [line substringWithRange:[m rangeAtIndex:1]];
                NSURL *resolved = [NSURL URLWithString:rel relativeToURL:baseURL];
                if (resolved.absoluteString.length > 0) return resolved.absoluteString;
            }
        } else if (![line hasPrefix:@"#"] && [line containsString:@".mp4"]) {
            NSURL *resolved = [NSURL URLWithString:line relativeToURL:baseURL];
            if (resolved.absoluteString.length > 0) return resolved.absoluteString;
        }
    }
    return nil;
}

static NSString *FetchAppleMusicMP4URL(NSString *songName, NSString *artistName, NSString *albumName) {
    NSString *cleanSong = CleanTitleForSearch(songName);
    NSString *mainArtist = PrimaryArtistName(artistName);
    NSString *cleanAlbum = CleanTitleForSearch(albumName);

    NSString *term = [NSString stringWithFormat:@"%@ %@", cleanSong ?: @"", mainArtist ?: @""];
    term = [term stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (term.length == 0) return nil;

    NSArray<NSString *> *countries = @[@"us", @"cn", @"hk"];
    NSMutableArray<NSString *> *candidateAlbums = [NSMutableArray array];
    NSMutableSet<NSString *> *seenAlbumIds = [NSMutableSet set];

    NSString *normSong = NormalizeForMatch(cleanSong);
    NSString *normArtist = NormalizeForMatch(mainArtist);
    NSString *normAlbum = NormalizeForMatch(cleanAlbum);
    NSInteger lastStatus = 0;
    NSError *lastErr = nil;
    NSString *lastUrl = @"";
    NSUInteger totalResults = 0;

    for (NSString *country in countries) {
        NSURLComponents *comp = [NSURLComponents componentsWithString:@"https://itunes.apple.com/search"];
        comp.queryItems = @[
            [NSURLQueryItem queryItemWithName:@"term" value:term],
            [NSURLQueryItem queryItemWithName:@"media" value:@"music"],
            [NSURLQueryItem queryItemWithName:@"entity" value:@"song"],
            [NSURLQueryItem queryItemWithName:@"country" value:country],
            [NSURLQueryItem queryItemWithName:@"limit" value:@"20"]
        ];
        NSURL *reqURL = comp.URL;
        lastUrl = reqURL.absoluteString ?: @"nil";
        if (!reqURL) continue;

        NSInteger status = 0;
        NSError *err = nil;
        NSData *data = SyncHTTPGetURL(reqURL, @{@"Accept": @"application/json"}, 8.0, &status, &err);
        lastStatus = status;
        if (err) lastErr = err;
        if (status != 200 || data.length == 0) continue;

        @try {
            NSDictionary *json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            NSArray *results = [json isKindOfClass:[NSDictionary class]] ? json[@"results"] : nil;
            if (![results isKindOfClass:[NSArray class]]) continue;
            totalResults += results.count;

            for (NSDictionary *item in results) {
                if (![item isKindOfClass:[NSDictionary class]]) continue;
                NSString *trackName = [item[@"trackName"] isKindOfClass:[NSString class]] ? item[@"trackName"] : @"";
                NSString *artName = [item[@"artistName"] isKindOfClass:[NSString class]] ? item[@"artistName"] : @"";
                NSString *colName = [item[@"collectionName"] isKindOfClass:[NSString class]] ? item[@"collectionName"] : @"";
                NSString *colUrl = [item[@"collectionViewUrl"] isKindOfClass:[NSString class]] ? item[@"collectionViewUrl"] : nil;
                NSString *colId = item[@"collectionId"] ? [NSString stringWithFormat:@"%@", item[@"collectionId"]] : nil;
                if (!colUrl || !colId) continue;

                NSString *nTrack = NormalizeForMatch(trackName);
                NSString *nArt = NormalizeForMatch(artName);
                NSString *nCol = NormalizeForMatch(colName);

                BOOL trackMatch = (normSong.length > 0 && ([nTrack containsString:normSong] || [normSong containsString:nTrack]));
                BOOL artistMatch = (normArtist.length == 0 || [nArt containsString:normArtist] || [normArtist containsString:nArt]);
                BOOL albumMatch = (normAlbum.length > 0 && ([nCol containsString:normAlbum] || [normAlbum containsString:nCol]));

                if (!(trackMatch && artistMatch) && !(albumMatch && (trackMatch || artistMatch))) continue;

                if (![seenAlbumIds containsObject:colId]) {
                    [seenAlbumIds addObject:colId];
                    NSString *clean = CleanAppleAlbumURL(colUrl);
                    if (clean) [candidateAlbums addObject:clean];
                }
            }
        } @catch (__unused NSException *e) {}
    }

    if (candidateAlbums.count == 0) {
        WriteLog(@"[AMSearch] itunes status=%ld code=%ld err=%@ url=%@ results=%lu",
                 (long)lastStatus, (long)lastErr.code, lastErr.localizedDescription ?: @"none", lastUrl, (unsigned long)totalResults);
    }

    NSUInteger limit = MIN(candidateAlbums.count, (NSUInteger)6);
    for (NSUInteger i = 0; i < limit; i++) {
        NSString *albumUrl = candidateAlbums[i];
        NSString *m3u8 = FetchM3U8ViaM8tecURL(albumUrl);
        if (m3u8.length == 0) {
            m3u8 = FetchM3U8FromAppleWebHTML(albumUrl);
        }
        if (m3u8.length > 0) {
            WriteLog(@"找到 Apple Music 动态封面 (专辑 #%lu)", (unsigned long)(i + 1));
            NSString *mp4 = ResolveSingleMP4FromMasterM3U8(m3u8);
            if (mp4.length > 0) {
                WriteLog(@"解析到 Apple Music MP4 地址");
                return mp4;
            }
        }
    }

    // 兜底：通过 m8tec 搜索接口直接查询（原歌手、合辑 Various Artists、单曲名）
    NSString *searchM3u8 = nil;
    if (cleanAlbum.length > 0) {
        if (mainArtist.length > 0) {
            searchM3u8 = FetchM3U8ViaM8tecSearch(mainArtist, cleanAlbum);
        }
        if (searchM3u8.length == 0) {
            searchM3u8 = FetchM3U8ViaM8tecSearch(@"Various Artists", cleanAlbum);
        }
    }
    if (searchM3u8.length == 0 && mainArtist.length > 0 && cleanSong.length > 0) {
        searchM3u8 = FetchM3U8ViaM8tecSearch(mainArtist, cleanSong);
    }
    if (searchM3u8.length > 0) {
        WriteLog(@"找到 Apple Music 动态封面 (m8tec 搜索直 hit)");
        NSString *mp4 = ResolveSingleMP4FromMasterM3U8(searchM3u8);
        if (mp4.length > 0) {
            WriteLog(@"解析到 Apple Music MP4 地址");
            return mp4;
        }
    }

    WriteLog(@"Apple Music 已检查 %lu 张专辑，均无动态封面", (unsigned long)limit);
    return nil;
}

#pragma mark - 网易云 eapi 动态封面

static NSString *AES128ECBEncryptHex(NSString *plainText, NSString *keyStr) {
    NSData *plainData = [plainText dataUsingEncoding:NSUTF8StringEncoding];
    NSData *keyData = [keyStr dataUsingEncoding:NSUTF8StringEncoding];
    size_t outCapacity = plainData.length + kCCBlockSizeAES128;
    void *outBuf = malloc(outCapacity);
    if (!outBuf) return nil;

    size_t outLen = 0;
    CCCryptorStatus st = CCCrypt(kCCEncrypt, kCCAlgorithmAES128, kCCOptionPKCS7Padding | kCCOptionECBMode,
                                 keyData.bytes, kCCKeySizeAES128, NULL,
                                 plainData.bytes, plainData.length,
                                 outBuf, outCapacity, &outLen);
    if (st != kCCSuccess) {
        free(outBuf);
        return nil;
    }

    const unsigned char *bytes = (const unsigned char *)outBuf;
    NSMutableString *hex = [NSMutableString stringWithCapacity:outLen * 2];
    for (size_t i = 0; i < outLen; i++) {
        [hex appendFormat:@"%02X", bytes[i]];
    }
    free(outBuf);
    return hex;
}

static NSString *NetEaseEAPIParams(NSString *apiPath, NSDictionary *payload) {
    NSData *jsonData = [NSJSONSerialization dataWithJSONObject:payload ?: @{} options:0 error:nil];
    NSString *jsonStr = [[NSString alloc] initWithData:jsonData encoding:NSUTF8StringEncoding] ?: @"{}";
    NSString *signPlain = [NSString stringWithFormat:@"nobody%@use%@md5forencrypt", apiPath, jsonStr];
    NSString *sign = MD5Hex(signPlain);
    NSString *fullPlain = [NSString stringWithFormat:@"%@-36cd479b6b5-%@-36cd479b6b5-%@", apiPath, jsonStr, sign];
    return AES128ECBEncryptHex(fullPlain, @"e82ckenh8dichen8");
}

static NSString *FetchNetEaseDynamicCoverURL(NSString *songName, NSString *artistName) {
    NSString *musicU = CurrentMusicU();
    if (musicU.length == 0) {
        WriteLog(@"未找到 MUSIC_U，跳过网易云接口");
        return nil;
    }

    NSString *keyword = [NSString stringWithFormat:@"%@ %@", songName ?: @"", artistName ?: @""];
    keyword = [keyword stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (keyword.length == 0) return nil;

    NSString *cookieHeader = [NSString stringWithFormat:@"MUSIC_U=%@; os=iOS;", musicU];
    NSDictionary *headers = @{
        @"Cookie": cookieHeader,
        @"User-Agent": @"NeteaseMusic/9.0.0 (iPhone; iOS 18.0; Scale/3.00)"
    };

    NSString *searchParams = NetEaseEAPIParams(@"/api/cloudsearch/pc", @{
        @"s": keyword,
        @"type": @1,
        @"limit": @5,
        @"offset": @0
    });
    if (searchParams.length == 0) return nil;

    NSData *searchResp = SyncHTTPPostForm(@"https://interface.music.163.com/eapi/cloudsearch/pc",
                                          [NSString stringWithFormat:@"params=%@", searchParams],
                                          headers, 8.0);
    if (searchResp.length == 0) return nil;

    NSString *songID = nil;
    @try {
        NSDictionary *json = [NSJSONSerialization JSONObjectWithData:searchResp options:0 error:nil];
        NSArray *songs = json[@"result"][@"songs"];
        if ([songs isKindOfClass:[NSArray class]] && songs.count > 0) {
            NSDictionary *first = songs.firstObject;
            if ([first isKindOfClass:[NSDictionary class]] && first[@"id"]) {
                songID = [NSString stringWithFormat:@"%@", first[@"id"]];
            }
        }
    } @catch (__unused NSException *e) {}

    if (songID.length == 0) {
        WriteLog(@"网易云未匹配到 songID");
        return nil;
    }
    WriteLog(@"网易云匹配到 songID: %@", songID);

    NSString *coverParams = NetEaseEAPIParams(@"/api/songplay/dynamic-cover", @{
        @"songId": songID
    });
    if (coverParams.length == 0) return nil;

    NSData *coverResp = SyncHTTPPostForm(@"https://interface.music.163.com/eapi/songplay/dynamic-cover",
                                         [NSString stringWithFormat:@"params=%@", coverParams],
                                         headers, 8.0);
    if (coverResp.length == 0) return nil;

    @try {
        NSDictionary *json = [NSJSONSerialization JSONObjectWithData:coverResp options:0 error:nil];
        NSInteger code = [json[@"code"] integerValue];
        NSString *url = nil;
        id dataObj = json[@"data"];
        if ([dataObj isKindOfClass:[NSDictionary class]]) {
            if ([dataObj[@"videoPlayUrl"] isKindOfClass:[NSString class]]) {
                url = dataObj[@"videoPlayUrl"];
            } else if ([dataObj[@"coverUrl"] isKindOfClass:[NSString class]] && [dataObj[@"coverUrl"] containsString:@".mp4"]) {
                url = dataObj[@"coverUrl"];
            }
        }
        WriteLog(@"网易云接口返回 code=%ld, url=%@", (long)code, url.length > 0 ? url : @"空");
        return url.length > 0 ? url : nil;
    } @catch (__unused NSException *e) {
        return nil;
    }
}

#pragma mark - 视频 3:4 适配、首帧提取与 7 种随机动效合成

static UIImage *Extract3x4PreviewImage(NSString *mp4Path) {
    if (mp4Path.length > 0 && [[NSFileManager defaultManager] fileExistsAtPath:mp4Path]) {
        AVURLAsset *asset = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:mp4Path] options:nil];
        AVAssetImageGenerator *gen = [AVAssetImageGenerator assetImageGeneratorWithAsset:asset];
        gen.appliesPreferredTrackTransform = YES;
        gen.requestedTimeToleranceBefore = kCMTimeZero;
        gen.requestedTimeToleranceAfter = kCMTimeZero;
        NSError *err = nil;
        CGImageRef cgImg = [gen copyCGImageAtTime:kCMTimeZero actualTime:NULL error:&err];
        if (cgImg) {
            UIImage *img = [UIImage imageWithCGImage:cgImg];
            CGImageRelease(cgImg);
            if (img.size.width > 0 && img.size.height > 0) {
                WriteLog(@"从视频首帧提取预览图成功: %dx%d", (int)img.size.width, (int)img.size.height);
                return img;
            }
        }
    }
    UIGraphicsBeginImageContextWithOptions(CGSizeMake(540, 720), YES, 1.0);
    [[UIColor blackColor] setFill];
    UIRectFill(CGRectMake(0, 0, 540, 720));
    UIImage *fallback = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return fallback;
}

static BOOL EnsureVideo3x4Sync(NSString *rawPath, NSString *outPath) {
    if (![[NSFileManager defaultManager] fileExistsAtPath:rawPath]) return NO;
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:rawPath] options:nil];
    NSArray<AVAssetTrack *> *videoTracks = [asset tracksWithMediaType:AVMediaTypeVideo];
    AVAssetTrack *vTrack = videoTracks.firstObject;
    if (!vTrack) return NO;

    CGSize natSize = CGSizeApplyAffineTransform(vTrack.naturalSize, vTrack.preferredTransform);
    CGFloat srcW = fabs(natSize.width);
    CGFloat srcH = fabs(natSize.height);
    if (srcW < 10 || srcH < 10) return NO;

    CGFloat ratio = srcW / srcH;
    if (fabs(ratio - 0.75) < 0.02) {
        [[NSFileManager defaultManager] removeItemAtPath:outPath error:nil];
        BOOL copied = [[NSFileManager defaultManager] copyItemAtPath:rawPath toPath:outPath error:nil];
        if (copied) {
            WriteLog(@"视频已是 3:4 (%dx%d), 免裁切直接使用", (int)srcW, (int)srcH);
            return YES;
        }
    }

    WriteLog(@"原视频 %dx%d, 裁切至 3:4", (int)srcW, (int)srcH);
    CGFloat targetW = srcW;
    CGFloat targetH = srcH;
    if (ratio > 0.75) {
        targetW = floor(srcH * 0.75 / 2.0) * 2.0;
    } else {
        targetH = floor(srcW / 0.75 / 2.0) * 2.0;
    }

    AVMutableComposition *comp = [AVMutableComposition composition];
    AVMutableCompositionTrack *compTrack = [comp addMutableTrackWithMediaType:AVMediaTypeVideo preferredTrackID:kCMPersistentTrackID_Invalid];
    [compTrack insertTimeRange:CMTimeRangeMake(kCMTimeZero, asset.duration) ofTrack:vTrack atTime:kCMTimeZero error:nil];

    AVMutableVideoComposition *videoComp = [AVMutableVideoComposition videoComposition];
    videoComp.renderSize = CGSizeMake(targetW, targetH);
    videoComp.frameDuration = CMTimeMake(1, 30);

    AVMutableVideoCompositionInstruction *inst = [AVMutableVideoCompositionInstruction videoCompositionInstruction];
    inst.timeRange = CMTimeRangeMake(kCMTimeZero, asset.duration);

    AVMutableVideoCompositionLayerInstruction *layerInst = [AVMutableVideoCompositionLayerInstruction videoCompositionLayerInstructionWithAssetTrack:compTrack];
    CGAffineTransform t = vTrack.preferredTransform;
    CGRect transformedRect = CGRectApplyAffineTransform(CGRectMake(0, 0, vTrack.naturalSize.width, vTrack.naturalSize.height), t);
    CGFloat offsetX = -transformedRect.origin.x - (srcW - targetW) * 0.5;
    CGFloat offsetY = -transformedRect.origin.y - (srcH - targetH) * 0.5;
    t = CGAffineTransformConcat(t, CGAffineTransformMakeTranslation(offsetX, offsetY));
    [layerInst setTransform:t atTime:kCMTimeZero];

    inst.layerInstructions = @[layerInst];
    videoComp.instructions = @[inst];

    NSString *tmpOut = [outPath stringByAppendingString:@".tmp.mp4"];
    [[NSFileManager defaultManager] removeItemAtPath:tmpOut error:nil];
    [[NSFileManager defaultManager] removeItemAtPath:outPath error:nil];

    AVAssetExportSession *exporter = [[AVAssetExportSession alloc] initWithAsset:comp presetName:AVAssetExportPresetHighestQuality];
    exporter.videoComposition = videoComp;
    exporter.outputURL = [NSURL fileURLWithPath:tmpOut];
    exporter.outputFileType = AVFileTypeMPEG4;

    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [exporter exportAsynchronouslyWithCompletionHandler:^{
        dispatch_semaphore_signal(sem);
    }];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(25.0 * NSEC_PER_SEC)));

    if (exporter.status == AVAssetExportSessionStatusCompleted && [[NSFileManager defaultManager] fileExistsAtPath:tmpOut]) {
        [[NSFileManager defaultManager] moveItemAtPath:tmpOut toPath:outPath error:nil];
        WriteLog(@"视频裁切导出成功");
        return YES;
    }
    [[NSFileManager defaultManager] removeItemAtPath:tmpOut error:nil];
    WriteLog(@"视频裁切导出失败 status=%ld", (long)exporter.status);
    return NO;
}

static UIImage *MakeAspectFillImage(UIImage *src, CGSize targetSize) {
    UIGraphicsBeginImageContextWithOptions(targetSize, YES, 1.0);
    CGFloat imgW = MAX(src.size.width, 1.0);
    CGFloat imgH = MAX(src.size.height, 1.0);
    CGFloat scale = MAX(targetSize.width / imgW, targetSize.height / imgH);
    CGFloat drawW = imgW * scale;
    CGFloat drawH = imgH * scale;
    [src drawInRect:CGRectMake((targetSize.width - drawW) * 0.5, (targetSize.height - drawH) * 0.5, drawW, drawH)];
    UIImage *out = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return out;
}

static UIImage *MakeBlurredBackdropImage(UIImage *src, CGSize targetSize) {
    CGFloat padW = targetSize.width * 1.25;
    CGFloat padH = targetSize.height * 1.25;
    UIImage *expanded = MakeAspectFillImage(src, CGSizeMake(padW, padH));

    UIImage *blurred = nil;
    static dispatch_once_t ciOnce;
    dispatch_once(&ciOnce, ^{
        dlopen("/System/Library/Frameworks/CoreImage.framework/CoreImage", RTLD_LAZY);
    });
    Class ciImageCls = NSClassFromString(@"CIImage");
    Class ciFilterCls = NSClassFromString(@"CIFilter");
    Class ciContextCls = NSClassFromString(@"CIContext");

    if (ciImageCls && ciFilterCls && ciContextCls && expanded.CGImage) {
        id ciInput = ((id (*)(id, SEL, CGImageRef))objc_msgSend)((id)ciImageCls, NSSelectorFromString(@"imageWithCGImage:"), expanded.CGImage);
        id filter = ((id (*)(id, SEL, NSString *))objc_msgSend)((id)ciFilterCls, NSSelectorFromString(@"filterWithName:"), @"CIGaussianBlur");
        if (ciInput && filter) {
            [filter setValue:ciInput forKey:@"inputImage"];
            [filter setValue:@(32.0) forKey:@"inputRadius"];
            id ciOutput = [filter valueForKey:@"outputImage"];
            id ctx = ((id (*)(id, SEL, id))objc_msgSend)((id)ciContextCls, NSSelectorFromString(@"contextWithOptions:"), nil);
            if (ciOutput && ctx) {
                CGRect cropRect = CGRectMake((padW - targetSize.width) * 0.5,
                                             (padH - targetSize.height) * 0.5,
                                             targetSize.width,
                                             targetSize.height);
                CGImageRef cgOut = ((CGImageRef (*)(id, SEL, id, CGRect))objc_msgSend)(ctx, NSSelectorFromString(@"createCGImage:fromRect:"), ciOutput, cropRect);
                if (cgOut) {
                    blurred = [UIImage imageWithCGImage:cgOut];
                    CGImageRelease(cgOut);
                }
            }
        }
    }

    if (!blurred) {
        blurred = MakeAspectFillImage(src, targetSize);
    }

    UIGraphicsBeginImageContextWithOptions(targetSize, YES, 1.0);
    [blurred drawInRect:CGRectMake(0, 0, targetSize.width, targetSize.height)];
    [[UIColor colorWithWhite:0.0 alpha:0.28] setFill];
    UIRectFillUsingBlendMode(CGRectMake(0, 0, targetSize.width, targetSize.height), kCGBlendModeNormal);
    UIImage *out = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return out;
}

static UIImage *MakeFloatingCardImage(UIImage *src, CGFloat cardSize, CGFloat canvasSize) {
    UIGraphicsBeginImageContextWithOptions(CGSizeMake(canvasSize, canvasSize), NO, 1.0);
    CGContextRef ctx = UIGraphicsGetCurrentContext();

    CGFloat origin = (canvasSize - cardSize) * 0.5;
    CGRect cardRect = CGRectMake(origin, origin, cardSize, cardSize);
    UIBezierPath *path = [UIBezierPath bezierPathWithRoundedRect:cardRect cornerRadius:26.0];

    CGContextSaveGState(ctx);
    CGContextSetShadowWithColor(ctx, CGSizeMake(0, 14), 24.0, [UIColor colorWithWhite:0.0 alpha:0.55].CGColor);
    [[UIColor blackColor] setFill];
    [path fill];
    CGContextRestoreGState(ctx);

    CGContextSaveGState(ctx);
    [path addClip];
    CGFloat imgW = MAX(src.size.width, 1.0);
    CGFloat imgH = MAX(src.size.height, 1.0);
    CGFloat fillScale = MAX(cardSize / imgW, cardSize / imgH);
    CGFloat drawW = imgW * fillScale;
    CGFloat drawH = imgH * fillScale;
    [src drawInRect:CGRectMake(CGRectGetMidX(cardRect) - drawW * 0.5, CGRectGetMidY(cardRect) - drawH * 0.5, drawW, drawH)];
    CGContextRestoreGState(ctx);

    [[UIColor colorWithWhite:1.0 alpha:0.18] setStroke];
    path.lineWidth = 1.5;
    [path stroke];

    UIImage *out = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return out;
}

typedef NS_ENUM(NSInteger, CodaDynamicStyle) {
    CodaDynamicStyleBreathing = 0,
    CodaDynamicStylePendulumCard = 1,
    CodaDynamicStyleFloatingCard = 2,
    CodaDynamicStyleShimmerSweep = 3,
    CodaDynamicStyleHaloPulse = 4,
    CodaDynamicStylePanoramicPan = 5,
    CodaDynamicStyleCinemaVignette = 6,
    CodaDynamicStyleFullscreenStatic = 7
};

static BOOL GenerateRandomDynamicVideoSync(UIImage *coverImage, NSString *outPath) {
    if (!coverImage || !coverImage.CGImage || outPath.length == 0) return NO;

    static void *cvHandle = NULL;
    static int32_t (*pPoolCreate)(CFAllocatorRef, CVPixelBufferPoolRef, CVPixelBufferRef *) = NULL;
    static int32_t (*pLock)(CVPixelBufferRef, uint64_t) = NULL;
    static int32_t (*pUnlock)(CVPixelBufferRef, uint64_t) = NULL;
    static void *(*pGetBase)(CVPixelBufferRef) = NULL;
    static size_t (*pGetBytesPerRow)(CVPixelBufferRef) = NULL;
    static void (*pRelease)(CVPixelBufferRef) = NULL;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        cvHandle = dlopen("/System/Library/Frameworks/CoreVideo.framework/CoreVideo", RTLD_LAZY);
        pPoolCreate = dlsym(RTLD_DEFAULT, "CVPixelBufferPoolCreatePixelBuffer");
        pLock = dlsym(RTLD_DEFAULT, "CVPixelBufferLockBaseAddress");
        pUnlock = dlsym(RTLD_DEFAULT, "CVPixelBufferUnlockBaseAddress");
        pGetBase = dlsym(RTLD_DEFAULT, "CVPixelBufferGetBaseAddress");
        pGetBytesPerRow = dlsym(RTLD_DEFAULT, "CVPixelBufferGetBytesPerRow");
        pRelease = dlsym(RTLD_DEFAULT, "CVPixelBufferRelease");
    });
    if (!pPoolCreate || !pLock || !pUnlock || !pGetBase || !pGetBytesPerRow || !pRelease) {
        WriteLog(@"CoreVideo 符号解析失败，跳过动态合成");
        return NO;
    }

    NSInteger selected = CDCSelectStyle();
    if (selected < 0) {
        WriteLog(@"合成动效已关闭或随机池为空，跳过合成");
        return NO;
    }
    CodaDynamicStyle style = (CodaDynamicStyle)selected;
    NSString *styleName = CDCStyleNames()[(NSUInteger)style];
    BOOL isStatic = (style == CodaDynamicStyleFullscreenStatic);

    // 全屏静态出 1080x1440 保清晰度；其余合成动效保持 540x720
    const NSInteger width = isStatic ? 1080 : 540;
    const NSInteger height = isStatic ? 1440 : 720;
    const NSInteger fps = 30;
    const NSInteger cycleFrames = 180;                       // 动效一个周期 6 秒
    const NSInteger totalFrames = isStatic ? 60 : cycleFrames * 4; // 静态 2 秒；动效 24 秒

    NSString *tmpOut = [outPath stringByAppendingString:@".fx.tmp.mp4"];
    [[NSFileManager defaultManager] removeItemAtPath:tmpOut error:nil];
    [[NSFileManager defaultManager] removeItemAtPath:outPath error:nil];

    NSError *writerErr = nil;
    AVAssetWriter *writer = [AVAssetWriter assetWriterWithURL:[NSURL fileURLWithPath:tmpOut] fileType:AVFileTypeMPEG4 error:&writerErr];
    if (!writer || writerErr) return NO;

    NSDictionary *videoSettings = @{
        AVVideoCodecKey: AVVideoCodecTypeH264,
        AVVideoWidthKey: @(width),
        AVVideoHeightKey: @(height),
        AVVideoCompressionPropertiesKey: @{
            AVVideoAverageBitRateKey: @(isStatic ? 8000000 : 2400000),
            AVVideoMaxKeyFrameIntervalKey: @(30)
        }
    };
    AVAssetWriterInput *writerInput = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo outputSettings:videoSettings];
    writerInput.expectsMediaDataInRealTime = NO;

    NSDictionary *pbAttrs = @{
        @"PixelFormatType": @(kCVPixelFormatType_32BGRA),
        @"Width": @(width),
        @"Height": @(height),
        @"CGImageCompatibility": @YES,
        @"CGBitmapContextCompatibility": @YES
    };
    AVAssetWriterInputPixelBufferAdaptor *adaptor = [AVAssetWriterInputPixelBufferAdaptor assetWriterInputPixelBufferAdaptorWithAssetWriterInput:writerInput sourcePixelBufferAttributes:pbAttrs];

    if (![writer canAddInput:writerInput]) return NO;
    [writer addInput:writerInput];
    if (![writer startWriting]) return NO;
    [writer startSessionAtSourceTime:kCMTimeZero];

    UIImage *fullCoverImg = nil;
    UIImage *backdropImg = nil;
    UIImage *cardImg = nil;

    if (isStatic) {
        // 整张封面完整显示（不模糊），上下用封面高斯模糊延伸补满，封面上下边缘羽化过渡
        // 模糊背景在 540x720 生成再放大，模糊更柔
        UIImage *blurBg = MakeBlurredBackdropImage(coverImage, CGSizeMake(540, 720));
        UIGraphicsBeginImageContextWithOptions(CGSizeMake(width, height), YES, 1.0);
        CGContextRef cctx = UIGraphicsGetCurrentContext();
        CGContextSetInterpolationQuality(cctx, kCGInterpolationHigh);
        if (blurBg.CGImage) {
            CGContextSaveGState(cctx);
            CGContextTranslateCTM(cctx, 0, height);
            CGContextScaleCTM(cctx, 1.0, -1.0);
            CGContextDrawImage(cctx, CGRectMake(0, 0, width, height), blurBg.CGImage);
            CGContextRestoreGState(cctx);
        }
        CGFloat coverH = (CGFloat)width * coverImage.size.height / MAX(coverImage.size.width, 1.0);
        if (coverH > height) coverH = height;
        CGFloat topY = ((CGFloat)height - coverH) * 0.5;
        CGRect coverRect = CGRectMake(0, topY, width, coverH);
        // 羽化蒙版：上下各 feather 像素渐变
        CGFloat feather = MIN(180.0, coverH * 0.12);
        CGColorSpaceRef graySpace = CGColorSpaceCreateDeviceGray();
        CGContextRef maskCtx = CGBitmapContextCreate(NULL, width, (size_t)coverH, 8, 0, graySpace, kCGImageAlphaNone);
        if (maskCtx) {
            CGFloat locs[] = {0.0, feather / coverH, 1.0 - feather / coverH, 1.0};
            CGFloat comps[] = {0.0, 1.0, 1.0, 0.0};
            CGFunctionRef fn = NULL;
            CGShadingRef shading = NULL;
            // 用逐行填充实现渐变，避免 CGFunction 回调
            for (NSInteger y = 0; y < (NSInteger)coverH; y++) {
                CGFloat a = 1.0;
                if (y < feather) a = (CGFloat)y / feather;
                else if (y > coverH - feather) a = (CGFloat)(coverH - y) / feather;
                a = a * a * (3.0 - 2.0 * a); // smoothstep
                CGContextSetGrayFillColor(maskCtx, a, 1.0);
                CGContextFillRect(maskCtx, CGRectMake(0, y, width, 1));
            }
            (void)locs; (void)comps; (void)fn; (void)shading;
            CGImageRef maskImg = CGBitmapContextCreateImage(maskCtx);
            if (maskImg) {
                CGContextSaveGState(cctx);
                CGContextClipToMask(cctx, coverRect, maskImg);
                [coverImage drawInRect:coverRect];
                CGContextRestoreGState(cctx);
                CGImageRelease(maskImg);
            } else {
                [coverImage drawInRect:coverRect];
            }
            CGContextRelease(maskCtx);
        } else {
            [coverImage drawInRect:coverRect];
        }
        CGColorSpaceRelease(graySpace);
        fullCoverImg = UIGraphicsGetImageFromCurrentImageContext();
        UIGraphicsEndImageContext();
    } else if (style == CodaDynamicStyleBreathing ||
        style == CodaDynamicStyleShimmerSweep ||
        style == CodaDynamicStylePanoramicPan ||
        style == CodaDynamicStyleCinemaVignette) {
        fullCoverImg = MakeAspectFillImage(coverImage, CGSizeMake(width, height));
    } else {
        backdropImg = MakeBlurredBackdropImage(coverImage, CGSizeMake(width, height));
        cardImg = MakeFloatingCardImage(coverImage, 400.0, 480.0);
    }

    CGColorSpaceRef colorSpace = CGColorSpaceCreateDeviceRGB();
    CGBitmapInfo bitmapInfo = kCGBitmapByteOrder32Little | kCGImageAlphaPremultipliedFirst;

    CGGradientRef shimmerGradient = NULL;
    CGGradientRef haloGradient = NULL;
    CGGradientRef vignetteGradient = NULL;

    if (style == CodaDynamicStyleShimmerSweep) {
        NSArray *colors = @[
            (__bridge id)[UIColor colorWithWhite:1.0 alpha:0.0].CGColor,
            (__bridge id)[UIColor colorWithWhite:1.0 alpha:0.24].CGColor,
            (__bridge id)[UIColor colorWithWhite:1.0 alpha:0.0].CGColor
        ];
        CGFloat locs[] = {0.0, 0.5, 1.0};
        shimmerGradient = CGGradientCreateWithColors(colorSpace, (__bridge CFArrayRef)colors, locs);
    } else if (style == CodaDynamicStyleHaloPulse) {
        NSArray *colors = @[
            (__bridge id)[UIColor colorWithWhite:1.0 alpha:0.42].CGColor,
            (__bridge id)[UIColor colorWithWhite:1.0 alpha:0.14].CGColor,
            (__bridge id)[UIColor colorWithWhite:1.0 alpha:0.0].CGColor
        ];
        CGFloat locs[] = {0.0, 0.55, 1.0};
        haloGradient = CGGradientCreateWithColors(colorSpace, (__bridge CFArrayRef)colors, locs);
    } else if (style == CodaDynamicStyleCinemaVignette) {
        NSArray *colors = @[
            (__bridge id)[UIColor colorWithWhite:0.0 alpha:0.0].CGColor,
            (__bridge id)[UIColor colorWithWhite:0.0 alpha:0.18].CGColor,
            (__bridge id)[UIColor colorWithWhite:0.0 alpha:0.56].CGColor
        ];
        CGFloat locs[] = {0.0, 0.62, 1.0};
        vignetteGradient = CGGradientCreateWithColors(colorSpace, (__bridge CFArrayRef)colors, locs);
    }

    BOOL failed = NO;
    for (NSInteger i = 0; i < totalFrames; i++) {
        @autoreleasepool {
            int waitCount = 0;
            while (!writerInput.readyForMoreMediaData && waitCount < 400) {
                [NSThread sleepForTimeInterval:0.005];
                waitCount++;
            }
            if (!writerInput.readyForMoreMediaData) {
                failed = YES;
                break;
            }

            CVPixelBufferRef pb = NULL;
            if (pPoolCreate(kCFAllocatorDefault, adaptor.pixelBufferPool, &pb) != 0 || !pb) {
                failed = YES;
                break;
            }

            pLock(pb, 0);
            void *baseAddress = pGetBase(pb);
            size_t bytesPerRow = pGetBytesPerRow(pb);
            CGContextRef ctx = CGBitmapContextCreate(baseAddress, width, height, 8, bytesPerRow, colorSpace, bitmapInfo);
            if (ctx) {
                double t = (double)(i % cycleFrames) / (double)cycleFrames;
                double wave = 0.5 - 0.5 * cos(2.0 * M_PI * t);
                CGPoint center = CGPointMake((CGFloat)width * 0.5, (CGFloat)height * 0.5);
                CGContextSetInterpolationQuality(ctx, kCGInterpolationMedium);

                if (isStatic && fullCoverImg.CGImage) {
                    CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
                    CGContextDrawImage(ctx, CGRectMake(0, 0, width, height), fullCoverImg.CGImage);
                } else if (style == CodaDynamicStyleBreathing && fullCoverImg.CGImage) {
                    CGFloat scale = 1.0 + 0.07 * (CGFloat)wave;
                    CGFloat drawW = (CGFloat)width * scale;
                    CGFloat drawH = (CGFloat)height * scale;
                    CGRect drawRect = CGRectMake(((CGFloat)width - drawW) * 0.5, ((CGFloat)height - drawH) * 0.5, drawW, drawH);
                    CGContextDrawImage(ctx, drawRect, fullCoverImg.CGImage);

                } else if (style == CodaDynamicStylePendulumCard && backdropImg.CGImage && cardImg.CGImage) {
                    CGContextDrawImage(ctx, CGRectMake(0, 0, width, height), backdropImg.CGImage);
                    CGFloat angle = (CGFloat)((2.5 * M_PI / 180.0) * sin(2.0 * M_PI * t));
                    CGFloat dy = (CGFloat)(6.0 * sin(4.0 * M_PI * t));
                    CGFloat cSize = 472.0;
                    CGContextSaveGState(ctx);
                    CGContextTranslateCTM(ctx, center.x, center.y + dy);
                    CGContextRotateCTM(ctx, angle);
                    CGContextDrawImage(ctx, CGRectMake(-cSize * 0.5, -cSize * 0.5, cSize, cSize), cardImg.CGImage);
                    CGContextRestoreGState(ctx);

                } else if (style == CodaDynamicStyleFloatingCard && backdropImg.CGImage && cardImg.CGImage) {
                    CGContextDrawImage(ctx, CGRectMake(0, 0, width, height), backdropImg.CGImage);
                    CGFloat dx = (CGFloat)(8.0 * sin(2.0 * M_PI * t));
                    CGFloat dy = (CGFloat)(12.0 * cos(2.0 * M_PI * t));
                    CGFloat scale = 1.0 + 0.035 * (CGFloat)wave;
                    CGFloat cSize = 480.0 * scale;
                    CGRect drawRect = CGRectMake(((CGFloat)width - cSize) * 0.5 + dx, ((CGFloat)height - cSize) * 0.5 + dy, cSize, cSize);
                    CGContextDrawImage(ctx, drawRect, cardImg.CGImage);

                } else if (style == CodaDynamicStyleShimmerSweep && fullCoverImg.CGImage) {
                    CGFloat scale = 1.0 + 0.04 * (CGFloat)wave;
                    CGFloat drawW = (CGFloat)width * scale;
                    CGFloat drawH = (CGFloat)height * scale;
                    CGRect drawRect = CGRectMake(((CGFloat)width - drawW) * 0.5, ((CGFloat)height - drawH) * 0.5, drawW, drawH);
                    CGContextDrawImage(ctx, drawRect, fullCoverImg.CGImage);

                    if (shimmerGradient && t < 0.75) {
                        double p = t / 0.75;
                        CGFloat offset = (CGFloat)(-450.0 + p * 1450.0);
                        CGPoint startPt = CGPointMake(offset - 160.0, offset - 220.0);
                        CGPoint endPt = CGPointMake(offset + 160.0, offset + 220.0);
                        CGContextDrawLinearGradient(ctx, shimmerGradient, startPt, endPt, 0);
                    }

                } else if (style == CodaDynamicStyleHaloPulse && backdropImg.CGImage && cardImg.CGImage) {
                    CGContextDrawImage(ctx, CGRectMake(0, 0, width, height), backdropImg.CGImage);
                    if (haloGradient) {
                        CGFloat glowRadius = 215.0 + 95.0 * (CGFloat)wave;
                        CGContextDrawRadialGradient(ctx, haloGradient, center, 80.0, center, glowRadius, 0);
                    }
                    CGFloat scale = 1.0 + 0.03 * (CGFloat)wave;
                    CGFloat cSize = 468.0 * scale;
                    CGRect drawRect = CGRectMake(((CGFloat)width - cSize) * 0.5, ((CGFloat)height - cSize) * 0.5, cSize, cSize);
                    CGContextDrawImage(ctx, drawRect, cardImg.CGImage);

                } else if (style == CodaDynamicStylePanoramicPan && fullCoverImg.CGImage) {
                    CGFloat scale = 1.14;
                    CGFloat drawW = (CGFloat)width * scale;
                    CGFloat drawH = (CGFloat)height * scale;
                    CGFloat maxX = (drawW - (CGFloat)width) * 0.45;
                    CGFloat maxY = (drawH - (CGFloat)height) * 0.42;
                    CGFloat dx = (CGFloat)(maxX * sin(2.0 * M_PI * t));
                    CGFloat dy = (CGFloat)(maxY * sin(4.0 * M_PI * t) * 0.65);
                    CGRect drawRect = CGRectMake(((CGFloat)width - drawW) * 0.5 + dx, ((CGFloat)height - drawH) * 0.5 + dy, drawW, drawH);
                    CGContextDrawImage(ctx, drawRect, fullCoverImg.CGImage);

                } else if (style == CodaDynamicStyleCinemaVignette && fullCoverImg.CGImage) {
                    CGFloat scale = 1.0 + 0.06 * (CGFloat)wave;
                    CGFloat drawW = (CGFloat)width * scale;
                    CGFloat drawH = (CGFloat)height * scale;
                    CGRect drawRect = CGRectMake(((CGFloat)width - drawW) * 0.5, ((CGFloat)height - drawH) * 0.5, drawW, drawH);
                    CGContextDrawImage(ctx, drawRect, fullCoverImg.CGImage);
                    if (vignetteGradient) {
                        CGFloat outerR = 440.0 + 55.0 * (CGFloat)(1.0 - wave);
                        CGContextDrawRadialGradient(ctx, vignetteGradient, center, 150.0, center, outerR, kCGGradientDrawsAfterEndLocation);
                    }
                }
                CGContextRelease(ctx);
            }
            pUnlock(pb, 0);

            CMTime pts = CMTimeMake(i, (int32_t)fps);
            BOOL appended = [adaptor appendPixelBuffer:pb withPresentationTime:pts];
            pRelease(pb);
            if (!appended) {
                failed = YES;
                break;
            }
        }
    }

    if (shimmerGradient) CGGradientRelease(shimmerGradient);
    if (haloGradient) CGGradientRelease(haloGradient);
    if (vignetteGradient) CGGradientRelease(vignetteGradient);
    CGColorSpaceRelease(colorSpace);

    if (failed) {
        [writer cancelWriting];
        [[NSFileManager defaultManager] removeItemAtPath:tmpOut error:nil];
        return NO;
    }

    [writerInput markAsFinished];

    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [writer finishWritingWithCompletionHandler:^{
        dispatch_semaphore_signal(sem);
    }];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(15.0 * NSEC_PER_SEC)));

    if (writer.status == AVAssetWriterStatusCompleted && [[NSFileManager defaultManager] fileExistsAtPath:tmpOut]) {
        [[NSFileManager defaultManager] moveItemAtPath:tmpOut toPath:outPath error:nil];
        WriteLog(@"静态封面合成 [%@] 生成成功: %ldx%ld", styleName, (long)width, (long)height);
        return YES;
    }

    [[NSFileManager defaultManager] removeItemAtPath:tmpOut error:nil];
    WriteLog(@"静态封面随机动效 [%@] 生成失败 status=%ld", styleName, (long)writer.status);
    return NO;
}

#pragma mark - 锁屏动态封面注入

static id BuildAnimatedArtworkWithFile(NSString *mp4Path, UIImage *previewImage) {
    Class cls = NSClassFromString(@"MPMediaItemAnimatedArtwork");
    if (!cls || mp4Path.length == 0 || !previewImage) return nil;

    NSString *artworkID = [NSString stringWithFormat:@"coda_%@", MD5Hex(mp4Path)];
    NSURL *fileURL = [NSURL fileURLWithPath:mp4Path];

    id obj = [cls alloc];
    SEL initSel = NSSelectorFromString(@"initWithArtworkID:previewImageRequestHandler:videoAssetFileURLRequestHandler:");
    if (![obj respondsToSelector:initSel]) return nil;

    id (^previewHandler)(CGSize, void (^)(UIImage * _Nullable)) = ^id(CGSize requestedSize, void (^completion)(UIImage * _Nullable)) {
        WriteLog(@"系统请求预览图 size=%dx%d, 返回=%dx%d",
                 (int)requestedSize.width, (int)requestedSize.height,
                 (int)previewImage.size.width, (int)previewImage.size.height);
        if (completion) completion(previewImage);
        return nil;
    };

    id (^videoHandler)(CGSize, void (^)(NSURL * _Nullable)) = ^id(CGSize requestedSize, void (^completion)(NSURL * _Nullable)) {
        BOOL exists = [[NSFileManager defaultManager] fileExistsAtPath:mp4Path];
        WriteLog(@"系统请求视频文件 exists=%d, path=%@", exists ? 1 : 0, mp4Path.lastPathComponent);
        if (completion) completion(exists ? fileURL : nil);
        return nil;
    };

    return ((id (*)(id, SEL, NSString *, id, id))objc_msgSend)(obj, initSel, artworkID, previewHandler, videoHandler);
}

static void InjectAnimatedArtworkIntoCenter(id animatedArtwork, NSUInteger expectedGen) {
    if (!animatedArtwork) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        @synchronized(gStateLock) {
            if (expectedGen != gPlaybackGeneration || !gLastNowPlayingInfo) return;
        }
        NSMutableDictionary *mutableInfo = [gLastNowPlayingInfo mutableCopy];
        mutableInfo[@"MPNowPlayingInfoProperty3x4AnimatedArtwork"] = animatedArtwork;
        MPNowPlayingInfoCenter *center = [MPNowPlayingInfoCenter defaultCenter];
        center.nowPlayingInfo = mutableInfo;
        WriteLog(@"已注入锁屏动态封面 (isDefault=1): MPNowPlayingInfoProperty3x4AnimatedArtwork");
    });
}

#pragma mark - 主流程调度

static void ProcessCoverForSong(NSString *songName, NSString *artistName, NSString *albumName, NSString *songKey, UIImage *staticCover, NSUInteger gen) {
    NSString *cacheKey = MD5Hex(songKey);
    NSString *officialMp4Path = [CacheDirectoryPath() stringByAppendingPathComponent:[NSString stringWithFormat:@"%@_3x4.mp4", cacheKey]];
    NSString *fxMp4Path = [CacheDirectoryPath() stringByAppendingPathComponent:[NSString stringWithFormat:@"%@_v6_%@_fx_3x4.mp4", cacheKey, CDCStyleConfigSignature()]];

    if ([[NSFileManager defaultManager] fileExistsAtPath:officialMp4Path]) {
        WriteLog(@"命中本地视频缓存");
        TouchCacheFile(officialMp4Path);
        UIImage *preview = Extract3x4PreviewImage(officialMp4Path);
        id animated = BuildAnimatedArtworkWithFile(officialMp4Path, preview);
        if (animated) {
            @synchronized(gStateLock) {
                gAnimatedArtworkCache[songKey] = animated;
                [gInFlightSongs removeObject:songKey];
            }
            InjectAnimatedArtworkIntoCenter(animated, gen);
            return;
        }
    }

    BOOL alreadyCheckedNoOfficial = NO;
    @synchronized(gStateLock) {
        alreadyCheckedNoOfficial = [gNoOfficialVideoSongs containsObject:songKey];
    }

    if (!alreadyCheckedNoOfficial) {
        NSString *mp4Url = FetchAppleMusicMP4URL(songName, artistName, albumName);
        NSString *sourceName = @"Apple Music";

        if (mp4Url.length == 0) {
            mp4Url = FetchNetEaseDynamicCoverURL(songName, artistName);
            sourceName = @"网易云";
        }

        if (mp4Url.length > 0) {
            NSInteger status = 0;
            NSData *videoData = SyncHTTPGet(mp4Url, nil, 25.0, &status, nil);
            if (status == 200 && videoData.length > 1024) {
                WriteLog(@"%@ 视频下载成功", sourceName);
                NSString *rawPath = [CacheDirectoryPath() stringByAppendingPathComponent:[NSString stringWithFormat:@"%@_raw.mp4", cacheKey]];
                [videoData writeToFile:rawPath atomically:YES];
                BOOL ok = EnsureVideo3x4Sync(rawPath, officialMp4Path);
                [[NSFileManager defaultManager] removeItemAtPath:rawPath error:nil];

                if (ok) {
                    TouchCacheFile(officialMp4Path);
                    CleanupVideoCacheIfNeeded(NO);
                    UIImage *preview = Extract3x4PreviewImage(officialMp4Path);
                    id animated = BuildAnimatedArtworkWithFile(officialMp4Path, preview);
                    if (animated) {
                        @synchronized(gStateLock) {
                            gAnimatedArtworkCache[songKey] = animated;
                            [gInFlightSongs removeObject:songKey];
                        }
                        InjectAnimatedArtworkIntoCenter(animated, gen);
                        return;
                    }
                }
            } else {
                WriteLog(@"%@ 视频下载失败 status=%ld len=%lu", sourceName, (long)status, (unsigned long)videoData.length);
            }
        }

        @synchronized(gStateLock) {
            [gNoOfficialVideoSongs addObject:songKey];
        }
    }

    if (staticCover) {
        BOOL hasFx = [[NSFileManager defaultManager] fileExistsAtPath:fxMp4Path];
        if (hasFx) {
            WriteLog(@"命中本地随机动效缓存");
            TouchCacheFile(fxMp4Path);
        } else {
            hasFx = GenerateRandomDynamicVideoSync(staticCover, fxMp4Path);
            if (hasFx) {
                TouchCacheFile(fxMp4Path);
                CleanupVideoCacheIfNeeded(NO);
            }
        }
        if (hasFx) {
            UIImage *preview = Extract3x4PreviewImage(fxMp4Path);
            id animated = BuildAnimatedArtworkWithFile(fxMp4Path, preview);
            if (animated) {
                @synchronized(gStateLock) {
                    gAnimatedArtworkCache[songKey] = animated;
                    [gInFlightSongs removeObject:songKey];
                }
                InjectAnimatedArtworkIntoCenter(animated, gen);
                return;
            }
        }
    }

    @synchronized(gStateLock) {
        if (staticCover) {
            gAnimatedArtworkCache[songKey] = [NSNull null];
        }
        [gInFlightSongs removeObject:songKey];
    }
}

#pragma mark - Hook MPNowPlayingInfoCenter

static IMP orig_setNowPlayingInfo = NULL;
static void hooked_setNowPlayingInfo(id self, SEL _cmd, NSDictionary *info) {
    if (![info isKindOfClass:[NSDictionary class]]) {
        if (orig_setNowPlayingInfo) {
            ((void (*)(id, SEL, NSDictionary *))orig_setNowPlayingInfo)(self, _cmd, info);
        }
        return;
    }

    NSString *title = [info[MPMediaItemPropertyTitle] isKindOfClass:[NSString class]] ? info[MPMediaItemPropertyTitle] : @"";
    NSString *artist = [info[MPMediaItemPropertyArtist] isKindOfClass:[NSString class]] ? info[MPMediaItemPropertyArtist] : @"";
    NSString *album = [info[MPMediaItemPropertyAlbumTitle] isKindOfClass:[NSString class]] ? info[MPMediaItemPropertyAlbumTitle] : @"";

    NSString *songName = title;
    NSString *artistName = artist;
    NSRange dotRange = [artist rangeOfString:@" · "];
    if (dotRange.location != NSNotFound) {
        songName = [[artist substringToIndex:dotRange.location] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        artistName = [[artist substringFromIndex:dotRange.location + dotRange.length] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    }

    NSString *songKey = [NSString stringWithFormat:@"%@|%@", songName ?: @"", artistName ?: @""];
    NSMutableDictionary *modifiedInfo = [info mutableCopy];
    BOOL shouldTriggerAsync = NO;
    NSUInteger activeGen = 0;

    @synchronized(gStateLock) {
        gLastNowPlayingInfo = [info copy];
        if (![gLastObservedSongKey isEqualToString:songKey] && songName.length > 0) {
            gLastObservedSongKey = [songKey copy];
            gPlaybackGeneration++;
            WriteLog(@"检测到切歌: %@", songKey);
        }
        activeGen = gPlaybackGeneration;

        id cached = gAnimatedArtworkCache[songKey];
        if (cached && cached != [NSNull null]) {
            modifiedInfo[@"MPNowPlayingInfoProperty3x4AnimatedArtwork"] = cached;
        } else if (cached == nil && songName.length > 0 && ![gInFlightSongs containsObject:songKey]) {
            [gInFlightSongs addObject:songKey];
            shouldTriggerAsync = YES;
        }
    }

    if (orig_setNowPlayingInfo) {
        ((void (*)(id, SEL, NSDictionary *))orig_setNowPlayingInfo)(self, _cmd, modifiedInfo);
    }

    if (shouldTriggerAsync) {
        UIImage *staticCover = nil;
        @try {
            MPMediaItemArtwork *artwork = info[MPMediaItemPropertyArtwork];
            if ([artwork respondsToSelector:@selector(imageWithSize:)]) {
                staticCover = [artwork imageWithSize:CGSizeMake(720, 720)];
            }
        } @catch (__unused NSException *e) {}

        dispatch_async(gWorkQueue, ^{
            ProcessCoverForSong(songName, artistName, album, songKey, staticCover, activeGen);
        });
    }
}


#pragma mark - 设置页（v1.0.6-mod）

@interface CodaDynamicCoverSettingsVC : UITableViewController
@end

@implementation CodaDynamicCoverSettingsVC
- (instancetype)init {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self) self.title = @"动态封面";
    return self;
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.navigationItem.largeTitleDisplayMode = UINavigationItemLargeTitleDisplayModeNever;
}
- (void)cdcChanged {
    @synchronized(gStateLock) {
        [gAnimatedArtworkCache removeAllObjects];
    }
    [self.tableView reloadData];
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView { return 3; }
- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (section == 0) return 3;
    return kCDCStyleCount;
}
- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    if (section == 0) return @"合成动效（官方动态封面取不到时）";
    if (section == 1) return @"固定样式";
    return @"随机池开关";
}
- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == 0) return @"获取顺序不变：先 Apple Music，再网易云，都没有才用合成动效。关闭合成后，没有官方动态封面的歌显示静态封面。改设置后切歌生效。";
    if (section == 2) return @"随机模式只从开着的样式里抽，全部关掉等于不合成。";
    return nil;
}
- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"cdc"];
    if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"cdc"];
    cell.accessoryView = nil;
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    if (indexPath.section == 0) {
        NSArray *titles = @[@"随机样式", @"固定一种样式", @"关闭合成动效"];
        NSArray *details = @[@"从随机池里抽一种", @"每首歌都用下面选的那种", @"只用官方动态封面"];
        cell.textLabel.text = titles[indexPath.row];
        cell.detailTextLabel.text = details[indexPath.row];
        if (CDCStyleMode() == indexPath.row) cell.accessoryType = UITableViewCellAccessoryCheckmark;
    } else if (indexPath.section == 1) {
        cell.textLabel.text = CDCStyleNames()[indexPath.row];
        cell.detailTextLabel.text = nil;
        if (CDCFixedStyle() == indexPath.row) cell.accessoryType = UITableViewCellAccessoryCheckmark;
    } else {
        cell.textLabel.text = CDCStyleNames()[indexPath.row];
        cell.detailTextLabel.text = nil;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        UISwitch *sw = [[UISwitch alloc] init];
        sw.on = (CDCEnabledMask() & (1 << indexPath.row)) != 0;
        sw.tag = indexPath.row;
        [sw addTarget:self action:@selector(cdcSwitchChanged:) forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = sw;
    }
    return cell;
}
- (void)cdcSwitchChanged:(UISwitch *)sender {
    NSInteger mask = CDCEnabledMask();
    if (sender.isOn) mask |= (1 << sender.tag);
    else mask &= ~(1 << sender.tag);
    [[NSUserDefaults standardUserDefaults] setInteger:mask forKey:kCDCEnabledMaskKey];
    [self cdcChanged];
}
- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    if (indexPath.section == 0) {
        [d setInteger:indexPath.row forKey:kCDCStyleModeKey];
        [self cdcChanged];
    } else if (indexPath.section == 1) {
        [d setInteger:indexPath.row forKey:kCDCFixedStyleKey];
        [d setInteger:1 forKey:kCDCStyleModeKey];
        [self cdcChanged];
    }
}
@end

#pragma mark - 插件收纳入口注入

static IMP orig_shelf_viewWillAppear = NULL;
static IMP orig_shelf_didSelect = NULL;

static void cdc_shelf_viewWillAppear(id self, SEL _cmd, BOOL animated) {
    if (orig_shelf_viewWillAppear) {
        ((void (*)(id, SEL, BOOL))orig_shelf_viewWillAppear)(self, _cmd, animated);
    }
    @try {
        NSArray *sections = [self valueForKey:@"sections"];
        if (![sections isKindOfClass:[NSArray class]] || sections.count == 0) return;
        for (NSArray *rows in sections) {
            for (id row in rows) {
                NSString *title = [row valueForKey:@"title"];
                if ([title isKindOfClass:[NSString class]] && [title containsString:@"动态封面"]) return;
            }
        }
        Class rowClass = NSClassFromString(@"CodaShelfRow");
        if (!rowClass) return;
        id row = [[rowClass alloc] init];
        [row setValue:@"动态封面  v1.0.6-mod" forKey:@"title"];
        [row setValue:@"锁屏 / 灵动岛动态封面，点按选择合成样式" forKey:@"detail"];
        // repoKey 行在收纳里是可点选带箭头的样式，点击由下面的 hook 拦截进设置页
        [row setValue:@"kang12138250-byte/coda-dynamic-cover" forKey:@"repoKey"];
        NSMutableArray *newSections = [sections mutableCopy];
        NSMutableArray *first = [newSections[0] mutableCopy];
        [first addObject:row];
        newSections[0] = [first copy];
        [self setValue:[newSections copy] forKey:@"sections"];
        [[self valueForKey:@"tableView"] reloadData];
    } @catch (__unused NSException *e) {}
}

static void cdc_shelf_didSelect(id self, SEL _cmd, UITableView *tableView, NSIndexPath *indexPath) {
    @try {
        UITableViewCell *cell = [tableView cellForRowAtIndexPath:indexPath];
        NSString *title = cell.textLabel.text ?: @"";
        if ([title containsString:@"动态封面"]) {
            [tableView deselectRowAtIndexPath:indexPath animated:YES];
            CodaDynamicCoverSettingsVC *vc = [[CodaDynamicCoverSettingsVC alloc] init];
            UINavigationController *nav = [self valueForKey:@"navigationController"];
            if (nav) {
                [nav pushViewController:vc animated:YES];
            } else {
                [(UIViewController *)self presentViewController:
                    [[UINavigationController alloc] initWithRootViewController:vc]
                    animated:YES completion:nil];
            }
            return;
        }
    } @catch (__unused NSException *e) {}
    if (orig_shelf_didSelect) {
        ((void (*)(id, SEL, UITableView *, NSIndexPath *))orig_shelf_didSelect)(self, _cmd, tableView, indexPath);
    }
}

static void CDCInstallShelfHook(void) {
    static BOOL installed = NO;
    if (installed) return;
    Class cls = NSClassFromString(@"CodaShelfListVC");
    if (!cls) return;
    Method m1 = class_getInstanceMethod(cls, @selector(viewWillAppear:));
    Method m2 = class_getInstanceMethod(cls, @selector(tableView:didSelectRowAtIndexPath:));
    if (!m1 || !m2) return;
    orig_shelf_viewWillAppear = method_setImplementation(m1, (IMP)cdc_shelf_viewWillAppear);
    orig_shelf_didSelect = method_setImplementation(m2, (IMP)cdc_shelf_didSelect);
    installed = YES;
    WriteLog(@"插件收纳入口 hook 已安装");
}

#pragma mark - 插件入口

__attribute__((constructor))
static void CodaDynamicCoverInit(void) {
    gAnimatedArtworkCache = [NSMutableDictionary dictionary];
    gInFlightSongs = [NSMutableSet set];
    gNoOfficialVideoSongs = [NSMutableSet set];
    gStateLock = [[NSObject alloc] init];
    gWorkQueue = dispatch_queue_create("com.coda.dynamiccover.work", DISPATCH_QUEUE_SERIAL);

    Method m1 = class_getInstanceMethod([MPNowPlayingInfoCenter class], @selector(setNowPlayingInfo:));
    if (m1) {
        orig_setNowPlayingInfo = method_setImplementation(m1, (IMP)hooked_setNowPlayingInfo);
    }

    Method m2 = class_getInstanceMethod([NSMutableURLRequest class], @selector(setValue:forHTTPHeaderField:));
    if (m2) {
        orig_setValueForHTTPHeaderField = method_setImplementation(m2, (IMP)hooked_setValueForHTTPHeaderField);
    }

    Method m3 = class_getInstanceMethod([NSMutableURLRequest class], @selector(setAllHTTPHeaderFields:));
    if (m3) {
        orig_setAllHTTPHeaderFields = method_setImplementation(m3, (IMP)hooked_setAllHTTPHeaderFields);
    }

    WriteLog(@"=== 插件初始化成功 CodaVer|DynamicCover|1.0.6-mod (Apple Music + 网易云 + 7种合成动效可设置) ===");
    CDCInstallShelfHook();
    for (int i = 1; i <= 10; i++) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(i * 0.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ CDCInstallShelfHook(); });
    }
    CleanupVideoCacheIfNeeded(YES);
}
