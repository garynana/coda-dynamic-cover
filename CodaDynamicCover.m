#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <MediaPlayer/MediaPlayer.h>
#import <AVFoundation/AVFoundation.h>
#import <CommonCrypto/CommonCryptor.h>
#import <CommonCrypto/CommonDigest.h>
#import <objc/runtime.h>

static NSString * const kDefaultsMusicUKey = @"CodaDynamicCover_MUSIC_U";
static NSString * const kEapiKey = @"e82ckenh8dichen8";

static IMP gOriginalSetNowPlayingInfo = NULL;
static IMP gOriginalDataTaskWithRequest = NULL;
static IMP gOriginalDataTaskWithRequestHandler = NULL;
static IMP gOriginalSetHeaderValue = NULL;
static IMP gOriginalSetAllHeaders = NULL;

static NSString *gCurrentTrackKey = nil;
static NSString *gCapturedMusicU = nil;
static id gCachedAnimatedArtwork = nil;
static NSString *gCachedArtworkKeyName = nil;
static NSString *gCachedArtworkTrackKey = nil;
static dispatch_queue_t gWorkQueue = nil;
static NSObject *gStateLock = nil;

#pragma mark - 0. 文件日志

static void CodaWriteLog(NSString *msg) {
    @synchronized (gStateLock) {
        NSArray<NSURL *> *docs = [[NSFileManager defaultManager] URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask];
        NSURL *logURL = [docs.firstObject URLByAppendingPathComponent:@"CodaCoverLog.txt"];
        NSDateFormatter *df = [[NSDateFormatter alloc] init];
        df.dateFormat = @"HH:mm:ss";
        NSString *line = [NSString stringWithFormat:@"[%@] %@\n", [df stringFromDate:[NSDate date]], msg];
        NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
        if ([[NSFileManager defaultManager] fileExistsAtPath:logURL.path]) {
            NSFileHandle *fh = [NSFileHandle fileHandleForWritingToURL:logURL error:nil];
            [fh seekToEndOfFile];
            [fh writeData:data];
            [fh closeFile];
        } else {
            [data writeToURL:logURL atomically:YES];
        }
    }
}

#pragma mark - 1. Cookie 自动捕获、扫描与兜底读取

static void CodaSaveMusicU(NSString *value, NSString *source) {
    if (value.length < 10) return;
    @synchronized (gStateLock) {
        if (![gCapturedMusicU isEqualToString:value]) {
            gCapturedMusicU = value;
            [[NSUserDefaults standardUserDefaults] setObject:value forKey:kDefaultsMusicUKey];
            CodaWriteLog([NSString stringWithFormat:@"成功获取 MUSIC_U (来源:%@, 长度:%lu)", source, (unsigned long)value.length]);
        }
    }
}

static void CodaExtractMusicUFromText(NSString * _Nullable text, NSString *source) {
    if (text.length == 0) return;
    NSRange range = [text rangeOfString:@"MUSIC_U="];
    if (range.location == NSNotFound) return;

    NSString *sub = [text substringFromIndex:range.location + range.length];
    NSCharacterSet *stopSet = [NSCharacterSet characterSetWithCharactersInString:@";\"' \r\n\t,"];
    NSRange stopRange = [sub rangeOfCharacterFromSet:stopSet];
    NSString *value = (stopRange.location != NSNotFound) ? [sub substringToIndex:stopRange.location] : sub;
    CodaSaveMusicU(value, source);
}

static void CodaScanUserDefaultsForMusicU(void) {
    NSDictionary *dict = [[NSUserDefaults standardUserDefaults] dictionaryRepresentation];
    for (NSString *key in dict) {
        if ([key isEqualToString:kDefaultsMusicUKey]) continue;
        id val = dict[key];
        if ([val isKindOfClass:[NSString class]]) {
            CodaExtractMusicUFromText((NSString *)val, @"UserDefaults");
        } else if ([val isKindOfClass:[NSData class]]) {
            NSString *str = [[NSString alloc] initWithData:(NSData *)val encoding:NSUTF8StringEncoding];
            if (str) CodaExtractMusicUFromText(str, @"UserDefaultsData");
        }
    }
}

static void CodaInspectSessionAndURL(id _Nullable session, NSURL * _Nullable url, NSURLRequest * _Nullable request) {
    NSString *host = url.host.lowercaseString ?: request.URL.host.lowercaseString;
    if (!host || ![host containsString:@"163.com"]) return;

    if (request) {
        NSString *cookieHeader = request.allHTTPHeaderFields[@"Cookie"] ?: request.allHTTPHeaderFields[@"cookie"];
        CodaExtractMusicUFromText(cookieHeader, @"RequestHeader");
    }

    if ([session isKindOfClass:[NSURLSession class]]) {
        NSHTTPCookieStorage *storage = ((NSURLSession *)session).configuration.HTTPCookieStorage;
        for (NSHTTPCookie *cookie in storage.cookies) {
            if ([cookie.domain containsString:@"163.com"] && [cookie.name isEqualToString:@"MUSIC_U"]) {
                CodaSaveMusicU(cookie.value, @"SessionStorage");
            }
        }
    }
}

static NSString * _Nullable CodaGetActiveMusicU(void) {
    @synchronized (gStateLock) {
        if (gCapturedMusicU.length > 0) return gCapturedMusicU;
    }

    NSArray<NSURL *> *docs = [[NSFileManager defaultManager] URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask];
    NSURL *manualFile = [docs.firstObject URLByAppendingPathComponent:@"music_u.txt"];
    if ([[NSFileManager defaultManager] fileExistsAtPath:manualFile.path]) {
        NSString *content = [NSString stringWithContentsOfURL:manualFile encoding:NSUTF8StringEncoding error:nil];
        content = [content stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if ([content containsString:@"MUSIC_U="]) {
            CodaExtractMusicUFromText(content, @"music_u.txt");
        } else if (content.length > 10) {
            CodaSaveMusicU(content, @"music_u.txt");
        }
        @synchronized (gStateLock) {
            if (gCapturedMusicU.length > 0) return gCapturedMusicU;
        }
    }

    for (NSHTTPCookie *cookie in [NSHTTPCookieStorage sharedHTTPCookieStorage].cookies) {
        if ([cookie.domain containsString:@"163.com"] && [cookie.name isEqualToString:@"MUSIC_U"] && cookie.value.length > 0) {
            CodaSaveMusicU(cookie.value, @"SharedCookie");
            return cookie.value;
        }
    }

    CodaScanUserDefaultsForMusicU();
    @synchronized (gStateLock) {
        if (gCapturedMusicU.length > 0) return gCapturedMusicU;
    }

    NSString *saved = [[NSUserDefaults standardUserDefaults] stringForKey:kDefaultsMusicUKey];
    if (saved.length > 0) {
        @synchronized (gStateLock) { gCapturedMusicU = saved; }
    }
    return saved;
}

#pragma mark - 2. CommonCrypto EAPI 加解密

static NSString *CodaMD5LowerHex(NSString *input) {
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

static NSData * _Nullable CodaAES128ECB(NSData *input, CCOperation op) {
    NSData *keyData = [kEapiKey dataUsingEncoding:NSUTF8StringEncoding];
    size_t outCapacity = input.length + kCCBlockSizeAES128;
    NSMutableData *outData = [NSMutableData dataWithLength:outCapacity];
    size_t outLength = 0;

    CCCryptorStatus status = CCCrypt(op,
                                     kCCAlgorithmAES128,
                                     kCCOptionPKCS7Padding | kCCOptionECBMode,
                                     keyData.bytes, keyData.length,
                                     NULL,
                                     input.bytes, input.length,
                                     outData.mutableBytes, outCapacity,
                                     &outLength);
    if (status != kCCSuccess) return nil;
    outData.length = outLength;
    return outData;
}

static NSString *CodaDataToUpperHex(NSData *data) {
    const unsigned char *bytes = (const unsigned char *)data.bytes;
    NSMutableString *hex = [NSMutableString stringWithCapacity:data.length * 2];
    for (NSUInteger i = 0; i < data.length; i++) {
        [hex appendFormat:@"%02X", bytes[i]];
    }
    return hex;
}

static void CodaEapiPost(NSString *apiPath, NSString *eapiUrlPath, NSDictionary *payload,
                         void (^completion)(NSDictionary * _Nullable json)) {
    NSData *jsonData = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];
    if (!jsonData) { completion(nil); return; }
    NSString *jsonStr = [[NSString alloc] initWithData:jsonData encoding:NSUTF8StringEncoding];

    NSString *digestInput = [NSString stringWithFormat:@"nobody%@use%@md5forencrypt", apiPath, jsonStr];
    NSString *md5 = CodaMD5LowerHex(digestInput);
    NSString *plain = [NSString stringWithFormat:@"%@-36cd479b6b5-%@-36cd479b6b5-%@", apiPath, jsonStr, md5];

    NSData *encrypted = CodaAES128ECB([plain dataUsingEncoding:NSUTF8StringEncoding], kCCEncrypt);
    if (!encrypted) { completion(nil); return; }

    NSString *bodyStr = [NSString stringWithFormat:@"params=%@", CodaDataToUpperHex(encrypted)];
    NSString *urlStr = [NSString stringWithFormat:@"https://interface.music.163.com%@", eapiUrlPath];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:urlStr]];
    req.HTTPMethod = @"POST";
    req.HTTPBody = [bodyStr dataUsingEncoding:NSUTF8StringEncoding];
    [req setValue:@"application/x-www-form-urlencoded" forHTTPHeaderField:@"Content-Type"];

    long long ts = (long long)[[NSDate date] timeIntervalSince1970];
    NSString *musicU = CodaGetActiveMusicU() ?: @"";
    NSString *cookie = [NSString stringWithFormat:@"os=pc; appver=3.1.23.204814; buildver=%lld; channel=netease; MUSIC_U=%@;", ts, musicU];
    [req setValue:cookie forHTTPHeaderField:@"Cookie"];

    [[[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *res, NSError *err) {
        if (err || !data) {
            CodaWriteLog([NSString stringWithFormat:@"请求 %@ 失败: %@", eapiUrlPath, err.localizedDescription]);
            completion(nil);
            return;
        }
        NSDictionary *json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if (!json) {
            NSData *decrypted = CodaAES128ECB(data, kCCDecrypt);
            if (decrypted) {
                json = [NSJSONSerialization JSONObjectWithData:decrypted options:0 error:nil];
            }
        }
        completion([json isKindOfClass:[NSDictionary class]] ? json : nil);
    }] resume];
}

#pragma mark - 3. 本地缓存、图片裁切、视频自动裁切

static NSURL *CodaCacheDirectoryURL(void) {
    NSArray<NSURL *> *urls = [[NSFileManager defaultManager] URLsForDirectory:NSCachesDirectory inDomains:NSUserDomainMask];
    NSURL *dir = [urls.firstObject URLByAppendingPathComponent:@"CodaDynamicCovers" isDirectory:YES];
    [[NSFileManager defaultManager] createDirectoryAtURL:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return dir;
}

static NSURL *CodaLocalRawVideoURLForSongID(NSString *songID) {
    return [CodaCacheDirectoryURL() URLByAppendingPathComponent:[NSString stringWithFormat:@"%@_raw.mp4", songID]];
}

static NSURL *CodaLocalCroppedVideoURLForSongID(NSString *songID, BOOL is3x4) {
    return [CodaCacheDirectoryURL() URLByAppendingPathComponent:[NSString stringWithFormat:@"%@_%@.mp4", songID, is3x4 ? @"3x4" : @"1x1"]];
}

static UIImage * _Nullable CodaCropImageToAspect(UIImage * _Nullable image, CGFloat targetAspect) {
    if (!image || image.size.width <= 0 || image.size.height <= 0) return image;
    CGFloat srcAspect = image.size.width / image.size.height;
    if (fabs(srcAspect - targetAspect) < 0.02) return image;

    CGFloat cropW = image.size.width;
    CGFloat cropH = image.size.height;
    if (srcAspect > targetAspect) cropW = cropH * targetAspect;
    else cropH = cropW / targetAspect;

    CGFloat x = (image.size.width - cropW) * 0.5;
    CGFloat y = (image.size.height - cropH) * 0.5;
    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
    fmt.scale = image.scale;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(cropW, cropH) format:fmt];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext * _Nonnull ctx) {
        [image drawAtPoint:CGPointMake(-x, -y)];
    }];
}

static void CodaPrepareCompliantVideo(NSString *songID, NSURL *rawURL, BOOL supports1x1, BOOL supports3x4,
                                      void (^completion)(NSURL * _Nullable finalURL, BOOL is3x4)) {
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:rawURL options:nil];
    [asset loadTracksWithMediaType:AVMediaTypeVideo completionHandler:^(NSArray<AVAssetTrack *> * _Nullable tracks, NSError * _Nullable error) {
        AVAssetTrack *track = tracks.firstObject;
        if (!track || error) { completion(rawURL, supports3x4); return; }

        CGRect transformedRect = CGRectApplyAffineTransform(CGRectMake(0, 0, track.naturalSize.width, track.naturalSize.height), track.preferredTransform);
        CGFloat dispW = fabs(transformedRect.size.width);
        CGFloat dispH = fabs(transformedRect.size.height);
        if (dispW <= 0 || dispH <= 0) { completion(rawURL, supports3x4); return; }

        CGFloat srcAspect = dispW / dispH;
        BOOL use3x4 = supports3x4 && (!supports1x1 || srcAspect < 0.88);
        CGFloat targetAspect = use3x4 ? 0.75 : 1.0;

        if (fabs(srcAspect - targetAspect) < 0.025) {
            completion(rawURL, use3x4);
            return;
        }

        NSURL *croppedURL = CodaLocalCroppedVideoURLForSongID(songID, use3x4);
        if ([[NSFileManager defaultManager] fileExistsAtPath:croppedURL.path]) {
            completion(croppedURL, use3x4);
            return;
        }

        CGFloat cropW = dispW;
        CGFloat cropH = dispH;
        if (srcAspect > targetAspect) cropW = dispH * targetAspect;
        else cropH = dispW / targetAspect;

        cropW = floor(cropW / 2.0) * 2.0;
        cropH = floor(cropH / 2.0) * 2.0;
        CGFloat offsetX = (dispW - cropW) * 0.5;
        CGFloat offsetY = (dispH - cropH) * 0.5;

        CGAffineTransform normT = CGAffineTransformConcat(track.preferredTransform, CGAffineTransformMakeTranslation(-transformedRect.origin.x, -transformedRect.origin.y));
        CGAffineTransform finalT = CGAffineTransformConcat(normT, CGAffineTransformMakeTranslation(-offsetX, -offsetY));

        AVMutableVideoComposition *videoComp = [AVMutableVideoComposition videoComposition];
        videoComp.renderSize = CGSizeMake(cropW, cropH);
        videoComp.frameDuration = CMTimeMake(1, 30);

        AVMutableVideoCompositionInstruction *inst = [AVMutableVideoCompositionInstruction videoCompositionInstruction];
        inst.timeRange = CMTimeRangeMake(kCMTimeZero, asset.duration);

        AVMutableVideoCompositionLayerInstruction *layerInst = [AVMutableVideoCompositionLayerInstruction videoCompositionLayerInstructionWithAssetTrack:track];
        [layerInst setTransform:finalT atTime:kCMTimeZero];
        inst.layerInstructions = @[layerInst];
        videoComp.instructions = @[inst];

        [[NSFileManager defaultManager] removeItemAtURL:croppedURL error:nil];
        AVAssetExportSession *exporter = [[AVAssetExportSession alloc] initWithAsset:asset presetName:AVAssetExportPresetHighestQuality];
        exporter.outputURL = croppedURL;
        exporter.outputFileType = AVFileTypeMPEG4;
        exporter.videoComposition = videoComp;
        exporter.shouldOptimizeForNetworkUse = YES;

        [exporter exportAsynchronouslyWithCompletionHandler:^{
            if (exporter.status == AVAssetExportSessionStatusCompleted) {
                completion(croppedURL, use3x4);
            } else {
                completion(rawURL, use3x4);
            }
        }];
    }];
}

#pragma mark - 4. 曲目匹配与直连下载

static BOOL CodaStringContainsNoiseTag(NSString *text) {
    NSString *lower = text.lowercaseString;
    NSArray<NSString *> *tags = @[@"live", @"伴奏", @"remix", @"dj版", @"dj ", @"翻唱", @"cover", @"纯音乐", @"instrumental"];
    for (NSString *tag in tags) {
        if ([lower containsString:tag]) return YES;
    }
    return NO;
}

static NSString * _Nullable CodaPickBestSongID(NSArray<NSDictionary *> *songs, NSString *targetTitle, NSTimeInterval targetDurationSec) {
    if (songs.count == 0) return nil;
    BOOL targetHasNoise = CodaStringContainsNoiseTag(targetTitle);
    NSString *bestID = nil;
    NSInteger bestScore = NSIntegerMin;

    for (NSDictionary *song in songs) {
        NSString *songID = [NSString stringWithFormat:@"%@", song[@"id"] ?: @""];
        if (songID.length == 0) continue;

        NSString *candName = [song[@"name"] isKindOfClass:[NSString class]] ? song[@"name"] : @"";
        NSTimeInterval candDurationSec = [song[@"dt"] doubleValue] / 1000.0;
        NSInteger score = 0;

        if (!targetHasNoise && CodaStringContainsNoiseTag(candName)) score -= 100;
        if ([candName.lowercaseString isEqualToString:targetTitle.lowercaseString]) score += 50;
        else if ([candName.lowercaseString containsString:targetTitle.lowercaseString]) score += 20;

        if (targetDurationSec > 1.0 && candDurationSec > 1.0) {
            NSTimeInterval diff = fabs(candDurationSec - targetDurationSec);
            if (diff <= 2.0) score += 60;
            else if (diff <= 4.0) score += 30;
            else if (diff > 10.0) score -= 40;
        }
        if (score > bestScore) { bestScore = score; bestID = songID; }
    }
    return bestID;
}

static void FetchNeteaseDynamicCoverDirect(NSString *title, NSString *artist, NSTimeInterval durationSec,
                                           void (^completion)(NSString * _Nullable songID, NSURL * _Nullable localVideoURL)) {
    if (CodaGetActiveMusicU().length == 0) {
        CodaWriteLog(@"中止: 未找到 MUSIC_U");
        completion(nil, nil);
        return;
    }

    NSString *keyword = artist.length > 0 ? [NSString stringWithFormat:@"%@ %@", title, artist] : title;
    NSDictionary *searchPayload = @{@"s": keyword, @"type": @1, @"limit": @8, @"offset": @0, @"total": @YES};

    CodaEapiPost(@"/api/cloudsearch/pc", @"/eapi/cloudsearch/pc", searchPayload, ^(NSDictionary * _Nullable json) {
        NSArray *songs = json[@"result"][@"songs"];
        if (![songs isKindOfClass:[NSArray class]]) { completion(nil, nil); return; }

        NSString *songID = CodaPickBestSongID(songs, title, durationSec);
        if (!songID) { completion(nil, nil); return; }

        NSURL *rawCached = CodaLocalRawVideoURLForSongID(songID);
        if ([[NSFileManager defaultManager] fileExistsAtPath:rawCached.path]) {
            completion(songID, rawCached);
            return;
        }

        CodaEapiPost(@"/api/songplay/dynamic-cover", @"/eapi/songplay/dynamic-cover", @{@"songId": songID, @"id": songID}, ^(NSDictionary * _Nullable cJson) {
            NSDictionary *dataDict = [cJson[@"data"] isKindOfClass:[NSDictionary class]] ? cJson[@"data"] : nil;
            NSString *videoUrlStr = dataDict[@"videoPlayUrl"] ?: dataDict[@"videoUrl"] ?: dataDict[@"url"];
            if (![videoUrlStr isKindOfClass:[NSString class]] || videoUrlStr.length == 0) {
                completion(nil, nil);
                return;
            }

            if ([videoUrlStr hasPrefix:@"http://"]) {
                videoUrlStr = [@"https://" stringByAppendingString:[videoUrlStr substringFromIndex:7]];
            }

            NSURL *remoteVideoURL = [NSURL URLWithString:videoUrlStr];
            if (!remoteVideoURL) { completion(nil, nil); return; }

            [[[NSURLSession sharedSession] downloadTaskWithURL:remoteVideoURL completionHandler:^(NSURL *location, NSURLResponse *dRes, NSError *dErr) {
                if (dErr || !location) { completion(nil, nil); return; }
                [[NSFileManager defaultManager] removeItemAtURL:rawCached error:nil];
                NSError *moveErr = nil;
                [[NSFileManager defaultManager] moveItemAtURL:location toURL:rawCached error:&moveErr];
                completion(moveErr ? nil : songID, moveErr ? nil : rawCached);
            }] resume];
        });
    });
}

#pragma mark - 5. 构造 iOS 26+ 动态封面并回写到原 center 实例

static void AttachAnimatedArtworkIfNeeded(MPNowPlayingInfoCenter *targetCenter, NSDictionary *originalInfo, NSString *trackKey) {
    if (@available(iOS 26.0, *)) {
        NSArray<NSString *> *supportedKeys = [MPNowPlayingInfoCenter supportedAnimatedArtworkKeys];
        BOOL supports1x1 = [supportedKeys containsObject:MPNowPlayingInfoProperty1x1AnimatedArtwork];
        BOOL supports3x4 = [supportedKeys containsObject:MPNowPlayingInfoProperty3x4AnimatedArtwork];
        if (!supports1x1 && !supports3x4) return;

        NSString *title = originalInfo[MPMediaItemPropertyTitle];
        NSString *artist = originalInfo[MPMediaItemPropertyArtist] ?: @"";
        NSTimeInterval durationSec = [originalInfo[MPMediaItemPropertyPlaybackDuration] doubleValue];
        MPMediaItemArtwork *staticArtwork = originalInfo[MPMediaItemPropertyArtwork];
        if (title.length == 0) return;

        // 预先在当前调用线程取出高清静态图，防止异步线程返回 nil
        UIImage *preRenderedStatic = staticArtwork ? [staticArtwork imageWithSize:CGSizeMake(800, 800)] : nil;
        __weak MPNowPlayingInfoCenter *weakCenter = targetCenter;

        dispatch_async(gWorkQueue, ^{
            FetchNeteaseDynamicCoverDirect(title, artist, durationSec, ^(NSString * _Nullable songID, NSURL * _Nullable rawVideoURL) {
                if (!songID || !rawVideoURL) return;

                CodaPrepareCompliantVideo(songID, rawVideoURL, supports1x1, supports3x4, ^(NSURL * _Nullable finalVideoURL, BOOL is3x4) {
                    if (!finalVideoURL) return;

                    @synchronized (gStateLock) {
                        if (![trackKey isEqualToString:gCurrentTrackKey]) return;
                    }

                    NSString *targetKey = is3x4 ? MPNowPlayingInfoProperty3x4AnimatedArtwork : MPNowPlayingInfoProperty1x1AnimatedArtwork;
                    CGFloat targetAspect = is3x4 ? 0.75 : 1.0;
                    UIImage *croppedPreview = CodaCropImageToAspect(preRenderedStatic, targetAspect);

                    MPMediaItemAnimatedArtwork *animatedArtwork = [[MPMediaItemAnimatedArtwork alloc]
                        initWithArtworkID:[NSString stringWithFormat:@"ncm_%@_%@", songID, is3x4 ? @"3x4" : @"1x1"]
                        previewImageRequestHandler:^(CGSize size, void (^completion)(UIImage * _Nullable image)) {
                            UIImage *base = preRenderedStatic ?: (staticArtwork ? [staticArtwork imageWithSize:size] : nil);
                            UIImage *resultImg = CodaCropImageToAspect(base, targetAspect) ?: croppedPreview;
                            CodaWriteLog([NSString stringWithFormat:@"系统请求预览图 size=%.0fx%.0f, 返回=%.0fx%.0f", size.width, size.height, resultImg.size.width, resultImg.size.height]);
                            completion(resultImg);
                        }
                        videoAssetFileURLRequestHandler:^(CGSize size, void (^completion)(NSURL * _Nullable url)) {
                            BOOL exists = [[NSFileManager defaultManager] fileExistsAtPath:finalVideoURL.path];
                            CodaWriteLog([NSString stringWithFormat:@"系统请求视频文件 exists=%d, path=%@", exists, finalVideoURL.lastPathComponent]);
                            completion(exists ? finalVideoURL : nil);
                        }];

                    @synchronized (gStateLock) {
                        if (![trackKey isEqualToString:gCurrentTrackKey]) return;
                        gCachedAnimatedArtwork = animatedArtwork;
                        gCachedArtworkKeyName = targetKey;
                        gCachedArtworkTrackKey = trackKey;
                    }

                    dispatch_async(dispatch_get_main_queue(), ^{
                        MPNowPlayingInfoCenter *strongCenter = weakCenter ?: [MPNowPlayingInfoCenter defaultCenter];
                        BOOL isDefault = (strongCenter == [MPNowPlayingInfoCenter defaultCenter]);
                        NSMutableDictionary *updatedInfo = [strongCenter.nowPlayingInfo mutableCopy] ?: [originalInfo mutableCopy];
                        NSString *latestTitle = updatedInfo[MPMediaItemPropertyTitle];
                        NSString *latestArtist = updatedInfo[MPMediaItemPropertyArtist] ?: @"";
                        NSString *latestKey = [NSString stringWithFormat:@"%@|%@", latestTitle ?: @"", latestArtist];
                        if (![latestKey isEqualToString:trackKey]) return;

                        updatedInfo[targetKey] = animatedArtwork;
                        strongCenter.nowPlayingInfo = updatedInfo;
                        CodaWriteLog([NSString stringWithFormat:@"已注入锁屏动态封面 (isDefault=%d): %@", isDefault, targetKey]);
                    });
                });
            });
        });
    }
}

#pragma mark - 6. Swizzle Hook 入口

static void SwizzledSetNowPlayingInfo(id self, SEL _cmd, NSDictionary<NSString *, id> *nowPlayingInfo) {
    if (!nowPlayingInfo) {
        ((void (*)(id, SEL, id))gOriginalSetNowPlayingInfo)(self, _cmd, nil);
        return;
    }

    NSString *title = nowPlayingInfo[MPMediaItemPropertyTitle];
    NSString *artist = nowPlayingInfo[MPMediaItemPropertyArtist] ?: @"";
    NSString *trackKey = [NSString stringWithFormat:@"%@|%@", title ?: @"", artist];

    NSMutableDictionary *mutableInfo = [nowPlayingInfo mutableCopy];
    BOOL shouldFetch = NO;

    if (@available(iOS 26.0, *)) {
        BOOL alreadyHasAnimated = (nowPlayingInfo[MPNowPlayingInfoProperty1x1AnimatedArtwork] != nil ||
                                   nowPlayingInfo[MPNowPlayingInfoProperty3x4AnimatedArtwork] != nil);

        @synchronized (gStateLock) {
            if (![trackKey isEqualToString:gCurrentTrackKey]) {
                gCurrentTrackKey = trackKey;
                gCachedAnimatedArtwork = nil;
                gCachedArtworkKeyName = nil;
                gCachedArtworkTrackKey = nil;
                shouldFetch = (title.length > 0);
                if (shouldFetch) CodaWriteLog([NSString stringWithFormat:@"检测到切歌: %@", trackKey]);
            } else if (!alreadyHasAnimated && gCachedAnimatedArtwork && gCachedArtworkKeyName && [gCachedArtworkTrackKey isEqualToString:trackKey]) {
                mutableInfo[gCachedArtworkKeyName] = gCachedAnimatedArtwork;
            }
        }
    }

    ((void (*)(id, SEL, id))gOriginalSetNowPlayingInfo)(self, _cmd, mutableInfo);

    if (shouldFetch) {
        AttachAnimatedArtworkIfNeeded((MPNowPlayingInfoCenter *)self, nowPlayingInfo, trackKey);
    }
}

static NSURLSessionDataTask *SwizzledDataTaskWithRequest(id self, SEL _cmd, NSURLRequest *request) {
    CodaInspectSessionAndURL(self, request.URL, request);
    return ((NSURLSessionDataTask * (*)(id, SEL, id))gOriginalDataTaskWithRequest)(self, _cmd, request);
}

static NSURLSessionDataTask *SwizzledDataTaskWithRequestHandler(id self, SEL _cmd, NSURLRequest *request, id handler) {
    CodaInspectSessionAndURL(self, request.URL, request);
    return ((NSURLSessionDataTask * (*)(id, SEL, id, id))gOriginalDataTaskWithRequestHandler)(self, _cmd, request, handler);
}

static void SwizzledSetHeaderValue(id self, SEL _cmd, NSString *value, NSString *field) {
    if ([field.lowercaseString isEqualToString:@"cookie"]) {
        CodaExtractMusicUFromText(value, @"MutableReqSetValue");
    }
    ((void (*)(id, SEL, id, id))gOriginalSetHeaderValue)(self, _cmd, value, field);
}

static void SwizzledSetAllHeaders(id self, SEL _cmd, NSDictionary<NSString *, NSString *> *headers) {
    NSString *cookie = headers[@"Cookie"] ?: headers[@"cookie"];
    if (cookie) CodaExtractMusicUFromText(cookie, @"MutableReqAllHeaders");
    ((void (*)(id, SEL, id))gOriginalSetAllHeaders)(self, _cmd, headers);
}

__attribute__((constructor))
static void CodaDynamicCoverInit(void) {
    gWorkQueue = dispatch_queue_create("com.coda.dynamiccover.worker", DISPATCH_QUEUE_CONCURRENT);
    gStateLock = [[NSObject alloc] init];
    CodaWriteLog(@"=== 插件初始化成功 ===");

    Method m1 = class_getInstanceMethod([MPNowPlayingInfoCenter class], @selector(setNowPlayingInfo:));
    if (m1) gOriginalSetNowPlayingInfo = method_setImplementation(m1, (IMP)SwizzledSetNowPlayingInfo);

    Method m2 = class_getInstanceMethod([NSURLSession class], @selector(dataTaskWithRequest:));
    if (m2) gOriginalDataTaskWithRequest = method_setImplementation(m2, (IMP)SwizzledDataTaskWithRequest);

    Method m3 = class_getInstanceMethod([NSURLSession class], @selector(dataTaskWithRequest:completionHandler:));
    if (m3) gOriginalDataTaskWithRequestHandler = method_setImplementation(m3, (IMP)SwizzledDataTaskWithRequestHandler);

    Method m4 = class_getInstanceMethod([NSMutableURLRequest class], @selector(setValue:forHTTPHeaderField:));
    if (m4) gOriginalSetHeaderValue = method_setImplementation(m4, (IMP)SwizzledSetHeaderValue);

    Method m5 = class_getInstanceMethod([NSMutableURLRequest class], @selector(setAllHTTPHeaderFields:));
    if (m5) gOriginalSetAllHeaders = method_setImplementation(m5, (IMP)SwizzledSetAllHeaders);
}
