#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <MediaPlayer/MediaPlayer.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreMedia/CoreMedia.h>
#import <CommonCrypto/CommonDigest.h>
#import <CommonCrypto/CommonCryptor.h>
#import <objc/runtime.h>

// ============================================================================
// 1. 日志工具 (写入 Documents/CodaCoverLog.txt)
// ============================================================================
static NSString *LogFilePath(void) {
    static NSString *path = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
        path = [docs stringByAppendingPathComponent:@"CodaCoverLog.txt"];
    });
    return path;
}

static void WriteLog(NSString *msg) {
    if (!msg) return;
    static dispatch_queue_t logQueue = nil;
    static NSDateFormatter *fmt = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        logQueue = dispatch_queue_create("com.coda.dynamiccover.log", DISPATCH_QUEUE_SERIAL);
        fmt = [[NSDateFormatter alloc] init];
        fmt.dateFormat = @"HH:mm:ss";
    });
    NSString *timeStr = [fmt stringFromDate:[NSDate date]];
    NSString *line = [NSString stringWithFormat:@"[%@] %@\n", timeStr, msg];
    dispatch_async(logQueue, ^{
        NSString *path = LogFilePath();
        NSFileManager *fm = [NSFileManager defaultManager];
        if (![fm fileExistsAtPath:path]) {
            [line writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
        } else {
            NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
            if (fh) {
                [fh seekToEndOfFile];
                NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
                if (data) [fh writeData:data];
                [fh closeFile];
            }
        }
    });
}

// ============================================================================
// 2. 全局状态与缓存
// ============================================================================
static NSString *const kSavedMusicUKey = @"CodaDynamicCover_MUSIC_U";
static NSString *gMusicU = nil;
static NSString *gCurrentSongKey = nil;
static NSMutableDictionary<NSString *, id> *gAnimatedArtworkCache = nil;
static NSMutableSet<NSString *> *gInFlightSongs = nil;
static NSDictionary *gLastRawNowPlayingInfo = nil;
static __weak MPNowPlayingInfoCenter *gLastTargetCenter = nil;
static dispatch_queue_t gWorkQueue = nil;

static void (*orig_setNowPlayingInfo)(id, SEL, NSDictionary *) = NULL;
static void (*orig_reqSetValue)(id, SEL, NSString *, NSString *) = NULL;
static void (*orig_reqSetAllHeaders)(id, SEL, NSDictionary *) = NULL;
static NSURLSessionDataTask *(*orig_dataTaskWithRequest)(id, SEL, NSURLRequest *) = NULL;
static NSURLSessionDataTask *(*orig_dataTaskWithRequestCompletion)(id, SEL, NSURLRequest *, void (^)(NSData *, NSURLResponse *, NSError *)) = NULL;

static void EnsureGlobals(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        gAnimatedArtworkCache = [NSMutableDictionary dictionary];
        gInFlightSongs = [NSMutableSet set];
        gWorkQueue = dispatch_queue_create("com.coda.dynamiccover.work", DISPATCH_QUEUE_SERIAL);
        gMusicU = [[NSUserDefaults standardUserDefaults] stringForKey:kSavedMusicUKey];
    });
}

static NSString *CacheDirectoryPath(void) {
    NSString *caches = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject;
    NSString *dir = [caches stringByAppendingPathComponent:@"CodaDynamicCovers"];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return dir;
}

static NSString *MD5Hex(NSString *input) {
    NSData *data = [input dataUsingEncoding:NSUTF8StringEncoding];
    unsigned char digest[CC_MD5_DIGEST_LENGTH];
    CC_MD5(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *out = [NSMutableString stringWithCapacity:CC_MD5_DIGEST_LENGTH * 2];
    for (int i = 0; i < CC_MD5_DIGEST_LENGTH; i++) {
        [out appendFormat:@"%02x", digest[i]];
    }
    return out;
}

// ============================================================================
// 3. MUSIC_U 捕获
// ============================================================================
static void TryExtractMusicUFromCookieString(NSString *cookieStr, NSString *source) {
    if (!cookieStr || cookieStr.length == 0) return;
    NSRange range = [cookieStr rangeOfString:@"MUSIC_U="];
    if (range.location == NSNotFound) return;
    NSString *sub = [cookieStr substringFromIndex:NSMaxRange(range)];
    NSRange semi = [sub rangeOfString:@";"];
    NSString *val = (semi.location != NSNotFound) ? [sub substringToIndex:semi.location] : sub;
    val = [val stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (val.length > 20) {
        EnsureGlobals();
        if (![gMusicU isEqualToString:val]) {
            gMusicU = [val copy];
            [[NSUserDefaults standardUserDefaults] setObject:gMusicU forKey:kSavedMusicUKey];
            [[NSUserDefaults standardUserDefaults] synchronize];
            @synchronized(gAnimatedArtworkCache) {
                NSArray *keys = [gAnimatedArtworkCache allKeys];
                for (NSString *k in keys) {
                    if (gAnimatedArtworkCache[k] == [NSNull null]) {
                        [gAnimatedArtworkCache removeObjectForKey:k];
                    }
                }
            }
            WriteLog([NSString stringWithFormat:@"成功获取 MUSIC_U (来源:%@, 长度:%lu)", source, (unsigned long)val.length]);
        }
    }
}

static void InspectURLRequestForCookie(NSURLRequest *req, NSString *source) {
    if (!req) return;
    NSDictionary *headers = req.allHTTPHeaderFields;
    for (NSString *key in headers) {
        if ([key.lowercaseString isEqualToString:@"cookie"]) {
            TryExtractMusicUFromCookieString(headers[key], source);
        }
    }
    if (req.URL) {
        NSArray<NSHTTPCookie *> *cookies = [[NSHTTPCookieStorage sharedHTTPCookieStorage] cookiesForURL:req.URL];
        for (NSHTTPCookie *c in cookies) {
            if ([c.name isEqualToString:@"MUSIC_U"]) {
                TryExtractMusicUFromCookieString([NSString stringWithFormat:@"MUSIC_U=%@", c.value], @"CookieStorage");
            }
        }
    }
}

static void hooked_reqSetValue(id self, SEL _cmd, NSString *value, NSString *field) {
    if (field && [field.lowercaseString isEqualToString:@"cookie"]) {
        TryExtractMusicUFromCookieString(value, @"MutableReqSetValue");
    }
    if (orig_reqSetValue) orig_reqSetValue(self, _cmd, value, field);
}

static void hooked_reqSetAllHeaders(id self, SEL _cmd, NSDictionary *headers) {
    for (NSString *key in headers) {
        if ([key.lowercaseString isEqualToString:@"cookie"]) {
            TryExtractMusicUFromCookieString(headers[key], @"MutableReqSetAll");
        }
    }
    if (orig_reqSetAllHeaders) orig_reqSetAllHeaders(self, _cmd, headers);
}

static NSURLSessionDataTask *hooked_dataTaskWithRequest(id self, SEL _cmd, NSURLRequest *request) {
    InspectURLRequestForCookie(request, @"NSURLSessionDataTask");
    return orig_dataTaskWithRequest(self, _cmd, request);
}

static NSURLSessionDataTask *hooked_dataTaskWithRequestCompletion(id self, SEL _cmd, NSURLRequest *request, void (^completionHandler)(NSData *, NSURLResponse *, NSError *)) {
    InspectURLRequestForCookie(request, @"NSURLSessionDataTaskCompletion");
    return orig_dataTaskWithRequestCompletion(self, _cmd, request, completionHandler);
}

// ============================================================================
// 4. 通用同步 HTTP 请求
// ============================================================================
static NSData *HttpGetSync(NSString *urlString, NSDictionary<NSString *, NSString *> *headers, NSInteger *outStatus, NSError **outError) {
    NSURL *url = [NSURL URLWithString:urlString];
    if (!url) return nil;
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    req.timeoutInterval = 12.0;
    [req setValue:@"Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15" forHTTPHeaderField:@"User-Agent"];
    for (NSString *k in headers) {
        [req setValue:headers[k] forHTTPHeaderField:k];
    }

    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block NSData *respData = nil;
    __block NSInteger statusCode = 0;
    __block NSError *reqErr = nil;
    NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    NSURLSession *session = [NSURLSession sessionWithConfiguration:cfg];
    [[session dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        if ([response isKindOfClass:[NSHTTPURLResponse class]]) {
            statusCode = ((NSHTTPURLResponse *)response).statusCode;
        }
        reqErr = error;
        if (!error) respData = data;
        dispatch_semaphore_signal(sem);
    }] resume];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(13 * NSEC_PER_SEC)));
    [session finishTasksAndInvalidate];
    if (outStatus) *outStatus = statusCode;
    if (outError) *outError = reqErr;
    return respData;
}

static BOOL DownloadFileSync(NSString *urlStr, NSURL *destURL) {
    NSURL *url = [NSURL URLWithString:urlStr];
    if (!url) return NO;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block BOOL ok = NO;
    NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    NSURLSession *session = [NSURLSession sessionWithConfiguration:cfg];
    [[session downloadTaskWithURL:url completionHandler:^(NSURL *location, NSURLResponse *response, NSError *error) {
        if (location && !error) {
            [[NSFileManager defaultManager] removeItemAtURL:destURL error:nil];
            ok = [[NSFileManager defaultManager] moveItemAtURL:location toURL:destURL error:nil];
        }
        dispatch_semaphore_signal(sem);
    }] resume];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(30 * NSEC_PER_SEC)));
    [session finishTasksAndInvalidate];
    return ok;
}

// ============================================================================
// 5. Apple Music 动态封面获取 (iTunes Search + 专辑页 JSON + HLS MP4 解析)
// ============================================================================
static NSArray<NSString *> *SearchAppleMusicAlbumURLs(NSString *title, NSString *artist, NSString *country) {
    NSString *keyword = artist.length > 0 ? [NSString stringWithFormat:@"%@ %@", title, artist] : title;
    NSURLComponents *comps = [NSURLComponents componentsWithString:@"https://itunes.apple.com/search"];
    comps.queryItems = @[
        [NSURLQueryItem queryItemWithName:@"term" value:keyword ?: @""],
        [NSURLQueryItem queryItemWithName:@"media" value:@"music"],
        [NSURLQueryItem queryItemWithName:@"entity" value:@"song"],
        [NSURLQueryItem queryItemWithName:@"country" value:country],
        [NSURLQueryItem queryItemWithName:@"limit" value:@"10"]
    ];
    NSString *urlStr = comps.URL.absoluteString;
    NSInteger status = 0;
    NSError *err = nil;
    NSData *data = HttpGetSync(urlStr, nil, &status, &err);
    if (!data) {
        NSString *failUrl = err.userInfo[NSURLErrorFailingURLStringErrorKey] ?: urlStr;
        WriteLog([NSString stringWithFormat:@"Apple Music(%@) 请求失败: status=%ld, err=%@, url=%@",
                  country, (long)status, err.localizedDescription ?: @"超时", failUrl]);
        return @[];
    }
    NSDictionary *json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    NSArray *results = [json isKindOfClass:[NSDictionary class]] ? json[@"results"] : nil;
    if (![results isKindOfClass:[NSArray class]] || results.count == 0) {
        return @[];
    }
    NSMutableArray<NSString *> *urls = [NSMutableArray array];
    NSMutableSet<NSString *> *seenCollectionIDs = [NSMutableSet set];
    for (NSDictionary *item in results) {
        if (![item isKindOfClass:[NSDictionary class]]) continue;
        NSString *albumUrl = item[@"collectionViewUrl"];
        NSString *colID = item[@"collectionId"] ? [NSString stringWithFormat:@"%@", item[@"collectionId"]] : albumUrl;
        if ([albumUrl isKindOfClass:[NSString class]] && albumUrl.length > 0 && ![seenCollectionIDs containsObject:colID]) {
            [seenCollectionIDs addObject:colID];
            [urls addObject:albumUrl];
            if (urls.count >= 3) break;
        }
    }
    return urls;
}

static id SafeDictPath(id obj, NSArray<NSString *> *keys) {
    id cur = obj;
    for (NSString *k in keys) {
        if (![cur isKindOfClass:[NSDictionary class]]) return nil;
        cur = ((NSDictionary *)cur)[k];
    }
    return cur;
}

static NSString *FindM3U8Recursively(id obj, NSArray<NSString *> *preferredKeys, NSInteger depth) {
    if (!obj || depth > 12) return nil;
    if ([obj isKindOfClass:[NSDictionary class]]) {
        NSDictionary *dict = (NSDictionary *)obj;
        for (NSString *pk in preferredKeys) {
            id sub = dict[pk];
            if (sub) {
                NSString *found = FindM3U8Recursively(sub, preferredKeys, depth + 1);
                if (found) return found;
            }
        }
        id videoVal = dict[@"video"];
        if ([videoVal isKindOfClass:[NSString class]] && [videoVal containsString:@".m3u8"]) {
            return videoVal;
        }
        for (NSString *k in dict) {
            if ([preferredKeys containsObject:k]) continue;
            NSString *found = FindM3U8Recursively(dict[k], preferredKeys, depth + 1);
            if (found) return found;
        }
    } else if ([obj isKindOfClass:[NSArray class]]) {
        for (id item in (NSArray *)obj) {
            NSString *found = FindM3U8Recursively(item, preferredKeys, depth + 1);
            if (found) return found;
        }
    } else if ([obj isKindOfClass:[NSString class]]) {
        NSString *s = (NSString *)obj;
        if ([s hasPrefix:@"https://"] && [s containsString:@".m3u8"]) {
            return s;
        }
    }
    return nil;
}

static NSString *ExtractAppleMusicMasterM3U8FromHTML(NSString *html, BOOL logDebug) {
    if (html.length == 0) return nil;

    @try {
        NSRange idRange = [html rangeOfString:@"id=\"serialized-server-data\""];
        BOOL hasSerialized = (idRange.location != NSNotFound);
        if (hasSerialized) {
            NSRange tagEnd = [html rangeOfString:@">" options:0 range:NSMakeRange(idRange.location, html.length - idRange.location)];
            if (tagEnd.location != NSNotFound) {
                NSUInteger jsonStart = NSMaxRange(tagEnd);
                NSRange scriptEnd = [html rangeOfString:@"</script>" options:0 range:NSMakeRange(jsonStart, html.length - jsonStart)];
                if (scriptEnd.location != NSNotFound && scriptEnd.location > jsonStart) {
                    NSString *jsonStr = [html substringWithRange:NSMakeRange(jsonStart, scriptEnd.location - jsonStart)];
                    NSData *jsonData = [jsonStr dataUsingEncoding:NSUTF8StringEncoding];
                    if (jsonData) {
                        id root = [NSJSONSerialization JSONObjectWithData:jsonData options:0 error:nil];
                        id sectionsContainer = nil;
                        if ([root isKindOfClass:[NSArray class]] && [(NSArray *)root count] > 0) {
                            sectionsContainer = SafeDictPath(((NSArray *)root)[0], @[@"data", @"sections"]);
                        } else if ([root isKindOfClass:[NSDictionary class]]) {
                            sectionsContainer = SafeDictPath(root, @[@"data", @"sections"]);
                        }
                        if ([sectionsContainer isKindOfClass:[NSArray class]]) {
                            for (id sec in (NSArray *)sectionsContainer) {
                                if (![sec isKindOfClass:[NSDictionary class]]) continue;
                                NSString *secID = ((NSDictionary *)sec)[@"id"];
                                if (![secID isKindOfClass:[NSString class]] || ![secID containsString:@"album-detail-header"]) continue;
                                NSString *tallUrl = FindM3U8Recursively(sec, @[@"tallVideoArtwork", @"motionDetailTall", @"motionTallVideo3x4"], 0);
                                if (tallUrl) {
                                    WriteLog(@"找到 Apple Music 原生 3:4 动态封面");
                                    return tallUrl;
                                }
                                NSString *sqUrl = FindM3U8Recursively(sec, @[@"videoArtwork", @"motionDetailSquare", @"motionSquareVideo1x1"], 0);
                                if (sqUrl) {
                                    WriteLog(@"找到 Apple Music 1:1 动态封面");
                                    return sqUrl;
                                }
                            }
                        }
                    }
                }
            }
        }

        NSRange moreRange = [html rangeOfString:@"you-might-also-like"];
        NSUInteger searchLimit = (moreRange.location != NSNotFound) ? moreRange.location : html.length;
        NSRange mvodRange = [html rangeOfString:@"https://mvod.itunes.apple.com/" options:0 range:NSMakeRange(0, searchLimit)];
        if (mvodRange.location != NSNotFound) {
            NSRange endQuote = [html rangeOfString:@"\"" options:0 range:NSMakeRange(mvodRange.location, html.length - mvodRange.location)];
            if (endQuote.location != NSNotFound && endQuote.location > mvodRange.location) {
                NSString *candidate = [html substringWithRange:NSMakeRange(mvodRange.location, endQuote.location - mvodRange.location)];
                if ([candidate containsString:@".m3u8"]) {
                    WriteLog(@"从网页中兜底提取到 Apple Music 视频流");
                    return candidate;
                }
            }
        }

        if (logDebug) {
            BOOL hasMvodAnywhere = [html containsString:@"mvod.itunes.apple.com"];
            WriteLog([NSString stringWithFormat:@"[AppleDebug] htmlLen=%lu, hasSerialized=%d, hasMvod=%d",
                      (unsigned long)html.length, hasSerialized, hasMvodAnywhere]);
        }
    } @catch (NSException *ex) {
        WriteLog([NSString stringWithFormat:@"Apple Music 网页解析异常: %@", ex.reason]);
    }
    return nil;
}

static NSString *ResolveSingleMP4FromMasterM3U8(NSString *masterUrlStr) {
    NSData *masterData = HttpGetSync(masterUrlStr, nil, NULL, NULL);
    if (!masterData) return nil;
    NSString *masterText = [[NSString alloc] initWithData:masterData encoding:NSUTF8StringEncoding];
    if (masterText.length == 0) return nil;

    NSArray<NSString *> *lines = [masterText componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]];
    NSString *bestChildUri = nil;
    NSString *fallbackChildUri = nil;

    for (NSUInteger i = 0; i < lines.count; i++) {
        NSString *line = [lines[i] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (![line hasPrefix:@"#EXT-X-STREAM-INF:"]) continue;

        NSString *uri = nil;
        for (NSUInteger j = i + 1; j < lines.count; j++) {
            NSString *next = [lines[j] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (next.length == 0) continue;
            if ([next hasPrefix:@"#"]) break;
            uri = next;
            break;
        }
        if (!uri) continue;
        if (!fallbackChildUri) fallbackChildUri = uri;

        BOOL isAVC = [line containsString:@"avc1"];
        NSInteger width = 0;
        NSRange resRange = [line rangeOfString:@"RESOLUTION="];
        if (resRange.location != NSNotFound) {
            NSString *sub = [line substringFromIndex:NSMaxRange(resRange)];
            width = [sub integerValue];
        }
        if (isAVC && width >= 450 && width <= 1100) {
            bestChildUri = uri;
            break;
        }
    }

    NSString *chosenChild = bestChildUri ?: fallbackChildUri;
    if (!chosenChild) return nil;

    NSURL *masterURL = [NSURL URLWithString:masterUrlStr];
    NSURL *childURL = [NSURL URLWithString:chosenChild relativeToURL:masterURL].absoluteURL;
    if (!childURL) return nil;

    NSData *childData = HttpGetSync(childURL.absoluteString, nil, NULL, NULL);
    if (!childData) return nil;
    NSString *childText = [[NSString alloc] initWithData:childData encoding:NSUTF8StringEncoding];
    if (childText.length == 0) return nil;

    NSString *mp4Uri = nil;
    NSArray<NSString *> *childLines = [childText componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]];
    for (NSString *rawLine in childLines) {
        NSString *line = [rawLine stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if ([line hasPrefix:@"#EXT-X-MAP:"]) {
            NSRange uRange = [line rangeOfString:@"URI=\""];
            if (uRange.location != NSNotFound) {
                NSString *sub = [line substringFromIndex:NSMaxRange(uRange)];
                NSRange endQuote = [sub rangeOfString:@"\""];
                if (endQuote.location != NSNotFound) {
                    mp4Uri = [sub substringToIndex:endQuote.location];
                    break;
                }
            }
        } else if (![line hasPrefix:@"#"] && [line.lowercaseString containsString:@".mp4"]) {
            mp4Uri = line;
            break;
        }
    }
    if (!mp4Uri) return nil;
    NSURL *mp4URL = [NSURL URLWithString:mp4Uri relativeToURL:childURL].absoluteURL;
    return mp4URL.absoluteString;
}

static NSString *FetchAppleMusicVideoURL(NSString *title, NSString *artist) {
    NSArray<NSString *> *albumUrls = SearchAppleMusicAlbumURLs(title, artist, @"us");
    if (albumUrls.count == 0) {
        albumUrls = SearchAppleMusicAlbumURLs(title, artist, @"cn");
    }
    if (albumUrls.count == 0) {
        WriteLog(@"Apple Music 未搜索到匹配专辑");
        return nil;
    }

    for (NSUInteger idx = 0; idx < albumUrls.count; idx++) {
        NSString *albumUrl = albumUrls[idx];
        NSInteger status = 0;
        NSData *htmlData = HttpGetSync(albumUrl, @{@"Accept-Language": @"en-US,en;q=0.9,zh-CN;q=0.8"}, &status, NULL);
        if (!htmlData) {
            WriteLog([NSString stringWithFormat:@"Apple Music 专辑页拉取失败 status=%ld", (long)status]);
            continue;
        }
        NSString *html = [[NSString alloc] initWithData:htmlData encoding:NSUTF8StringEncoding];
        NSString *masterM3U8 = ExtractAppleMusicMasterM3U8FromHTML(html, (idx == 0));
        if (!masterM3U8) continue;

        NSString *mp4Url = ResolveSingleMP4FromMasterM3U8(masterM3U8);
        if (mp4Url) {
            WriteLog(@"解析到 Apple Music MP4 地址");
            return mp4Url;
        }
    }

    WriteLog([NSString stringWithFormat:@"Apple Music 已检查 %lu 张专辑，均无动态封面", (unsigned long)albumUrls.count]);
    return nil;
}

// ============================================================================
// 6. 网易云 EAPI 加解密与请求
// ============================================================================
static NSString *EncryptEapiParams(NSString *apiPath, NSDictionary *payload) {
    NSError *err = nil;
    NSData *jsonData = [NSJSONSerialization dataWithJSONObject:payload options:0 error:&err];
    if (!jsonData) return nil;
    NSString *jsonStr = [[NSString alloc] initWithData:jsonData encoding:NSUTF8StringEncoding];
    NSString *msg = [NSString stringWithFormat:@"nobody%@use%@md5forencrypt", apiPath, jsonStr];
    NSString *digest = MD5Hex(msg);
    NSString *plain = [NSString stringWithFormat:@"%@-36cd479b6b5-%@-36cd479b6b5-%@", apiPath, jsonStr, digest];
    NSData *plainData = [plain dataUsingEncoding:NSUTF8StringEncoding];

    const char *key = "e82ckenh8dichen8";
    size_t bufferSize = plainData.length + kCCBlockSizeAES128;
    void *buffer = malloc(bufferSize);
    size_t numBytesEncrypted = 0;

    CCCryptorStatus status = CCCrypt(kCCEncrypt,
                                     kCCAlgorithmAES,
                                     kCCOptionPKCS7Padding | kCCOptionECBMode,
                                     key,
                                     kCCKeySizeAES128,
                                     NULL,
                                     plainData.bytes,
                                     plainData.length,
                                     buffer,
                                     bufferSize,
                                     &numBytesEncrypted);
    if (status != kCCSuccess) {
        free(buffer);
        return nil;
    }
    const unsigned char *bytes = (const unsigned char *)buffer;
    NSMutableString *hex = [NSMutableString stringWithCapacity:numBytesEncrypted * 2];
    for (size_t i = 0; i < numBytesEncrypted; i++) {
        [hex appendFormat:@"%02X", bytes[i]];
    }
    free(buffer);
    return hex;
}

static NSDictionary *SendEapiSync(NSString *urlString, NSString *apiPath, NSDictionary *payload, NSString *musicU) {
    NSString *encParams = EncryptEapiParams(apiPath, payload);
    if (!encParams) return nil;

    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:urlString]];
    req.HTTPMethod = @"POST";
    req.timeoutInterval = 15.0;
    [req setValue:@"application/x-www-form-urlencoded" forHTTPHeaderField:@"Content-Type"];
    [req setValue:@"https://music.163.com" forHTTPHeaderField:@"Referer"];
    [req setValue:@"Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148" forHTTPHeaderField:@"User-Agent"];
    NSString *cookie = [NSString stringWithFormat:@"os=ios; appver=9.0.0; MUSIC_U=%@;", musicU ?: @""];
    [req setValue:cookie forHTTPHeaderField:@"Cookie"];

    NSString *bodyStr = [NSString stringWithFormat:@"params=%@", encParams];
    req.HTTPBody = [bodyStr dataUsingEncoding:NSUTF8StringEncoding];

    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block NSData *respData = nil;
    NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    NSURLSession *session = [NSURLSession sessionWithConfiguration:cfg];
    [[session dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        respData = data;
        dispatch_semaphore_signal(sem);
    }] resume];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(16 * NSEC_PER_SEC)));
    [session finishTasksAndInvalidate];

    if (!respData) return nil;
    id obj = [NSJSONSerialization JSONObjectWithData:respData options:0 error:nil];
    return [obj isKindOfClass:[NSDictionary class]] ? obj : nil;
}

static NSString *SearchNetEaseSongID(NSString *title, NSString *artist, NSString *musicU) {
    NSString *keyword = artist.length > 0 ? [NSString stringWithFormat:@"%@ %@", title, artist] : title;
    NSDictionary *payload = @{
        @"s": keyword ?: @"",
        @"type": @1,
        @"limit": @5,
        @"offset": @0,
        @"total": @YES,
        @"header": @{@"os": @"ios", @"appver": @"9.0.0"}
    };
    NSDictionary *res = SendEapiSync(@"https://interface.music.163.com/eapi/cloudsearch/pc", @"/api/cloudsearch/pc", payload, musicU);
    NSArray *songs = res[@"result"][@"songs"];
    if (![songs isKindOfClass:[NSArray class]] || songs.count == 0) return nil;
    id songID = songs.firstObject[@"id"];
    return songID ? [NSString stringWithFormat:@"%@", songID] : nil;
}

static NSString *FetchNetEaseDynamicCoverURL(NSString *songID, NSString *musicU) {
    NSDictionary *payload = @{
        @"songId": @([songID longLongValue]),
        @"header": @{@"os": @"ios", @"appver": @"9.0.0"}
    };
    NSDictionary *res = SendEapiSync(@"https://interface.music.163.com/eapi/songplay/dynamic-cover", @"/api/songplay/dynamic-cover", payload, musicU);
    NSInteger code = [res[@"code"] integerValue];
    NSString *videoUrl = nil;
    id dataObj = res[@"data"];
    if ([dataObj isKindOfClass:[NSDictionary class]]) {
        id u = dataObj[@"videoPlayUrl"];
        if ([u isKindOfClass:[NSString class]] && [u length] > 0) {
            videoUrl = u;
        }
    }
    WriteLog([NSString stringWithFormat:@"网易云接口返回 code=%ld, url=%@", (long)code, videoUrl ?: @"空"]);
    if ([videoUrl hasPrefix:@"http://"]) {
        videoUrl = [@"https://" stringByAppendingString:[videoUrl substringFromIndex:7]];
    }
    return videoUrl;
}

// ============================================================================
// 7. 视频 3:4 适配与 3:4 预览图提取
// ============================================================================
static BOOL EnsureVideo3x4Sync(NSURL *srcURL, NSURL *dstURL) {
    AVURLAsset *asset = [AVURLAsset assetWithURL:srcURL];
    AVAssetTrack *videoTrack = [asset tracksWithMediaType:AVMediaTypeVideo].firstObject;
    if (!videoTrack) return NO;

    CGAffineTransform t = videoTrack.preferredTransform;
    CGRect transformed = CGRectApplyAffineTransform(CGRectMake(0, 0, videoTrack.naturalSize.width, videoTrack.naturalSize.height), t);
    CGFloat srcW = fabs(transformed.size.width);
    CGFloat srcH = fabs(transformed.size.height);
    if (srcW <= 0 || srcH <= 0) return NO;

    if (fabs((srcW / srcH) - 0.75) < 0.02) {
        WriteLog([NSString stringWithFormat:@"视频已是 3:4 (%.0fx%.0f)，免裁切直接使用", srcW, srcH]);
        [[NSFileManager defaultManager] removeItemAtURL:dstURL error:nil];
        return [[NSFileManager defaultManager] moveItemAtURL:srcURL toURL:dstURL error:nil];
    }

    WriteLog([NSString stringWithFormat:@"原视频 %.0fx%.0f, 裁切至 3:4", srcW, srcH]);

    CGFloat cropW, cropH;
    if (srcW / srcH > 0.75) {
        cropH = floor(srcH / 2.0) * 2.0;
        cropW = floor((cropH * 3.0 / 4.0) / 2.0) * 2.0;
    } else {
        cropW = floor(srcW / 2.0) * 2.0;
        cropH = floor((cropW * 4.0 / 3.0) / 2.0) * 2.0;
    }

    CGFloat offsetX = (srcW - cropW) / 2.0;
    CGFloat offsetY = (srcH - cropH) / 2.0;

    CGAffineTransform normalize = CGAffineTransformTranslate(t, -transformed.origin.x, -transformed.origin.y);
    CGAffineTransform finalTransform = CGAffineTransformConcat(normalize, CGAffineTransformMakeTranslation(-offsetX, -offsetY));

    AVMutableVideoComposition *videoComp = [AVMutableVideoComposition videoComposition];
    videoComp.renderSize = CGSizeMake(cropW, cropH);
    videoComp.frameDuration = CMTimeMake(1, 30);

    AVMutableVideoCompositionInstruction *instruction = [AVMutableVideoCompositionInstruction videoCompositionInstruction];
    instruction.timeRange = CMTimeRangeMake(kCMTimeZero, asset.duration);

    AVMutableVideoCompositionLayerInstruction *layerInst = [AVMutableVideoCompositionLayerInstruction videoCompositionLayerInstructionWithAssetTrack:videoTrack];
    [layerInst setTransform:finalTransform atTime:kCMTimeZero];
    instruction.layerInstructions = @[layerInst];
    videoComp.instructions = @[instruction];

    [[NSFileManager defaultManager] removeItemAtURL:dstURL error:nil];
    AVAssetExportSession *exporter = [[AVAssetExportSession alloc] initWithAsset:asset presetName:AVAssetExportPresetHighestQuality];
    exporter.outputURL = dstURL;
    exporter.outputFileType = AVFileTypeMPEG4;
    exporter.videoComposition = videoComp;
    exporter.shouldOptimizeForNetworkUse = YES;

    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [exporter exportAsynchronouslyWithCompletionHandler:^{
        dispatch_semaphore_signal(sem);
    }];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(30 * NSEC_PER_SEC)));

    BOOL success = (exporter.status == AVAssetExportSessionStatusCompleted);
    if (!success) {
        WriteLog([NSString stringWithFormat:@"视频裁切失败: %@", exporter.error.localizedDescription]);
    } else {
        WriteLog(@"视频裁切导出成功");
    }
    return success;
}

static UIImage *Extract3x4PreviewImage(NSURL *videoURL, UIImage *fallbackArtwork) {
    if (videoURL) {
        AVURLAsset *asset = [AVURLAsset assetWithURL:videoURL];
        AVAssetImageGenerator *gen = [AVAssetImageGenerator assetImageGeneratorWithAsset:asset];
        gen.appliesPreferredTrackTransform = YES;
        gen.requestedTimeToleranceBefore = kCMTimeZero;
        gen.requestedTimeToleranceAfter = kCMTimeZero;
        gen.maximumSize = CGSizeMake(900, 1200);
        NSError *err = nil;
        CGImageRef cgImg = [gen copyCGImageAtTime:kCMTimeZero actualTime:NULL error:&err];
        if (cgImg) {
            UIImage *img = [UIImage imageWithCGImage:cgImg];
            CGImageRelease(cgImg);
            if (img && img.size.width > 0 && img.size.height > 0) {
                WriteLog([NSString stringWithFormat:@"从视频首帧提取预览图成功: %.0fx%.0f", img.size.width, img.size.height]);
                return img;
            }
        } else {
            WriteLog([NSString stringWithFormat:@"提取视频首帧失败: %@", err.localizedDescription]);
        }
    }

    CGSize targetSize = CGSizeMake(540, 720);
    UIGraphicsBeginImageContextWithOptions(targetSize, YES, 1.0);
    if (fallbackArtwork && fallbackArtwork.size.width > 0 && fallbackArtwork.size.height > 0) {
        CGFloat scale = MAX(targetSize.width / fallbackArtwork.size.width, targetSize.height / fallbackArtwork.size.height);
        CGFloat drawW = fallbackArtwork.size.width * scale;
        CGFloat drawH = fallbackArtwork.size.height * scale;
        [fallbackArtwork drawInRect:CGRectMake((targetSize.width - drawW) / 2.0, (targetSize.height - drawH) / 2.0, drawW, drawH)];
    } else {
        [[UIColor colorWithWhite:0.15 alpha:1.0] setFill];
        UIRectFill(CGRectMake(0, 0, targetSize.width, targetSize.height));
    }
    UIImage *fallback = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return fallback;
}

// ============================================================================
// 8. 锁屏注入主流程
// ============================================================================
static NSString *PreferredAnimatedArtworkKey(void) {
    if (@available(iOS 26.0, *)) {
        NSArray<NSString *> *keys = [MPNowPlayingInfoCenter supportedAnimatedArtworkKeys];
        if ([keys containsObject:MPNowPlayingInfoProperty3x4AnimatedArtwork]) {
            return MPNowPlayingInfoProperty3x4AnimatedArtwork;
        }
        if ([keys containsObject:MPNowPlayingInfoProperty1x1AnimatedArtwork]) {
            return MPNowPlayingInfoProperty1x1AnimatedArtwork;
        }
    }
    return nil;
}

static id BuildAnimatedArtwork(NSString *cacheHash, NSURL *localVideoURL, UIImage *previewImage) {
    if (@available(iOS 26.0, *)) {
        NSString *artworkID = [NSString stringWithFormat:@"coda_%@_3x4", cacheHash];
        MPMediaItemAnimatedArtwork *anim = [[MPMediaItemAnimatedArtwork alloc]
            initWithArtworkID:artworkID
            previewImageRequestHandler:^(CGSize requestedSize, void (^completionHandler)(UIImage * _Nullable)) {
                WriteLog([NSString stringWithFormat:@"系统请求预览图 size=%.0fx%.0f, 返回=%.0fx%.0f",
                          requestedSize.width, requestedSize.height,
                          previewImage.size.width, previewImage.size.height]);
                if (completionHandler) {
                    completionHandler(previewImage);
                }
            }
            videoAssetFileURLRequestHandler:^(CGSize requestedSize, void (^completionHandler)(NSURL * _Nullable)) {
                BOOL exists = [[NSFileManager defaultManager] fileExistsAtPath:localVideoURL.path];
                WriteLog([NSString stringWithFormat:@"系统请求视频文件 exists=%d, path=%@", exists, localVideoURL.lastPathComponent]);
                if (completionHandler) {
                    completionHandler(exists ? localVideoURL : nil);
                }
            }];
        return anim;
    }
    return nil;
}

static void MarkNoDynamicCover(NSString *songKey) {
    @synchronized(gAnimatedArtworkCache) {
        gAnimatedArtworkCache[songKey] = [NSNull null];
    }
    @synchronized(gInFlightSongs) {
        [gInFlightSongs removeObject:songKey];
    }
}

static void ProcessSongForDynamicCover(NSString *songKey, NSString *title, NSString *artist, UIImage *fallbackSquareImg) {
    EnsureGlobals();
    NSString *animatedKey = PreferredAnimatedArtworkKey();
    if (!animatedKey) {
        WriteLog(@"中止: 当前系统不支持动态封面 Key");
        MarkNoDynamicCover(songKey);
        return;
    }

    NSString *cacheHash = MD5Hex(songKey);
    NSString *cacheDir = CacheDirectoryPath();
    NSURL *rawURL = [NSURL fileURLWithPath:[cacheDir stringByAppendingPathComponent:[NSString stringWithFormat:@"%@_raw.mp4", cacheHash]]];
    NSURL *croppedURL = [NSURL fileURLWithPath:[cacheDir stringByAppendingPathComponent:[NSString stringWithFormat:@"%@_3x4.mp4", cacheHash]]];

    if ([[NSFileManager defaultManager] fileExistsAtPath:croppedURL.path]) {
        WriteLog(@"命中本地视频缓存");
    } else {
        NSString *videoUrlStr = FetchAppleMusicVideoURL(title, artist);
        NSString *sourceName = @"Apple Music";

        if (videoUrlStr.length == 0) {
            NSString *musicU = gMusicU;
            if (musicU.length == 0) {
                WriteLog(@"提示: 未找到 MUSIC_U，跳过网易云兜底");
                MarkNoDynamicCover(songKey);
                return;
            }
            NSString *songID = SearchNetEaseSongID(title, artist, musicU);
            if (songID.length > 0) {
                WriteLog([NSString stringWithFormat:@"网易云匹配到 songID: %@", songID]);
                videoUrlStr = FetchNetEaseDynamicCoverURL(songID, musicU);
                sourceName = @"网易云";
            } else {
                WriteLog(@"网易云未匹配到 songID");
            }
        }

        if (videoUrlStr.length == 0) {
            MarkNoDynamicCover(songKey);
            return;
        }
        if (!DownloadFileSync(videoUrlStr, rawURL)) {
            WriteLog([NSString stringWithFormat:@"%@ 视频下载失败", sourceName]);
            @synchronized(gInFlightSongs) { [gInFlightSongs removeObject:songKey]; }
            return;
        }
        WriteLog([NSString stringWithFormat:@"%@ 视频下载成功", sourceName]);
        if (!EnsureVideo3x4Sync(rawURL, croppedURL)) {
            @synchronized(gInFlightSongs) { [gInFlightSongs removeObject:songKey]; }
            return;
        }
        [[NSFileManager defaultManager] removeItemAtURL:rawURL error:nil];
    }

    UIImage *previewImage = Extract3x4PreviewImage(croppedURL, fallbackSquareImg);
    id animArtwork = BuildAnimatedArtwork(cacheHash, croppedURL, previewImage);
    if (!animArtwork) {
        @synchronized(gInFlightSongs) { [gInFlightSongs removeObject:songKey]; }
        return;
    }

    @synchronized(gAnimatedArtworkCache) {
        gAnimatedArtworkCache[songKey] = animArtwork;
    }
    @synchronized(gInFlightSongs) {
        [gInFlightSongs removeObject:songKey];
    }

    dispatch_async(dispatch_get_main_queue(), ^{
        if (![gCurrentSongKey isEqualToString:songKey]) return;
        MPNowPlayingInfoCenter *center = gLastTargetCenter ?: [MPNowPlayingInfoCenter defaultCenter];
        NSMutableDictionary *updated = gLastRawNowPlayingInfo ? [gLastRawNowPlayingInfo mutableCopy] : [NSMutableDictionary dictionary];
        updated[animatedKey] = animArtwork;
        BOOL isDefault = (center == [MPNowPlayingInfoCenter defaultCenter]);
        WriteLog([NSString stringWithFormat:@"已注入锁屏动态封面 (isDefault=%d): %@", isDefault, animatedKey]);
        if (orig_setNowPlayingInfo) {
            orig_setNowPlayingInfo(center, @selector(setNowPlayingInfo:), updated);
        }
    });
}

static void hooked_setNowPlayingInfo(id self, SEL _cmd, NSDictionary *nowPlayingInfo) {
    EnsureGlobals();
    if (!nowPlayingInfo) {
        orig_setNowPlayingInfo(self, _cmd, nil);
        return;
    }

    NSString *rawTitle = nowPlayingInfo[MPMediaItemPropertyTitle];
    NSString *rawArtist = nowPlayingInfo[MPMediaItemPropertyArtist];
    if (![rawTitle isKindOfClass:[NSString class]] || rawTitle.length == 0) {
        orig_setNowPlayingInfo(self, _cmd, nowPlayingInfo);
        return;
    }

    NSString *searchTitle = rawTitle;
    NSString *searchArtist = [rawArtist isKindOfClass:[NSString class]] ? rawArtist : @"";
    NSRange sepRange = [searchArtist rangeOfString:@" · "];
    if (sepRange.location != NSNotFound) {
        searchTitle = [[searchArtist substringToIndex:sepRange.location] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        searchArtist = [[searchArtist substringFromIndex:NSMaxRange(sepRange)] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    }

    NSString *songKey = [NSString stringWithFormat:@"%@|%@", searchTitle, searchArtist];
    gLastRawNowPlayingInfo = [nowPlayingInfo copy];
    gLastTargetCenter = (MPNowPlayingInfoCenter *)self;

    BOOL songChanged = ![gCurrentSongKey isEqualToString:songKey];
    if (songChanged) {
        gCurrentSongKey = [songKey copy];
        WriteLog([NSString stringWithFormat:@"检测到切歌: %@", songKey]);
    }

    id cachedAnim = nil;
    @synchronized(gAnimatedArtworkCache) {
        cachedAnim = gAnimatedArtworkCache[songKey];
    }

    if (cachedAnim == [NSNull null]) {
        orig_setNowPlayingInfo(self, _cmd, nowPlayingInfo);
        return;
    }

    NSString *animatedKey = PreferredAnimatedArtworkKey();
    if (cachedAnim && animatedKey) {
        NSMutableDictionary *mutableInfo = [nowPlayingInfo mutableCopy];
        mutableInfo[animatedKey] = cachedAnim;
        orig_setNowPlayingInfo(self, _cmd, mutableInfo);
        return;
    }

    orig_setNowPlayingInfo(self, _cmd, nowPlayingInfo);

    BOOL shouldFetch = NO;
    @synchronized(gInFlightSongs) {
        if (![gInFlightSongs containsObject:songKey]) {
            [gInFlightSongs addObject:songKey];
            shouldFetch = YES;
        }
    }

    if (shouldFetch) {
        UIImage *fallbackSquareImg = nil;
        MPMediaItemArtwork *art = nowPlayingInfo[MPMediaItemPropertyArtwork];
        if ([art isKindOfClass:[MPMediaItemArtwork class]]) {
            fallbackSquareImg = [art imageWithSize:CGSizeMake(600, 600)];
        }
        dispatch_async(gWorkQueue, ^{
            ProcessSongForDynamicCover(songKey, searchTitle, searchArtist, fallbackSquareImg);
        });
    }
}

// ============================================================================
// 9. 构造函数 (Swizzle)
// ============================================================================
static void SwizzleMethod(Class cls, SEL sel, IMP newIMP, IMP *outOrig) {
    if (!cls) return;
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return;
    *outOrig = method_getImplementation(m);
    method_setImplementation(m, newIMP);
}

__attribute__((constructor))
static void CodaDynamicCoverInit(void) {
    EnsureGlobals();
    WriteLog(@"=== 插件初始化成功 (Apple Music + 网易云双源) ===");
    SwizzleMethod([MPNowPlayingInfoCenter class], @selector(setNowPlayingInfo:), (IMP)hooked_setNowPlayingInfo, (IMP *)&orig_setNowPlayingInfo);
    SwizzleMethod([NSMutableURLRequest class], @selector(setValue:forHTTPHeaderField:), (IMP)hooked_reqSetValue, (IMP *)&orig_reqSetValue);
    SwizzleMethod([NSMutableURLRequest class], @selector(setAllHTTPHeaderFields:), (IMP)hooked_reqSetAllHeaders, (IMP *)&orig_reqSetAllHeaders);
    SwizzleMethod([NSURLSession class], @selector(dataTaskWithRequest:), (IMP)hooked_dataTaskWithRequest, (IMP *)&orig_dataTaskWithRequest);
    SwizzleMethod([NSURLSession class], @selector(dataTaskWithRequest:completionHandler:), (IMP)hooked_dataTaskWithRequestCompletion, (IMP *)&orig_dataTaskWithRequestCompletion);
}
// ============================================================================
// 1. 日志工具 (写入 Documents/CodaCoverLog.txt)
// ============================================================================
static NSString *LogFilePath(void) {
    static NSString *path = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
        path = [docs stringByAppendingPathComponent:@"CodaCoverLog.txt"];
    });
    return path;
}

static void WriteLog(NSString *msg) {
    if (!msg) return;
    static dispatch_queue_t logQueue = nil;
    static NSDateFormatter *fmt = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        logQueue = dispatch_queue_create("com.coda.dynamiccover.log", DISPATCH_QUEUE_SERIAL);
        fmt = [[NSDateFormatter alloc] init];
        fmt.dateFormat = @"HH:mm:ss";
    });
    NSString *timeStr = [fmt stringFromDate:[NSDate date]];
    NSString *line = [NSString stringWithFormat:@"[%@] %@\n", timeStr, msg];
    dispatch_async(logQueue, ^{
        NSString *path = LogFilePath();
        NSFileManager *fm = [NSFileManager defaultManager];
        if (![fm fileExistsAtPath:path]) {
            [line writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
        } else {
            NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
            if (fh) {
                [fh seekToEndOfFile];
                NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
                if (data) [fh writeData:data];
                [fh closeFile];
            }
        }
    });
}

// ============================================================================
// 2. 全局状态与缓存
// ============================================================================
static NSString *const kSavedMusicUKey = @"CodaDynamicCover_MUSIC_U";
static NSString *gMusicU = nil;
static NSString *gCurrentSongKey = nil;
static NSMutableDictionary<NSString *, id> *gAnimatedArtworkCache = nil;
static NSMutableSet<NSString *> *gInFlightSongs = nil;
static NSDictionary *gLastRawNowPlayingInfo = nil;
static __weak MPNowPlayingInfoCenter *gLastTargetCenter = nil;
static dispatch_queue_t gWorkQueue = nil;

static void (*orig_setNowPlayingInfo)(id, SEL, NSDictionary *) = NULL;
static void (*orig_reqSetValue)(id, SEL, NSString *, NSString *) = NULL;
static void (*orig_reqSetAllHeaders)(id, SEL, NSDictionary *) = NULL;
static NSURLSessionDataTask *(*orig_dataTaskWithRequest)(id, SEL, NSURLRequest *) = NULL;
static NSURLSessionDataTask *(*orig_dataTaskWithRequestCompletion)(id, SEL, NSURLRequest *, void (^)(NSData *, NSURLResponse *, NSError *)) = NULL;

static void EnsureGlobals(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        gAnimatedArtworkCache = [NSMutableDictionary dictionary];
        gInFlightSongs = [NSMutableSet set];
        gWorkQueue = dispatch_queue_create("com.coda.dynamiccover.work", DISPATCH_QUEUE_SERIAL);
        gMusicU = [[NSUserDefaults standardUserDefaults] stringForKey:kSavedMusicUKey];
    });
}

static NSString *CacheDirectoryPath(void) {
    NSString *caches = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject;
    NSString *dir = [caches stringByAppendingPathComponent:@"CodaDynamicCovers"];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return dir;
}

static NSString *MD5Hex(NSString *input) {
    NSData *data = [input dataUsingEncoding:NSUTF8StringEncoding];
    unsigned char digest[CC_MD5_DIGEST_LENGTH];
    CC_MD5(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *out = [NSMutableString stringWithCapacity:CC_MD5_DIGEST_LENGTH * 2];
    for (int i = 0; i < CC_MD5_DIGEST_LENGTH; i++) {
        [out appendFormat:@"%02x", digest[i]];
    }
    return out;
}

// ============================================================================
// 3. MUSIC_U 捕获
// ============================================================================
static void TryExtractMusicUFromCookieString(NSString *cookieStr, NSString *source) {
    if (!cookieStr || cookieStr.length == 0) return;
    NSRange range = [cookieStr rangeOfString:@"MUSIC_U="];
    if (range.location == NSNotFound) return;
    NSString *sub = [cookieStr substringFromIndex:NSMaxRange(range)];
    NSRange semi = [sub rangeOfString:@";"];
    NSString *val = (semi.location != NSNotFound) ? [sub substringToIndex:semi.location] : sub;
    val = [val stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (val.length > 20) {
        EnsureGlobals();
        if (![gMusicU isEqualToString:val]) {
            gMusicU = [val copy];
            [[NSUserDefaults standardUserDefaults] setObject:gMusicU forKey:kSavedMusicUKey];
            [[NSUserDefaults standardUserDefaults] synchronize];
            @synchronized(gAnimatedArtworkCache) {
                NSArray *keys = [gAnimatedArtworkCache allKeys];
                for (NSString *k in keys) {
                    if (gAnimatedArtworkCache[k] == [NSNull null]) {
                        [gAnimatedArtworkCache removeObjectForKey:k];
                    }
                }
            }
            WriteLog([NSString stringWithFormat:@"成功获取 MUSIC_U (来源:%@, 长度:%lu)", source, (unsigned long)val.length]);
        }
    }
}

static void InspectURLRequestForCookie(NSURLRequest *req, NSString *source) {
    if (!req) return;
    NSDictionary *headers = req.allHTTPHeaderFields;
    for (NSString *key in headers) {
        if ([key.lowercaseString isEqualToString:@"cookie"]) {
            TryExtractMusicUFromCookieString(headers[key], source);
        }
    }
    if (req.URL) {
        NSArray<NSHTTPCookie *> *cookies = [[NSHTTPCookieStorage sharedHTTPCookieStorage] cookiesForURL:req.URL];
        for (NSHTTPCookie *c in cookies) {
            if ([c.name isEqualToString:@"MUSIC_U"]) {
                TryExtractMusicUFromCookieString([NSString stringWithFormat:@"MUSIC_U=%@", c.value], @"CookieStorage");
            }
        }
    }
}

static void hooked_reqSetValue(id self, SEL _cmd, NSString *value, NSString *field) {
    if (field && [field.lowercaseString isEqualToString:@"cookie"]) {
        TryExtractMusicUFromCookieString(value, @"MutableReqSetValue");
    }
    if (orig_reqSetValue) orig_reqSetValue(self, _cmd, value, field);
}

static void hooked_reqSetAllHeaders(id self, SEL _cmd, NSDictionary *headers) {
    for (NSString *key in headers) {
        if ([key.lowercaseString isEqualToString:@"cookie"]) {
            TryExtractMusicUFromCookieString(headers[key], @"MutableReqSetAll");
        }
    }
    if (orig_reqSetAllHeaders) orig_reqSetAllHeaders(self, _cmd, headers);
}

static NSURLSessionDataTask *hooked_dataTaskWithRequest(id self, SEL _cmd, NSURLRequest *request) {
    InspectURLRequestForCookie(request, @"NSURLSessionDataTask");
    return orig_dataTaskWithRequest(self, _cmd, request);
}

static NSURLSessionDataTask *hooked_dataTaskWithRequestCompletion(id self, SEL _cmd, NSURLRequest *request, void (^completionHandler)(NSData *, NSURLResponse *, NSError *)) {
    InspectURLRequestForCookie(request, @"NSURLSessionDataTaskCompletion");
    return orig_dataTaskWithRequestCompletion(self, _cmd, request, completionHandler);
}

// ============================================================================
// 4. 通用同步 HTTP 请求
// ============================================================================
static NSData *HttpGetSync(NSString *urlString, NSDictionary<NSString *, NSString *> *headers, NSInteger *outStatus, NSError **outError) {
    NSURL *url = [NSURL URLWithString:urlString];
    if (!url) return nil;
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    req.timeoutInterval = 12.0;
    [req setValue:@"Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15" forHTTPHeaderField:@"User-Agent"];
    for (NSString *k in headers) {
        [req setValue:headers[k] forHTTPHeaderField:k];
    }

    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block NSData *respData = nil;
    __block NSInteger statusCode = 0;
    __block NSError *reqErr = nil;
    NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration defaultSessionConfiguration];
    NSURLSession *session = [NSURLSession sessionWithConfiguration:cfg];
    [[session dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        if ([response isKindOfClass:[NSHTTPURLResponse class]]) {
            statusCode = ((NSHTTPURLResponse *)response).statusCode;
        }
        reqErr = error;
        if (!error) respData = data;
        dispatch_semaphore_signal(sem);
    }] resume];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(13 * NSEC_PER_SEC)));
    [session finishTasksAndInvalidate];
    if (outStatus) *outStatus = statusCode;
    if (outError) *outError = reqErr;
    return respData;
}

static BOOL DownloadFileSync(NSString *urlStr, NSURL *destURL) {
    NSURL *url = [NSURL URLWithString:urlStr];
    if (!url) return NO;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block BOOL ok = NO;
    NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    NSURLSession *session = [NSURLSession sessionWithConfiguration:cfg];
    [[session downloadTaskWithURL:url completionHandler:^(NSURL *location, NSURLResponse *response, NSError *error) {
        if (location && !error) {
            [[NSFileManager defaultManager] removeItemAtURL:destURL error:nil];
            ok = [[NSFileManager defaultManager] moveItemAtURL:location toURL:destURL error:nil];
        }
        dispatch_semaphore_signal(sem);
    }] resume];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(30 * NSEC_PER_SEC)));
    [session finishTasksAndInvalidate];
    return ok;
}

// ============================================================================
// 5. Apple Music 动态封面获取 (iTunes Search + 专辑页 JSON + HLS MP4 解析)
// ============================================================================
static NSArray<NSString *> *SearchAppleMusicAlbumURLs(NSString *title, NSString *artist, NSString *country) {
    NSString *keyword = artist.length > 0 ? [NSString stringWithFormat:@"%@ %@", title, artist] : title;
    NSURLComponents *comps = [NSURLComponents componentsWithString:@"https://itunes.apple.com/search"];
    comps.queryItems = @[
        [NSURLQueryItem queryItemWithName:@"term" value:keyword ?: @""],
        [NSURLQueryItem queryItemWithName:@"media" value:@"music"],
        [NSURLQueryItem queryItemWithName:@"entity" value:@"song"],
        [NSURLQueryItem queryItemWithName:@"country" value:country],
        [NSURLQueryItem queryItemWithName:@"limit" value:@"10"]
    ];
    NSString *urlStr = comps.URL.absoluteString;
    NSInteger status = 0;
    NSError *err = nil;
    NSData *data = HttpGetSync(urlStr, nil, &status, &err);
    if (!data) {
        NSString *failUrl = err.userInfo[NSURLErrorFailingURLStringErrorKey] ?: urlStr;
        WriteLog([NSString stringWithFormat:@"Apple Music(%@) 请求失败: status=%ld, err=%@, url=%@",
                  country, (long)status, err.localizedDescription ?: @"超时", failUrl]);
        return @[];
    }
    NSDictionary *json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    NSArray *results = [json isKindOfClass:[NSDictionary class]] ? json[@"results"] : nil;
    if (![results isKindOfClass:[NSArray class]] || results.count == 0) {
        return @[];
    }
    NSMutableArray<NSString *> *urls = [NSMutableArray array];
    NSMutableSet<NSString *> *seenCollectionIDs = [NSMutableSet set];
    for (NSDictionary *item in results) {
        if (![item isKindOfClass:[NSDictionary class]]) continue;
        NSString *albumUrl = item[@"collectionViewUrl"];
        NSString *colID = item[@"collectionId"] ? [NSString stringWithFormat:@"%@", item[@"collectionId"]] : albumUrl;
        if ([albumUrl isKindOfClass:[NSString class]] && albumUrl.length > 0 && ![seenCollectionIDs containsObject:colID]) {
            [seenCollectionIDs addObject:colID];
            [urls addObject:albumUrl];
            if (urls.count >= 3) break;
        }
    }
    return urls;
}

static NSString *FindM3U8Recursively(id obj, NSArray<NSString *> *preferredKeys) {
    if ([obj isKindOfClass:[NSDictionary class]]) {
        NSDictionary *dict = (NSDictionary *)obj;
        // 先检查优先键名
        for (NSString *pk in preferredKeys) {
            id sub = dict[pk];
            if (sub) {
                NSString *found = FindM3U8Recursively(sub, preferredKeys);
                if (found) return found;
            }
        }
        // 再检查常见 video 字段
        id videoVal = dict[@"video"];
        if ([videoVal isKindOfClass:[NSString class]] && [videoVal containsString:@".m3u8"]) {
            return videoVal;
        }
        for (NSString *k in dict) {
            if ([preferredKeys containsObject:k]) continue;
            NSString *found = FindM3U8Recursively(dict[k], preferredKeys);
            if (found) return found;
        }
    } else if ([obj isKindOfClass:[NSArray class]]) {
        for (id item in (NSArray *)obj) {
            NSString *found = FindM3U8Recursively(item, preferredKeys);
            if (found) return found;
        }
    } else if ([obj isKindOfClass:[NSString class]]) {
        NSString *s = (NSString *)obj;
        if ([s hasPrefix:@"https://"] && [s containsString:@".m3u8"]) {
            return s;
        }
    }
    return nil;
}

static NSString *ExtractAppleMusicMasterM3U8FromHTML(NSString *html, BOOL logDebug) {
    if (html.length == 0) return nil;

    // 1. 优先从 serialized-server-data 的 album-detail-header 中提取
    NSRange idRange = [html rangeOfString:@"id=\"serialized-server-data\""];
    BOOL hasSerialized = (idRange.location != NSNotFound);
    if (hasSerialized) {
        NSRange tagEnd = [html rangeOfString:@">" options:0 range:NSMakeRange(idRange.location, html.length - idRange.location)];
        if (tagEnd.location != NSNotFound) {
            NSUInteger jsonStart = NSMaxRange(tagEnd);
            NSRange scriptEnd = [html rangeOfString:@"</script>" options:0 range:NSMakeRange(jsonStart, html.length - jsonStart)];
            if (scriptEnd.location != NSNotFound && scriptEnd.location > jsonStart) {
                NSString *jsonStr = [html substringWithRange:NSMakeRange(jsonStart, scriptEnd.location - jsonStart)];
                NSData *jsonData = [jsonStr dataUsingEncoding:NSUTF8StringEncoding];
                if (jsonData) {
                    id root = [NSJSONSerialization JSONObjectWithData:jsonData options:0 error:nil];
                    id sectionsContainer = nil;
                    if ([root isKindOfClass:[NSArray class]] && [root count] > 0 && [root[0] isKindOfClass:[NSDictionary class]]) {
                        sectionsContainer = root[0][@"data"][@"sections"];
                    } else if ([root isKindOfClass:[NSDictionary class]]) {
                        sectionsContainer = root[@"data"][@"sections"];
                    }
                    if ([sectionsContainer isKindOfClass:[NSArray class]]) {
                        for (NSDictionary *sec in (NSArray *)sectionsContainer) {
                            if (![sec isKindOfClass:[NSDictionary class]]) continue;
                            NSString *secID = sec[@"id"];
                            if (![secID isKindOfClass:[NSString class]] || ![secID containsString:@"album-detail-header"]) continue;
                            NSString *tallUrl = FindM3U8Recursively(sec, @[@"tallVideoArtwork", @"motionDetailTall", @"motionTallVideo3x4"]);
                            if (tallUrl) {
                                WriteLog(@"找到 Apple Music 原生 3:4 动态封面");
                                return tallUrl;
                            }
                            NSString *sqUrl = FindM3U8Recursively(sec, @[@"videoArtwork", @"motionDetailSquare", @"motionSquareVideo1x1"]);
                            if (sqUrl) {
                                WriteLog(@"找到 Apple Music 1:1 动态封面");
                                return sqUrl;
                            }
                        }
                    }
                }
            }
        }
    }

    // 2. 兜底：直接在 HTML 前半部分（推荐专辑之前）查找 mvod.itunes.apple.com/...m3u8
    NSRange moreRange = [html rangeOfString:@"you-might-also-like"];
    NSUInteger searchLimit = (moreRange.location != NSNotFound) ? moreRange.location : html.length;
    NSRange mvodRange = [html rangeOfString:@"https://mvod.itunes.apple.com/" options:0 range:NSMakeRange(0, searchLimit)];
    if (mvodRange.location != NSNotFound) {
        NSRange endQuote = [html rangeOfString:@"\"" options:0 range:NSMakeRange(mvodRange.location, html.length - mvodRange.location)];
        if (endQuote.location != NSNotFound) {
            NSString *candidate = [html substringWithRange:NSMakeRange(mvodRange.location, endQuote.location - mvodRange.location)];
            if ([candidate containsString:@".m3u8"]) {
                WriteLog(@"从网页中兜底提取到 Apple Music 视频流");
                return candidate;
            }
        }
    }

    if (logDebug) {
        BOOL hasMvodAnywhere = [html containsString:@"mvod.itunes.apple.com"];
        WriteLog([NSString stringWithFormat:@"[AppleDebug] htmlLen=%lu, hasSerialized=%d, hasMvod=%d",
                  (unsigned long)html.length, hasSerialized, hasMvodAnywhere]);
    }
    return nil;
}

static NSString *ResolveSingleMP4FromMasterM3U8(NSString *masterUrlStr) {
    NSData *masterData = HttpGetSync(masterUrlStr, nil, NULL, NULL);
    if (!masterData) return nil;
    NSString *masterText = [[NSString alloc] initWithData:masterData encoding:NSUTF8StringEncoding];
    if (masterText.length == 0) return nil;

    NSArray<NSString *> *lines = [masterText componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]];
    NSString *bestChildUri = nil;
    NSString *fallbackChildUri = nil;

    for (NSUInteger i = 0; i < lines.count; i++) {
        NSString *line = [lines[i] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (![line hasPrefix:@"#EXT-X-STREAM-INF:"]) continue;

        NSString *uri = nil;
        for (NSUInteger j = i + 1; j < lines.count; j++) {
            NSString *next = [lines[j] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (next.length == 0) continue;
            if ([next hasPrefix:@"#"]) break;
            uri = next;
            break;
        }
        if (!uri) continue;
        if (!fallbackChildUri) fallbackChildUri = uri;

        BOOL isAVC = [line containsString:@"avc1"];
        NSInteger width = 0;
        NSRange resRange = [line rangeOfString:@"RESOLUTION="];
        if (resRange.location != NSNotFound) {
            NSString *sub = [line substringFromIndex:NSMaxRange(resRange)];
            width = [sub integerValue];
        }
        if (isAVC && width >= 450 && width <= 1100) {
            bestChildUri = uri;
            break;
        }
    }

    NSString *chosenChild = bestChildUri ?: fallbackChildUri;
    if (!chosenChild) return nil;

    NSURL *masterURL = [NSURL URLWithString:masterUrlStr];
    NSURL *childURL = [NSURL URLWithString:chosenChild relativeToURL:masterURL].absoluteURL;
    if (!childURL) return nil;

    NSData *childData = HttpGetSync(childURL.absoluteString, nil, NULL, NULL);
    if (!childData) return nil;
    NSString *childText = [[NSString alloc] initWithData:childData encoding:NSUTF8StringEncoding];
    if (childText.length == 0) return nil;

    NSString *mp4Uri = nil;
    NSArray<NSString *> *childLines = [childText componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]];
    for (NSString *rawLine in childLines) {
        NSString *line = [rawLine stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if ([line hasPrefix:@"#EXT-X-MAP:"]) {
            NSRange uRange = [line rangeOfString:@"URI=\""];
            if (uRange.location != NSNotFound) {
                NSString *sub = [line substringFromIndex:NSMaxRange(uRange)];
                NSRange endQuote = [sub rangeOfString:@"\""];
                if (endQuote.location != NSNotFound) {
                    mp4Uri = [sub substringToIndex:endQuote.location];
                    break;
                }
            }
        } else if (![line hasPrefix:@"#"] && [line.lowercaseString containsString:@".mp4"]) {
            mp4Uri = line;
            break;
        }
    }
    if (!mp4Uri) return nil;
    NSURL *mp4URL = [NSURL URLWithString:mp4Uri relativeToURL:childURL].absoluteURL;
    return mp4URL.absoluteString;
}

static NSString *FetchAppleMusicVideoURL(NSString *title, NSString *artist) {
    NSArray<NSString *> *albumUrls = SearchAppleMusicAlbumURLs(title, artist, @"us");
    if (albumUrls.count == 0) {
        albumUrls = SearchAppleMusicAlbumURLs(title, artist, @"cn");
    }
    if (albumUrls.count == 0) {
        WriteLog(@"Apple Music 未搜索到匹配专辑");
        return nil;
    }

    for (NSUInteger idx = 0; idx < albumUrls.count; idx++) {
        NSString *albumUrl = albumUrls[idx];
        NSInteger status = 0;
        NSData *htmlData = HttpGetSync(albumUrl, @{@"Accept-Language": @"en-US,en;q=0.9,zh-CN;q=0.8"}, &status, NULL);
        if (!htmlData) {
            WriteLog([NSString stringWithFormat:@"Apple Music 专辑页拉取失败 status=%ld", (long)status]);
            continue;
        }
        NSString *html = [[NSString alloc] initWithData:htmlData encoding:NSUTF8StringEncoding];
        NSString *masterM3U8 = ExtractAppleMusicMasterM3U8FromHTML(html, (idx == 0));
        if (!masterM3U8) continue;

        NSString *mp4Url = ResolveSingleMP4FromMasterM3U8(masterM3U8);
        if (mp4Url) {
            WriteLog(@"解析到 Apple Music MP4 地址");
            return mp4Url;
        }
    }

    WriteLog([NSString stringWithFormat:@"Apple Music 已检查 %lu 张专辑，均无动态封面", (unsigned long)albumUrls.count]);
    return nil;
}

// ============================================================================
// 6. 网易云 EAPI 加解密与请求
// ============================================================================
static NSString *EncryptEapiParams(NSString *apiPath, NSDictionary *payload) {
    NSError *err = nil;
    NSData *jsonData = [NSJSONSerialization dataWithJSONObject:payload options:0 error:&err];
    if (!jsonData) return nil;
    NSString *jsonStr = [[NSString alloc] initWithData:jsonData encoding:NSUTF8StringEncoding];
    NSString *msg = [NSString stringWithFormat:@"nobody%@use%@md5forencrypt", apiPath, jsonStr];
    NSString *digest = MD5Hex(msg);
    NSString *plain = [NSString stringWithFormat:@"%@-36cd479b6b5-%@-36cd479b6b5-%@", apiPath, jsonStr, digest];
    NSData *plainData = [plain dataUsingEncoding:NSUTF8StringEncoding];

    const char *key = "e82ckenh8dichen8";
    size_t bufferSize = plainData.length + kCCBlockSizeAES128;
    void *buffer = malloc(bufferSize);
    size_t numBytesEncrypted = 0;

    CCCryptorStatus status = CCCrypt(kCCEncrypt,
                                     kCCAlgorithmAES,
                                     kCCOptionPKCS7Padding | kCCOptionECBMode,
                                     key,
                                     kCCKeySizeAES128,
                                     NULL,
                                     plainData.bytes,
                                     plainData.length,
                                     buffer,
                                     bufferSize,
                                     &numBytesEncrypted);
    if (status != kCCSuccess) {
        free(buffer);
        return nil;
    }
    const unsigned char *bytes = (const unsigned char *)buffer;
    NSMutableString *hex = [NSMutableString stringWithCapacity:numBytesEncrypted * 2];
    for (size_t i = 0; i < numBytesEncrypted; i++) {
        [hex appendFormat:@"%02X", bytes[i]];
    }
    free(buffer);
    return hex;
}

static NSDictionary *SendEapiSync(NSString *urlString, NSString *apiPath, NSDictionary *payload, NSString *musicU) {
    NSString *encParams = EncryptEapiParams(apiPath, payload);
    if (!encParams) return nil;

    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:urlString]];
    req.HTTPMethod = @"POST";
    req.timeoutInterval = 15.0;
    [req setValue:@"application/x-www-form-urlencoded" forHTTPHeaderField:@"Content-Type"];
    [req setValue:@"https://music.163.com" forHTTPHeaderField:@"Referer"];
    [req setValue:@"Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148" forHTTPHeaderField:@"User-Agent"];
    NSString *cookie = [NSString stringWithFormat:@"os=ios; appver=9.0.0; MUSIC_U=%@;", musicU ?: @""];
    [req setValue:cookie forHTTPHeaderField:@"Cookie"];

    NSString *bodyStr = [NSString stringWithFormat:@"params=%@", encParams];
    req.HTTPBody = [bodyStr dataUsingEncoding:NSUTF8StringEncoding];

    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block NSData *respData = nil;
    NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    NSURLSession *session = [NSURLSession sessionWithConfiguration:cfg];
    [[session dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        respData = data;
        dispatch_semaphore_signal(sem);
    }] resume];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(16 * NSEC_PER_SEC)));
    [session finishTasksAndInvalidate];

    if (!respData) return nil;
    id obj = [NSJSONSerialization JSONObjectWithData:respData options:0 error:nil];
    return [obj isKindOfClass:[NSDictionary class]] ? obj : nil;
}

static NSString *SearchNetEaseSongID(NSString *title, NSString *artist, NSString *musicU) {
    NSString *keyword = artist.length > 0 ? [NSString stringWithFormat:@"%@ %@", title, artist] : title;
    NSDictionary *payload = @{
        @"s": keyword ?: @"",
        @"type": @1,
        @"limit": @5,
        @"offset": @0,
        @"total": @YES,
        @"header": @{@"os": @"ios", @"appver": @"9.0.0"}
    };
    NSDictionary *res = SendEapiSync(@"https://interface.music.163.com/eapi/cloudsearch/pc", @"/api/cloudsearch/pc", payload, musicU);
    NSArray *songs = res[@"result"][@"songs"];
    if (![songs isKindOfClass:[NSArray class]] || songs.count == 0) return nil;
    id songID = songs.firstObject[@"id"];
    return songID ? [NSString stringWithFormat:@"%@", songID] : nil;
}

static NSString *FetchNetEaseDynamicCoverURL(NSString *songID, NSString *musicU) {
    NSDictionary *payload = @{
        @"songId": @([songID longLongValue]),
        @"header": @{@"os": @"ios", @"appver": @"9.0.0"}
    };
    NSDictionary *res = SendEapiSync(@"https://interface.music.163.com/eapi/songplay/dynamic-cover", @"/api/songplay/dynamic-cover", payload, musicU);
    NSInteger code = [res[@"code"] integerValue];
    NSString *videoUrl = nil;
    id dataObj = res[@"data"];
    if ([dataObj isKindOfClass:[NSDictionary class]]) {
        id u = dataObj[@"videoPlayUrl"];
        if ([u isKindOfClass:[NSString class]] && [u length] > 0) {
            videoUrl = u;
        }
    }
    WriteLog([NSString stringWithFormat:@"网易云接口返回 code=%ld, url=%@", (long)code, videoUrl ?: @"空"]);
    if ([videoUrl hasPrefix:@"http://"]) {
        videoUrl = [@"https://" stringByAppendingString:[videoUrl substringFromIndex:7]];
    }
    return videoUrl;
}

// ============================================================================
// 7. 视频 3:4 适配与 3:4 预览图提取
// ============================================================================
static BOOL EnsureVideo3x4Sync(NSURL *srcURL, NSURL *dstURL) {
    AVURLAsset *asset = [AVURLAsset assetWithURL:srcURL];
    AVAssetTrack *videoTrack = [asset tracksWithMediaType:AVMediaTypeVideo].firstObject;
    if (!videoTrack) return NO;

    CGAffineTransform t = videoTrack.preferredTransform;
    CGRect transformed = CGRectApplyAffineTransform(CGRectMake(0, 0, videoTrack.naturalSize.width, videoTrack.naturalSize.height), t);
    CGFloat srcW = fabs(transformed.size.width);
    CGFloat srcH = fabs(transformed.size.height);
    if (srcW <= 0 || srcH <= 0) return NO;

    if (fabs((srcW / srcH) - 0.75) < 0.02) {
        WriteLog([NSString stringWithFormat:@"视频已是 3:4 (%.0fx%.0f)，免裁切直接使用", srcW, srcH]);
        [[NSFileManager defaultManager] removeItemAtURL:dstURL error:nil];
        return [[NSFileManager defaultManager] moveItemAtURL:srcURL toURL:dstURL error:nil];
    }

    WriteLog([NSString stringWithFormat:@"原视频 %.0fx%.0f, 裁切至 3:4", srcW, srcH]);

    CGFloat cropW, cropH;
    if (srcW / srcH > 0.75) {
        cropH = floor(srcH / 2.0) * 2.0;
        cropW = floor((cropH * 3.0 / 4.0) / 2.0) * 2.0;
    } else {
        cropW = floor(srcW / 2.0) * 2.0;
        cropH = floor((cropW * 4.0 / 3.0) / 2.0) * 2.0;
    }

    CGFloat offsetX = (srcW - cropW) / 2.0;
    CGFloat offsetY = (srcH - cropH) / 2.0;

    CGAffineTransform normalize = CGAffineTransformTranslate(t, -transformed.origin.x, -transformed.origin.y);
    CGAffineTransform finalTransform = CGAffineTransformConcat(normalize, CGAffineTransformMakeTranslation(-offsetX, -offsetY));

    AVMutableVideoComposition *videoComp = [AVMutableVideoComposition videoComposition];
    videoComp.renderSize = CGSizeMake(cropW, cropH);
    videoComp.frameDuration = CMTimeMake(1, 30);

    AVMutableVideoCompositionInstruction *instruction = [AVMutableVideoCompositionInstruction videoCompositionInstruction];
    instruction.timeRange = CMTimeRangeMake(kCMTimeZero, asset.duration);

    AVMutableVideoCompositionLayerInstruction *layerInst = [AVMutableVideoCompositionLayerInstruction videoCompositionLayerInstructionWithAssetTrack:videoTrack];
    [layerInst setTransform:finalTransform atTime:kCMTimeZero];
    instruction.layerInstructions = @[layerInst];
    videoComp.instructions = @[instruction];

    [[NSFileManager defaultManager] removeItemAtURL:dstURL error:nil];
    AVAssetExportSession *exporter = [[AVAssetExportSession alloc] initWithAsset:asset presetName:AVAssetExportPresetHighestQuality];
    exporter.outputURL = dstURL;
    exporter.outputFileType = AVFileTypeMPEG4;
    exporter.videoComposition = videoComp;
    exporter.shouldOptimizeForNetworkUse = YES;

    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [exporter exportAsynchronouslyWithCompletionHandler:^{
        dispatch_semaphore_signal(sem);
    }];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(30 * NSEC_PER_SEC)));

    BOOL success = (exporter.status == AVAssetExportSessionStatusCompleted);
    if (!success) {
        WriteLog([NSString stringWithFormat:@"视频裁切失败: %@", exporter.error.localizedDescription]);
    } else {
        WriteLog(@"视频裁切导出成功");
    }
    return success;
}

static UIImage *Extract3x4PreviewImage(NSURL *videoURL, UIImage *fallbackArtwork) {
    if (videoURL) {
        AVURLAsset *asset = [AVURLAsset assetWithURL:videoURL];
        AVAssetImageGenerator *gen = [AVAssetImageGenerator assetImageGeneratorWithAsset:asset];
        gen.appliesPreferredTrackTransform = YES;
        gen.requestedTimeToleranceBefore = kCMTimeZero;
        gen.requestedTimeToleranceAfter = kCMTimeZero;
        gen.maximumSize = CGSizeMake(900, 1200);
        NSError *err = nil;
        CGImageRef cgImg = [gen copyCGImageAtTime:kCMTimeZero actualTime:NULL error:&err];
        if (cgImg) {
            UIImage *img = [UIImage imageWithCGImage:cgImg];
            CGImageRelease(cgImg);
            if (img && img.size.width > 0 && img.size.height > 0) {
                WriteLog([NSString stringWithFormat:@"从视频首帧提取预览图成功: %.0fx%.0f", img.size.width, img.size.height]);
                return img;
            }
        } else {
            WriteLog([NSString stringWithFormat:@"提取视频首帧失败: %@", err.localizedDescription]);
        }
    }

    CGSize targetSize = CGSizeMake(540, 720);
    UIGraphicsBeginImageContextWithOptions(targetSize, YES, 1.0);
    if (fallbackArtwork && fallbackArtwork.size.width > 0 && fallbackArtwork.size.height > 0) {
        CGFloat scale = MAX(targetSize.width / fallbackArtwork.size.width, targetSize.height / fallbackArtwork.size.height);
        CGFloat drawW = fallbackArtwork.size.width * scale;
        CGFloat drawH = fallbackArtwork.size.height * scale;
        [fallbackArtwork drawInRect:CGRectMake((targetSize.width - drawW) / 2.0, (targetSize.height - drawH) / 2.0, drawW, drawH)];
    } else {
        [[UIColor colorWithWhite:0.15 alpha:1.0] setFill];
        UIRectFill(CGRectMake(0, 0, targetSize.width, targetSize.height));
    }
    UIImage *fallback = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return fallback;
}

// ============================================================================
// 8. 锁屏注入主流程
// ============================================================================
static NSString *PreferredAnimatedArtworkKey(void) {
    if (@available(iOS 26.0, *)) {
        NSArray<NSString *> *keys = [MPNowPlayingInfoCenter supportedAnimatedArtworkKeys];
        if ([keys containsObject:MPNowPlayingInfoProperty3x4AnimatedArtwork]) {
            return MPNowPlayingInfoProperty3x4AnimatedArtwork;
        }
        if ([keys containsObject:MPNowPlayingInfoProperty1x1AnimatedArtwork]) {
            return MPNowPlayingInfoProperty1x1AnimatedArtwork;
        }
    }
    return nil;
}

static id BuildAnimatedArtwork(NSString *cacheHash, NSURL *localVideoURL, UIImage *previewImage) {
    if (@available(iOS 26.0, *)) {
        NSString *artworkID = [NSString stringWithFormat:@"coda_%@_3x4", cacheHash];
        MPMediaItemAnimatedArtwork *anim = [[MPMediaItemAnimatedArtwork alloc]
            initWithArtworkID:artworkID
            previewImageRequestHandler:^(CGSize requestedSize, void (^completionHandler)(UIImage * _Nullable)) {
                WriteLog([NSString stringWithFormat:@"系统请求预览图 size=%.0fx%.0f, 返回=%.0fx%.0f",
                          requestedSize.width, requestedSize.height,
                          previewImage.size.width, previewImage.size.height]);
                if (completionHandler) {
                    completionHandler(previewImage);
                }
            }
            videoAssetFileURLRequestHandler:^(CGSize requestedSize, void (^completionHandler)(NSURL * _Nullable)) {
                BOOL exists = [[NSFileManager defaultManager] fileExistsAtPath:localVideoURL.path];
                WriteLog([NSString stringWithFormat:@"系统请求视频文件 exists=%d, path=%@", exists, localVideoURL.lastPathComponent]);
                if (completionHandler) {
                    completionHandler(exists ? localVideoURL : nil);
                }
            }];
        return anim;
    }
    return nil;
}

static void MarkNoDynamicCover(NSString *songKey) {
    @synchronized(gAnimatedArtworkCache) {
        gAnimatedArtworkCache[songKey] = [NSNull null];
    }
    @synchronized(gInFlightSongs) {
        [gInFlightSongs removeObject:songKey];
    }
}

static void ProcessSongForDynamicCover(NSString *songKey, NSString *title, NSString *artist, UIImage *fallbackSquareImg) {
    EnsureGlobals();
    NSString *animatedKey = PreferredAnimatedArtworkKey();
    if (!animatedKey) {
        WriteLog(@"中止: 当前系统不支持动态封面 Key");
        MarkNoDynamicCover(songKey);
        return;
    }

    NSString *cacheHash = MD5Hex(songKey);
    NSString *cacheDir = CacheDirectoryPath();
    NSURL *rawURL = [NSURL fileURLWithPath:[cacheDir stringByAppendingPathComponent:[NSString stringWithFormat:@"%@_raw.mp4", cacheHash]]];
    NSURL *croppedURL = [NSURL fileURLWithPath:[cacheDir stringByAppendingPathComponent:[NSString stringWithFormat:@"%@_3x4.mp4", cacheHash]]];

    if ([[NSFileManager defaultManager] fileExistsAtPath:croppedURL.path]) {
        WriteLog(@"命中本地视频缓存");
    } else {
        NSString *videoUrlStr = FetchAppleMusicVideoURL(title, artist);
        NSString *sourceName = @"Apple Music";

        if (videoUrlStr.length == 0) {
            NSString *musicU = gMusicU;
            if (musicU.length == 0) {
                WriteLog(@"提示: 未找到 MUSIC_U，跳过网易云兜底");
                MarkNoDynamicCover(songKey);
                return;
            }
            NSString *songID = SearchNetEaseSongID(title, artist, musicU);
            if (songID.length > 0) {
                WriteLog([NSString stringWithFormat:@"网易云匹配到 songID: %@", songID]);
                videoUrlStr = FetchNetEaseDynamicCoverURL(songID, musicU);
                sourceName = @"网易云";
            } else {
                WriteLog(@"网易云未匹配到 songID");
            }
        }

        if (videoUrlStr.length == 0) {
            MarkNoDynamicCover(songKey);
            return;
        }
        if (!DownloadFileSync(videoUrlStr, rawURL)) {
            WriteLog([NSString stringWithFormat:@"%@ 视频下载失败", sourceName]);
            @synchronized(gInFlightSongs) { [gInFlightSongs removeObject:songKey]; }
            return;
        }
        WriteLog([NSString stringWithFormat:@"%@ 视频下载成功", sourceName]);
        if (!EnsureVideo3x4Sync(rawURL, croppedURL)) {
            @synchronized(gInFlightSongs) { [gInFlightSongs removeObject:songKey]; }
            return;
        }
        [[NSFileManager defaultManager] removeItemAtURL:rawURL error:nil];
    }

    UIImage *previewImage = Extract3x4PreviewImage(croppedURL, fallbackSquareImg);
    id animArtwork = BuildAnimatedArtwork(cacheHash, croppedURL, previewImage);
    if (!animArtwork) {
        @synchronized(gInFlightSongs) { [gInFlightSongs removeObject:songKey]; }
        return;
    }

    @synchronized(gAnimatedArtworkCache) {
        gAnimatedArtworkCache[songKey] = animArtwork;
    }
    @synchronized(gInFlightSongs) {
        [gInFlightSongs removeObject:songKey];
    }

    dispatch_async(dispatch_get_main_queue(), ^{
        if (![gCurrentSongKey isEqualToString:songKey]) return;
        MPNowPlayingInfoCenter *center = gLastTargetCenter ?: [MPNowPlayingInfoCenter defaultCenter];
        NSMutableDictionary *updated = gLastRawNowPlayingInfo ? [gLastRawNowPlayingInfo mutableCopy] : [NSMutableDictionary dictionary];
        updated[animatedKey] = animArtwork;
        BOOL isDefault = (center == [MPNowPlayingInfoCenter defaultCenter]);
        WriteLog([NSString stringWithFormat:@"已注入锁屏动态封面 (isDefault=%d): %@", isDefault, animatedKey]);
        if (orig_setNowPlayingInfo) {
            orig_setNowPlayingInfo(center, @selector(setNowPlayingInfo:), updated);
        }
    });
}

static void hooked_setNowPlayingInfo(id self, SEL _cmd, NSDictionary *nowPlayingInfo) {
    EnsureGlobals();
    if (!nowPlayingInfo) {
        orig_setNowPlayingInfo(self, _cmd, nil);
        return;
    }

    NSString *rawTitle = nowPlayingInfo[MPMediaItemPropertyTitle];
    NSString *rawArtist = nowPlayingInfo[MPMediaItemPropertyArtist];
    if (![rawTitle isKindOfClass:[NSString class]] || rawTitle.length == 0) {
        orig_setNowPlayingInfo(self, _cmd, nowPlayingInfo);
        return;
    }

    NSString *searchTitle = rawTitle;
    NSString *searchArtist = [rawArtist isKindOfClass:[NSString class]] ? rawArtist : @"";
    NSRange sepRange = [searchArtist rangeOfString:@" · "];
    if (sepRange.location != NSNotFound) {
        searchTitle = [[searchArtist substringToIndex:sepRange.location] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        searchArtist = [[searchArtist substringFromIndex:NSMaxRange(sepRange)] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    }

    NSString *songKey = [NSString stringWithFormat:@"%@|%@", searchTitle, searchArtist];
    gLastRawNowPlayingInfo = [nowPlayingInfo copy];
    gLastTargetCenter = (MPNowPlayingInfoCenter *)self;

    BOOL songChanged = ![gCurrentSongKey isEqualToString:songKey];
    if (songChanged) {
        gCurrentSongKey = [songKey copy];
        WriteLog([NSString stringWithFormat:@"检测到切歌: %@", songKey]);
    }

    id cachedAnim = nil;
    @synchronized(gAnimatedArtworkCache) {
        cachedAnim = gAnimatedArtworkCache[songKey];
    }

    if (cachedAnim == [NSNull null]) {
        orig_setNowPlayingInfo(self, _cmd, nowPlayingInfo);
        return;
    }

    NSString *animatedKey = PreferredAnimatedArtworkKey();
    if (cachedAnim && animatedKey) {
        NSMutableDictionary *mutableInfo = [nowPlayingInfo mutableCopy];
        mutableInfo[animatedKey] = cachedAnim;
        orig_setNowPlayingInfo(self, _cmd, mutableInfo);
        return;
    }

    orig_setNowPlayingInfo(self, _cmd, nowPlayingInfo);

    BOOL shouldFetch = NO;
    @synchronized(gInFlightSongs) {
        if (![gInFlightSongs containsObject:songKey]) {
            [gInFlightSongs addObject:songKey];
            shouldFetch = YES;
        }
    }

    if (shouldFetch) {
        UIImage *fallbackSquareImg = nil;
        MPMediaItemArtwork *art = nowPlayingInfo[MPMediaItemPropertyArtwork];
        if ([art isKindOfClass:[MPMediaItemArtwork class]]) {
            fallbackSquareImg = [art imageWithSize:CGSizeMake(600, 600)];
        }
        dispatch_async(gWorkQueue, ^{
            ProcessSongForDynamicCover(songKey, searchTitle, searchArtist, fallbackSquareImg);
        });
    }
}

// ============================================================================
// 9. 构造函数 (Swizzle)
// ============================================================================
static void SwizzleMethod(Class cls, SEL sel, IMP newIMP, IMP *outOrig) {
    if (!cls) return;
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return;
    *outOrig = method_getImplementation(m);
    method_setImplementation(m, newIMP);
}

__attribute__((constructor))
static void CodaDynamicCoverInit(void) {
    EnsureGlobals();
    WriteLog(@"=== 插件初始化成功 (Apple Music + 网易云双源) ===");
    SwizzleMethod([MPNowPlayingInfoCenter class], @selector(setNowPlayingInfo:), (IMP)hooked_setNowPlayingInfo, (IMP *)&orig_setNowPlayingInfo);
    SwizzleMethod([NSMutableURLRequest class], @selector(setValue:forHTTPHeaderField:), (IMP)hooked_reqSetValue, (IMP *)&orig_reqSetValue);
    SwizzleMethod([NSMutableURLRequest class], @selector(setAllHTTPHeaderFields:), (IMP)hooked_reqSetAllHeaders, (IMP *)&orig_reqSetAllHeaders);
    SwizzleMethod([NSURLSession class], @selector(dataTaskWithRequest:), (IMP)hooked_dataTaskWithRequest, (IMP *)&orig_dataTaskWithRequest);
    SwizzleMethod([NSURLSession class], @selector(dataTaskWithRequest:completionHandler:), (IMP)hooked_dataTaskWithRequestCompletion, (IMP *)&orig_dataTaskWithRequestCompletion);
}
