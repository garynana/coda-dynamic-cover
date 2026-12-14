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

static NSString *gCurrentTrackKey = nil;
static NSString *gCapturedMusicU = nil;
static id gCachedAnimatedArtwork = nil;
static NSString *gCachedArtworkKeyName = nil;
static NSString *gCachedArtworkTrackKey = nil;
static dispatch_queue_t gWorkQueue = nil;
static NSObject *gStateLock = nil;

#pragma mark - 1. Cookie 自动捕获与持久化

static void CodaExtractMusicUFromCookieString(NSString * _Nullable cookieHeader) {
    if (cookieHeader.length == 0) return;
    NSRange range = [cookieHeader rangeOfString:@"MUSIC_U="];
    if (range.location == NSNotFound) return;

    NSString *sub = [cookieHeader substringFromIndex:range.location + range.length];
    NSRange semi = [sub rangeOfString:@";"];
    NSString *value = (semi.location != NSNotFound) ? [sub substringToIndex:semi.location] : sub;
    value = [value stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];

    if (value.length > 0) {
        @synchronized (gStateLock) {
            if (![gCapturedMusicU isEqualToString:value]) {
                gCapturedMusicU = value;
                [[NSUserDefaults standardUserDefaults] setObject:value forKey:kDefaultsMusicUKey];
            }
        }
    }
}

static NSString * _Nullable CodaGetActiveMusicU(void) {
    @synchronized (gStateLock) {
        if (gCapturedMusicU.length > 0) return gCapturedMusicU;
    }

    for (NSHTTPCookie *cookie in [NSHTTPCookieStorage sharedHTTPCookieStorage].cookies) {
        if ([cookie.domain containsString:@"163.com"] && [cookie.name isEqualToString:@"MUSIC_U"] && cookie.value.length > 0) {
            @synchronized (gStateLock) {
                gCapturedMusicU = cookie.value;
                [[NSUserDefaults standardUserDefaults] setObject:cookie.value forKey:kDefaultsMusicUKey];
            }
            return cookie.value;
        }
    }

    NSString *saved = [[NSUserDefaults standardUserDefaults] stringForKey:kDefaultsMusicUKey];
    if (saved.length > 0) {
        @synchronized (gStateLock) {
            gCapturedMusicU = saved;
        }
    }
    return saved;
}

static void CodaInspectRequestForCookie(NSURLRequest * _Nullable request) {
    NSString *host = request.URL.host.lowercaseString;
    if (!host || ![host containsString:@"163.com"]) return;
    NSString *cookieHeader = request.allHTTPHeaderFields[@"Cookie"] ?: request.allHTTPHeaderFields[@"cookie"];
    CodaExtractMusicUFromCookieString(cookieHeader);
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
        if (err || !data) { completion(nil); return; }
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

#pragma mark - 3. 本地缓存、图片裁切与曲目匹配

static NSURL *CodaCacheDirectoryURL(void) {
    NSArray<NSURL *> *urls = [[NSFileManager defaultManager] URLsForDirectory:NSCachesDirectory inDomains:NSUserDomainMask];
    NSURL *dir = [urls.firstObject URLByAppendingPathComponent:@"CodaDynamicCovers" isDirectory:YES];
    [[NSFileManager defaultManager] createDirectoryAtURL:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return dir;
}

static NSURL *CodaLocalVideoURLForSongID(NSString *songID) {
    return [CodaCacheDirectoryURL() URLByAppendingPathComponent:[NSString stringWithFormat:@"%@.mp4", songID]];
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

static void CodaDetectVideoAspect(NSURL *videoURL, void (^completion)(CGFloat aspectRatio)) {
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:videoURL options:nil];
    [asset loadTracksWithMediaType:AVMediaTypeVideo completionHandler:^(NSArray<AVAssetTrack *> * _Nullable tracks, NSError * _Nullable error) {
        AVAssetTrack *track = tracks.firstObject;
        if (!track || error) { completion(1.0); return; }
        CGSize transformed = CGSizeApplyAffineTransform(track.naturalSize, track.preferredTransform);
        CGFloat w = fabs(transformed.width);
        CGFloat h = fabs(transformed.height);
        completion((w > 0 && h > 0) ? (w / h) : 1.0);
    }];
}

#pragma mark - 4. 直连网易云获取动态封面并下载

static void FetchNeteaseDynamicCoverDirect(NSString *title, NSString *artist, NSTimeInterval durationSec,
                                           void (^completion)(NSString * _Nullable songID, NSURL * _Nullable localVideoURL)) {
    NSString *keyword = artist.length > 0 ? [NSString stringWithFormat:@"%@ %@", title, artist] : title;
    NSDictionary *searchPayload = @{@"s": keyword, @"type": @1, @"limit": @8, @"offset": @0, @"total": @YES};

    CodaEapiPost(@"/api/cloudsearch/pc", @"/eapi/cloudsearch/pc", searchPayload, ^(NSDictionary * _Nullable json) {
        NSArray *songs = json[@"result"][@"songs"];
        if (![songs isKindOfClass:[NSArray class]]) { completion(nil, nil); return; }

        NSString *songID = CodaPickBestSongID(songs, title, durationSec);
        if (!songID) { completion(nil, nil); return; }

        NSURL *cachedFile = CodaLocalVideoURLForSongID(songID);
        if ([[NSFileManager defaultManager] fileExistsAtPath:cachedFile.path]) {
            completion(songID, cachedFile);
            return;
        }

        if (CodaGetActiveMusicU().length == 0) { completion(nil, nil); return; }

        CodaEapiPost(@"/api/song/dynamic/cover", @"/eapi/song/dynamic/cover", @{@"songId": songID}, ^(NSDictionary * _Nullable cJson) {
            NSString *videoUrlStr = cJson[@"data"][@"videoPlayUrl"];
            if (![videoUrlStr isKindOfClass:[NSString class]] || videoUrlStr.length == 0) {
                completion(nil, nil);
                return;
            }
            NSURL *remoteVideoURL = [NSURL URLWithString:videoUrlStr];
            if (!remoteVideoURL) { completion(nil, nil); return; }

            [[[NSURLSession sharedSession] downloadTaskWithURL:remoteVideoURL completionHandler:^(NSURL *location, NSURLResponse *dRes, NSError *dErr) {
                if (dErr || !location) { completion(nil, nil); return; }
                [[NSFileManager defaultManager] removeItemAtURL:cachedFile error:nil];
                NSError *moveErr = nil;
                [[NSFileManager defaultManager] moveItemAtURL:location toURL:cachedFile error:&moveErr];
                completion(moveErr ? nil : songID, moveErr ? nil : cachedFile);
            }] resume];
        });
    });
}

#pragma mark - 5. 构造 iOS 26+ 动态封面并回写

static void AttachAnimatedArtworkIfNeeded(NSDictionary *originalInfo, NSString *trackKey) {
    if (@available(iOS 26.0, *)) {
        NSSet<NSString *> *supportedKeys = [MPNowPlayingInfoCenter supportedAnimatedArtworkKeys];
        BOOL supports1x1 = [supportedKeys containsObject:MPNowPlayingInfoProperty1x1AnimatedArtwork];
        BOOL supports3x4 = [supportedKeys containsObject:MPNowPlayingInfoProperty3x4AnimatedArtwork];
        if (!supports1x1 && !supports3x4) return;

        NSString *title = originalInfo[MPMediaItemPropertyTitle];
        NSString *artist = originalInfo[MPMediaItemPropertyArtist] ?: @"";
        NSTimeInterval durationSec = [originalInfo[MPMediaItemPropertyPlaybackDuration] doubleValue];
        MPMediaItemArtwork *staticArtwork = originalInfo[MPMediaItemPropertyArtwork];
        if (title.length == 0) return;

        dispatch_async(gWorkQueue, ^{
            FetchNeteaseDynamicCoverDirect(title, artist, durationSec, ^(NSString * _Nullable songID, NSURL * _Nullable localVideoURL) {
                if (!songID || !localVideoURL) return;

                CodaDetectVideoAspect(localVideoURL, ^(CGFloat videoAspect) {
                    @synchronized (gStateLock) {
                        if (![trackKey isEqualToString:gCurrentTrackKey]) return;
                    }

                    BOOL isTall = (videoAspect < 0.88);
                    NSString *targetKey = nil;
                    CGFloat targetAspect = 1.0;

                    if (isTall && supports3x4) {
                        targetKey = MPNowPlayingInfoProperty3x4AnimatedArtwork;
                        targetAspect = 0.75;
                    } else if (!isTall && supports1x1) {
                        targetKey = MPNowPlayingInfoProperty1x1AnimatedArtwork;
                        targetAspect = 1.0;
                    } else if (supports1x1) {
                        targetKey = MPNowPlayingInfoProperty1x1AnimatedArtwork;
                        targetAspect = 1.0;
                    } else {
                        return;
                    }

                    UIImage *rawPreview = staticArtwork ? [staticArtwork imageWithSize:CGSizeMake(800, 800)] : nil;
                    UIImage *croppedPreview = CodaCropImageToAspect(rawPreview, targetAspect);

                    MPMediaItemAnimatedArtwork *animatedArtwork = [[MPMediaItemAnimatedArtwork alloc]
                        initWithArtworkID:[NSString stringWithFormat:@"ncm_%@_%@", songID, isTall ? @"3x4" : @"1x1"]
                        previewImageRequestHandler:^(CGSize size, void (^completion)(UIImage * _Nullable image)) {
                            UIImage *base = staticArtwork ? [staticArtwork imageWithSize:size] : croppedPreview;
                            completion(CodaCropImageToAspect(base, targetAspect));
                        }
                        videoAssetFileURLRequestHandler:^(CGSize size, void (^completion)(NSURL * _Nullable url)) {
                            completion(localVideoURL);
                        }];

                    @synchronized (gStateLock) {
                        if (![trackKey isEqualToString:gCurrentTrackKey]) return;
                        gCachedAnimatedArtwork = animatedArtwork;
                        gCachedArtworkKeyName = targetKey;
                        gCachedArtworkTrackKey = trackKey;
                    }

                    dispatch_async(dispatch_get_main_queue(), ^{
                        MPNowPlayingInfoCenter *center = [MPNowPlayingInfoCenter defaultCenter];
                        NSMutableDictionary *updatedInfo = [center.nowPlayingInfo mutableCopy] ?: [originalInfo mutableCopy];
                        NSString *latestTitle = updatedInfo[MPMediaItemPropertyTitle];
                        NSString *latestArtist = updatedInfo[MPMediaItemPropertyArtist] ?: @"";
                        NSString *latestKey = [NSString stringWithFormat:@"%@|%@", latestTitle ?: @"", latestArtist];
                        if (![latestKey isEqualToString:trackKey]) return;

                        updatedInfo[targetKey] = animatedArtwork;
                        center.nowPlayingInfo = updatedInfo;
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
            } else if (!alreadyHasAnimated && gCachedAnimatedArtwork && gCachedArtworkKeyName && [gCachedArtworkTrackKey isEqualToString:trackKey]) {
                mutableInfo[gCachedArtworkKeyName] = gCachedAnimatedArtwork;
            }
        }
    }

    ((void (*)(id, SEL, id))gOriginalSetNowPlayingInfo)(self, _cmd, mutableInfo);

    if (shouldFetch) {
        AttachAnimatedArtworkIfNeeded(nowPlayingInfo, trackKey);
    }
}

static NSURLSessionDataTask *SwizzledDataTaskWithRequest(id self, SEL _cmd, NSURLRequest *request) {
    CodaInspectRequestForCookie(request);
    return ((NSURLSessionDataTask * (*)(id, SEL, id))gOriginalDataTaskWithRequest)(self, _cmd, request);
}

static NSURLSessionDataTask *SwizzledDataTaskWithRequestHandler(id self, SEL _cmd, NSURLRequest *request, id handler) {
    CodaInspectRequestForCookie(request);
    return ((NSURLSessionDataTask * (*)(id, SEL, id, id))gOriginalDataTaskWithRequestHandler)(self, _cmd, request, handler);
}

__attribute__((constructor))
static void CodaDynamicCoverInit(void) {
    gWorkQueue = dispatch_queue_create("com.coda.dynamiccover.worker", DISPATCH_QUEUE_CONCURRENT);
    gStateLock = [[NSObject alloc] init];

    Method m1 = class_getInstanceMethod([MPNowPlayingInfoCenter class], @selector(setNowPlayingInfo:));
    if (m1) gOriginalSetNowPlayingInfo = method_setImplementation(m1, (IMP)SwizzledSetNowPlayingInfo);

    Method m2 = class_getInstanceMethod([NSURLSession class], @selector(dataTaskWithRequest:));
    if (m2) gOriginalDataTaskWithRequest = method_setImplementation(m2, (IMP)SwizzledDataTaskWithRequest);

    Method m3 = class_getInstanceMethod([NSURLSession class], @selector(dataTaskWithRequest:completionHandler:));
    if (m3) gOriginalDataTaskWithRequestHandler = method_setImplementation(m3, (IMP)SwizzledDataTaskWithRequestHandler);
}
