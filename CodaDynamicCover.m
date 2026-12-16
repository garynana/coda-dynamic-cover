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

static NSMutableDictionary<NSString *, id> *gAnimatedArtworkCache = nil;
static NSMutableSet<NSString *> *gInFlightSongs = nil;
static NSString *gCapturedMusicU = nil;
static NSString *gLastObservedSongKey = nil;
static NSUInteger gPlaybackGeneration = 0;
static NSDictionary *gLastNowPlayingInfo = nil;
static dispatch_queue_t gWorkQueue = nil;
static NSObject *gStateLock = nil;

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

static NSData *SyncHTTPGet(NSString *urlString, NSDictionary<NSString *, NSString *> *headers, NSTimeInterval timeout, NSInteger *outStatus, NSError **outError) {
    NSURL *url = [NSURL URLWithString:urlString];
    if (!url) {
        if (outError) *outError = [NSError errorWithDomain:@"CodaCover" code:-1 userInfo:@{NSLocalizedDescriptionKey: @"unsupported URL"}];
        return nil;
    }
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:timeout];
    [req setValue:@"Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1" forHTTPHeaderField:@"User-Agent"];
    for (NSString *k in headers) {
        [req setValue:headers[k] forHTTPHeaderField:k];
    }

    __block NSData *resData = nil;
    __block NSInteger status = 0;
    __block NSError *resErr = nil;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [[[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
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

static NSString *FetchM3U8ViaM8tec(NSString *cleanAlbumUrl) {
    if (cleanAlbumUrl.length == 0) return nil;
    NSURLComponents *comp = [NSURLComponents componentsWithString:@"https://artwork.m8tec.top/api/v1/artwork/url"];
    comp.queryItems = @[[NSURLQueryItem queryItemWithName:@"url" value:cleanAlbumUrl]];
    if (!comp.URL) return nil;

    NSInteger status = 0;
    NSData *data = SyncHTTPGet(comp.URL.absoluteString, nil, 8.0, &status, nil);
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

static NSString *FetchAppleMusicMP4URL(NSString *songName, NSString *artistName) {
    NSString *term = [NSString stringWithFormat:@"%@ %@", songName ?: @"", artistName ?: @""];
    term = [term stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (term.length == 0) return nil;

    NSArray<NSString *> *countries = @[@"us", @"cn"];
    NSMutableArray<NSString *> *candidateAlbums = [NSMutableArray array];
    NSMutableSet<NSString *> *seenAlbumIds = [NSMutableSet set];

    NSString *normSong = NormalizeForMatch(songName);
    NSString *normArtist = NormalizeForMatch(artistName);

    for (NSString *country in countries) {
        NSURLComponents *comp = [NSURLComponents componentsWithString:@"https://itunes.apple.com/search"];
        comp.queryItems = @[
            [NSURLQueryItem queryItemWithName:@"term" value:term],
            [NSURLQueryItem queryItemWithName:@"media" value:@"music"],
            [NSURLQueryItem queryItemWithName:@"entity" value:@"song"],
            [NSURLQueryItem queryItemWithName:@"country" value:country],
            [NSURLQueryItem queryItemWithName:@"limit" value:@"15"]
        ];
