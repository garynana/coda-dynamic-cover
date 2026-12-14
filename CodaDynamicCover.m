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
static NSMutableDictionary<NSString *, id> *gAnimatedArtworkCache = nil; // 值可能是 MPMediaItemAnimatedArtwork 或 NSNull(无动态封面)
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
// 4. 网易云 EAPI 加解密与请求
// ============================================================================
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

static NSString *SearchSongID(NSString *title, NSString *artist, NSString *musicU) {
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

static NSString *FetchDynamicCoverURL(NSString *songID, NSString *musicU) {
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
    WriteLog([NSString stringWithFormat:@"动态封面接口返回 code=%ld, url=%@", (long)code, videoUrl ?: @"空"]);
    if ([videoUrl hasPrefix:@"http://"]) {
        videoUrl = [@"https://" stringByAppendingString:[videoUrl substringFromIndex:7]];
    }
    return videoUrl;
}

// ============================================================================
// 5. 视频下载、3:4 裁切与 3:4 预览图提取
// ============================================================================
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

static BOOL CropVideoTo3x4Sync(NSURL *srcURL, NSURL *dstURL) {
    AVURLAsset *asset = [AVURLAsset assetWithURL:srcURL];
    AVAssetTrack *videoTrack = [asset tracksWithMediaType:AVMediaTypeVideo].firstObject;
    if (!videoTrack) return NO;

    CGAffineTransform t = videoTrack.preferredTransform;
    CGRect transformed = CGRectApplyAffineTransform(CGRectMake(0, 0, videoTrack.naturalSize.width, videoTrack.naturalSize.height), t);
    CGFloat srcW = fabs(transformed.size.width);
    CGFloat srcH = fabs(transformed.size.height);
    if (srcW <= 0 || srcH <= 0) return NO;

    WriteLog([NSString stringWithFormat:@"原视频 %.0fx%.0f, 目标 3:4", srcW, srcH]);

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
    WriteLog([NSString stringWithFormat:@"使用兜底 3:4 预览图: %.0fx%.0f", fallback.size.width, fallback.size.height]);
    return fallback;
}

// ============================================================================
// 6. 锁屏注入逻辑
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

static id BuildAnimatedArtwork(NSString *songID, NSURL *localVideoURL, UIImage *previewImage) {
    if (@available(iOS 26.0, *)) {
        NSString *artworkID = [NSString stringWithFormat:@"coda_%@_3x4", songID];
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
    NSString *musicU = gMusicU;
    if (musicU.length == 0) {
        WriteLog(@"中止: 未找到 MUSIC_U");
        @synchronized(gInFlightSongs) { [gInFlightSongs removeObject:songKey]; }
        return;
    }

    NSString *animatedKey = PreferredAnimatedArtworkKey();
    if (!animatedKey) {
        WriteLog(@"中止: 当前系统不支持动态封面 Key");
        MarkNoDynamicCover(songKey);
        return;
    }

    NSString *songID = SearchSongID(title, artist, musicU);
    if (songID.length == 0) {
        WriteLog(@"中止: 未匹配到网易云 songID");
        MarkNoDynamicCover(songKey);
        return;
    }
    WriteLog([NSString stringWithFormat:@"匹配到 songID: %@", songID]);

    NSString *cacheDir = CacheDirectoryPath();
    NSURL *rawURL = [NSURL fileURLWithPath:[cacheDir stringByAppendingPathComponent:[NSString stringWithFormat:@"%@_raw.mp4", songID]]];
    NSURL *croppedURL = [NSURL fileURLWithPath:[cacheDir stringByAppendingPathComponent:[NSString stringWithFormat:@"%@_3x4.mp4", songID]]];

    if ([[NSFileManager defaultManager] fileExistsAtPath:croppedURL.path]) {
        WriteLog(@"命中本地视频缓存");
    } else {
        NSString *videoUrlStr = FetchDynamicCoverURL(songID, musicU);
        if (videoUrlStr.length == 0) {
            MarkNoDynamicCover(songKey);
            return;
        }
        if (!DownloadFileSync(videoUrlStr, rawURL)) {
            WriteLog(@"视频下载失败");
            @synchronized(gInFlightSongs) { [gInFlightSongs removeObject:songKey]; }
            return;
        }
        WriteLog(@"视频下载并保存成功");
        if (!CropVideoTo3x4Sync(rawURL, croppedURL)) {
            @synchronized(gInFlightSongs) { [gInFlightSongs removeObject:songKey]; }
            return;
        }
        [[NSFileManager defaultManager] removeItemAtURL:rawURL error:nil];
    }

    UIImage *previewImage = Extract3x4PreviewImage(croppedURL, fallbackSquareImg);
    id animArtwork = BuildAnimatedArtwork(songID, croppedURL, previewImage);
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

    // 兼容 Coda 锁屏歌词模式：歌手栏为 "歌名 · 歌手"，标题栏为当前歌词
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
        // 已知该歌曲无动态封面，直接透传，不重复查询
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
// 7. 构造函数 (Swizzle)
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
    WriteLog(@"=== 插件初始化成功 ===");
    SwizzleMethod([MPNowPlayingInfoCenter class], @selector(setNowPlayingInfo:), (IMP)hooked_setNowPlayingInfo, (IMP *)&orig_setNowPlayingInfo);
    SwizzleMethod([NSMutableURLRequest class], @selector(setValue:forHTTPHeaderField:), (IMP)hooked_reqSetValue, (IMP *)&orig_reqSetValue);
    SwizzleMethod([NSMutableURLRequest class], @selector(setAllHTTPHeaderFields:), (IMP)hooked_reqSetAllHeaders, (IMP *)&orig_reqSetAllHeaders);
    SwizzleMethod([NSURLSession class], @selector(dataTaskWithRequest:), (IMP)hooked_dataTaskWithRequest, (IMP *)&orig_dataTaskWithRequest);
    SwizzleMethod([NSURLSession class], @selector(dataTaskWithRequest:completionHandler:), (IMP)hooked_dataTaskWithRequestCompletion, (IMP *)&orig_dataTaskWithRequestCompletion);
}
