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
            // 清除之前的失败负缓存，便于新登录态重新尝试网易云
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

    // 如果是 Master Playlist，先挑选最高码率的 avc1 / hvc1 子 m3u8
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

    // 子 VOD m3u8：查找 #EXT-X-MAP:URI="..." 或直接 .mp4 行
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
        if (!comp.URL) continue;

        NSInteger status = 0;
        NSData *data = SyncHTTPGet(comp.URL.absoluteString, nil, 8.0, &status, nil);
        if (status != 200 || data.length == 0) continue;

        @try {
            NSDictionary *json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            NSArray *results = [json isKindOfClass:[NSDictionary class]] ? json[@"results"] : nil;
            if (![results isKindOfClass:[NSArray class]]) continue;

            for (NSDictionary *item in results) {
                if (![item isKindOfClass:[NSDictionary class]]) continue;
                NSString *trackName = [item[@"trackName"] isKindOfClass:[NSString class]] ? item[@"trackName"] : @"";
                NSString *artName = [item[@"artistName"] isKindOfClass:[NSString class]] ? item[@"artistName"] : @"";
                NSString *colUrl = [item[@"collectionViewUrl"] isKindOfClass:[NSString class]] ? item[@"collectionViewUrl"] : nil;
                NSString *colId = item[@"collectionId"] ? [NSString stringWithFormat:@"%@", item[@"collectionId"]] : nil;
                if (!colUrl || !colId) continue;

                NSString *nTrack = NormalizeForMatch(trackName);
                NSString *nArt = NormalizeForMatch(artName);
                BOOL trackMatch = (normSong.length == 0 || [nTrack containsString:normSong] || [normSong containsString:nTrack]);
                BOOL artistMatch = (normArtist.length == 0 || [nArt containsString:normArtist] || [normArtist containsString:nArt]);
                if (!trackMatch || !artistMatch) continue;

                if (![seenAlbumIds containsObject:colId]) {
                    [seenAlbumIds addObject:colId];
                    NSString *clean = CleanAppleAlbumURL(colUrl);
                    if (clean) [candidateAlbums addObject:clean];
                }
            }
        } @catch (__unused NSException *e) {}
    }

    NSUInteger limit = MIN(candidateAlbums.count, (NSUInteger)5);
    for (NSUInteger i = 0; i < limit; i++) {
        NSString *albumUrl = candidateAlbums[i];
        NSString *m3u8 = FetchM3U8ViaM8tec(albumUrl);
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

#pragma mark - 视频 3:4 适配、首帧提取与呼吸缩放合成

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
    // 将旋转后原点校正到 (0,0) 并居中裁切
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

static BOOL GenerateBreathingVideoSync(UIImage *coverImage, NSString *outPath) {
    if (!coverImage || !coverImage.CGImage || outPath.length == 0) return NO;

    // 通过 dlopen/dlsym 动态获取 CoreVideo 函数，避免修改 build.yml 链接参数
    static void *cvHandle = NULL;
    static int32_t (*pPoolCreate)(CFAllocatorRef, void *, void **) = NULL;
    static int32_t (*pLock)(void *, uint64_t) = NULL;
    static int32_t (*pUnlock)(void *, uint64_t) = NULL;
    static void *(*pGetBase)(void *) = NULL;
    static size_t (*pGetBytesPerRow)(void *) = NULL;
    static void (*pRelease)(void *) = NULL;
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
        WriteLog(@"CoreVideo 符号解析失败，跳过呼吸缩放生成");
        return NO;
    }

    const NSInteger width = 540;
    const NSInteger height = 720;
    const NSInteger fps = 30;
    const NSInteger totalFrames = 180; // 6 秒无缝循环

    NSString *tmpOut = [outPath stringByAppendingString:@".breath.tmp.mp4"];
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
            AVVideoAverageBitRateKey: @(2200000),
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

    // 预生成标准方向、铺满 3:4 的高清底图，避免每帧重复解码大图
    UIGraphicsBeginImageContextWithOptions(CGSizeMake(width, height), YES, 1.0);
    CGFloat imgW = coverImage.size.width;
    CGFloat imgH = coverImage.size.height;
    CGFloat fillScale = MAX((CGFloat)width / MAX(imgW, 1.0), (CGFloat)height / MAX(imgH, 1.0));
    CGFloat baseW = imgW * fillScale;
    CGFloat baseH = imgH * fillScale;
    CGRect baseRect = CGRectMake(((CGFloat)width - baseW) * 0.5, ((CGFloat)height - baseH) * 0.5, baseW, baseH);
    [coverImage drawInRect:baseRect];
    UIImage *normalizedBase = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();

    CGImageRef cgCover = normalizedBase.CGImage;
    if (!cgCover) {
        [writer cancelWriting];
        return NO;
    }

    CGColorSpaceRef colorSpace = CGColorSpaceCreateDeviceRGB();
    CGBitmapInfo bitmapInfo = kCGBitmapByteOrder32Little | kCGImageAlphaPremultipliedFirst;

    for (NSInteger i = 0; i < totalFrames; i++) {
        @autoreleasepool {
            int waitCount = 0;
            while (!writerInput.readyForMoreMediaData && waitCount < 400) {
                [NSThread sleepForTimeInterval:0.005];
                waitCount++;
            }
            if (!writerInput.readyForMoreMediaData) {
                CGColorSpaceRelease(colorSpace);
                [writer cancelWriting];
                [[NSFileManager defaultManager] removeItemAtPath:tmpOut error:nil];
                return NO;
            }

            void *pb = NULL;
            if (pPoolCreate(kCFAllocatorDefault, (__bridge void *)adaptor.pixelBufferPool, &pb) != 0 || !pb) {
                CGColorSpaceRelease(colorSpace);
                [writer cancelWriting];
                [[NSFileManager defaultManager] removeItemAtPath:tmpOut error:nil];
                return NO;
            }

            pLock(pb, 0);
            void *baseAddress = pGetBase(pb);
            size_t bytesPerRow = pGetBytesPerRow(pb);
            CGContextRef ctx = CGBitmapContextCreate(baseAddress, width, height, 8, bytesPerRow, colorSpace, bitmapInfo);
            if (ctx) {
                // 正弦波平滑呼吸：t=0 -> 1.00x, t=0.5 -> 1.07x, t=1.0 -> 1.00x
                double t = (double)i / (double)totalFrames;
                double wave = 0.5 - 0.5 * cos(2.0 * M_PI * t);
                CGFloat scale = 1.0 + 0.07 * (CGFloat)wave;
                CGFloat drawW = (CGFloat)width * scale;
                CGFloat drawH = (CGFloat)height * scale;
                CGRect drawRect = CGRectMake(((CGFloat)width - drawW) * 0.5, ((CGFloat)height - drawH) * 0.5, drawW, drawH);

                CGContextSetInterpolationQuality(ctx, kCGInterpolationMedium);
                CGContextDrawImage(ctx, drawRect, cgCover);
                CGContextRelease(ctx);
            }
            pUnlock(pb, 0);

            CMTime pts = CMTimeMake(i, (int32_t)fps);
            BOOL appended = [adaptor appendPixelBuffer:(CVPixelBufferRef)pb withPresentationTime:pts];
            pRelease(pb);
            if (!appended) {
                CGColorSpaceRelease(colorSpace);
                [writer cancelWriting];
                [[NSFileManager defaultManager] removeItemAtPath:tmpOut error:nil];
                return NO;
            }
        }
    }

    CGColorSpaceRelease(colorSpace);
    [writerInput markAsFinished];

    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [writer finishWritingWithCompletionHandler:^{
        dispatch_semaphore_signal(sem);
    }];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(15.0 * NSEC_PER_SEC)));

    if (writer.status == AVAssetWriterStatusCompleted && [[NSFileManager defaultManager] fileExistsAtPath:tmpOut]) {
        [[NSFileManager defaultManager] moveItemAtPath:tmpOut toPath:outPath error:nil];
        WriteLog(@"静态封面呼吸缩放生成成功: 540x720 (6s)");
        return YES;
    }

    [[NSFileManager defaultManager] removeItemAtPath:tmpOut error:nil];
    WriteLog(@"静态封面呼吸缩放生成失败 status=%ld", (long)writer.status);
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

static void ProcessCoverForSong(NSString *songName, NSString *artistName, NSString *songKey, UIImage *staticCover, NSUInteger gen) {
    NSString *cacheKey = MD5Hex(songKey);
    NSString *officialMp4Path = [CacheDirectoryPath() stringByAppendingPathComponent:[NSString stringWithFormat:@"%@_3x4.mp4", cacheKey]];
    NSString *breathMp4Path = [CacheDirectoryPath() stringByAppendingPathComponent:[NSString stringWithFormat:@"%@_%@_breath_3x4.mp4", cacheKey, @"v1"]];

    // 1. 优先命中官方动态封面本地缓存
    if ([[NSFileManager defaultManager] fileExistsAtPath:officialMp4Path]) {
        WriteLog(@"命中本地视频缓存");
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

    // 2. 查询 Apple Music
    NSString *mp4Url = FetchAppleMusicMP4URL(songName, artistName);
    NSString *sourceName = @"Apple Music";

    // 3. 回退网易云音乐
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

    // 4. 兜底：静态封面本地呼吸缩放动效
    if (staticCover) {
        BOOL hasBreath = [[NSFileManager defaultManager] fileExistsAtPath:breathMp4Path];
        if (hasBreath) {
            WriteLog(@"命中本地呼吸缩放缓存");
        } else {
            hasBreath = GenerateBreathingVideoSync(staticCover, breathMp4Path);
        }
        if (hasBreath) {
            UIImage *preview = Extract3x4PreviewImage(breathMp4Path);
            id animated = BuildAnimatedArtworkWithFile(breathMp4Path, preview);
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
        // 仅当有静态封面却依然失败时才写负缓存；若静态封面尚未就绪，等下次更新再触发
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

    // 兼容 Coda 锁屏歌词："歌名 · 歌手" 放在 Artist 中，Title 是当前歌词行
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
            ProcessCoverForSong(songName, artistName, songKey, staticCover, activeGen);
        });
    }
}

#pragma mark - 插件入口

__attribute__((constructor))
static void CodaDynamicCoverInit(void) {
    gAnimatedArtworkCache = [NSMutableDictionary dictionary];
    gInFlightSongs = [NSMutableSet set];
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

    WriteLog(@"=== 插件初始化成功 (Apple Music + 网易云 + 呼吸缩放兜底) ===");
}
