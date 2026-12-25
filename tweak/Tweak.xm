#import <Foundation/Foundation.h>
#import <CoreFoundation/CoreFoundation.h>
#import <UIKit/UIKit.h>
#import <CallKit/CallKit.h>
#import <CoreLocation/CoreLocation.h>
#import <QuartzCore/QuartzCore.h>
#import <sys/stat.h>
#import <errno.h>
#import <fcntl.h>
#import <sys/socket.h>
#import <netinet/in.h>
#import <netinet/tcp.h>
#import <arpa/inet.h>
#import <unistd.h>
#import <time.h>
#import <math.h>
#import <string.h>
#import <notify.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <CoreVideo/CoreVideo.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreImage/CoreImage.h>
#import <Metal/Metal.h>
#import <dlfcn.h>
#import <errno.h>
#import <mach/mach_time.h>

// CGWindowListCreateImage 在 iOS SDK 头文件与链接 stub 里都不公开，但
// CoreGraphics 框架实际导出该符号（越狱环境可正常调用），故用 dlsym
// 运行时解析。实时画面抓帧用它取 WindowServer 合成缓冲，才能包含高德
// 地图的 GPU 图层。
typedef uint32_t MotoCGWindowID;
typedef uint32_t MotoCGWindowListOption;
typedef uint32_t MotoCGWindowImageOption;
enum {
    kMotoCGNullWindowID = 0,
    kMotoCGWindowListOptionOnScreenOnly = (1 << 0),
    kMotoCGWindowListExcludeDesktopElements = (1 << 4),
    kMotoCGWindowImageBoundsIgnoreFraming = (1 << 0),
};
typedef CGImageRef (*MotoCGWindowListCreateImageFn)(
    CGRect imageRect, MotoCGWindowListOption listOption,
    MotoCGWindowID windowID, MotoCGWindowImageOption imageOption);

static MotoCGWindowListCreateImageFn MotoCGWindowListCreateImage(void) {
    static MotoCGWindowListCreateImageFn fn = NULL;
    static BOOL resolved = NO;
    if (!resolved) {
        resolved = YES;
        void *handle = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics",
                              RTLD_LAZY);
        if (handle != NULL) {
            fn = (MotoCGWindowListCreateImageFn)dlsym(handle,
                                                      "CGWindowListCreateImage");
        }
    }
    return fn;
}

// LaunchServices 私有接口：用于找到 App 自己的数据容器。池文件写在
// App/Documents 下，即使 App 仍有沙盒也一定能读到，不依赖 TrollStore 的
// 非沙盒权限。
@interface LSApplicationProxy : NSObject
+ (instancetype)applicationProxyForIdentifier:(NSString *)identifier;
@property(nonatomic, readonly) NSURL *dataContainerURL;
@end

// 圆屏通知桥：SpringBoard 里截获系统通知横幅与来电状态，序列化成 plist 后
// 通过 CFMessagePort 发给 MotoGPS App，由 App 走 BLE 送到圆屏。只转发文字，
// 不做任何通知内容持久化。
//
// 诊断：所有关键步骤追加写入 /var/mobile/Documents/MotoNotifyBridge.log，
// 用 Filza 打开即可确认插件是否加载、钩子是否触发、端口发送是否成功。

static void MotoNotifyLog(NSString *format, ...);

static void MotoNotifyLogMethods(Class cls, NSString *keyword) {
    if (cls == Nil) return;
    unsigned int count = 0;
    Method *methods = class_copyMethodList(cls, &count);
    for (unsigned int i = 0; i < count; ++i) {
        NSString *name = NSStringFromSelector(method_getName(methods[i]));
        if ([name rangeOfString:keyword options:NSCaseInsensitiveSearch].location !=
            NSNotFound) {
            MotoNotifyLog(@"method %@ %@", NSStringFromClass(cls), name);
        }
    }
    free(methods);
}

#define kMotoNotifyPort CFSTR("org.example.motogps.notifybridge")
#define kMotoNotifyLogPath "/var/mobile/Documents/MotoNotifyBridge.log"
// 事件池：CFMessagePort 跨 bootstrap namespace 常被系统限制，App 侧读不到
// SpringBoard 注册的端口。每条事件同时以「4 字节小端长度 + 二进制 plist」
// 追加到池文件，App 轮询读取后清空，作为兜底通道。
#define kMotoNotifySpoolPath "/var/mobile/Documents/MotoNotifyBridge.spool"
#define kMotoNotifyDarwinEvent "org.example.motogps.notify.spool"
#define kMotoNotifySpoolLimit (32 * 1024)

static NSArray<NSString *> *MotoNotifySpoolFilePaths(void) {
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    Class proxyClass = NSClassFromString(@"LSApplicationProxy");
    if (proxyClass != Nil) {
        LSApplicationProxy *proxy =
            [proxyClass applicationProxyForIdentifier:@"org.example.motogps"];
        NSString *container = proxy.dataContainerURL.path;
        if (container.length > 0) {
            [paths addObject:[container
                stringByAppendingPathComponent:@"Documents/MotoNotifyBridge.spool"]];
        }
    }
    // 公共路径保留双写：兼容旧版 App，也避免 LaunchServices 返回的容器与
    // TrollStore 实际数据目录不一致导致 App 永远读不到。
    if (![paths containsObject:@kMotoNotifySpoolPath]) {
        [paths addObject:@kMotoNotifySpoolPath];
    }
    return paths;
}

enum {
    MotoNoticeKindMessage = 0,
    MotoNoticeKindCallRinging = 1,
    MotoNoticeKindCallAnswered = 2,
    MotoNoticeKindCallEnded = 3,
    MotoNoticeKindClear = 4,
};

static uint32_t gMotoNoticeToken = 1;

static void MotoNotifyLog(NSString *format, ...) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
      struct stat st;
      if (stat(kMotoNotifyLogPath, &st) == 0 && st.st_size > 128 * 1024) {
          remove(kMotoNotifyLogPath);
      }
    });
    va_list args;
    va_start(args, format);
    NSString *line = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    NSString *stamped = [NSString
        stringWithFormat:@"%@ %@\n", [NSDate date], line];
    FILE *file = fopen(kMotoNotifyLogPath, "a");
    if (file) {
        fputs(stamped.UTF8String, file);
        fclose(file);
    }
    NSLog(@"[MotoNotify] %@", line);
}

static void MotoNotifySpool(NSData *data) {
    BOOL written = NO;
    for (NSString *path in MotoNotifySpoolFilePaths()) {
        const char *filename = path.fileSystemRepresentation;
        struct stat st;
        if (stat(filename, &st) == 0 && st.st_size > kMotoNotifySpoolLimit) {
            // 超出上限（App 长时间没读）就重开，避免无限增长。
            FILE *reset = fopen(filename, "w");
            if (reset != NULL) fclose(reset);
        }
        FILE *file = fopen(filename, "a");
        if (file == NULL) {
            MotoNotifyLog(@"spool open failed path=%@", path);
            continue;
        }
        uint32_t length = (uint32_t)data.length;
        fwrite(&length, sizeof(length), 1, file);
        fwrite(data.bytes, 1, length, file);
        fclose(file);
        written = YES;
        MotoNotifyLog(@"spool written path=%@ bytes=%u", path,
                      (unsigned int)(length + 4));
    }
    if (written) {
        // Darwin 通知只负责叫 App 立即来读，事件本体仍在池文件中。
        notify_post(kMotoNotifyDarwinEvent);
    }
}

static SInt32 MotoNotifySend(int kind, NSString *app, NSString *title,
                             NSString *body, NSData *iconPNG,
                             uint32_t iconCRC) {
    static CFMessagePortRef port = NULL;
    if (port == NULL) {
        port = CFMessagePortCreateRemote(kCFAllocatorDefault, kMotoNotifyPort);
    }
    NSMutableDictionary *payload = [NSMutableDictionary dictionary];
    payload[@"kind"] = @(kind);
    payload[@"token"] = @(gMotoNoticeToken++);
    payload[@"unix"] = @((uint32_t)time(NULL));
    payload[@"app"] = app.length > 0 ? app : @"";
    payload[@"title"] = title.length > 0 ? title : @"";
    payload[@"body"] = body.length > 0 ? body : @"";
    // 图标只在变化时携带，池文件体积才可控；icon_crc 始终携带供 App 侧
    // 缓存比对。
    if (iconPNG.length > 0) {
        payload[@"icon"] = iconPNG;
        payload[@"icon_crc"] = @(iconCRC);
    }
    NSData *data = [NSPropertyListSerialization
        dataWithPropertyList:payload
                      format:NSPropertyListBinaryFormat_v1_0
                     options:0
                       error:NULL];
    if (data == nil) {
        MotoNotifyLog(@"send kind=%d plist=nil", kind);
        return -1;
    }
    // 池文件是独立兜底通道：无论 CFMessagePort 是否存在都必须先写入。
    MotoNotifySpool(data);
    if (port == NULL) {
        MotoNotifyLog(@"send kind=%d app=%@ spool=written port=missing", kind,
                      app);
        return -1;
    }
    SInt32 status = CFMessagePortSendRequest(
        port, 0, (__bridge CFDataRef)data, 0.1, 0.1, NULL, NULL);
    MotoNotifyLog(@"send kind=%d app=%@ title=%@ status=%d", kind, app, title,
                  (int)status);
    if (status != kCFMessagePortSuccess) {
        // App 未运行或重启后端口失效：释放缓存，下次事件重建。
        CFRelease(port);
        port = NULL;
    }
    return status;
}

static NSString *MotoAppDisplayName(NSString *section) {
    static NSDictionary<NSString *, NSString *> *names;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
      names = @{
          @"com.apple.MobileSMS" : @"短信",
          @"com.apple.mobilemail" : @"邮件",
          @"com.apple.mobilephone" : @"电话",
          @"com.apple.mobileslideshow" : @"照片",
          @"com.apple.reminders" : @"提醒事项",
          @"com.apple.mobilecal" : @"日历",
          @"com.apple.AppStore" : @"App Store",
          @"com.apple.MobileAddressBook" : @"通讯录",
          @"com.apple.mobiletimer" : @"时钟",
          @"com.tencent.xin" : @"微信",
          @"com.tencent.mqq" : @"QQ",
          @"com.tencent.wework" : @"企业微信",
          @"com.alipay.iphoneclient" : @"支付宝",
          @"com.taobao.taobao4iphone" : @"淘宝",
          @"com.ss.iphone.ugc.Aweme" : @"抖音",
          @"com.sina.weibo" : @"微博",
          @"com.bilibili.bilibili" : @"哔哩哔哩",
          @"com.tencent.qqmusic" : @"QQ音乐",
          @"com.netease.cloudmusic" : @"网易云音乐",
      };
    });
    NSString *name = names[section];
    if (name.length > 0) return name;
    NSString *tail = [section componentsSeparatedByString:@"."].lastObject;
    return tail.length > 0 ? tail : @"通知";
}

// ---- 通知应用图标 -----------------------------------------------------------
// SpringBoard 里取 App 图标渲染成 60x60 圆角 PNG。优先走 SBIconModel（拿到
// 的是系统真实图标），失败时回退到 App Bundle 内的原始图标文件。全程私有
// API，统一包 @try。

static UIImage *MotoIconForSection(NSString *section) {
    UIImage *icon = nil;
    @try {
        Class modelClass = NSClassFromString(@"SBIconModel");
        id model = nil;
        if (modelClass) {
            if ([modelClass respondsToSelector:@selector(sharedInstance)]) {
                model = [modelClass performSelector:@selector(sharedInstance)];
            }
            if (!model &&
                [modelClass respondsToSelector:@selector(applicationIconModel)]) {
                model = [modelClass performSelector:@selector(applicationIconModel)];
            }
        }
        if (model) {
            id sbIcon = nil;
            if ([model respondsToSelector:@selector(iconForApplicationIdentifier:)]) {
                sbIcon = [model performSelector:@selector(iconForApplicationIdentifier:)
                                     withObject:section];
            }
            if (!sbIcon && [model respondsToSelector:@selector(iconForSectionID:)]) {
                sbIcon = [model performSelector:@selector(iconForSectionID:)
                                     withObject:section];
            }
            if (sbIcon &&
                [sbIcon respondsToSelector:@selector(_applicationIconImage)]) {
                icon = [sbIcon performSelector:@selector(_applicationIconImage)];
            }
        }
        if (!icon) {
            Class proxyClass = NSClassFromString(@"LSApplicationProxy");
            if (proxyClass) {
                LSApplicationProxy *proxy =
                    [proxyClass applicationProxyForIdentifier:section];
                // iconFileURL 是私有属性，编译期不可见，走 performSelector。
                NSURL *iconURL = [proxy respondsToSelector:@selector(iconFileURL)]
                                     ? [proxy performSelector:@selector(iconFileURL)]
                                     : nil;
                if (iconURL.path.length > 0) {
                    icon = [UIImage imageWithContentsOfFile:iconURL.path];
                }
            }
        }
    } @catch (NSException *exception) {
        MotoNotifyLog(@"icon exception %@", exception);
        return nil;
    }
    return icon;
}

// 缩放成 60x60、圆角半径与 iOS 一致（22.5%）的 PNG，圆角外保持透明。
static NSData *MotoIconPNG(UIImage *icon) {
    if (!icon) return nil;
    const CGFloat side = 60.0;
    UIGraphicsImageRendererFormat *format =
        [UIGraphicsImageRendererFormat defaultFormat];
    format.opaque = NO;
    format.scale = 1.0;
    UIGraphicsImageRenderer *renderer =
        [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(side, side)
                                               format:format];
    UIImage *result = [renderer imageWithActions:
        ^(UIGraphicsImageRendererContext *context) {
          UIBezierPath *path = [UIBezierPath
              bezierPathWithRoundedRect:CGRectMake(0, 0, side, side)
                           cornerRadius:side * 0.225];
          [path addClip];
          [icon drawInRect:CGRectMake(0, 0, side, side)];
        }];
    return UIImagePNGRepresentation(result);
}

static uint32_t MotoIconCRC(NSData *data) {
    uint32_t crc = 0xFFFFFFFFU;
    const uint8_t *bytes = (const uint8_t *)data.bytes;
    for (NSUInteger i = 0; i < data.length; ++i) {
        crc ^= bytes[i];
        for (int bit = 0; bit < 8; ++bit) {
            crc = (crc & 1U) ? (crc >> 1) ^ 0xEDB88320U : crc >> 1;
        }
    }
    return ~crc;
}

// BBObserver 与 SBNotificationBannerDestination 两路都可能拿到同一条通知，
// 用 2 秒窗口去重，避免圆屏重复弹两次。
static NSString *gMotoLastKey = nil;
static NSTimeInterval gMotoLastAt = 0;

// 每个 App 的图标 PNG 缓存与「上次已发送」的 CRC，图标不变时不重复携带。
static NSMutableDictionary<NSString *, NSData *> *gMotoIconPNGs = nil;
static NSMutableDictionary<NSString *, NSNumber *> *gMotoIconSentCRCs = nil;

static void MotoNotifyEmitMessage(NSString *section, NSString *title,
                                  NSString *body, NSString *source) {
    if (section.length == 0) {
        MotoNotifyLog(@"skip src=%@ empty section", source);
        return;
    }
    if ([section isEqualToString:@"com.apple.springboard"]) return;
    if (title.length == 0 && body.length == 0) {
        MotoNotifyLog(@"skip src=%@ section=%@ empty text", source, section);
        return;
    }
    NSString *key = [NSString stringWithFormat:@"%@|%@|%@", section, title, body];
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    if (gMotoLastKey != nil && [gMotoLastKey isEqualToString:key] &&
        now - gMotoLastAt < 2.0) {
        MotoNotifyLog(@"dedupe src=%@ section=%@", source, section);
        return;
    }
    gMotoLastKey = key;
    gMotoLastAt = now;
    NSData *iconPNG = nil;
    uint32_t iconCRC = 0;
    static dispatch_once_t iconOnce;
    dispatch_once(&iconOnce, ^{
      gMotoIconPNGs = [NSMutableDictionary dictionary];
      gMotoIconSentCRCs = [NSMutableDictionary dictionary];
    });
    if (gMotoIconPNGs[section] == nil) {
        NSData *rendered = MotoIconPNG(MotoIconForSection(section));
        if (rendered.length > 0) gMotoIconPNGs[section] = rendered;
    }
    iconPNG = gMotoIconPNGs[section];
    if (iconPNG.length > 0) {
        iconCRC = MotoIconCRC(iconPNG);
        NSNumber *sent = gMotoIconSentCRCs[section];
        if (sent != nil && sent.unsignedIntValue == iconCRC) {
            // 图标没变：只带 CRC 让 App 侧命中缓存。
            iconPNG = nil;
        } else {
            gMotoIconSentCRCs[section] = @(iconCRC);
        }
    }
    MotoNotifyLog(@"emit src=%@ section=%@ titleLen=%lu bodyLen=%lu icon=%u",
                  source, section, (unsigned long)title.length,
                  (unsigned long)body.length,
                  (unsigned int)(iconPNG ? iconPNG.length : 0));
    MotoNotifySend(MotoNoticeKindMessage, MotoAppDisplayName(section), title,
                   body, iconPNG, iconCRC);
}

// 只声明用到的字段，避免依赖完整的 BulletinBoard 私有头。
@interface BBBulletin : NSObject
- (NSString *)sectionID;
- (NSString *)title;
- (NSString *)message;
@end

@interface BBBulletinUpdate : NSObject
- (BBBulletin *)bulletin;
@end

@interface NCNotificationContent : NSObject
- (NSString *)title;
- (NSString *)message;
@end

@interface NCNotificationRequest : NSObject
- (NSString *)sectionIdentifier;
- (NCNotificationContent *)content;
@end

@interface SBNotificationBannerDestination : NSObject
- (void)presentNotificationRequest:(NCNotificationRequest *)request;
@end

@interface MotoNotifyCallObserver : NSObject <CXCallObserverDelegate>
@property(nonatomic, strong) CXCallObserver *observer;
@property(nonatomic, strong) NSMutableSet<NSUUID *> *ringing;
@end

@implementation MotoNotifyCallObserver

+ (instancetype)shared {
    static MotoNotifyCallObserver *shared = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
      shared = [[MotoNotifyCallObserver alloc] init];
    });
    return shared;
}

- (instancetype)init {
    if ((self = [super init])) {
        _ringing = [NSMutableSet set];
        _observer = [[CXCallObserver alloc] init];
        [_observer setDelegate:self queue:dispatch_get_main_queue()];
        MotoNotifyLog(@"call observer ready");
    }
    return self;
}

- (void)callObserver:(CXCallObserver *)callObserver callChanged:(CXCall *)call {
    if (call.isOutgoing) return;
    if (call.hasEnded) {
        [self.ringing removeObject:call.UUID];
        MotoNotifySend(MotoNoticeKindCallEnded, @"电话", @"通话结束", @"", nil, 0);
    } else if (call.hasConnected) {
        MotoNotifySend(MotoNoticeKindCallAnswered, @"电话", @"通话中", @"", nil, 0);
    } else if (![self.ringing containsObject:call.UUID]) {
        [self.ringing addObject:call.UUID];
        MotoNotifySend(MotoNoticeKindCallRinging, @"电话", @"来电", @"", nil, 0);
    }
}

@end

// ============================================================================
// 导航桥（高德 App 进程 / CarPlay）
// ----------------------------------------------------------------------------
// 目的：高德导航（手机屏导航或 CarPlay 里的高德）运行时，把「转向 + 指令 +
// 到下一动作距离 + 剩余距离/时间 + 路名 + 限速 + 车速 + 方位」写进
// CFPreferences 域 org.example.motogps.navbridge，App 轮询读取后转成 BLE
// 导航报文投给圆屏。
//
// 为什么用 CFPreferences 而不是池文件：高德是沙盒 App，写不了
// /var/mobile/Documents（MotoNotifyLog/池文件那条路在高德里必然失败）。
// CFPreferences 由 cfprefsd 代写，App 侧用同一 user/host 读同一个域即可，
// 不依赖容器路径，也不受沙盒读写限制。
//
// 为什么不 %hook 私有类：AMapNaviKit 的类名/方法签名跨版本会变，%hook 在类
// 不存在时直接让进程崩掉。这里全部走 objc runtime 反射 + 方法交换，找不到
// 就只写 probe 诊断，绝不影响高德本身的 UI 与导航。
//
// 注意：本段代码只在高德进程里跑，不碰 SBIconModel / BBObserver 等
// SpringBoard 私有类（见 %ctor 的进程分流）。
// ============================================================================

#define kMotoNavDomain CFSTR("org.example.motogps.navbridge")
// 与 App 约定的「现在有导航数据」通知名；失败无妨，App 本来也轮询。
#define kMotoNavDarwinEvent "org.example.motogps.nav.update"
#define kMotoNavProbeLimit 1000

static uint32_t gMotoNavSeq = 1;
static BOOL gMotoNavHasEmitted = NO;
static BOOL gMotoNavLastActive = NO;
static NSString *gMotoNavLastManeuver = nil;
static NSString *gMotoNavLastInstruction = nil;
static NSString *gMotoNavLastSource = nil;
static NSString *gMotoNavLastSignature = nil;
static NSTimeInterval gMotoNavLastEmitAt = 0;
static NSTimeInterval gMotoNavLastSignatureAt = 0;
// 车速/方位由 CLLocationManager 在主队列刷新，nav 事件发出时顺手带上。
static uint32_t gMotoNavSpeedKph = 0;
static uint32_t gMotoNavHeadingDeg = 0;

static BOOL gMotoNavCarPlayInstalled = NO;
// 原 IMP 按「实际拥有该方法的类 + selector」存，替换实现里沿 self 的继承链
// 查回来。键用字符串而不是 Method 指针，便于记录与排查。
static NSMutableDictionary<NSString *, NSValue *> *gMotoNavOriginals = nil;
static NSMutableSet<NSValue *> *gMotoNavSwizzledMethods = nil;

// ---- 诊断 ------------------------------------------------------------------
// 高德进程里写不了 /var/mobile/Documents，所以诊断只走 NSLog + CFPreferences
// 的 probe 键（App/工具可用 defaults 读出来），不做落盘。
static void MotoNavProbe(NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *line = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    NSLog(@"[MotoNav] probe %@", line);
    static NSMutableString *buffer = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
      buffer = [NSMutableString string];
    });
    if (buffer.length > 0) [buffer appendString:@"\n"];
    [buffer appendString:line];
    if (buffer.length > kMotoNavProbeLimit) {
        // 只保留尾部：诊断只关心最近发生的事，也避免该值无上限地变大。
        [buffer deleteCharactersInRange:NSMakeRange(0, buffer.length - kMotoNavProbeLimit)];
    }
    CFPreferencesSetValue(CFSTR("probe"),
                          (__bridge CFPropertyListRef)[NSString stringWithString:buffer],
                          kMotoNavDomain, kCFPreferencesCurrentUser,
                          kCFPreferencesCurrentHost);
    CFPreferencesAppSynchronize(kMotoNavDomain);
}

// 落盘诊断：写当前进程自己沙盒的 Documents/MotoNavDiag.txt（高德进程写不了
// /var/mobile/Documents，但自己的容器随便写），Filza 路径：
// /var/mobile/Containers/Data/Application/<高德UUID>/Documents/MotoNavDiag.txt
// 用于区分：没注入 / 注入了但 TCP 连不上 / TCP 正常。
static void MotoNavDiag(NSString *line) {
    @autoreleasepool {
        NSString *dir = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents"];
        NSString *path = [dir stringByAppendingPathComponent:@"MotoNavDiag.txt"];
        NSString *stamp = [NSString stringWithFormat:@"%.0f %@\n",
                           [NSDate date].timeIntervalSince1970, line];
        [[NSFileManager defaultManager] createDirectoryAtPath:dir
                                  withIntermediateDirectories:YES
                                                   attributes:nil
                                                        error:nil];
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
        if (fh == nil) {
            [stamp writeToFile:path atomically:NO encoding:NSUTF8StringEncoding error:nil];
        } else {
            @try {
                [fh seekToEndOfFile];
                [fh writeData:[stamp dataUsingEncoding:NSUTF8StringEncoding]];
            } @catch (NSException *e) {
            } @finally {
                [fh closeFile];
            }
        }
    }
}

// ---- 回环 TCP 通道（前向声明） ---------------------------------------------
// 高德是沙盒 App，cfprefsd 拒绝其写跨域偏好（实测 navbridge.plist 不生成），
// 故结构化导航数据与注入心跳改走 127.0.0.1:47823 TCP，与实时画面共用端口、
// 用 magic 区分帧。完整实现见下方 live 段之后（复用 gMotoNavLiveSocket
// 与 MotoNavLiveConnect）。
static int MotoNavLiveConnect(void);
static BOOL MotoNavTCPSendFrame(const char *magic, const NSData *payload);
static void MotoNavSendJSON(const char *magic, NSDictionary *dict);
static void MotoNavPresentControlCenter(void);
static void MotoNavSendHello(void);
static void MotoNavTCPStart(void);
/// 由 App 经 MCTL 控制帧设置：是否应推送实时画面。收到控制帧后不再读偏好。
static BOOL gMotoNavLiveWanted = NO;
static BOOL gMotoNavTCPReceivedControl = NO;
static void MotoTouchHandle(const uint8_t *bytes);

// ---- 字段取值小工具 --------------------------------------------------------
// 高德 SDK 的属性在不同版本里名字略有差异，全部走 KVC 并逐个 @try，读不到
// 就当 0/空，绝不把异常抛给高德自己的回调。
static id MotoNavKVC(id obj, NSString *key) {
    if (obj == nil || key.length == 0) return nil;
    @try {
        return [obj valueForKey:key];
    } @catch (NSException *exception) {
        return nil;
    }
}

static uint32_t MotoNavUInt(id obj, NSString *key) {
    id value = MotoNavKVC(obj, key);
    if ([value isKindOfClass:[NSNumber class]]) {
        double d = [value doubleValue];
        if (d != d || d <= 0) return 0;  // NaN / 负数一律当 0（车速 -1 表示无效）
        if (d > 4.0e9) return 4000000000u;
        return (uint32_t)d;
    }
    if ([value isKindOfClass:[NSString class]]) {
        return (uint32_t)[value intValue];
    }
    return 0;
}

// 依次尝试多个键，取第一条非空文本（数组取第一项，覆盖 instructionVariants）。
static NSString *MotoNavText(id obj, NSArray<NSString *> *keys) {
    for (NSString *key in keys) {
        id value = MotoNavKVC(obj, key);
        if ([value isKindOfClass:[NSString class]] && [value length] > 0) {
            return value;
        }
        if ([value isKindOfClass:[NSArray class]]) {
            for (id item in (NSArray *)value) {
                if ([item isKindOfClass:[NSString class]] && [item length] > 0) {
                    return item;
                }
            }
        }
        if ([value isKindOfClass:[NSAttributedString class]]) {
            NSString *string = [(NSAttributedString *)value string];
            if (string.length > 0) return string;
        }
    }
    return nil;
}

// ---- 转向映射 --------------------------------------------------------------
static NSString *MotoNavNormalizeManeuver(NSString *maneuver) {
    static NSSet<NSString *> *allowed = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
      allowed = [NSSet setWithArray:@[
          @"continue", @"slight_left", @"left", @"sharp_left", @"u_turn_left",
          @"slight_right", @"right", @"sharp_right", @"u_turn_right",
          @"roundabout", @"exit", @"arrive", @"unknown"
      ]];
    });
    if (maneuver.length > 0 && [allowed containsObject:maneuver]) return maneuver;
    return @"unknown";
}

// 常见 AMapNaviIconType 取值。未知给 nil，让调用方去用文本兜底。
static NSString *MotoNavManeuverFromIcon(NSInteger icon) {
    switch (icon) {
        case 1:
            return @"continue";  // 起步
        case 2:
            return @"arrive";
        case 3:
            return @"left";
        case 4:
            return @"right";
        case 5:
            return @"u_turn_left";
        case 6:
            return @"continue";  // 直行
        case 7:
            return @"slight_right";
        case 8:
            return @"slight_left";
        case 9:
            return @"sharp_right";
        case 10:
            return @"sharp_left";
        case 11:
            return @"roundabout";
        default:
            return nil;
    }
}

// 中文关键词兜底：iconType 缺失或取值被高德改过时，靠文本也能认出来。
// 「驶出/出口」放在环岛之前，否则「驶出环岛」会被判成环岛。
static NSString *MotoNavManeuverFromText(NSString *text) {
    if (text.length == 0) return nil;
    if ([text containsString:@"驶出"] || [text containsString:@"出口"]) return @"exit";
    if ([text containsString:@"掉头"]) return @"u_turn_left";
    if ([text containsString:@"环岛"]) return @"roundabout";
    if ([text containsString:@"左前方"] || [text containsString:@"靠左"]) return @"slight_left";
    if ([text containsString:@"右前方"] || [text containsString:@"靠右"]) return @"slight_right";
    if ([text containsString:@"左后"]) return @"sharp_left";
    if ([text containsString:@"右后"]) return @"sharp_right";
    if ([text containsString:@"左转"]) return @"left";
    if ([text containsString:@"右转"]) return @"right";
    if ([text containsString:@"到达"] || [text containsString:@"终点"]) return @"arrive";
    if ([text containsString:@"直行"] || [text containsString:@"继续"] || [text containsString:@"沿"]) {
        return @"continue";
    }
    return nil;
}

// CarPlay maneuver 图标名（symbolName）映射。先判唯一的（掉头/环岛/到达/出口），
// 再按「程度 + 方向」组合，最后才是普通的左右转。
static NSString *MotoNavManeuverFromSymbol(NSString *symbol) {
    if (symbol.length == 0) return nil;
    NSString *s = symbol.lowercaseString;
    if ([s containsString:@"uturn"] || [s containsString:@"u-turn"] ||
        [s containsString:@"u_turn"]) {
        return @"u_turn_left";
    }
    if ([s containsString:@"roundabout"] || [s containsString:@"rotary"]) return @"roundabout";
    if ([s containsString:@"arrive"] || [s containsString:@"destination"]) return @"arrive";
    if ([s containsString:@"offramp"] || [s containsString:@"exit"]) return @"exit";
    BOOL left = [s containsString:@"left"];
    BOOL right = [s containsString:@"right"];
    BOOL mild = [s containsString:@"slight"] || [s containsString:@"fork"] ||
                [s containsString:@"merge"] || [s containsString:@"branch"] ||
                [s containsString:@"turn.up"];
    if (left && mild) return @"slight_left";
    if (right && mild) return @"slight_right";
    if (left && [s containsString:@"sharp"]) return @"sharp_left";
    if (right && [s containsString:@"sharp"]) return @"sharp_right";
    if (left) return @"left";
    if (right) return @"right";
    if ([s containsString:@"straight"] || [s containsString:@"continue"] ||
        [s containsString:@"depart"]) {
        return @"continue";
    }
    if ([s containsString:@"merge"] || [s containsString:@"branch"]) return @"continue";
    return nil;
}

// ---- nav 事件写入（节流 + 去重） -------------------------------------------
// 节流规则（与 App 侧约定）：
//   * 同一 active 状态下最小间隔 0.7s；
//   * maneuver / instruction 变化、active 翻转、source 切换 → 立即发；
//   * 内容完全相同的重复回调，1s 内直接丢弃（超过 1s 允许当作心跳重发）。
static void MotoNavEmit(BOOL active, NSString *source, NSString *maneuver,
                        NSString *instruction, NSString *road, NSString *nextRoad,
                        uint32_t distanceM, uint32_t remainM, uint32_t remainS,
                        uint32_t limitKph, uint32_t exitNo) {
    @autoreleasepool {
        NSString *src = source.length > 0 ? source : @"amap";
        NSString *man = MotoNavNormalizeManeuver(maneuver);
        NSString *ins = instruction.length > 0 ? instruction : @"";
        NSString *rd = road.length > 0 ? road : @"";
        NSString *nrd = nextRoad.length > 0 ? nextRoad : @"";
        if (!active) {
            // 结束导航：除 seq/ts/source 外全部清零，App 收到就收起导航页。
            man = @"unknown";
            ins = @"";
            rd = @"";
            nrd = @"";
            distanceM = 0;
            remainM = 0;
            remainS = 0;
            limitKph = 0;
            exitNo = 0;
        }
        NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
        NSString *signature = [NSString
            stringWithFormat:@"%d|%@|%@|%@|%@|%@|%u|%u|%u|%u|%u|%u|%u",
                             active ? 1 : 0, src, man, ins, rd, nrd, distanceM,
                             remainM, remainS, limitKph, exitNo, gMotoNavSpeedKph,
                             gMotoNavHeadingDeg];
        BOOL flipped = (!gMotoNavHasEmitted) || (active != gMotoNavLastActive) ||
                       ![gMotoNavLastSource isEqualToString:src];
        BOOL keyChanged = ![gMotoNavLastManeuver isEqualToString:man] ||
                          ![gMotoNavLastInstruction isEqualToString:ins];
        if ([signature isEqualToString:gMotoNavLastSignature] &&
            now - gMotoNavLastSignatureAt < 1.0) {
            return;  // 完全相同且 1s 内：丢弃
        }
        if (!flipped && !keyChanged && now - gMotoNavLastEmitAt < 0.7) {
            return;  // 同状态下未到 0.7s
        }
        uint32_t seq = gMotoNavSeq++;
        NSDictionary *nav = @{
            @"seq" : @(seq),
            @"ts" : @((uint32_t)time(NULL)),
            @"active" : @(active),
            @"source" : src,
            @"maneuver" : man,
            @"instruction" : ins,
            @"road" : rd,
            @"next_road" : nrd,
            @"distance_m" : @(distanceM),
            @"remain_m" : @(remainM),
            @"remain_s" : @(remainS),
            @"speed_kph" : @(gMotoNavSpeedKph),
            @"heading_deg" : @(gMotoNavHeadingDeg),
            @"limit_kph" : @(limitKph),
            @"exit" : @(exitNo),
        };
        // 字典里只有 NSNumber/NSString，一定能过 CFPropertyList 校验。
        CFPreferencesSetValue(CFSTR("nav"), (__bridge CFPropertyListRef)nav,
                              kMotoNavDomain, kCFPreferencesCurrentUser,
                              kCFPreferencesCurrentHost);
        CFPreferencesAppSynchronize(kMotoNavDomain);
        // Darwin 通知只是让 App 立刻来读，读不到也没关系（App 另有轮询）。
        notify_post(kMotoNavDarwinEvent);
        // 同步走回环 TCP 发给 App：高德沙盒写不了跨域偏好，TCP 才是可靠通道。
        MotoNavSendJSON("MNAV", nav);
        NSLog(@"[MotoNav] nav seq=%u active=%d src=%@ man=%@ dist=%um "
              @"remain=%um/%us spd=%u hdg=%u lim=%u ins=%@",
              seq, active ? 1 : 0, src, man, distanceM, remainM, remainS,
              gMotoNavSpeedKph, gMotoNavHeadingDeg, limitKph, ins);
        gMotoNavHasEmitted = YES;
        gMotoNavLastActive = active;
        gMotoNavLastManeuver = man;
        gMotoNavLastInstruction = ins;
        gMotoNavLastSource = src;
        gMotoNavLastSignature = signature;
        gMotoNavLastEmitAt = now;
        gMotoNavLastSignatureAt = now;
    }
}

// ---- runtime 方法交换基础设施 ---------------------------------------------
static void MotoNavSwizzleInit(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
      gMotoNavOriginals = [NSMutableDictionary dictionary];
      gMotoNavSwizzledMethods = [NSMutableSet set];
    });
}

static NSString *MotoNavOriginalKey(Class cls, SEL sel) {
    return [NSString stringWithFormat:@"%s|%s", class_getName(cls), sel_getName(sel)];
}

// 找到「真正声明了 sel 的那个类」。不这样做的话，对继承来的方法做交换会把
// 原 IMP 记在错误的类名下，替换实现里沿 self 的继承链就查不回来（甚至把自
// 己记成原实现 → 无限递归）。
static Class MotoNavOwningClass(Class cls, SEL sel) {
    for (Class c = cls; c != Nil; c = class_getSuperclass(c)) {
        unsigned int count = 0;
        BOOL found = NO;
        Method *methods = class_copyMethodList(c, &count);
        for (unsigned int i = 0; i < count; ++i) {
            if (method_getName(methods[i]) == sel) {
                found = YES;
                break;
            }
        }
        if (methods != NULL) free(methods);
        if (found) return c;
    }
    return Nil;
}

// 替换实现里用 self 反查原 IMP：self 可能是子类实例（甚至 NSProxy/元类的
// 场景），所以沿继承链找。
static IMP MotoNavOriginalIMP(id self, SEL sel) {
    if (gMotoNavOriginals.count == 0) return NULL;
    for (Class c = object_getClass(self); c != Nil; c = class_getSuperclass(c)) {
        NSValue *value = gMotoNavOriginals[MotoNavOriginalKey(c, sel)];
        if (value != nil) return (IMP)value.pointerValue;
    }
    return NULL;
}

// 返回：1 新装、0 已经装过、-1 类/方法不存在。
static NSInteger MotoNavSwizzle(Class cls, SEL sel, IMP replacement) {
    if (cls == Nil || sel == NULL || replacement == NULL) return -1;
    MotoNavSwizzleInit();
    Method method = class_getInstanceMethod(cls, sel);
    if (method == NULL) return -1;
    Class owner = MotoNavOwningClass(cls, sel);
    if (owner == Nil) return -1;
    NSValue *handle = [NSValue valueWithPointer:method];
    if ([gMotoNavSwizzledMethods containsObject:handle]) return 0;
    IMP original = method_getImplementation(method);
    gMotoNavOriginals[MotoNavOriginalKey(owner, sel)] =
        [NSValue valueWithPointer:(void *)original];
    method_setImplementation(method, replacement);
    [gMotoNavSwizzledMethods addObject:handle];
    MotoNavProbe(@"swizzle %s -%s", class_getName(owner), sel_getName(sel));
    return 1;
}

// ---- 高德手机导航 ----------------------------------------------------------
static NSArray<NSString *> *MotoNavUpdateSelectorNames(void) {
    static NSArray<NSString *> *names = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
      names = @[
          @"driveManager:updateNaviInfo:", @"rideManager:updateNaviInfo:",
          @"walkManager:updateNaviInfo:", @"naviManager:updateNaviInfo:"
      ];
    });
    return names;
}

static NSArray<NSString *> *MotoNavArrivedSelectorNames(void) {
    static NSArray<NSString *> *names = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
      names = @[
          @"driveManagerOnArrivedDestination:", @"rideManagerOnArrivedDestination:",
          @"walkManagerOnArrivedDestination:"
      ];
    });
    return names;
}

// 实时画面叠加用的导航状态：主线程（导航回调）写，抓帧后台线程读。
static volatile BOOL gNavOverlayActive = NO;
static volatile uint32_t gNavOverlaySegM = 0;
static volatile uint32_t gNavOverlayRemainM = 0;
static volatile uint32_t gNavOverlayRemainS = 0;
static NSString *gNavOverlayRoad = nil;
static NSString *gNavOverlayInstruction = nil;

static void MotoNavOverlayUpdate(BOOL active, NSString *instruction,
                                 NSString *road, uint32_t segM,
                                 uint32_t remainM, uint32_t remainS) {
    gNavOverlayActive = active;
    gNavOverlaySegM = segM;
    gNavOverlayRemainM = remainM;
    gNavOverlayRemainS = remainS;
    gNavOverlayRoad = [road copy];
    gNavOverlayInstruction = [instruction copy];
}

static void MotoNavHandleAMapUpdate(id manager, id naviInfo) {
    if (naviInfo == nil) return;
    NSNumber *iconNumber = MotoNavKVC(naviInfo, @"iconType");
    NSString *road = MotoNavText(naviInfo, @[ @"curRoadName", @"currentRoadName" ]);
    NSString *nextRoad = MotoNavText(naviInfo, @[ @"nextRoadName" ]);
    // 不同 SDK 版本里「指令文本」叫法不同，按可能性排序列出。
    NSString *instruction = MotoNavText(naviInfo, @[
        @"instructionVariants", @"instruction", @"naviText", @"guideText",
        @"simpleGuideText"
    ]);
    // AMap SDK 的距离单位是米。
    uint32_t remainM = MotoNavUInt(naviInfo, @"remainDistance");
    uint32_t remainS = MotoNavUInt(naviInfo, @"remainTime");
    uint32_t segM = MotoNavUInt(naviInfo, @"currentSegmentRemainDistance");
    if (segM == 0 && MotoNavKVC(naviInfo, @"currentSegmentRemainDistance") == nil) {
        segM = remainM;  // 老版本没有分段剩余距离，退化用总剩余
    }
    uint32_t limit = MotoNavUInt(naviInfo, @"speedLimit");
    if (limit == 0) limit = MotoNavUInt(manager, @"speedLimit");
    uint32_t exitNo = MotoNavUInt(naviInfo, @"roundaboutExitDirection");
    // naviMode：0 未导航 / 1 模拟导航 / 2 GPS 导航，取不到就按「在导航」处理
    // （能收到 updateNaviInfo 本身就说明导航在跑）。
    BOOL active = YES;
    id mode = MotoNavKVC(manager, @"naviMode");
    if ([mode isKindOfClass:[NSNumber class]] && [mode integerValue] == 0) {
        active = NO;
    }
    NSString *man = nil;
    if ([iconNumber isKindOfClass:[NSNumber class]]) {
        man = MotoNavManeuverFromIcon([iconNumber integerValue]);
    }
    if (man == nil) man = MotoNavManeuverFromText(instruction);
    if (man == nil) man = MotoNavManeuverFromText(road);
    if (man == nil) man = MotoNavManeuverFromText(nextRoad);
    if (man == nil) man = @"unknown";
    MotoNavOverlayUpdate(active, instruction, road, segM, remainM, remainS);
    MotoNavEmit(active, @"amap", man, instruction, road, nextRoad, segM, remainM,
                remainS, limit, exitNo);
}

// 替换实现：必须先调原实现，否则高德自己的导航 UI 就不刷新了。
static void MotoNavUpdateHook(id self, SEL _cmd, id manager, id naviInfo) {
    IMP original = MotoNavOriginalIMP(self, _cmd);
    if (original != NULL) {
        ((void (*)(id, SEL, id, id))original)(self, _cmd, manager, naviInfo);
    }
    @try {
        MotoNavHandleAMapUpdate(manager, naviInfo);
    } @catch (NSException *exception) {
        NSLog(@"[MotoNav] update exception %@", exception);
    }
}

static void MotoNavStopHook(id self, SEL _cmd) {
    IMP original = MotoNavOriginalIMP(self, _cmd);
    if (original != NULL) {
        ((void (*)(id, SEL))original)(self, _cmd);
    }
    @try {
        MotoNavEmit(NO, @"amap", @"unknown", @"", @"", @"", 0, 0, 0, 0, 0);
    } @catch (NSException *exception) {
        NSLog(@"[MotoNav] stop exception %@", exception);
    }
}

static void MotoNavArrivedHook(id self, SEL _cmd, id manager) {
    IMP original = MotoNavOriginalIMP(self, _cmd);
    if (original != NULL) {
        ((void (*)(id, SEL, id))original)(self, _cmd, manager);
    }
    @try {
        MotoNavEmit(YES, @"amap", @"arrive", @"到达目的地", @"", @"", 0, 0, 0, 0, 0);
        // 到达后高德往往不再回调 updateNaviInfo，主动兜底复位，否则圆屏会一直
        // 停在导航页。
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
                         MotoNavEmit(NO, @"amap", @"unknown", @"", @"", @"", 0, 0,
                                     0, 0, 0);
                       });
    } @catch (NSException *exception) {
        NSLog(@"[MotoNav] arrived exception %@", exception);
    }
}

// CarPlay 里高德用的是公开框架，会话对象就是 CPNavigationSession。
static double MotoNavCPMeters(id estimates) {
    double meters = 0;
    @try {
        id distance = [estimates valueForKey:@"distanceRemaining"];
        if ([distance isKindOfClass:[NSNumber class]]) {
            meters = [distance doubleValue];
        } else if ([distance respondsToSelector:@selector(doubleValue)]) {
            // NSMeasurement：先取数值，再尽量按单位换算成米。
            meters = [distance doubleValue];
            id unit = nil;
            @try {
                unit = [distance valueForKey:@"unit"];
            } @catch (NSException *exception) {
                unit = nil;
            }
            NSString *symbol = nil;
            @try {
                symbol = [unit valueForKey:@"symbol"];
            } @catch (NSException *exception) {
                symbol = nil;
            }
            if ([symbol isEqualToString:@"km"]) {
                meters *= 1000.0;
            } else if ([symbol isEqualToString:@"mi"]) {
                meters *= 1609.344;
            } else if ([symbol isEqualToString:@"yd"]) {
                meters *= 0.9144;
            }
        }
    } @catch (NSException *exception) {
        meters = 0;
    }
    if (!(meters > 0) || meters > 4.0e9) return 0;  // 含 NaN
    return meters;
}

static void MotoNavHandleCPUpdate(id maneuver, id estimates) {
    NSString *instruction = MotoNavText(maneuver, @[
        @"instructionVariants", @"shortInstructionVariants", @"instruction"
    ]);
    NSString *symbol = MotoNavText(maneuver, @[ @"symbolName" ]);
    NSString *road = MotoNavText(maneuver, @[ @"roadName", @"roadFollowingManeuverVariants" ]);
    uint32_t exitNo = MotoNavUInt(maneuver, @"junctionExitNumber");
    uint32_t remainM = (uint32_t)MotoNavCPMeters(estimates);
    uint32_t remainS = MotoNavUInt(estimates, @"timeRemaining");
    NSString *man = MotoNavManeuverFromSymbol(symbol);
    if (man == nil) man = MotoNavManeuverFromText(instruction);
    if (man == nil) man = @"unknown";
    // CarPlay 的 travel estimates 只有「到目的地」的剩余量，没有「到下一动作」
    // 的距离，这里两者同值，由 App 侧按自己的展示习惯处理。
    MotoNavEmit(YES, @"carplay", man, instruction, road, nil, remainM, remainM,
                remainS, 0, exitNo);
}

static void MotoNavCPUpdateHook(id self, SEL _cmd, id estimates, id maneuver) {
    IMP original = MotoNavOriginalIMP(self, _cmd);
    if (original != NULL) {
        ((void (*)(id, SEL, id, id))original)(self, _cmd, estimates, maneuver);
    }
    @try {
        MotoNavHandleCPUpdate(maneuver, estimates);
    } @catch (NSException *exception) {
        NSLog(@"[MotoNav] cp update exception %@", exception);
    }
}

static void MotoNavCPEndHook(id self, SEL _cmd) {
    IMP original = MotoNavOriginalIMP(self, _cmd);
    if (original != NULL) {
        ((void (*)(id, SEL))original)(self, _cmd);
    }
    @try {
        MotoNavEmit(NO, @"carplay", @"unknown", @"", @"", @"", 0, 0, 0, 0, 0);
    } @catch (NSException *exception) {
        NSLog(@"[MotoNav] cp end exception %@", exception);
    }
}

static void MotoNavCPPauseHook(id self, SEL _cmd, NSUInteger reason, id description) {
    IMP original = MotoNavOriginalIMP(self, _cmd);
    if (original != NULL) {
        ((void (*)(id, SEL, NSUInteger, id))original)(self, _cmd, reason, description);
    }
    @try {
        MotoNavEmit(NO, @"carplay", @"unknown", @"", @"", @"", 0, 0, 0, 0, 0);
    } @catch (NSException *exception) {
        NSLog(@"[MotoNav] cp pause exception %@", exception);
    }
}

// ---- 安装 ------------------------------------------------------------------
/// hooked==0 时倾倒真实类名/协议名，用于对齐高德 15.x 的代理协议。
/// 只跑一次，输出写到高德沙盒 Documents/MotoNavDiag.txt。
static void MotoNavDumpHookCandidates(void) {
    static BOOL dumped = NO;
    if (dumped) return;
    dumped = YES;

    unsigned int pcount = 0;
    Protocol *__unsafe_unretained *protocols = objc_copyProtocolList(&pcount);
    NSMutableString *protoLine = [NSMutableString stringWithString:@"[proto]"];
    if (protocols != NULL) {
        for (unsigned int i = 0; i < pcount; ++i) {
            const char *pn = protocol_getName(protocols[i]);
            if (pn == NULL) continue;
            if (strstr(pn, "Navi") || strstr(pn, "Drive") || strstr(pn, "drive")) {
                [protoLine appendFormat:@" %s", pn];
            }
        }
        free(protocols);
    }
    MotoNavDiag(protoLine);

    int count = objc_getClassList(NULL, 0);
    if (count <= 0) return;
    Class *classes = (Class *)malloc(sizeof(Class) * (size_t)count);
    if (classes == NULL) return;
    count = objc_getClassList(classes, count);
    int emitted = 0;
    for (int i = 0; i < count && emitted < 60; ++i) {
        Class cls = classes[i];
        if (cls == Nil) continue;
        const char *name = class_getName(cls);
        if (name == NULL) continue;
        if (!strstr(name, "Navi") && !strstr(name, "Drive") &&
            !strstr(name, "drive")) {
            continue;
        }
        NSMutableString *line =
            [NSMutableString stringWithFormat:@"[cls] %s:", name];
        unsigned int mcount = 0;
        Method *methods = class_copyMethodList(cls, &mcount);
        int shown = 0;
        for (unsigned int j = 0; j < mcount && shown < 6; ++j) {
            const char *sel = sel_getName(method_getName(methods[j]));
            if (sel == NULL) continue;
            if (strstr(sel, "update") || strstr(sel, "Update") ||
                strstr(sel, "arrive") || strstr(sel, "Arrive")) {
                [line appendFormat:@" %s", sel];
                shown++;
            }
        }
        if (methods != NULL) free(methods);
        if (shown > 0) {
            MotoNavDiag(line);
            emitted++;
        }
    }
    free(classes);
    MotoNavDiag([NSString stringWithFormat:@"[dump] done classes=%d", count]);
}

static NSUInteger MotoNavInstallAMapDelegates(void) {
    MotoNavSwizzleInit();
    int count = objc_getClassList(NULL, 0);
    if (count <= 0) {
        MotoNavProbe(@"classes=0");
        return 0;
    }
    Class *classes = (Class *)malloc(sizeof(Class) * (size_t)count);
    if (classes == NULL) {
        MotoNavProbe(@"classes=malloc-failed");
        return 0;
    }
    count = objc_getClassList(classes, count);
    Protocol *driveProtocol = NSProtocolFromString(@"AMapNaviDriveManagerDelegate");
    Protocol *rideProtocol = NSProtocolFromString(@"AMapNaviRideManagerDelegate");
    Protocol *walkProtocol = NSProtocolFromString(@"AMapNaviWalkManagerDelegate");
    NSArray<NSString *> *updateSelectors = MotoNavUpdateSelectorNames();
    NSMutableSet<NSString *> *candidates = [NSMutableSet set];
    for (int i = 0; i < count; ++i) {
        Class cls = classes[i];
        if (cls == Nil) continue;
        const char *name = class_getName(cls);
        if (name == NULL) continue;
        BOOL match = NO;
        if (driveProtocol && class_conformsToProtocol(cls, driveProtocol)) match = YES;
        if (!match && rideProtocol && class_conformsToProtocol(cls, rideProtocol)) match = YES;
        if (!match && walkProtocol && class_conformsToProtocol(cls, walkProtocol)) match = YES;
        if (!match) {
            // 协议名跨版本可能改动：只要实现了任一更新回调，就当作委托类。
            // 但只对名字里带 Navi 的类做这个兜底 —— 对全部类逐个
            // class_getInstanceMethod 会拖慢启动，而导航委托类的名字必然带
            // Navi（AMapNaviXxx）。
            BOOL naviNamed = (strstr(name, "Navi") != NULL) || (strstr(name, "navi") != NULL);
            if (naviNamed) {
                for (NSString *selectorName in updateSelectors) {
                    if (class_getInstanceMethod(cls, NSSelectorFromString(selectorName)) != NULL) {
                        match = YES;
                        break;
                    }
                }
            }
        }
        if (match) [candidates addObject:[NSString stringWithUTF8String:name]];
    }
    free(classes);
    NSUInteger hooked = 0;
    for (NSString *name in candidates) {
        Class cls = NSClassFromString(name);
        if (cls == Nil) continue;
        for (NSString *selectorName in updateSelectors) {
            if (MotoNavSwizzle(cls, NSSelectorFromString(selectorName),
                               (IMP)MotoNavUpdateHook) > 0) {
                hooked++;
            }
        }
        for (NSString *selectorName in MotoNavArrivedSelectorNames()) {
            MotoNavSwizzle(cls, NSSelectorFromString(selectorName),
                           (IMP)MotoNavArrivedHook);
        }
    }
    MotoNavProbe(@"classes=%d delegates=%lu hooked=%lu", count,
                 (unsigned long)candidates.count, (unsigned long)hooked);
    if (hooked == 0) MotoNavDumpHookCandidates();
    return hooked;
}

// 结束导航：stopNavi / stopEmulatorNavi 挂在 manager 单例上。
static void MotoNavInstallAMapStopHooks(void) {
    NSArray<NSString *> *managerNames =
        @[ @"AMapNaviDriveManager", @"AMapNaviRideManager", @"AMapNaviWalkManager" ];
    for (NSString *name in managerNames) {
        Class cls = NSClassFromString(name);
        if (cls == Nil) continue;
        MotoNavSwizzle(cls, NSSelectorFromString(@"stopNavi"), (IMP)MotoNavStopHook);
        MotoNavSwizzle(cls, NSSelectorFromString(@"stopEmulatorNavi"), (IMP)MotoNavStopHook);
    }
}

static void MotoNavTryInstallCarPlay(void) {
    if (gMotoNavCarPlayInstalled) return;
    Class cls = NSClassFromString(@"CPNavigationSession");
    if (cls == Nil) {
        // CarPlay 框架可能晚于插件加载，交给 2s/5s 重试。
        MotoNavProbe(@"carplay class=nil");
        return;
    }
    NSInteger travel = MotoNavSwizzle(cls, NSSelectorFromString(@"updateTravelEstimates:forManeuver:"),
                                      (IMP)MotoNavCPUpdateHook);
    NSInteger estimates = MotoNavSwizzle(cls, NSSelectorFromString(@"updateEstimates:forManeuver:"),
                                         (IMP)MotoNavCPUpdateHook);
    NSInteger finish = MotoNavSwizzle(cls, NSSelectorFromString(@"finishTrip"),
                                      (IMP)MotoNavCPEndHook);
    NSInteger cancel = MotoNavSwizzle(cls, NSSelectorFromString(@"cancelTrip"),
                                      (IMP)MotoNavCPEndHook);
    NSInteger pause = MotoNavSwizzle(cls, NSSelectorFromString(@"pauseTripForReason:description:"),
                                     (IMP)MotoNavCPPauseHook);
    if (travel >= 0 || estimates >= 0 || finish >= 0 || cancel >= 0 || pause >= 0) {
        gMotoNavCarPlayInstalled = YES;
        MotoNavProbe(@"carplay hooked travel=%ld estimates=%ld finish=%ld cancel=%ld pause=%ld",
                     (long)travel, (long)estimates, (long)finish, (long)cancel, (long)pause);
    } else {
        MotoNavProbe(@"carplay methods=none");
    }
}

// ---- 位置 / 车速 -----------------------------------------------------------
// 高德自己已有定位权限，同进程再开一个 CLLocationManager 直接复用该权限。
// 只取 speed/course，坐标不落盘也不进 nav 字典。
@interface MotoNavLocation : NSObject <CLLocationManagerDelegate>
@property(nonatomic, strong) CLLocationManager *manager;
@end

@implementation MotoNavLocation

+ (instancetype)shared {
    static MotoNavLocation *shared = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
      shared = [[MotoNavLocation alloc] init];
    });
    return shared;
}

- (instancetype)init {
    if ((self = [super init])) {
        _manager = [[CLLocationManager alloc] init];
        _manager.desiredAccuracy = kCLLocationAccuracyBest;
        _manager.distanceFilter = 1.0;
        _manager.delegate = self;
        // 不主动 requestWhenInUseAuthorization：高德自己会请求，重复请求只会
        // 制造额外弹窗；授权状态变化后本实例会自动开始收到更新。
        [_manager startUpdatingLocation];
        NSLog(@"[MotoNav] location manager started");
    }
    return self;
}

- (void)locationManager:(CLLocationManager *)manager
     didUpdateLocations:(NSArray<CLLocation *> *)locations {
    CLLocation *location = locations.lastObject;
    if (location == nil) return;
    double speed = location.speed;  // m/s，负值表示本次无效
    gMotoNavSpeedKph = speed > 0 ? (uint32_t)lround(speed * 3.6) : 0;
    double course = location.course;  // 度，负值表示无效
    gMotoNavHeadingDeg = (course >= 0 && course < 360) ? ((uint32_t)lround(course) % 360) : 0;
}

- (void)locationManager:(CLLocationManager *)manager didFailWithError:(NSError *)error {
    NSLog(@"[MotoNav] location error %@", error.localizedDescription);
}

@end

// ---- 车道级实时画面（live 模式）-------------------------------------------
// App 在设置里选「实时画面」后，把 mode=live 写进 org.example.motogps.navmode。
// 这里以约 2.5fps 截取高德进程自己的窗口（手机前台，或 CarPlay 的
// CPTemplateApplicationScene），中心方形裁剪后缩放到 232x232 JPEG，经回环
// TCP 发给 App，再由 App 分块走 BLE 送到圆屏。只截高德自己的窗口，不使用
// 系统截屏接口，也不会碰到其他 App 的画面。
//
// 帧格式（与 App 侧 NavFrameReceiver 一致）：
//   "MFR1"(4) + frameID(u32 BE) + width(u16 BE) + height(u16 BE)
//   + jpegLen(u32 BE) + JPEG。

#define kMotoNavModeDomain CFSTR("org.example.motogps.navmode")
#define kMotoNavLivePort 47823
#define kMotoNavLiveNoSigPipe 0x1022  // SO_NOSIGPIPE

// 圆屏实测（12-11，串口 spd_dbg_mir + spd_dbg_rx）：
//   固件侧已不是瓶颈：收到多少帧就渲染多少帧（fps 完全相等，零丢帧），
//   单帧 12.5(解码) + 76.5(放大) + 8.9(推送) ≈ 98 ms，即 10 fps 余量。
//   链路参数：2M PHY（tx=2/rx=2）、ATT MTU=517、连接间隔 30ms。
//   但实测只跑到 18~20 KB/s（320x320 q0.50 → 约 5.6 KB/帧，3.3 fps），
//   折算约等于「每个连接事件只写出一个 512B 分块」，与射频能力差近 10 倍，
//   限速在手机端 CoreBluetooth 的写调度，不在圆屏。
//   目标 12 fps @ 320x320 需要约 68 KB/s，靠 App 侧成批写出去吃满连接事件。
//   采集间隔取 1/12 s 与目标帧率对齐。
// 采集边长直接取圆屏的 466：固件完全不做放大，1:1 写屏，比任何插值算法
// 都锐，同时把固件每帧 77ms 的放大开销整个省掉。
// 投屏只在 Wi-Fi 通道存在：蓝牙链路约 8KB/s，画面帧会把导航数据、设置和
// 通道切换指令一起挤掉，因此这里没有任何蓝牙小图档位。
static const CGFloat kMotoNavLiveSide = 466.0;
/// 投屏裁剪窗口相对屏幕中心上移的量，单位与 466 画布一致。
static const CGFloat kMotoNavLiveVerticalLift = 120.0;
// 由 App 下发：向下移动取图窗口，让车辆/人物标记进入可视区。
static CGFloat gMotoNavLiveVerticalOffset = 0.0;
static void MotoNavUpdateTransportControl(CGFloat verticalOffset);
static NSData *MotoNavBackgroundHintJPEG(void);
// 投屏节拍统一按 60Hz 驱动，再按通道分频：蓝牙每 5 拍一帧（12fps，链路只有
// 约 50KB/s），Wi-Fi 每 4 拍一帧（15fps）。固定节拍不必在切通道时重建
// NSTimer，也不会因为改间隔把正在跑的长任务打断。
static const NSTimeInterval kMotoNavLiveTickInterval = 1.0 / 60.0;
static uint32_t gMotoNavLiveTickCounter = 0;

static int gMotoNavLiveSocket = -1;
static uint32_t gMotoNavLiveFrameID = 0;
static NSTimer *gMotoNavLiveTimer = nil;
static NSUInteger gMotoNavAMapHookCount = 0;
static NSUInteger gMotoNavHookRetryTick = 0;

// 开关与模式都由 App 经 CFPreferences 写入；cfprefsd 跨进程可见。
// 键缺失时按「关闭」处理，避免用户没装新版 App 时插件空转。
static BOOL MotoNavLiveModeEnabled(void) {
    // 收到 App 的 MCTL 控制帧后以控制帧为准（高德沙盒读不到跨域偏好）。
    if (gMotoNavTCPReceivedControl) {
        return gMotoNavLiveWanted;
    }
    CFPropertyListRef modeValue = CFPreferencesCopyValue(
        CFSTR("mode"), kMotoNavModeDomain, kCFPreferencesCurrentUser,
        kCFPreferencesCurrentHost);
    CFPropertyListRef enabledValue = CFPreferencesCopyValue(
        CFSTR("enabled"), kMotoNavModeDomain, kCFPreferencesCurrentUser,
        kCFPreferencesCurrentHost);
    BOOL live = NO;
    if (modeValue != NULL) {
        if (CFGetTypeID(modeValue) == CFStringGetTypeID()) {
            live = CFStringCompare((CFStringRef)modeValue, CFSTR("live"), 0) ==
                   kCFCompareEqualTo;
        }
        CFRelease(modeValue);
    }
    BOOL enabled = NO;
    if (enabledValue != NULL) {
        if (CFGetTypeID(enabledValue) == CFStringGetTypeID()) {
            enabled = CFStringCompare((CFStringRef)enabledValue, CFSTR("0"), 0) !=
                      kCFCompareEqualTo;
        } else if (CFGetTypeID(enabledValue) == CFNumberGetTypeID()) {
            int flag = 0;
            CFNumberGetValue((CFNumberRef)enabledValue, kCFNumberIntType, &flag);
            enabled = flag != 0;
        }
        CFRelease(enabledValue);
    }
    return live && enabled;
}

static int MotoNavLiveConnect(void) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    int yes = 1;
    setsockopt(fd, SOL_SOCKET, kMotoNavLiveNoSigPipe, &yes, sizeof(yes));
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &yes, sizeof(yes));
    // 回环对端（App）没在监听时不能阻塞主线程等重试。
    struct timeval tv = {0, 50 * 1000};
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = htons(kMotoNavLivePort);
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        close(fd);
        return -1;
    }
    return fd;
}

static BOOL MotoNavLiveWriteAll(const uint8_t *bytes, size_t length) {
    while (length > 0) {
        ssize_t sent = send(gMotoNavLiveSocket, bytes, length, 0);
        if (sent <= 0) {
            close(gMotoNavLiveSocket);
            gMotoNavLiveSocket = -1;
            return NO;
        }
        bytes += sent;
        length -= (size_t)sent;
    }
    return YES;
}

// 所有对 gMotoNavLiveSocket 的写必须串行：导航回调线程、实时画面发送
// （现在在后台队列）与心跳可能并发，不加锁会让帧头和数据交错写坏。
static NSLock *gMotoNavTCPLock = nil;

static void MotoNavTCPEnsureLock(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{ gMotoNavTCPLock = [[NSLock alloc] init]; });
}

// 采样文本走通用 MSTS 帧，不改变 MFR1 JPEG 头和图像发送路径。
static BOOL MotoNavTCPSendFrame(const char *magic, const NSData *payload);

// 手机端采集/回环链路采样。只输出 NSLog，不写诊断文件，避免每秒落盘反过来
// 影响抓帧；计数单独加锁，因为主线程 tick、编码队列和 TCP 发送线程都会更新。
static NSLock *gMotoNavSampleLock = nil;
static NSTimeInterval gMotoNavSampleStartedAt = 0;
static NSUInteger gMotoNavSampleTicks = 0;
static NSUInteger gMotoNavSampleEncodedFrames = 0;
static NSUInteger gMotoNavSampleEncodedBytes = 0;
static NSUInteger gMotoNavSampleSentFrames = 0;
static NSUInteger gMotoNavSampleSentBytes = 0;
static NSUInteger gMotoNavSampleBusyDrops = 0;
static NSUInteger gMotoNavSamplePendingDrops = 0;

static void MotoNavSampleEnsureLock(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{ gMotoNavSampleLock = [NSLock new]; });
}

static void MotoNavSampleEncoded(NSUInteger bytes, BOOL replaced) {
    MotoNavSampleEnsureLock();
    [gMotoNavSampleLock lock];
    gMotoNavSampleEncodedFrames++;
    gMotoNavSampleEncodedBytes += bytes;
    if (replaced) gMotoNavSamplePendingDrops++;
    [gMotoNavSampleLock unlock];
}

static void MotoNavSampleSent(NSUInteger bytes) {
    MotoNavSampleEnsureLock();
    [gMotoNavSampleLock lock];
    gMotoNavSampleSentFrames++;
    gMotoNavSampleSentBytes += bytes;
    [gMotoNavSampleLock unlock];
}

static void MotoNavSampleBusyDrop(void) {
    MotoNavSampleEnsureLock();
    [gMotoNavSampleLock lock];
    gMotoNavSampleBusyDrops++;
    [gMotoNavSampleLock unlock];
}

static void MotoNavSampleTick(BOOL active) {
    MotoNavSampleEnsureLock();
    [gMotoNavSampleLock lock];
    if (!active) {
        gMotoNavSampleStartedAt = 0;
        gMotoNavSampleTicks = 0;
        gMotoNavSampleEncodedFrames = 0;
        gMotoNavSampleEncodedBytes = 0;
        gMotoNavSampleSentFrames = 0;
        gMotoNavSampleSentBytes = 0;
        gMotoNavSampleBusyDrops = 0;
        gMotoNavSamplePendingDrops = 0;
        [gMotoNavSampleLock unlock];
        return;
    }
    const NSTimeInterval now = CACurrentMediaTime();
    gMotoNavSampleTicks++;
    if (gMotoNavSampleStartedAt == 0) {
        gMotoNavSampleStartedAt = now;
        [gMotoNavSampleLock unlock];
        return;
    }
    const NSTimeInterval elapsed = now - gMotoNavSampleStartedAt;
    if (elapsed < 1.0) {
        [gMotoNavSampleLock unlock];
        return;
    }
    const NSUInteger ticks = gMotoNavSampleTicks;
    const NSUInteger encoded = gMotoNavSampleEncodedFrames;
    const NSUInteger encodedBytes = gMotoNavSampleEncodedBytes;
    const NSUInteger sent = gMotoNavSampleSentFrames;
    const NSUInteger sentBytes = gMotoNavSampleSentBytes;
    const NSUInteger busyDrops = gMotoNavSampleBusyDrops;
    const NSUInteger pendingDrops = gMotoNavSamplePendingDrops;
    gMotoNavSampleStartedAt = now;
    gMotoNavSampleTicks = 0;
    gMotoNavSampleEncodedFrames = 0;
    gMotoNavSampleEncodedBytes = 0;
    gMotoNavSampleSentFrames = 0;
    gMotoNavSampleSentBytes = 0;
    gMotoNavSampleBusyDrops = 0;
    gMotoNavSamplePendingDrops = 0;
    [gMotoNavSampleLock unlock];
    const double averageJPEGKB = encoded > 0
                                     ? (double)encodedBytes / (double)encoded / 1024.0
                                     : 0;
    NSString *summary = [NSString
        stringWithFormat:@"[MotoNavSample] dt=%.0fms tick=%.2fHz encode=%.2ffps tcp=%.2ffps tcp=%.1fKB/s jpeg=%.1fKB busy_drop=%lu pending_drop=%lu",
                         elapsed * 1000.0, ticks / elapsed, encoded / elapsed,
                         sent / elapsed, sentBytes / elapsed / 1024.0,
                         averageJPEGKB, (unsigned long)busyDrops,
                         (unsigned long)pendingDrops];
    NSLog(@"%@", summary);
    NSData *payload = [summary dataUsingEncoding:NSUTF8StringEncoding];
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_LOW, 0), ^{
      MotoNavTCPSendFrame("MSTS", payload);
    });
}

static void MotoNavLiveSend(NSData *jpeg, uint16_t width, uint16_t height) {
    if (jpeg.length == 0) return;
    MotoNavTCPEnsureLock();
    [gMotoNavTCPLock lock];
    @try {
        if (gMotoNavLiveSocket < 0) {
            gMotoNavLiveSocket = MotoNavLiveConnect();
            if (gMotoNavLiveSocket < 0) return;
        }
        uint8_t header[16];
        header[0] = 'M';
        header[1] = 'F';
        header[2] = 'R';
        header[3] = '1';
        uint32_t frameID = ++gMotoNavLiveFrameID;
        uint32_t length = (uint32_t)jpeg.length;
        header[4] = (uint8_t)(frameID >> 24);
        header[5] = (uint8_t)(frameID >> 16);
        header[6] = (uint8_t)(frameID >> 8);
        header[7] = (uint8_t)frameID;
        header[8] = (uint8_t)(width >> 8);
        header[9] = (uint8_t)width;
        header[10] = (uint8_t)(height >> 8);
        header[11] = (uint8_t)height;
        header[12] = (uint8_t)(length >> 24);
        header[13] = (uint8_t)(length >> 16);
        header[14] = (uint8_t)(length >> 8);
        header[15] = (uint8_t)length;
        if (!MotoNavLiveWriteAll(header, sizeof(header)) ||
            !MotoNavLiveWriteAll((const uint8_t *)jpeg.bytes, jpeg.length)) {
            return;
        }
        MotoNavSampleSent(jpeg.length);
    } @finally {
        [gMotoNavTCPLock unlock];
    }
}

// ---- 回环 TCP 通用通道（实现） ---------------------------------------------
// 帧格式：magic(4 ASCII) + payloadLen(u32 BE) + payload。MFR1 例外（16 字节头
// 直接跟 JPEG，见上）。所有写都加锁，因为导航回调线程与 live timer 可能并发。

// gMotoNavTCPLock 与 MotoNavTCPEnsureLock 已提前到 MotoNavLiveSend 之前定义。
static BOOL gMotoNavTCPHelloSent = NO;

/// 已持锁状态下写满指定字节，失败关闭 socket。
static BOOL MotoNavTCPWriteAllLocked(const uint8_t *bytes, size_t length) {
    while (length > 0) {
        ssize_t sent = send(gMotoNavLiveSocket, bytes, length, 0);
        if (sent <= 0) {
            close(gMotoNavLiveSocket);
            gMotoNavLiveSocket = -1;
            return NO;
        }
        bytes += sent;
        length -= (size_t)sent;
    }
    return YES;
}

/// 加锁发送原始字节流（header + payload，无 length 前缀），自动连接。
static BOOL MotoNavTCPSendRaw(const void *header, size_t headerLen,
                              const void *payload, size_t payloadLen) {
    MotoNavTCPEnsureLock();
    [gMotoNavTCPLock lock];
    BOOL ok = NO;
    @try {
        if (gMotoNavLiveSocket < 0) {
            gMotoNavLiveSocket = MotoNavLiveConnect();
        }
        if (gMotoNavLiveSocket >= 0) {
            ok = MotoNavTCPWriteAllLocked((const uint8_t *)header, headerLen);
            if (ok && payloadLen > 0) {
                ok = MotoNavTCPWriteAllLocked((const uint8_t *)payload, payloadLen);
            }
            if (!ok) {
                close(gMotoNavLiveSocket);
                gMotoNavLiveSocket = -1;
            }
        }
    } @finally {
        [gMotoNavTCPLock unlock];
    }
    return ok;
}

/// 发送 magic(4) + len(u32 BE) + payload。
static BOOL MotoNavTCPSendFrame(const char *magic, const NSData *payload) {
    uint8_t header[8];
    header[0] = (uint8_t)magic[0];
    header[1] = (uint8_t)magic[1];
    header[2] = (uint8_t)magic[2];
    header[3] = (uint8_t)magic[3];
    uint32_t len = payload ? (uint32_t)payload.length : 0;
    header[4] = (uint8_t)(len >> 24);
    header[5] = (uint8_t)(len >> 16);
    header[6] = (uint8_t)(len >> 8);
    header[7] = (uint8_t)len;
    return MotoNavTCPSendRaw(header, 8,
                             payload ? payload.bytes : NULL,
                             payload ? payload.length : 0);
}

static NSData *MotoNavJSONData(NSDictionary *dict) {
    if (dict == nil) return nil;
    NSError *err = nil;
    NSData *json = [NSJSONSerialization dataWithJSONObject:dict options:0 error:&err];
    if (json == nil) NSLog(@"[MotoNav] tcp json serialize failed %@", err);
    return json;
}

static void MotoNavSendJSON(const char *magic, NSDictionary *dict) {
    NSData *json = MotoNavJSONData(dict);
    if (json == nil) return;
    if (!MotoNavTCPSendFrame(magic, json)) {
        NSLog(@"[MotoNav] tcp send %s failed (app not listening?)", magic);
    } else if (strcmp(magic, "MNAV") == 0) {
        // 导航数据发送成功，60s 一条落盘确认数据流。
        static CFAbsoluteTime lastOk = 0;
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        if (now - lastOk > 60.0) {
            lastOk = now;
            MotoNavDiag(@"mnav sent ok");
        }
    }
}

/// 进程启动后发一次心跳，让 App 确认插件已注入本进程。
static void MotoNavSendHello(void) {
    if (gMotoNavTCPHelloSent) return;
    NSDictionary *hello = @{
        @"pid": @((int)getpid()),
        @"bundle": @"com.autonavi.amap",
        @"ts": @((uint32_t)time(NULL)),
    };
    NSData *json = MotoNavJSONData(hello);
    if (json != nil && MotoNavTCPSendFrame("MHEL", json)) {
        gMotoNavTCPHelloSent = YES;
        NSLog(@"[MotoNav] tcp hello sent (app connected)");
        MotoNavDiag(@"tcp hello sent (app connected)");
    } else {
        // 读循环每 0.5s 重试，失败诊断限流 30s 一条，避免刷爆文件。
        static CFAbsoluteTime lastFailLog = 0;
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        if (now - lastFailLog > 30.0) {
            lastFailLog = now;
            MotoNavDiag(@"tcp hello failed (app not listening?)");
        }
    }
}

/// 后台线程：收 App 的 MCTL 控制帧驱动 live 开关；断线重连并重发心跳。
static void MotoNavTCPReadLoop(void) {
    NSMutableData *pending = [NSMutableData data];
    uint8_t buf[4096];
    while (YES) {
        MotoNavTCPEnsureLock();
        [gMotoNavTCPLock lock];
        int fd = gMotoNavLiveSocket;
        [gMotoNavTCPLock unlock];
        if (fd < 0) {
            [NSThread sleepForTimeInterval:0.5];
            MotoNavSendHello();
            continue;
        }
        ssize_t n = recv(fd, buf, sizeof(buf), 0);
        if (n <= 0) {
            MotoNavTCPEnsureLock();
            [gMotoNavTCPLock lock];
            if (gMotoNavLiveSocket == fd) { close(fd); gMotoNavLiveSocket = -1; }
            [gMotoNavTCPLock unlock];
            gMotoNavTCPHelloSent = NO;
            [NSThread sleepForTimeInterval:0.5];
            MotoNavSendHello();
            continue;
        }
        @autoreleasepool {
            [pending appendBytes:buf length:(NSUInteger)n];
            while (pending.length >= 8) {
                const uint8_t *h = (const uint8_t *)pending.bytes;
                const BOOL isTouch = h[0] == 'M' && h[1] == 'T' &&
                                     h[2] == 'C' && h[3] == 'H';
                if (!(h[0] == 'M' && h[1] == 'C' && h[2] == 'T' && h[3] == 'L') &&
                    !isTouch) {
                    [pending replaceBytesInRange:NSMakeRange(0, 1) withBytes:NULL length:0];
                    continue;
                }
                uint32_t len = ((uint32_t)h[4] << 24) | ((uint32_t)h[5] << 16) |
                               ((uint32_t)h[6] << 8) | h[7];
                if (len > 64 * 1024) {
                    [pending replaceBytesInRange:NSMakeRange(0, 1) withBytes:NULL length:0];
                    continue;
                }
                if (pending.length < 8 + len) break;
                NSData *payload = [pending subdataWithRange:NSMakeRange(8, len)];
                [pending replaceBytesInRange:NSMakeRange(0, 8 + len) withBytes:NULL length:0];
                if (isTouch && len == 8) {
                    // payload 由 block 持有，避免异步执行时指向已释放缓冲区。
                    dispatch_async(dispatch_get_main_queue(), ^{
                      MotoTouchHandle((const uint8_t *)payload.bytes);
                    });
                    continue;
                }
                NSError *e = nil;
                id obj = [NSJSONSerialization JSONObjectWithData:payload options:0 error:&e];
                if ([obj isKindOfClass:[NSDictionary class]]) {
                    NSDictionary *ctl = (NSDictionary *)obj;
                    NSNumber *en = ctl[@"enabled"];
                    NSString *mode = ctl[@"mode"];
                    // 蓝牙通道不参与投屏：蓝牙只有约 8KB/s，画面帧会把导航
                    // 数据和设置、切换指令一起挤掉。只认 Wi-Fi 高质量模式。
                    gMotoNavLiveWanted = (en != nil && en.boolValue) &&
                                         [mode isEqualToString:@"live"] &&
                                         [ctl[@"wifiQuality"] boolValue];
                    gMotoNavTCPReceivedControl = YES;
                    if ([ctl[@"openControlCenter"] boolValue]) {
                        MotoNavPresentControlCenter();
                    }
                    MotoNavUpdateTransportControl(
                        [ctl[@"verticalOffset"] doubleValue]);
                    NSLog(@"[MotoNav] mctl enabled=%@ mode=%@ liveWanted=%d offset=%.0f",
                          en, mode, gMotoNavLiveWanted,
                          gMotoNavLiveVerticalOffset);
                }
            }
        }
    }
}

// 打开控制中心：iOS 不允许普通 App 拉起下拉栏，但插件跑在 SpringBoard 里可以。
// 切到 Wi-Fi 时用户真正要的是控制中心里的「个人热点」开关，所以直接拉控制中心。
static void MotoNavPresentControlCenter(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        @try {
            Class cls = objc_getClass("SBControlCenterController");
            if (cls != Nil) {
                id ctl = ((id (*)(id, SEL))objc_msgSend)(
                    (id)cls, sel_registerName("sharedInstance"));
                if (ctl != nil) {
                    SEL present2 = sel_registerName("presentAnimated:completion:");
                    if ([ctl respondsToSelector:present2]) {
                        ((void (*)(id, SEL, BOOL, id))objc_msgSend)(
                            ctl, present2, YES, nil);
                        NSLog(@"[MotoNav] control center presented");
                        return;
                    }
                    SEL present = sel_registerName("presentAnimated:");
                    if ([ctl respondsToSelector:present]) {
                        ((void (*)(id, SEL, BOOL))objc_msgSend)(ctl, present, YES);
                        NSLog(@"[MotoNav] control center presented");
                        return;
                    }
                }
            }
            NSLog(@"[MotoNav] control center unavailable, fallback to settings");
            [[UIApplication sharedApplication]
                openURL:[NSURL URLWithString:@"App-Prefs:root=PersonalHotspot"]
                options:@{}
                completionHandler:nil];
        } @catch (NSException *exception) {
            NSLog(@"[MotoNav] control center exception %@", exception);
        }
    });
}

static void MotoNavTCPStart(void) {
    MotoNavSendHello();
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        MotoNavTCPReadLoop();
    });
}

// CarPlay 场景优先（车机正在导航时手机本体会被收起），其次是手机前台场景。
static UIWindow *MotoNavLiveCaptureWindow(void) {
    UIWindow *best = nil;
    NSInteger bestScore = -1;
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        UIWindowScene *windowScene = (UIWindowScene *)scene;
        NSString *sceneName = NSStringFromClass([scene class]);
        NSInteger score = 0;
        if ([sceneName containsString:@"TemplateApplicationScene"] ||
            [sceneName containsString:@"CarPlay"]) {
            score = 2;
        } else if (scene.activationState == UISceneActivationStateForegroundActive) {
            score = 1;
        } else {
            continue;
        }
        for (UIWindow *window in windowScene.windows) {
            if (window.hidden || window.alpha <= 0.01) continue;
            CGSize size = window.bounds.size;
            if (size.width < 100 || size.height < 100) continue;
            if (score > bestScore || (score == bestScore && window.isKeyWindow)) {
                best = window;
                bestScore = score;
            }
        }
    }
    return best;
}

// 把整幅 CGImage 裁中心正方形并缩放到 kMotoNavLiveSide。调用方持有 shot。
// 高质量下采样：按 2 倍逐级缩小，每级都是一次覆盖整个像素足迹的采样，
// 等效面积平均，细节保留远好于单次大幅缩小。
// 注意：这里不能用 CoreImage —— 在 SpringBoard 里创建 CIContext 会让
// 看门狗把桌面拖黑，实测装机即黑屏。
static UIImage *MotoNavRenderScaled(CGImageRef image, CGFloat w, CGFloat h) {
    UIGraphicsImageRendererFormat *format =
        [UIGraphicsImageRendererFormat defaultFormat];
    format.scale = 1.0;
    format.opaque = YES;
    UIGraphicsImageRenderer *renderer =
        [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(w, h)
                                               format:format];
    return [renderer imageWithActions:^(
                         UIGraphicsImageRendererContext *context) {
        CGContextSetInterpolationQuality(context.CGContext,
                                         kCGInterpolationHigh);
        CGContextDrawImage(context.CGContext, CGRectMake(0, 0, w, h), image);
    }];
}

static UIImage *MotoNavCropScale(CGImageRef shot,
                                 UIGraphicsImageRenderer *renderer) {
    (void)renderer;
    if (shot == NULL) return nil;
    const size_t pw = CGImageGetWidth(shot);
    const size_t ph = CGImageGetHeight(shot);
    if (pw < 32 || ph < 32) return nil;
    const size_t crop = MIN(pw, ph);
    // 裁剪窗口整体上移：手机屏幕下半部分是操作栏/卡片，圆屏只需要地图主体。
    // 位移按 466 画布为基准换算到源图像素，窗口内仍有内容，不会出现黑边。
    const CGFloat lift =
        kMotoNavLiveVerticalLift * static_cast<CGFloat>(crop) /
        static_cast<CGFloat>(kMotoNavLiveSide);
    const int max_crop_y = static_cast<int>(ph - crop);
    const CGFloat downward = gMotoNavLiveVerticalOffset *
                             static_cast<CGFloat>(crop) /
                             static_cast<CGFloat>(kMotoNavLiveSide);
    int crop_y = static_cast<int>((ph - crop) / 2 - lift + downward);
    crop_y = MAX(0, MIN(max_crop_y, crop_y));
    CGImageRef square = CGImageCreateWithImageInRect(
        shot, CGRectMake((pw - crop) / 2, crop_y, crop, crop));
    if (square == NULL) return nil;
    const CGFloat side = kMotoNavLiveSide;
    // 源图是整幅地图纹理的中心方形（约 1080x1080），压到 466 属于 2 倍以上
    // 下采样。单次 CGContextDrawImage 在这种倍率下只按 2x2 源像素取样，
    // 会丢掉大部分细节，文字边缘直接糊掉；kCGInterpolationHigh 主要作用于
    // 放大，对缩小几乎没有改善。先逐级减半把这个倍率压到 2 倍以内，最后
    // 一步缩放到目标边长，即可拿到接近面积平均的结果。
    CGImageRef current = CGImageRetain(square);
    CGImageRelease(square);
    size_t current_w = crop;
    while (current != NULL && current_w > static_cast<size_t>(side) * 2) {
        const CGFloat next = static_cast<CGFloat>(current_w / 2);
        UIImage *step = MotoNavRenderScaled(current, next, next);
        CGImageRelease(current);
        if (step == nil || step.CGImage == NULL) {
            current = NULL;
            break;
        }
        current = CGImageRetain(step.CGImage);
        current_w = current_w / 2;
    }
    UIImage *result = nil;
    if (current != NULL) {
        result = MotoNavRenderScaled(current, side, side);
        CGImageRelease(current);
    }
    return result;
}

// ---- ReplayKit 屏幕采集 ----------------------------------------------------
// 高德地图是独立的 GPU 合成层，所有视图重绘类截图都拿不到它（实测
// drawViewHierarchy / renderInContext / CGWindowListCreateImage /
// UIScreen _image 全部无效），只有系统级屏幕采集能拿到包含地图的最终
// 合成帧。故用 ReplayKit 的 startCaptureWithHandler 持续采集，只缓存
// 最新一帧，避免每帧转换与内存增长。
// 全部走动态调用：不依赖 ReplayKit 头文件，也不需要链接该框架。
static BOOL gMotoNavCaptureStarted = NO;
static BOOL gMotoNavCaptureFailed = NO;
static CVPixelBufferRef gMotoNavLatestPixel = NULL;
static NSUInteger gMotoNavCaptureFrames = 0;
static NSObject *gMotoNavCaptureLock = nil;
// ReplayKit 采集帧的原始分辨率（裁中心方形前），供画面诊断叠加显示。
// 若这里已是低分辨率，说明源头被降采样，糊来自采集而非 JPEG 压缩。
static NSUInteger gMotoNavSrcW = 0;
static NSUInteger gMotoNavSrcH = 0;

static void MotoNavCaptureStorePixel(CVPixelBufferRef pixel) {
    if (pixel == NULL) return;
    CVPixelBufferRef copy = (CVPixelBufferRef)CFRetain(pixel);
    if (gMotoNavCaptureLock == nil) gMotoNavCaptureLock = [NSObject new];
    @synchronized (gMotoNavCaptureLock) {
        if (gMotoNavLatestPixel != NULL) CFRelease(gMotoNavLatestPixel);
        gMotoNavLatestPixel = copy;
    }
    gMotoNavCaptureFrames++;
}

static CVPixelBufferRef MotoNavCaptureTakePixel(void) {
    if (gMotoNavCaptureLock == nil) return NULL;
    @synchronized (gMotoNavCaptureLock) {
        if (gMotoNavLatestPixel == NULL) return NULL;
        return (CVPixelBufferRef)CFRetain(gMotoNavLatestPixel);
    }
}

static void MotoNavCaptureStartIfNeeded(void) {
    if (gMotoNavCaptureStarted || gMotoNavCaptureFailed) return;
    gMotoNavCaptureStarted = YES;
    Class recorderClass = NSClassFromString(@"RPScreenRecorder");
    if (recorderClass == Nil) {
        gMotoNavCaptureFailed = YES;
        MotoNavDiag(@"replaykit: RPScreenRecorder missing");
        return;
    }
    id recorder = ((id (*)(id, SEL))objc_msgSend)(
        recorderClass, NSSelectorFromString(@"sharedRecorder"));
    if (recorder == nil) {
        gMotoNavCaptureFailed = YES;
        MotoNavDiag(@"replaykit: sharedRecorder nil");
        return;
    }
    @try {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(
            recorder, NSSelectorFromString(@"setMicrophoneEnabled:"), NO);
    } @catch (NSException *exception) {
    }
    SEL startSel =
        NSSelectorFromString(@"startCaptureWithHandler:completionHandler:");
    if (![recorder respondsToSelector:startSel]) {
        gMotoNavCaptureFailed = YES;
        MotoNavDiag(@"replaykit: startCapture unavailable");
        return;
    }
    void (^handler)(CMSampleBufferRef, NSInteger, NSError *) =
        ^(CMSampleBufferRef sampleBuffer, NSInteger type, NSError *error) {
          // RPSampleBufferTypeVideo == 1
          if (type != 1 || sampleBuffer == NULL) return;
          CVPixelBufferRef pixel =
              (CVPixelBufferRef)CMSampleBufferGetImageBuffer(sampleBuffer);
          if (pixel != NULL) MotoNavCaptureStorePixel(pixel);
        };
    void (^completion)(NSError *) = ^(NSError *error) {
      if (error != nil) {
          gMotoNavCaptureFailed = YES;
          MotoNavDiag([NSString stringWithFormat:@"replaykit start failed: %@",
                       error.localizedDescription]);
      } else {
          MotoNavDiag(@"replaykit capture started");
      }
    };
    @try {
        ((void (*)(id, SEL, id, id))objc_msgSend)(recorder, startSel, handler,
                                                  completion);
    } @catch (NSException *exception) {
        gMotoNavCaptureFailed = YES;
        MotoNavDiag(@"replaykit start exception");
    }
}

static void MotoNavCaptureStop(void) {
    if (!gMotoNavCaptureStarted || gMotoNavCaptureFailed) return;
    gMotoNavCaptureStarted = NO;
    Class recorderClass = NSClassFromString(@"RPScreenRecorder");
    if (recorderClass == Nil) return;
    id recorder = ((id (*)(id, SEL))objc_msgSend)(
        recorderClass, NSSelectorFromString(@"sharedRecorder"));
    if (recorder == nil) return;
    SEL stopSel = NSSelectorFromString(@"stopCaptureWithHandler:");
    if ([recorder respondsToSelector:stopSel]) {
        @try {
            ((void (*)(id, SEL, id))objc_msgSend)(recorder, stopSel,
                                                 ^(NSError *error){});
        } @catch (NSException *exception) {
        }
    }
    MotoNavDiag(@"replaykit capture stopped");
}

// 取最新采集帧并渲染成 side×side 的 UIImage。必须在后台队列调用。
//
// 方向修正（重要）：不能再用 [CIContext createCGImage:fromRect:] 做最终
// 输出——CoreImage 坐标系原点在左下角，该 API 输出的位图会上下颠倒，
// 圆屏看到的导航画面方向是反的。这里先把 CVPixelBuffer 拷进一个 top-down
// 的 CGBitmapContext 生成方向正确的 CGImage，再复用 MotoNavCropScale 的
// 纯 CG 中心裁剪 + 逐级减半缩放（与兜底采集路径一致，方向已验证正确）。
static UIImage *MotoNavCaptureTakeImage(CGFloat side) {
    CVPixelBufferRef pixel = MotoNavCaptureTakePixel();
    if (pixel == NULL) return nil;
    UIImage *result = nil;
    @try {
        if (CVPixelBufferGetWidth(pixel) >= 32 &&
            CVPixelBufferGetHeight(pixel) >= 32 &&
            !CVPixelBufferIsPlanar(pixel)) {
            CVPixelBufferLockBaseAddress(pixel, 0);
            void *base = CVPixelBufferGetBaseAddress(pixel);
            const size_t w = CVPixelBufferGetWidth(pixel);
            const size_t h = CVPixelBufferGetHeight(pixel);
            const size_t rowBytes = CVPixelBufferGetBytesPerRow(pixel);
            CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
            // ReplayKit 采集为 32BGRA：用 32Little + PremultipliedFirst 匹配，
            // 与 MotoNavTakeMetalImage 的位图格式保持一致。
            CGBitmapInfo info =
                kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little;
            CGContextRef ctx =
                CGBitmapContextCreate(base, w, h, 8, rowBytes, space, info);
            CGImageRef shot = NULL;
            if (ctx != NULL) {
                shot = CGBitmapContextCreateImage(ctx);
                CGContextRelease(ctx);
            }
            CGColorSpaceRelease(space);
            CVPixelBufferUnlockBaseAddress(pixel, 0);

            // 兜底：少数设备/系统下 ReplayKit 不是 32BGRA，直接 CGBitmapContext
            // 建不出来。用 CIContext render:toBitmap: 输出到自建位图——该 API
            // 走标准左上原点坐标系，不会像 createCGImage:fromRect: 那样翻转。
            if (shot == NULL) {
                CIImage *ci = [CIImage imageWithCVPixelBuffer:pixel];
                if (ci != nil) {
                    static CIContext *sCI = nil;
                    if (sCI == nil) {
                        sCI = [CIContext contextWithOptions:nil];
                    }
                    const size_t bpr = w * 4;
                    void *bits = calloc(h, bpr);
                    if (bits != NULL) {
                        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
                        [sCI render:ci
                            toBitmap:bits
                            rowBytes:bpr
                              bounds:CGRectMake(0, 0, w, h)
                              format:kCIFormatRGBA8
                         colorSpace:cs];
                        CGContextRef bctx = CGBitmapContextCreate(
                            bits, w, h, 8, bpr, cs,
                            kCGImageAlphaPremultipliedLast |
                                kCGBitmapByteOrderDefault);
                        if (bctx != NULL) {
                            shot = CGBitmapContextCreateImage(bctx);
                            CGContextRelease(bctx);
                        }
                        CGColorSpaceRelease(cs);
                        free(bits);
                    }
                }
            }
            if (shot != NULL) {
                // 记录抓帧源分辨率，供画面角落诊断叠加显示。
                gMotoNavSrcW = CGImageGetWidth(shot);
                gMotoNavSrcH = CGImageGetHeight(shot);
                UIGraphicsImageRendererFormat *format =
                    [UIGraphicsImageRendererFormat defaultFormat];
                format.scale = 1.0;
                format.opaque = YES;
                UIGraphicsImageRenderer *renderer =
                    [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(side,
                                                                             side)
                                                           format:format];
                UIImage *scaled = MotoNavCropScale(shot, renderer);
                if (scaled != nil) result = scaled;
                CGImageRelease(shot);
            }
        }
    } @catch (NSException *exception) {
        result = nil;
    }
    CFRelease(pixel);
    return result;
}

// 采集帧的裁剪 / 缩放 / JPEG 编码全部很重，放在串行后台队列执行，
// 主线程只做「取最新帧并投递」，否则会拖慢高德自身的 UI 渲染。
// 忙时直接丢弃新帧：实时画面只追最新一帧，积压反而增加延迟。
static dispatch_queue_t gMotoNavFrameQueue = nil;
static NSObject *gMotoNavFrameBusyLock = nil;
static BOOL gMotoNavFrameEncoding = NO;

// 自适应 JPEG 质量：链路带宽固定，帧越小帧率越高，而帧大小随地图细节波动。
// 按上一帧字节数闭环调整，把单帧压在 kMotoNavLiveFrameTargetBytes 附近：
// 超了就降质量保帧率，明显偏小就升质量换清晰度。
//
// 【画质修复】此前下限 0.16、目标 15KB：466x466 地图细节丰富，q=0.5 就易
// 超 15KB，闭环一路把质量钉死在 0.16——圆屏画面因此整体发糊（文字块状伪影、
// 道路边缘模糊）。源头截图是屏幕原生分辨率、逐级减半缩放也用 high 插值，
// 糊完全来自 JPEG 质量。现把下限提到 0.50、目标放宽到 32KB，把码率预算
// 全部让给画质（帧率会从 ~2fps 降到 ~1fps，导航看路足够清晰）。
//
// 1.2.49 继续把码率预算让给画质：下限 0.62、目标 40KB（帧率 ~0.8fps）。
// 若源头截图本身就是低分辨率（ReplayKit 降采样），再高 JPEG 质量也救不了，
// 所以同时在画面角落叠加诊断文字显示源分辨率与当前 q，投屏可见，确认后移除。
static const NSUInteger kMotoNavLiveFrameTargetBytes = 40 * 1024;
static CGFloat gMotoNavLiveQuality = 0.80;
static const CGFloat kMotoNavLiveQualityFloor = 0.62;
static const CGFloat kMotoNavLiveQualityCeil = 0.88;
static BOOL gMotoNavIsBackground = NO;

static void MotoNavUpdateTransportControl(CGFloat verticalOffset) {
    // 画质固定 0.80：帧越大圆屏解码和 TCP 传输越紧张，观感反而更卡。
    gMotoNavLiveQuality = 0.80;
    gMotoNavLiveVerticalOffset = MAX(-160.0, MIN(160.0, verticalOffset));
}

// 圆屏面板的有效显示区是 466 方图的内接圆，方图四角落在物理不可见的区域，
// 却照样参与 JPEG 压缩、白吃掉约两成字节预算。这里先把圆外涂黑再编码：面板
// 上看到的画面完全不变，省下的字节全部回到可见圆内，等于同码率下白赚画质。
static UIImage *MotoNavCircleMaskImage(UIImage *image) {
    if (image == nil) return nil;
    const CGFloat side = kMotoNavLiveSide;
    UIGraphicsImageRendererFormat *format =
        [UIGraphicsImageRendererFormat defaultFormat];
    format.scale = 1.0;
    format.opaque = YES;
    UIGraphicsImageRenderer *renderer =
        [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(side, side)
                                               format:format];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
      CGContextRef context = ctx.CGContext;
      [[UIColor blackColor] setFill];
      UIRectFill(CGRectMake(0, 0, side, side));
      CGContextAddEllipseInRect(context, CGRectMake(0, 0, side, side));
      CGContextClip(context);
      // 抓帧结果上下颠倒，这里做一次垂直翻转；裁剪窗口的上移在
      // MotoNavCropScale 里完成，避免黑边。
      CGContextTranslateCTM(context, 0, side);
      CGContextScaleCTM(context, 1, -1);
      [image drawInRect:CGRectMake(0, 0, side, side)];
    }];
}

static NSData *MotoNavLiveEncodeJPEG(UIImage *image) {
    UIImage *masked = MotoNavCircleMaskImage(image);
    NSData *jpeg =
        UIImageJPEGRepresentation(masked, gMotoNavLiveQuality);
    if (jpeg.length == 0) return nil;
    // 目标码率 40KB，质量在 0.62...0.88 之间闭环。
    const NSUInteger targetBytes = kMotoNavLiveFrameTargetBytes;
    const CGFloat qualityFloor = kMotoNavLiveQualityFloor;
    const CGFloat qualityCeil = kMotoNavLiveQualityCeil;
    if (jpeg.length > targetBytes) {
        gMotoNavLiveQuality =
            MAX(qualityFloor, gMotoNavLiveQuality - 0.06);
    } else if (jpeg.length < targetBytes * 3 / 4) {
        gMotoNavLiveQuality =
            MIN(qualityCeil, gMotoNavLiveQuality + 0.03);
    }
    return jpeg;
}

// 高德退后台后 WindowServer/Metal 都可能只给黑帧。直接生成一张 upright
// 中文提示 JPEG，不再依赖已经无法刷新的地图画面，也不需要固件中文字库。
static NSData *MotoNavBackgroundHintJPEG(void) {
    static NSData *cached = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
      const CGFloat side = kMotoNavLiveSide;
      UIGraphicsImageRendererFormat *format =
          [UIGraphicsImageRendererFormat defaultFormat];
      format.scale = 1.0;
      format.opaque = YES;
      UIGraphicsImageRenderer *renderer =
          [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(side, side)
                                                 format:format];
      UIImage *image = [renderer imageWithActions:^(
          UIGraphicsImageRendererContext *ctx) {
        [[UIColor blackColor] setFill];
        UIRectFill(CGRectMake(0, 0, side, side));
        NSMutableParagraphStyle *center = [NSMutableParagraphStyle new];
        center.alignment = NSTextAlignmentCenter;
        [@"高德在后台" drawInRect:CGRectMake(30, 170, side - 60, 52)
                  withAttributes:@{
                    NSFontAttributeName : [UIFont boldSystemFontOfSize:34],
                    NSForegroundColorAttributeName : [UIColor whiteColor],
                    NSParagraphStyleAttributeName : center,
                  }];
        [@"请切回前台继续投屏" drawInRect:CGRectMake(20, 238, side - 40, 40)
                           withAttributes:@{
                             NSFontAttributeName : [UIFont systemFontOfSize:24],
                             NSForegroundColorAttributeName :
                                 [UIColor colorWithWhite:0.82 alpha:1.0],
                             NSParagraphStyleAttributeName : center,
                           }];
      }];
      cached = UIImageJPEGRepresentation(image, 0.92);
    });
    return cached;
}

// 采集与发送解耦。原来编码块里同步调用 MotoNavLiveSend()，而这条回环 TCP
// 写会一直阻塞到 BLE 把整帧发完（实测 169ms）；这期间 12Hz 的抓帧 tick 全
// 被 gMotoNavFrameEncoding 挡掉，于是每帧之间有 62ms 链路纯空转，占整个帧
// 周期的 27%。现在编码完成的帧只丢进「最新帧」槽位，由独立发送线程负责写
// 链路：链路一空闲就有帧可发，旧帧自动被新帧覆盖，延迟不会累积。
static NSData *gMotoNavPendingJPEG = nil;
static NSLock *gMotoNavPendingLock = nil;
static dispatch_semaphore_t gMotoNavSendSignal = nil;

static void MotoNavSendPumpStart(void) {
    // 采集与编码在后台队列、发送在主线程 tick 之外的路径上调用，用
    // dispatch_once 保证只拉起一个发送线程，不会出现两个泵交替写帧。
    static dispatch_once_t once;
    dispatch_once(&once, ^{
      gMotoNavPendingLock = [NSLock new];
      gMotoNavSendSignal = dispatch_semaphore_create(0);
      dispatch_queue_t queue =
          dispatch_queue_create("org.example.motogps.framesend", NULL);
      dispatch_async(queue, ^{
        for (;;) {
            @autoreleasepool {
                dispatch_semaphore_wait(gMotoNavSendSignal,
                                        DISPATCH_TIME_FOREVER);
                NSData *jpeg = nil;
                [gMotoNavPendingLock lock];
                jpeg = gMotoNavPendingJPEG;
                gMotoNavPendingJPEG = nil;
                [gMotoNavPendingLock unlock];
                if (jpeg.length > 0) {
                    MotoNavLiveSend(jpeg, (uint16_t)kMotoNavLiveSide,
                                    (uint16_t)kMotoNavLiveSide);
                }
            }
        }
      });
    });
}

static void MotoNavLiveSendLatest(NSData *jpeg) {
    // 进入后台后，任何晚到的旧编码帧或黑帧都统一替换成提示帧；回到前台
    // 后该开关复位，下一张正常地图帧会自动覆盖提示。
    if (gMotoNavIsBackground) jpeg = MotoNavBackgroundHintJPEG();
    if (jpeg.length == 0) return;
    MotoNavSendPumpStart();
    [gMotoNavPendingLock lock];
    const BOOL replaced = gMotoNavPendingJPEG != nil;
    gMotoNavPendingJPEG = jpeg;
    [gMotoNavPendingLock unlock];
    MotoNavSampleEncoded(jpeg.length, replaced);
    dispatch_semaphore_signal(gMotoNavSendSignal);
}

static void MotoNavSendCapturedFrame(void) {
    if (gMotoNavFrameQueue == nil) {
        gMotoNavFrameQueue =
            dispatch_queue_create("org.example.motogps.liveframe", NULL);
        gMotoNavFrameBusyLock = [NSObject new];
    }
    @synchronized (gMotoNavFrameBusyLock) {
        if (gMotoNavFrameEncoding) {
            MotoNavSampleBusyDrop();
            return;
        }
        gMotoNavFrameEncoding = YES;
    }
    dispatch_async(gMotoNavFrameQueue, ^{
      @autoreleasepool {
        UIImage *image = MotoNavCaptureTakeImage(kMotoNavLiveSide);
        if (image != nil) {
            // 质量与 kMotoNavLiveSide 一起决定帧字节数，进而决定实际帧率。
            NSData *jpeg = MotoNavLiveEncodeJPEG(image);
            if (jpeg.length > 0 && jpeg.length <= 96 * 1024) {
                static int sDumpTick = 0;
                if (++sDumpTick % 15 == 1) {
                    NSString *path = [[NSHomeDirectory()
                        stringByAppendingPathComponent:@"Documents"]
                        stringByAppendingPathComponent:@"motogps_live_frame.jpg"];
                    [jpeg writeToFile:path atomically:NO];
                }
                MotoNavLiveSendLatest(jpeg);
            }
        }
        @synchronized (gMotoNavFrameBusyLock) {
            gMotoNavFrameEncoding = NO;
        }
      }
    });
}

// ---- 高德地图视图快照 ------------------------------------------------------
// 高德地图提供 -takeSnapshotInRect:timeOut:callback:：直接返回包含路线、
// 车辆与 3D 建筑图层的地图画面。这条路不需要系统录屏授权（ReplayKit 每次
// 启动都会弹「允许录屏」），开销也远小于全屏采集编码。
// 运行时按「方法是否响应」探测视图，不绑定具体类名，兼容高德各版本。
static BOOL gMotoNavMapSnapshotBusy = NO;
static NSTimeInterval gMotoNavMapSnapshotAt = 0;
static BOOL gMotoNavMapSnapshotLogged = NO;
static NSUInteger gMotoNavMapMissingTicks = 0;
static NSUInteger gMotoNavMapSnapshotFailures = 0;

static BOOL MotoNavMapViewResponds(id view) {
    return [view respondsToSelector:@selector(takeSnapshotInRect:timeOut:callback:)] ||
           [view respondsToSelector:@selector(takeSnapshotInRect:callback:)];
}

static UIView *gMotoNavLargestMapView = nil;
static CGFloat gMotoNavLargestMapArea = 0;

static void MotoNavScanMapViews(UIView *root) {
    if (root == nil) return;
    if (MotoNavMapViewResponds(root)) {
        const CGFloat area = root.bounds.size.width * root.bounds.size.height;
        if (area > gMotoNavLargestMapArea) {
            gMotoNavLargestMapArea = area;
            gMotoNavLargestMapView = root;
        }
    }
    for (UIView *sub in root.subviews) MotoNavScanMapViews(sub);
}

// 导航页常同时存在主地图与顶部车道图/路口放大图。取面积最大的那个，
// 否则会把顶部小图当主图，导致圆屏只显示顶上一条。
static UIView *MotoNavFindMapView(UIView *root) {
    gMotoNavLargestMapView = nil;
    gMotoNavLargestMapArea = 0;
    MotoNavScanMapViews(root);
    return gMotoNavLargestMapView;
}

static UIImage *MotoNavSquareImage(CGImageRef shot) {
    UIGraphicsImageRendererFormat *format =
        [UIGraphicsImageRendererFormat defaultFormat];
    format.scale = 1.0;
    format.opaque = YES;
    UIGraphicsImageRenderer *renderer =
        [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(kMotoNavLiveSide,
                                                                 kMotoNavLiveSide)
                                               format:format];
    return MotoNavCropScale(shot, renderer);
}

static NSString *MotoNavOverlayDistanceText(void) {
    uint32_t m = gNavOverlaySegM > 0 ? gNavOverlaySegM : gNavOverlayRemainM;
    if (m == 0) return @"";
    if (m >= 1000) return [NSString stringWithFormat:@"%.1fkm", m / 1000.0];
    return [NSString stringWithFormat:@"%um", (unsigned)m];
}

static NSString *MotoNavOverlayTimeText(void) {
    if (gNavOverlayRemainS == 0) return @"";
    uint32_t minutes = (gNavOverlayRemainS + 59) / 60;
    if (minutes >= 60) {
        return [NSString stringWithFormat:@"%u小时%u分", minutes / 60,
                                          minutes % 60];
    }
    return [NSString stringWithFormat:@"%u分钟", (unsigned)minutes];
}

// CarPlay 的转弯卡片/剩余时间属于 UIKit 层，Metal 抓帧拿不到，
// 这里用导航回调里的数据把卡片补画到实时画面顶部。
static UIImage *MotoNavOverlayCard(UIImage *base) {
    if (base == nil || !gNavOverlayActive) return base;
    const CGFloat side = base.size.width;
    if (side < 64) return base;
    NSString *line1 = gNavOverlayInstruction.length > 0
                          ? gNavOverlayInstruction
                          : gNavOverlayRoad;
    NSString *dist = MotoNavOverlayDistanceText();
    NSString *time = MotoNavOverlayTimeText();
    NSString *line2 = nil;
    if (time.length > 0 && dist.length > 0) {
        line2 = [NSString stringWithFormat:@"%@ · %@", time, dist];
    } else if (time.length > 0) {
        line2 = time;
    } else if (dist.length > 0) {
        line2 = dist;
    }
    if (line1.length == 0 && line2.length == 0) return base;
    UIGraphicsImageRendererFormat *format =
        [UIGraphicsImageRendererFormat defaultFormat];
    format.scale = 1.0;
    format.opaque = YES;
    UIGraphicsImageRenderer *renderer =
        [[UIGraphicsImageRenderer alloc] initWithSize:base.size format:format];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
      [base drawInRect:CGRectMake(0, 0, side, side)];
      const CGFloat barH = side * 0.28;
      [[UIColor colorWithWhite:0.0 alpha:0.62] setFill];
      UIRectFill(CGRectMake(0, 0, side, barH));
      const CGFloat pad = side * 0.05;
      const CGFloat font1 = MAX(11.0, side * 0.055);
      const CGFloat font2 = MAX(10.0, side * 0.048);
      NSDictionary *a1 = @{
          NSFontAttributeName : [UIFont boldSystemFontOfSize:font1],
          NSForegroundColorAttributeName : UIColor.whiteColor
      };
      NSDictionary *a2 = @{
          NSFontAttributeName : [UIFont systemFontOfSize:font2],
          NSForegroundColorAttributeName :
              [UIColor colorWithWhite:0.88 alpha:1.0]
      };
      if (line1.length > 0) {
          [line1 drawInRect:CGRectMake(pad, side * 0.03, side - pad * 2,
                                       font1 * 1.35)
             withAttributes:a1];
      }
      if (line2.length > 0) {
          [line2 drawInRect:CGRectMake(pad, side * 0.03 + font1 * 1.4,
                                       side - pad * 2, font2 * 1.35)
             withAttributes:a2];
      }
    }];
}

static void MotoNavSendFrameImage(UIImage *image) {
    if (image == nil) return;
    UIImage *frame = MotoNavSquareImage(image.CGImage);
    if (frame == nil) return;
    frame = MotoNavOverlayCard(frame);
    if (frame == nil) return;
    // Metal 纹理这条路是高德地图的实际主路径，编码质量由自适应闭环统一
    // 控制在 ~7 KB/帧（见 MotoNavLiveEncodeJPEG）。
    NSData *jpeg = MotoNavLiveEncodeJPEG(frame);
    if (jpeg.length == 0 || jpeg.length > 96 * 1024) return;
    // 诊断落盘：每 15 帧覆盖写一张，Filza 直接看发出去的图长什么样。
    static int sDumpTick = 0;
    if (++sDumpTick % 15 == 1) {
        NSString *path = [[NSHomeDirectory()
            stringByAppendingPathComponent:@"Documents"]
            stringByAppendingPathComponent:@"motogps_live_frame.jpg"];
        [jpeg writeToFile:path atomically:NO];
    }
    MotoNavLiveSendLatest(jpeg);
}

// ---- CAMetalLayer 纹理捕获 -------------------------------------------------
// 高德导航的地图渲染类不响应 takeSnapshotInRect（实测找不到该视图），
// 地图由 Metal 直接画进 CAMetalLayer。hook nextDrawable 记住最近一帧的
// 纹理，抓帧时用 blit 读回像素——不需要系统录屏授权，也不依赖视图类名。
static __weak id<MTLTexture> gMotoNavMetalTexture = nil;
static BOOL gMotoNavMetalIsWide = NO;
static BOOL gMotoNavMetalWideLogged = NO;
static IMP gMotoNavOriginalNextDrawable = NULL;

static id MotoNavHookedNextDrawable(id self, SEL _cmd) {
    id drawable = NULL;
    if (gMotoNavOriginalNextDrawable != NULL) {
        drawable = ((id (*)(id, SEL))gMotoNavOriginalNextDrawable)(self, _cmd);
    }
    if (drawable != nil) {
        @try {
            id<MTLTexture> texture = [drawable texture];
            if (texture != nil) {
                CGRect bounds = [(CALayer *)self bounds];
                // CarPlay 场景优先：车机屏是宽屏（宽 > 高），且导航在
                // 外部显示场景中持续渲染，手机主屏锁屏/切后台都不影响。
                // 一旦拿到宽屏帧就固定优先用它，避免被手机竖屏层覆盖。
                const BOOL wide = bounds.size.width > bounds.size.height * 1.2;
                if (wide) {
                    gMotoNavMetalTexture = texture;
                    gMotoNavMetalIsWide = YES;
                    if (!gMotoNavMetalWideLogged) {
                        gMotoNavMetalWideLogged = YES;
                        MotoNavDiag([NSString stringWithFormat:
                            @"metal layer: CarPlay wide %.0fx%.0f tex=%lux%lu",
                            bounds.size.width, bounds.size.height,
                            (unsigned long)texture.width,
                            (unsigned long)texture.height]);
                    }
                } else if (!gMotoNavMetalIsWide || gMotoNavMetalTexture == nil) {
                    // CarPlay 断开或宽屏帧已释放时，回落到手机竖屏层。
                    gMotoNavMetalTexture = texture;
                    gMotoNavMetalIsWide = NO;
                }
            }
        } @catch (NSException *exception) {
            gMotoNavMetalTexture = nil;
        }
    }
    return drawable;
}

static void MotoNavInstallMetalHook(void) {
    static BOOL installed = NO;
    if (installed) return;
    installed = YES;
    Class layerClass = NSClassFromString(@"CAMetalLayer");
    if (layerClass == Nil) {
        MotoNavDiag(@"metal hook: CAMetalLayer missing");
        return;
    }
    SEL sel = NSSelectorFromString(@"nextDrawable");
    Method method = class_getInstanceMethod(layerClass, sel);
    if (method == NULL) {
        MotoNavDiag(@"metal hook: nextDrawable missing");
        return;
    }
    gMotoNavOriginalNextDrawable = method_getImplementation(method);
    method_setImplementation(method, (IMP)MotoNavHookedNextDrawable);
    MotoNavDiag(@"metal hook installed");
}

static UIImage *MotoNavTakeMetalImage(void) {
    id<MTLTexture> texture = gMotoNavMetalTexture;
    if (texture == nil || texture.width < 200 || texture.height < 200) return nil;
    UIImage *result = nil;
    @try {
        id<MTLDevice> device = texture.device;
        // 只读回中心正方形：CarPlay 是 1920x720 这类宽屏，整图读回要
        // 5MB 以上，中心方形直接把读回量砍掉一半以上，也省掉后续裁剪。
        const NSUInteger side = MIN(texture.width, texture.height);
        const NSUInteger originX = (texture.width - side) / 2;
        // 主 Metal 路径之前在这里直接居中裁成方形，后面的 SquareImage 再
        // 也无法调整垂直位置。Wi-Fi 下移量必须放进真正的 GPU 读回原点。
        const NSInteger maxOriginY = static_cast<NSInteger>(texture.height - side);
        const NSInteger downward = static_cast<NSInteger>(llround(
            gMotoNavLiveVerticalOffset * static_cast<CGFloat>(side) /
            static_cast<CGFloat>(kMotoNavLiveSide)));
        const NSInteger originYValue = MAX(0, MIN(maxOriginY,
            static_cast<NSInteger>((texture.height - side) / 2) + downward));
        const NSUInteger originY = static_cast<NSUInteger>(originYValue);
        const NSUInteger bytesPerRow = side * 4;
        id<MTLCommandQueue> queue = [device newCommandQueue];
        id<MTLBuffer> buffer =
            [device newBufferWithLength:bytesPerRow * side
                                options:MTLResourceStorageModeShared];
        if (buffer != nil && queue != nil) {
            id<MTLCommandBuffer> command = [queue commandBuffer];
            id<MTLBlitCommandEncoder> blit = [command blitCommandEncoder];
            [blit copyFromTexture:texture
                      sourceSlice:0
                      sourceLevel:0
                     sourceOrigin:MTLOriginMake(originX, originY, 0)
                       sourceSize:MTLSizeMake(side, side, 1)
                         toBuffer:buffer
                destinationOffset:0
           destinationBytesPerRow:bytesPerRow
         destinationBytesPerImage:0];
            [blit endEncoding];
            [command commit];
            [command waitUntilCompleted];
            CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
            CGContextRef ctx = CGBitmapContextCreate(
                buffer.contents, side, side, 8, bytesPerRow, space,
                kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
            if (ctx != NULL) {
                CGImageRef cg = CGBitmapContextCreateImage(ctx);
                if (cg != NULL) {
                    result = [UIImage imageWithCGImage:cg];
                    CGImageRelease(cg);
                }
                CGContextRelease(ctx);
            }
            CGColorSpaceRelease(space);
        }
    } @catch (NSException *exception) {
        result = nil;
    }
    return result;
}

// 发起一次地图快照；返回 YES 表示本次 tick 已交给快照处理。
static BOOL MotoNavTryMapSnapshot(UIView *mapView) {
    if (mapView == nil) return NO;
    const NSTimeInterval now = CACurrentMediaTime();
    if (gMotoNavMapSnapshotBusy) {
        // 回调迟到的版本也别把路径永久卡死：1 秒后强制复位重试。
        if (now - gMotoNavMapSnapshotAt < 1.0) return YES;
        gMotoNavMapSnapshotBusy = NO;
    }
    gMotoNavMapSnapshotBusy = YES;
    gMotoNavMapSnapshotAt = now;
    const CGRect rect = mapView.bounds;
    void (^callback)(UIImage *) = ^(UIImage *snapshot) {
      gMotoNavMapSnapshotBusy = NO;
      if (snapshot == nil) {
          gMotoNavMapSnapshotFailures++;
          if (!gMotoNavMapSnapshotLogged) {
              gMotoNavMapSnapshotLogged = YES;
              MotoNavDiag(@"map snapshot: callback nil");
          }
          return;
      }
      gMotoNavMapSnapshotFailures = 0;
      if (!gMotoNavMapSnapshotLogged) {
          gMotoNavMapSnapshotLogged = YES;
          MotoNavDiag([NSString stringWithFormat:
              @"map snapshot ok %@ class=%@",
              NSStringFromCGSize(snapshot.size),
              NSStringFromClass([mapView class])]);
      }
      MotoNavSendFrameImage(snapshot);
    };
    @try {
        if ([mapView respondsToSelector:@selector(takeSnapshotInRect:timeOut:callback:)]) {
            ((void (*)(id, SEL, CGRect, NSTimeInterval, id))objc_msgSend)(
                mapView, @selector(takeSnapshotInRect:timeOut:callback:), rect,
                0.8, callback);
        } else {
            // 旧版本只有 takeSnapshotInRect:callback:（默认超时）。
            ((void (*)(id, SEL, CGRect, id))objc_msgSend)(
                mapView, @selector(takeSnapshotInRect:callback:), rect,
                callback);
        }
    } @catch (NSException *exception) {
        gMotoNavMapSnapshotBusy = NO;
        if (!gMotoNavMapSnapshotLogged) {
            gMotoNavMapSnapshotLogged = YES;
            MotoNavDiag([NSString stringWithFormat:@"map snapshot exception %@",
                         exception.reason]);
        }
        return NO;
    }
    return YES;
}

// 一次性窗口清单诊断：若所有截图路径都拿不到地图，用它判断地图
// 渲染在哪个窗口/图层。
// 只打印与地图/GPU 相关的视图，定位地图渲染层的真实类名。
static void MotoNavDumpViewTree(UIView *view, int depth) {
    if (view == nil || depth > 14) return;
    NSString *cls = NSStringFromClass(view.class);
    NSString *layerCls = NSStringFromClass(view.layer.class);
    if ([layerCls containsString:@"Metal"] || [layerCls containsString:@"GL"] ||
        [cls containsString:@"Map"] || [cls containsString:@"Navi"]) {
        MotoNavDiag([NSString stringWithFormat:
            @"view %@ frame=%@ layer=%@ hidden=%d",
            cls, NSStringFromCGRect(view.frame), layerCls, view.isHidden]);
    }
    for (UIView *sub in view.subviews) MotoNavDumpViewTree(sub, depth + 1);
}

static void MotoNavDumpWindows(void) {
    static BOOL dumped = NO;
    if (dumped) return;
    dumped = YES;
    @try {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        NSArray<UIWindow *> *windows =
            [UIApplication sharedApplication].windows;
#pragma clang diagnostic pop
        MotoNavDiag([NSString stringWithFormat:@"windows=%lu",
                     (unsigned long)windows.count]);
        for (UIWindow *w in windows) {
            MotoNavDiag([NSString stringWithFormat:
                @"win %@ frame=%@ level=%.0f hidden=%d alpha=%.2f layer=%@",
                NSStringFromClass(w.class), NSStringFromCGRect(w.frame),
                w.windowLevel, w.isHidden, w.alpha,
                NSStringFromClass(w.layer.class)]);
            MotoNavDumpViewTree(w, 0);
        }
    } @catch (NSException *exception) {
        MotoNavDiag(@"windows dump exception");
    }
}

static UIImage *MotoNavLiveCapture(UIWindow *window) {
    CGRect bounds = window.bounds;
    CGFloat side = MIN(bounds.size.width, bounds.size.height);
    if (!(side >= 32.0)) return nil;
    UIGraphicsImageRendererFormat *format =
        [UIGraphicsImageRendererFormat defaultFormat];
    format.scale = 1.0;
    format.opaque = YES;
    UIGraphicsImageRenderer *renderer =
        [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(kMotoNavLiveSide,
                                                                 kMotoNavLiveSide)
                                               format:format];
    MotoNavDumpWindows();

    static NSString *sCapturePath = nil;

    // ReplayKit 采集路径不在这里：它要走后台队列编码，见 MotoNavLiveTick。
    // 下面是采集不可用时的同步兜底（只能截到 UIKit 层，不含 GPU 地图）。

    // 路径 1：-[UIScreen _image]（CGS 合成缓冲，越狱环境 App 进程可用，
    // 包含 GPU 地图层）。实测新 iOS 上该私有 API 已失效。
    @try {
        UIScreen *screen = window.windowScene.screen ?: UIScreen.mainScreen;
        SEL sel = NSSelectorFromString(@"_image");
        if ([screen respondsToSelector:sel]) {
            UIImage *img = ((UIImage *(*)(id, SEL))objc_msgSend)(screen, sel);
            UIImage *result = MotoNavCropScale(img.CGImage, renderer);
            if (result != nil) {
                if (sCapturePath == nil) {
                    sCapturePath = @"screen _image";
                    MotoNavDiag(@"live capture path: screen _image");
                }
                return result;
            }
        }
    } @catch (NSException *exception) {
    }

    // 路径 2：CGWindowListCreateImage（旧系统可用，保留尝试）。
    CGImageRef shot = NULL;
    @try {
        MotoCGWindowListCreateImageFn createImage =
            MotoCGWindowListCreateImage();
        if (createImage != NULL) {
            shot = createImage(
                CGRectNull,
                (MotoCGWindowListOption)(kMotoCGWindowListOptionOnScreenOnly |
                                         kMotoCGWindowListExcludeDesktopElements),
                kMotoCGNullWindowID, kMotoCGWindowImageBoundsIgnoreFraming);
        }
    } @catch (NSException *exception) {
        if (shot != NULL) {
            CGImageRelease(shot);
            shot = NULL;
        }
    }
    if (shot != NULL) {
        UIImage *result = MotoNavCropScale(shot, renderer);
        CGImageRelease(shot);
        if (result != nil) {
            if (sCapturePath == nil) {
                sCapturePath = @"CGWindowList";
                MotoNavDiag(@"live capture path: CGWindowList");
            }
            return result;
        }
    } else if (sCapturePath == nil) {
        static NSUInteger sNullCount = 0;
        if (++sNullCount <= 3)
            MotoNavDiag(@"live capture: CGWindowListCreateImage NULL");
    }

    // 兜底：视图快照（部分系统限制 App 进程调用窗口服务器截图）。
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
      CGContextRef cg = context.CGContext;
      CGFloat scale = kMotoNavLiveSide / side;
      CGContextScaleCTM(cg, scale, scale);
      CGContextTranslateCTM(cg, -(bounds.origin.x + (bounds.size.width - side) / 2.0),
                            -(bounds.origin.y + (bounds.size.height - side) / 2.0));
      BOOL drew = NO;
      @try {
          drew = [window drawViewHierarchyInRect:bounds afterScreenUpdates:YES];
      } @catch (NSException *exception) {
          drew = NO;
      }
      if (!drew) {
          @try {
              [window.layer renderInContext:cg];
          } @catch (NSException *exception) {
              NSLog(@"[MotoNav] live render exception %@", exception);
          }
      }
    }];
}

// Metal 抓取（blit + 等 GPU 完成）与 JPEG 编码都重，放后台串行队列，
// 主线程只投递一帧引用，避免拖慢高德 UI。忙时直接丢帧，只追最新画面，
// 延迟不会累积。
static void MotoNavScheduleMetalFrame(void) {
    if (gMotoNavFrameQueue == nil) {
        gMotoNavFrameQueue =
            dispatch_queue_create("org.example.motogps.liveframe", NULL);
        gMotoNavFrameBusyLock = [NSObject new];
    }
    @synchronized (gMotoNavFrameBusyLock) {
        if (gMotoNavFrameEncoding) {
            MotoNavSampleBusyDrop();
            return;
        }
        gMotoNavFrameEncoding = YES;
    }
    dispatch_async(gMotoNavFrameQueue, ^{
      @autoreleasepool {
        UIImage *image = MotoNavTakeMetalImage();
        if (image != nil) MotoNavSendFrameImage(image);
        @synchronized (gMotoNavFrameBusyLock) {
            gMotoNavFrameEncoding = NO;
        }
      }
    });
}

static void MotoNavLiveTick(void) {
    // 60Hz 节拍四拍出一帧，即 15fps（约 66ms）。投屏只在 Wi-Fi 通道存在，
    // 一帧 40KB 时约 600KB/s，手机热点 2.4G 给 ESP32-S3 的 TCP 实测余量充足；
    // 圆屏单帧 466×466 解码+推屏约 50~70ms，也吃得下 15fps。之前固定六拍
    // （10fps）把采集节拍本身变成了 100ms 的固有延迟，地图移动看起来一顿一顿。
    // 放在最前面，被跳过的拍子不做任何抓帧/编码工作。
    const uint32_t divisor = 4u;
    if ((gMotoNavLiveTickCounter++ % divisor) != 0u) return;
    @autoreleasepool {
        // 导航代理通常在用户开始导航后才创建，启动时和 5 秒后的两次扫描
        // 很容易全部错过。未挂到回调前持续低频补扫，保证导航信息能恢复。
        gMotoNavHookRetryTick++;
        if (gMotoNavHookRetryTick % 10 == 0) {
            if (gMotoNavAMapHookCount == 0) {
                gMotoNavAMapHookCount = MotoNavInstallAMapDelegates();
                MotoNavInstallAMapStopHooks();
            }
            MotoNavTryInstallCarPlay();
        }

        // 实时画面不能依赖结构化导航回调：不同高德版本的私有回调可能
        // 全部变更，但只要高德窗口在前台，画面镜像仍应独立工作。
        const BOOL liveEnabled = MotoNavLiveModeEnabled();
        MotoNavSampleTick(liveEnabled);
        if (!liveEnabled) {
            // 关掉模式就停采集，避免系统录制指示常驻。
            MotoNavCaptureStop();
            gMotoNavMapMissingTicks = 0;
            return;
        }
        // 高德在前台即可采集；窗口只用于兜底快照。
        UIWindow *window = MotoNavLiveCaptureWindow();
        if (window == nil) return;
        MotoNavDumpWindows();
        MotoNavInstallMetalHook();
        // 首选 Metal 纹理捕获：直接拿高德地图的 GPU 渲染结果，
        // 不需要录屏授权，也不依赖地图视图类名。抓取与编码在后台队列。
        if (gMotoNavMetalTexture != nil) {
            MotoNavScheduleMetalFrame();
            return;
        }

        // 其次高德地图自带的快照 API（部分版本可用）。
        UIView *mapView = MotoNavFindMapView(window);
        if (mapView != nil && gMotoNavMapSnapshotFailures <= 20) {
            gMotoNavMapMissingTicks = 0;
            MotoNavTryMapSnapshot(mapView);
            return;
        }

        // 找不到地图视图（多半不在导航页）才启用 ReplayKit 兜底。
        // 60 帧（约 30 秒）都找不到才启动，避免没必要时弹录屏授权。
        if (++gMotoNavMapMissingTicks > 60) {
            MotoNavCaptureStartIfNeeded();
            if (gMotoNavCaptureFrames > 0) {
                MotoNavSendCapturedFrame();
                return;
            }
        }

        // 最后兜底：同步视图快照（只能截到 UIKit 层）。
        UIImage *image = MotoNavLiveCapture(window);
        if (image == nil) return;
        // 与主路径统一走自适应质量，否则切到兜底路径时观感会突然变糊。
        NSData *jpeg = MotoNavLiveEncodeJPEG(image);
        if (jpeg.length == 0 || jpeg.length > 96 * 1024) return;
        MotoNavLiveSendLatest(jpeg);
    }
}

static void MotoNavLiveStart(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
      if (gMotoNavLiveTimer != nil) return;
      gMotoNavLiveTimer = [NSTimer
          scheduledTimerWithTimeInterval:kMotoNavLiveTickInterval
                                 repeats:YES
                                   block:^(NSTimer *timer) {
                                     MotoNavLiveTick();
                                   }];
      // 5ms 容差，保证 60Hz 节拍不会被系统合并到明显更低的频率。
      gMotoNavLiveTimer.tolerance = 0.005;
      [[NSRunLoop mainRunLoop] addTimer:gMotoNavLiveTimer
                                forMode:NSRunLoopCommonModes];
      MotoNavProbe(@"live timer started %.0fms (12fps BLE / 15fps Wi-Fi)",
                   kMotoNavLiveTickInterval * 1000.0);
    });
}

static void MotoNavStart(void) {
    @autoreleasepool {
        // 启动回环 TCP：发心跳让 App 确认插件已注入，并接收 MCTL 控制帧。
        MotoNavTCPStart();
        MotoNavProbe(@"start pid=%d", (int)getpid());
        NSUInteger hooked = MotoNavInstallAMapDelegates();
        gMotoNavAMapHookCount = hooked;
        MotoNavDiag([NSString stringWithFormat:@"start hooked=%lu home=%@",
                     (unsigned long)hooked, NSHomeDirectory()]);
        MotoNavInstallAMapStopHooks();
        MotoNavTryInstallCarPlay();
        static dispatch_once_t backgroundObserverOnce;
        dispatch_once(&backgroundObserverOnce, ^{
          NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
          [center addObserverForName:UIApplicationDidEnterBackgroundNotification
                              object:nil
                               queue:[NSOperationQueue mainQueue]
                          usingBlock:^(NSNotification *note) {
                            gMotoNavIsBackground = YES;
                            MotoNavLiveSendLatest(MotoNavBackgroundHintJPEG());
                          }];
          [center addObserverForName:UIApplicationDidBecomeActiveNotification
                              object:nil
                               queue:[NSOperationQueue mainQueue]
                          usingBlock:^(NSNotification *note) {
                            gMotoNavIsBackground = NO;
                          }];
        });
        MotoNavLiveStart();
        if (hooked == 0) {
            // AMapNaviKit 可能在启动稍后才加载，5 秒后补扫一次（交换本身幂等）。
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                             gMotoNavAMapHookCount = MotoNavInstallAMapDelegates();
                             if (gMotoNavAMapHookCount == 0) {
                                 MotoNavProbe(@"amap delegates still 0; periodic retry enabled");
                             }
                             MotoNavInstallAMapStopHooks();
                             MotoNavTryInstallCarPlay();
                           });
        }
        // CarPlay 只在真正投屏时才加载框架，装过一次就不再装。
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
                         MotoNavTryInstallCarPlay();
                       });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
                         MotoNavTryInstallCarPlay();
                       });
        [MotoNavLocation shared];
        // 上次进程退出可能留下 active=1，启动先写一条 inactive 让 App 复位。
        MotoNavEmit(NO, @"amap", @"unknown", @"", @"", @"", 0, 0, 0, 0, 0);
    }
}

// 实验：让高德在后台仍按"前台"状态驱动自己的地图渲染。
// iOS 默认在 App 进入后台后停止 UI 合成与 display link 回调，
// 投屏会因此冻结。这里让高德进程以为始终在前台，尽量让它继续
// 渲染地图；能否真正继续出帧取决于高德内部的渲染驱动方式。
%group MotoNavBackgroundHooks
%hook UIApplication
- (UIApplicationState)applicationState {
    return UIApplicationStateActive;
}
- (BOOL)isProtectedDataAvailable {
    return YES;
}
%end
%hook UIScene
- (UISceneActivationState)activationState {
    return UISceneActivationStateForegroundActive;
}
%end
%hook NSNotificationCenter
- (void)postNotificationName:(NSNotificationName)aName object:(id)anObject {
    if ([aName isEqualToString:UIApplicationDidEnterBackgroundNotification] ||
        [aName isEqualToString:UISceneDidEnterBackgroundNotification] ||
        [aName isEqualToString:UISceneWillDeactivateNotification]) {
        return;
    }
    %orig;
}
%end
%end

%group MotoNotificationHooks

%hook BBObserver

// 本机 iOS 的实际新增通知入口（由运行时方法列表确认）。参数是
// BBBulletinUpdate，真正的标题/正文在其 bulletin 中。
- (void)_queue_updateAddBulletin:(BBBulletinUpdate *)update
                       withReply:(id)reply {
    %orig;
    @try {
        BBBulletin *bulletin = [update bulletin];
        MotoNotifyLog(@"BBObserver queueAdd section=%@",
                      [bulletin sectionID]);
        MotoNotifyEmitMessage([bulletin sectionID], [bulletin title],
                              [bulletin message], @"BBObserverQueueAdd");
    } @catch (NSException *exception) {
        MotoNotifyLog(@"BBObserverQueueAdd exception %@", exception);
    }
}

- (void)observer:(id)observer
     addBulletin:(BBBulletin *)bulletin
        forFeed:(NSUInteger)feed {
    %orig;
    @try {
        MotoNotifyLog(@"BBObserver addBulletin feed=%lu", (unsigned long)feed);
        if (feed != 1) return;  // BulletinFeedNotification
        MotoNotifyEmitMessage([bulletin sectionID], [bulletin title],
                              [bulletin message], @"BBObserver");
    } @catch (NSException *exception) {
        MotoNotifyLog(@"BBObserver exception %@", exception);
    }
}

- (void)addBulletin:(BBBulletin *)bulletin
            forFeed:(NSUInteger)feed
playLightsAndSirens:(BOOL)playLightsAndSirens
          withReply:(id)reply {
    %orig;
    @try {
        MotoNotifyLog(@"BBObserver addBulletinLights feed=%lu",
                      (unsigned long)feed);
        MotoNotifyEmitMessage([bulletin sectionID], [bulletin title],
                              [bulletin message], @"BBObserverLights");
    } @catch (NSException *exception) {
        MotoNotifyLog(@"BBObserverLights exception %@", exception);
    }
}

- (void)addBulletinRequest:(BBBulletin *)request
           forDestinations:(NSUInteger)destinations
            withCompletion:(id)completion {
    %orig;
    @try {
        MotoNotifyLog(@"BBObserver addBulletinRequest destinations=%lu",
                      (unsigned long)destinations);
        MotoNotifyEmitMessage([request sectionID], [request title],
                              [request message], @"BBObserverRequest");
    } @catch (NSException *exception) {
        MotoNotifyLog(@"BBObserverRequest exception %@", exception);
    }
}

- (void)addBulletinRequest:(BBBulletin *)request
                   forFeed:(NSUInteger)feed
            withCompletion:(id)completion {
    %orig;
    @try {
        MotoNotifyLog(@"BBObserver addBulletinRequest feed=%lu",
                      (unsigned long)feed);
        MotoNotifyEmitMessage([request sectionID], [request title],
                              [request message], @"BBObserverRequestFeed");
    } @catch (NSException *exception) {
        MotoNotifyLog(@"BBObserverRequestFeed exception %@", exception);
    }
}

%end

%hook SBNotificationBannerDestination

- (void)postNotificationRequest:(NCNotificationRequest *)request {
    %orig;
    @try {
        NCNotificationContent *content = [request content];
        MotoNotifyLog(@"SBanner post section=%@", [request sectionIdentifier]);
        MotoNotifyEmitMessage([request sectionIdentifier], [content title],
                              [content message], @"SBannerPost");
    } @catch (NSException *exception) {
        MotoNotifyLog(@"SBannerPost exception %@", exception);
    }
}

- (void)presentNotificationRequest:(NCNotificationRequest *)request {
    %orig;
    @try {
        NCNotificationContent *content = [request content];
        MotoNotifyEmitMessage([request sectionIdentifier], [content title],
                              [content message], @"SBanner");
    } @catch (NSException *exception) {
        MotoNotifyLog(@"SBanner exception %@", exception);
    }
}

%end

%end  // MotoNotificationHooks

// ---- 系统“正在播放”状态 ---------------------------------------------------
// 仅由 SpringBoard 分支启动。MediaRemote 的异步回调统一落到专用串行队列，
// 文件先完整写入同目录临时文件，再 rename 替换，App 不会读到半份 plist。
#define kMotoMediaStateSharedPath "/var/mobile/Documents/MotoMediaState.plist"

typedef void (*MotoMediaRemoteGetNowPlayingInfoFn)(
    dispatch_queue_t queue, void (^completion)(CFDictionaryRef information));

static dispatch_queue_t gMotoMediaQueue = NULL;
static dispatch_source_t gMotoMediaTimer = NULL;

static MotoMediaRemoteGetNowPlayingInfoFn MotoMediaGetNowPlayingInfoFunction(void) {
    static MotoMediaRemoteGetNowPlayingInfoFn fn = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
      void *handle = dlopen(
          "/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote",
          RTLD_LAZY);
      if (handle != NULL) {
          fn = (MotoMediaRemoteGetNowPlayingInfoFn)dlsym(
              handle, "MRMediaRemoteGetNowPlayingInfo");
      }
    });
    return fn;
}

static NSArray<NSString *> *MotoMediaStatePaths(void) {
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    @try {
        Class proxyClass = NSClassFromString(@"LSApplicationProxy");
        if (proxyClass != Nil) {
            LSApplicationProxy *proxy =
                [proxyClass applicationProxyForIdentifier:@"org.example.motogps"];
            NSString *container = proxy.dataContainerURL.path;
            if (container.length > 0) {
                [paths addObject:[container stringByAppendingPathComponent:
                    @"Documents/MotoMediaState.plist"]];
            }
        }
    } @catch (NSException *exception) {
    }
    NSString *sharedPath = @kMotoMediaStateSharedPath;
    if (![paths containsObject:sharedPath]) [paths addObject:sharedPath];
    return paths;
}

static void MotoMediaWriteFile(NSString *path, NSData *data) {
    NSString *temporaryPath = [path stringByAppendingString:@".tmp"];
    const char *temporaryFilename = temporaryPath.fileSystemRepresentation;
    int fd = open(temporaryFilename, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (fd < 0) return;

    const uint8_t *cursor = (const uint8_t *)data.bytes;
    size_t remaining = data.length;
    BOOL success = YES;
    while (remaining > 0) {
        ssize_t count = write(fd, cursor, remaining);
        if (count > 0) {
            cursor += count;
            remaining -= (size_t)count;
            continue;
        }
        if (count < 0 && errno == EINTR) continue;
        success = NO;
        break;
    }
    if (close(fd) != 0) success = NO;
    if (!success) {
        unlink(temporaryFilename);
        return;
    }
    if (rename(temporaryFilename, path.fileSystemRepresentation) != 0) {
        unlink(temporaryFilename);
    }
}

static NSString *MotoMediaInfoString(NSDictionary *info, NSString *key) {
    id value = info[key];
    return [value isKindOfClass:[NSString class]] ? value : @"";
}

static double MotoMediaInfoNumber(NSDictionary *info, NSString *key) {
    id value = info[key];
    if (![value respondsToSelector:@selector(doubleValue)]) return 0.0;
    double number = [value doubleValue];
    return isfinite(number) && number > 0.0 ? number : 0.0;
}

// 音乐 App 进程里 SBMediaController 不存在，用进程自己的显示名。
static NSString *gMotoMediaAppName = nil;

static NSString *MotoMediaPlayerName(void) {
    @try {
        Class controllerClass = NSClassFromString(@"SBMediaController");
        id controller = nil;
        if ([controllerClass respondsToSelector:@selector(sharedInstance)]) {
            controller = [controllerClass performSelector:@selector(sharedInstance)];
        }
        id application = nil;
        if ([controller respondsToSelector:@selector(nowPlayingApplication)]) {
            application = [controller performSelector:@selector(nowPlayingApplication)];
        }
        if ([application respondsToSelector:@selector(displayName)]) {
            NSString *displayName = [application performSelector:@selector(displayName)];
            if ([displayName isKindOfClass:[NSString class]] && displayName.length > 0) {
                return displayName;
            }
        }
        if ([application respondsToSelector:@selector(bundleIdentifier)]) {
            NSString *identifier =
                [application performSelector:@selector(bundleIdentifier)];
            if ([identifier isKindOfClass:[NSString class]] && identifier.length > 0) {
                return identifier;
            }
        }
    } @catch (NSException *exception) {
    }
    if (gMotoMediaAppName.length > 0) return gMotoMediaAppName;
    return @"手机音乐";
}

// SpringBoard 聚合源：第三方播放器（网易云 / QQ 音乐）通过 MediaRemote
// 注册的「正在播放」信息最终都会汇入 SBMediaController。它运行在
// SpringBoard 进程内，不受 App 沙盒限制，也不会触发 App 内直接调
// MRMediaRemoteGetNowPlayingInfo 的那种闪退。之前版本只试了采集文件 +
// MediaRemote（本机恒空），完全没读这里，这是第三方歌名拿不到的主因。
static NSDictionary *MotoSBMediaNowPlayingInfo(void) {
    NSDictionary *info = nil;
    @try {
        Class controllerClass = NSClassFromString(@"SBMediaController");
        id controller = nil;
        if ([controllerClass respondsToSelector:@selector(sharedInstance)]) {
            controller = [controllerClass performSelector:@selector(sharedInstance)];
        }
        // 不同 iOS 版本私有 getter 名字不同，逐个尝试（respondsToSelector
        // 保护，取不到就退回原链路，不会崩）。
        NSArray<NSString *> *selectors = @[
            @"nowPlayingInfo", @"_nowPlayingInfo",
            @"nowPlayingInfoIfExists", @"_nowPlayingInfoIfExists"
        ];
        for (NSString *name in selectors) {
            SEL sel = NSSelectorFromString(name);
            if (![controller respondsToSelector:sel]) continue;
            // objc_msgSend 避免 ARC 下未知 selector 的 performSelector 警告。
            id value = ((id (*)(id, SEL))objc_msgSend)(controller, sel);
            if ([value isKindOfClass:[NSDictionary class]] && [value count] > 0) {
                info = value;
                break;
            }
        }
    } @catch (NSException *exception) {
    }
    return info;
}

// 采集链路诊断：随镜像一起写进 plist，App 屏显可读，一次定位断在哪一环。
static NSString *gMotoMediaDiagSB = @"?";
static NSString *gMotoMediaDiagCap = @"?";

// ---- 播放位置实时化（音乐 App 进程内）------------------------------------
// MPNowPlayingInfo 里的 elapsedPlaybackTime 是「播放器推 info 那一刻」的位置
// 快照，播放器之后不再更新它。手机端若把这个快照当成「此刻的进度」，锚点
// 基准就是错的——歌词会整体偏移（能显示但不同步）。
// 做法：hook MPNowPlayingInfoCenter.setNowPlayingInfo:，在推送的那一刻记下
// (elapsed, rate) 与系统 uptime，位置就变成 elapsed + (now - pushTime) * rate，
// 与系统锁屏进度条同源同算法，任何时刻都能算准。
// 只有 elapsed 真的变了（或首次推送）才更新锚点：播放器有时会重复推送同一份
// 旧数据，若每次都重置锚点，位置会被反复拽回 0。
static double gMotoMusicAnchorElapsed = 0.0;
static NSTimeInterval gMotoMusicAnchorUptime = 0.0;
static double gMotoMusicAnchorRate = 0.0;
static double gMotoMusicAnchorLastElapsed = -1.0;
static double gMotoMusicAnchorLastRate = -1.0;
// 曲目指纹：时长 + 歌手。用来识别「换歌」——播放器的标题在网易云里是当前
// 歌词行，逐行变化，不能当曲目标识；但时长与歌手在换歌时必然改变。
static double gMotoMusicAnchorDuration = -1.0;
static NSString *gMotoMusicAnchorArtist = nil;
static NSString *gMotoMusicAnchorAlbum = nil;
static BOOL gMotoMusicAnchorValid = NO;
static id gMotoMusicAnchorLock = nil;
static IMP gMotoMusicOrigSetNowPlayingInfo = NULL;

// swizzle 用的替身方法声明：运行时以 IMP 形式挂到 MPNowPlayingInfoCenter 上。
@interface NSObject (MotoNowPlayingInfoHook)
- (void)moto_setNowPlayingInfo:(NSDictionary *)info;
@end
static NSDictionary *MotoMediaReadStateFile(NSString *path) {
    if (path.length == 0) return nil;
    id object = [NSDictionary dictionaryWithContentsOfFile:path];
    return [object isKindOfClass:[NSDictionary class]] ? object : nil;
}

// 前向声明：带实时位置的发布函数定义在下面。
static void MotoMediaPublishLive(NSArray<NSString *> *paths, NSDictionary *info,
                                 double livePosition, NSTimeInterval liveUptime);

static void MotoMediaPublishTo(NSArray<NSString *> *paths, NSDictionary *info) {
    MotoMediaPublishLive(paths, info, -1.0, 0.0);
}

// 位置实时化版本：livePosition >= 0 时用它作为 positionSeconds 的值，
// 并把「算这个值的时刻」一起发布（positionUpdatedUptime）。App 侧用同一个
// uptime 时钟补上传输延迟，就能得到与播放器完全一致的进度。
static void MotoMediaPublishLive(NSArray<NSString *> *paths, NSDictionary *info,
                                 double livePosition, NSTimeInterval liveUptime) {
    BOOL connected = info.count > 0;
    double playbackRate = MotoMediaInfoNumber(info, @"kMRMediaRemoteNowPlayingInfoPlaybackRate");
    if (playbackRate == 0.0) playbackRate = MotoMediaInfoNumber(info, @"playbackRate");
    if (playbackRate == 0.0) playbackRate = MotoMediaInfoNumber(info, @"MPNowPlayingInfoPropertyPlaybackRate");
    double position = MotoMediaInfoNumber(info, @"kMRMediaRemoteNowPlayingInfoElapsedPlaybackTime");
    if (position == 0.0) position = MotoMediaInfoNumber(info, @"elapsedPlaybackTime");
    if (position == 0.0) position = MotoMediaInfoNumber(info, @"MPNowPlayingInfoPropertyElapsedPlaybackTime");
    double duration = MotoMediaInfoNumber(info, @"kMRMediaRemoteNowPlayingInfoPlaybackDuration");
    if (duration == 0.0) duration = MotoMediaInfoNumber(info, @"playbackDuration");
    if (duration == 0.0) duration = MotoMediaInfoNumber(info, @"MPMediaItemPropertyPlaybackDuration");
    NSString *title = MotoMediaInfoString(info, @"kMRMediaRemoteNowPlayingInfoTitle");
    if (title.length == 0) title = MotoMediaInfoString(info, @"title");
    if (title.length == 0) title = MotoMediaInfoString(info, @"MPMediaItemPropertyTitle");
    NSString *artist = MotoMediaInfoString(info, @"kMRMediaRemoteNowPlayingInfoArtist");
    if (artist.length == 0) artist = MotoMediaInfoString(info, @"artist");
    if (artist.length == 0) artist = MotoMediaInfoString(info, @"MPMediaItemPropertyArtist");
    // 实时位置优先：它已经包含「锚点 + 经过的时间」，比原始快照准。
    if (livePosition >= 0.0) {
        position = livePosition;
    }
    NSDictionary *state = @{
        @"connected" : @(connected),
        @"playing" : @(connected && playbackRate > 0.0),
        @"positionSeconds" : @(position),
        @"durationSeconds" : @(duration),
        @"sourceName" : connected ? MotoMediaPlayerName() : @"手机音乐",
        @"trackTitle" : title,
        @"artistName" : artist,
        @"updatedUptime" : @([[NSProcessInfo processInfo] systemUptime]),
        // 位置算出来的那一刻：App 侧按同一个 uptime 时钟补上传输延迟，
        // 歌词行就能与播放器进度严格对齐。
        // 关键：只有真的算出了实时位置（livePosition >= 0，hook 生效）才写这个
        // 键。若 hook 没挂上（播放器不走 setNowPlayingInfo:），写 0 —— App 侧
        // 据此判定「位置不可信」，继续走旧的锚点外推 + 歌词行脉冲兜底；
        // 若此时也写上时间戳，App 会把冻结的快照当成可信位置，歌词就永远
        // 停在第一句。
        @"positionUpdatedUptime" : @(livePosition >= 0.0 ? liveUptime : 0.0),
        // 采集链路诊断（App 屏显可读）：SB = SpringBoard 聚合源是否有歌名，
        // CAP = 音乐进程采集文件是否有歌名。两个都「空」说明手机端没喂数据。
        @"diagSB" : gMotoMediaDiagSB,
        @"diagCAP" : gMotoMediaDiagCap,
    };
    NSData *data = [NSPropertyListSerialization
        dataWithPropertyList:state
                      format:NSPropertyListBinaryFormat_v1_0
                     options:0
                       error:NULL];
    if (data == nil) return;
    // 空态保护：本 iOS 上 MediaRemote 常返回空。发布空态前，若仍有带有效
    // 曲目且新鲜的镜像文件（音乐 App 进程采集写的），不要覆盖——防止
    // SpringBoard 的空数据把音乐 App 采到的好数据来回冲掉。
    if (!connected) {
        for (NSString *path in paths) {
            NSDictionary *existing = MotoMediaReadStateFile(path);
            NSString *existingTitle = MotoMediaInfoString(existing, @"trackTitle");
            double updated = [existing[@"updatedUptime"] doubleValue];
            if (existingTitle.length > 0 &&
                [[NSProcessInfo processInfo] systemUptime] - updated < 10.0) {
                return;
            }
        }
    }
    for (NSString *path in paths) {
        MotoMediaWriteFile(path, data);
    }
}

// 直接发布一个已构建好的 state 字典。用于「转发」场景：采集端写出来的
// 已经是本插件的 state 格式，不能再走原始键解析那条路。
static void MotoMediaPublishState(NSArray<NSString *> *paths, NSDictionary *state) {
    if (state == nil) return;
    NSData *data = [NSPropertyListSerialization
        dataWithPropertyList:state
                      format:NSPropertyListBinaryFormat_v1_0
                     options:0
                       error:NULL];
    if (data == nil) return;
    for (NSString *path in paths) {
        MotoMediaWriteFile(path, data);
    }
}

static void MotoMediaPublish(NSDictionary *info) {
    MotoMediaPublishTo(MotoMediaStatePaths(), info);
}

// ---- 音乐 App 进程内采集（iOS 16.5 MediaRemote 拿不到第三方数据）--------
// 本 iOS 上 SpringBoard 调 MRMediaRemoteGetNowPlayingInfo 恒返回空（App 进程
// 调甚至直接崩），但音乐播放器往锁屏推歌名用的 MPNowPlayingInfoCenter 每次都
// 有完整数据。沙盒进程写不了 /var/mobile/Documents，所以注入音乐 App：
// 定时读本进程 NowPlayingInfo 写进自己沙盒的 Documents，SpringBoard 再收走
// 转发到现有镜像链路（App 容器 + 共享路径）。
static NSArray<NSString *> *MotoMusicCaptureBundleIDs(void) {
    static NSArray<NSString *> *bundleIDs = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
      bundleIDs = @[ @"com.netease.cloudmusic", @"com.tencent.QQMusic" ];
    });
    return bundleIDs;
}

static NSArray<NSString *> *MotoMusicAppCapturePaths(void) {
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    for (NSString *dir in NSSearchPathForDirectoriesInDomains(
             NSDocumentDirectory, NSUserDomainMask, YES)) {
        [paths addObject:[dir stringByAppendingPathComponent:
                                    @"MotoMediaState.plist"]];
    }
    return paths;
}

static void MotoMusicAppPublishTick(void) {
    NSDictionary *info = nil;
    Class centerClass = NSClassFromString(@"MPNowPlayingInfoCenter");
    if ([centerClass respondsToSelector:@selector(defaultCenter)]) {
        id center = [centerClass performSelector:@selector(defaultCenter)];
        if ([center respondsToSelector:@selector(nowPlayingInfo)]) {
            id value = [center performSelector:@selector(nowPlayingInfo)];
            if ([value isKindOfClass:[NSDictionary class]]) info = value;
        }
    }
    // 位置实时化：锚点在播放器推送 info 的那一刻由 hook 记录，这里按
    // elapsed + (now - pushTime) * rate 算出此刻真实进度，随镜像一起发布。
    double livePosition = -1.0;
    NSTimeInterval liveUptime = 0.0;
    @synchronized (gMotoMusicAnchorLock) {
        if (gMotoMusicAnchorValid && info != nil) {
            NSTimeInterval now = [[NSProcessInfo processInfo] systemUptime];
            double rate = gMotoMusicAnchorRate > 0.0 ? gMotoMusicAnchorRate : 0.0;
            double elapsed = gMotoMusicAnchorElapsed;
            // 暂停（rate=0）时位置就停在锚点上，不要继续走。
            double position = elapsed + (now - gMotoMusicAnchorUptime) * rate;
            if (position < 0.0) position = 0.0;
            livePosition = position;
            liveUptime = now;
        }
    }
    MotoMediaPublishLive(MotoMusicAppCapturePaths(), info, livePosition, liveUptime);
}

// ---- hook MPNowPlayingInfoCenter.setNowPlayingInfo: ------------------------
// 播放器每次更新 NowPlayingInfo 都会走这个方法。它带进来的字典里有
// elapsedPlaybackTime（那一刻的播放位置）与 playbackRate（播放速率）。
// 关键在于「那一刻」——只要记下系统 uptime，之后就能算出任意时刻的真实
// 进度：position = elapsed + (now - pushTime) * rate。
// 这与系统锁屏进度条的算法一致，所以歌词行能严格贴着播放器走。
static void MotoMusicNoteNowPlayingInfo(NSDictionary *info) {
    if (![info isKindOfClass:[NSDictionary class]]) return;
    double elapsed = MotoMediaInfoNumber(info, @"MPNowPlayingInfoPropertyElapsedPlaybackTime");
    if (elapsed == 0.0) elapsed = MotoMediaInfoNumber(info, @"elapsedPlaybackTime");
    double rate = MotoMediaInfoNumber(info, @"MPNowPlayingInfoPropertyPlaybackRate");
    if (rate == 0.0) rate = MotoMediaInfoNumber(info, @"playbackRate");
    // 曲目指纹：时长 + 歌手。换歌时这两个必然变，而标题在网易云里是当前
    // 歌词行、逐行变化，不能拿来判断换歌。
    double duration = MotoMediaInfoNumber(info, @"MPMediaItemPropertyPlaybackDuration");
    if (duration == 0.0) duration = MotoMediaInfoNumber(info, @"playbackDuration");
    if (duration == 0.0) duration = MotoMediaInfoNumber(info, @"MPNowPlayingInfoPropertyMediaItemPlaybackDuration");
    NSString *artist = MotoMediaInfoString(info, @"MPMediaItemPropertyArtist");
    if (artist.length == 0) artist = MotoMediaInfoString(info, @"artist");
    if (artist.length == 0) artist = MotoMediaInfoString(info, @"MPNowPlayingInfoPropertyArtist");
    // 专辑名：播放器播放中不会把专辑换成歌词行，所以它是比标题更可靠的
    // 换歌信号（时长缺失时的兜底）。
    NSString *album = MotoMediaInfoString(info, @"MPMediaItemPropertyAlbumTitle");
    if (album.length == 0) album = MotoMediaInfoString(info, @"albumTitle");
    NSTimeInterval now = [[NSProcessInfo processInfo] systemUptime];
    @synchronized (gMotoMusicAnchorLock) {
        BOOL trackChanged = NO;
        if (!gMotoMusicAnchorValid) {
            trackChanged = YES;
        } else if (duration > 0.0 && gMotoMusicAnchorDuration > 0.0 &&
                   fabs(duration - gMotoMusicAnchorDuration) > 0.5) {
            trackChanged = YES;   // 换了另一首歌
        } else if (artist.length > 0 && gMotoMusicAnchorArtist.length > 0 &&
                   ![artist isEqualToString:gMotoMusicAnchorArtist]) {
            trackChanged = YES;   // 换了另一首歌
        } else if (duration <= 0.0 && album.length > 0 &&
                   gMotoMusicAnchorAlbum.length > 0 &&
                   ![album isEqualToString:gMotoMusicAnchorAlbum]) {
            trackChanged = YES;   // 时长缺失时，用专辑名判断换歌
        } else if (elapsed < gMotoMusicAnchorLastElapsed - 1.0) {
            trackChanged = YES;   // 位置回退：seek 回去或重新从头播
        } else if (fabs(elapsed - gMotoMusicAnchorLastElapsed) > 0.001) {
            trackChanged = YES;   // 位置推进了：这是一份新鲜的当前快照
        } else if (fabs(rate - gMotoMusicAnchorLastRate) > 0.001) {
            trackChanged = YES;   // 播放/暂停切换
        }
        // 其余情况：播放器重复推送同一份旧数据（elapsed 不变）。保留原锚点，
        // 否则位置会被反复拽回推送那一刻的值，永远不往前走。
        if (!trackChanged) return;
        gMotoMusicAnchorElapsed = elapsed;
        gMotoMusicAnchorRate = rate;
        gMotoMusicAnchorUptime = now;
        gMotoMusicAnchorLastElapsed = elapsed;
        gMotoMusicAnchorLastRate = rate;
        if (duration > 0.0) gMotoMusicAnchorDuration = duration;
        if (artist.length > 0) gMotoMusicAnchorArtist = artist;
        if (album.length > 0) gMotoMusicAnchorAlbum = album;
        gMotoMusicAnchorValid = YES;
    }
}

static void MotoMusicSetNowPlayingInfoHook(id self, SEL _cmd, NSDictionary *info) {
    // 先记锚点再调用原实现：原实现可能同步触发回调，顺序反了会记到旧值。
    MotoMusicNoteNowPlayingInfo(info);
    if (gMotoMusicOrigSetNowPlayingInfo != NULL) {
        ((void (*)(id, SEL, NSDictionary *))gMotoMusicOrigSetNowPlayingInfo)(self, _cmd, info);
    }
}

static void MotoMusicHookNowPlayingInfoCenter(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
      if (gMotoMusicAnchorLock == nil) {
        gMotoMusicAnchorLock = [[NSObject alloc] init];
      }
      Class centerClass = NSClassFromString(@"MPNowPlayingInfoCenter");
      if (centerClass == Nil) return;
      SEL originalSelector = NSSelectorFromString(@"setNowPlayingInfo:");
      Method originalMethod = class_getInstanceMethod(centerClass, originalSelector);
      if (originalMethod == NULL) return;
      gMotoMusicOrigSetNowPlayingInfo = method_getImplementation(originalMethod);
      // setNowPlayingInfo: 实际是继承自 NSNowPlayingInfoCenter 的。若直接交换
      // 继承来的那个 Method，运行时查方法仍然先命中 MPNowPlayingInfoCenter
      // 自己那份原实现，hook 等于没挂上。所以先把原实现复制进子类，再交换。
      if (class_addMethod(centerClass, originalSelector,
                         gMotoMusicOrigSetNowPlayingInfo,
                         method_getTypeEncoding(originalMethod))) {
          originalMethod = class_getInstanceMethod(centerClass, originalSelector);
      }
      // 用 method_exchangeImplementations 而不是 MSHook：不依赖 Substrate
      // 符号，逻辑注入环境（ElleKit）下同样可用，也不会有额外的 hook 层开销。
      SEL hookSelector = @selector(moto_setNowPlayingInfo:);
      if (class_getInstanceMethod(centerClass, hookSelector) == NULL) {
          class_addMethod(centerClass, hookSelector,
                          (IMP)MotoMusicSetNowPlayingInfoHook, "v@:@");
      }
      Method hookMethod = class_getInstanceMethod(centerClass, hookSelector);
      if (hookMethod == NULL) return;
      method_exchangeImplementations(originalMethod, hookMethod);
      // 注意：交换之后 originalMethod 的 IMP 已经变成替身，不能再回读，
      // 否则会把替身当成原实现保存，导致无限递归。原 IMP 在交换前已存好。
    });
}

static void MotoMusicAppStart(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
      gMotoMediaAppName =
          [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleDisplayName"] ?:
          [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleName"] ?:
          [[NSBundle mainBundle] bundleIdentifier];
      // hook 播放器推送 NowPlayingInfo 的动作：这是唯一能拿到「位置基准
      // 时刻」的地方。播放器的 elapsedPlaybackTime 是快照，之后不再更新，
      // 只有记下推送时刻才能算出真实进度。
      MotoMusicHookNowPlayingInfoCenter();
      MotoMusicAppPublishTick();
      // 与 SpringBoard 端镜像同节奏：1.5s 刷一次 updatedUptime，App 端
      // 新鲜度判断（镜像0s）才能一直成立。
      [NSTimer scheduledTimerWithTimeInterval:1.5
                                      repeats:YES
                                        block:^(NSTimer *timer) {
                                          MotoMusicAppPublishTick();
                                        }];
    });
}

// SpringBoard 侧：定位音乐 App 沙盒里的采集文件（缓存路径，过期重扫）。
static NSString *MotoMediaLocateCapturedFile(void) {
    static NSString *capturedPath = nil;
    static NSTimeInterval lastScan = 0;
    NSTimeInterval now = [[NSProcessInfo processInfo] systemUptime];
    if (capturedPath != nil) {
        if (now - lastScan < 30) {
            if ([[NSFileManager defaultManager]
                    fileExistsAtPath:capturedPath]) {
                return capturedPath;
            }
            capturedPath = nil;
        } else {
            lastScan = now;
            if ([[NSFileManager defaultManager]
                    fileExistsAtPath:capturedPath]) {
                return capturedPath;
            }
            capturedPath = nil;
        }
    }
    if (now - lastScan < 5) return nil;  // 重扫节流
    lastScan = now;
    NSFileManager *fileManager = [NSFileManager defaultManager];
    NSArray<NSString *> *roots = [fileManager
        contentsOfDirectoryAtPath:@"/var/mobile/Containers/Data/Application"
                            error:nil];
    NSMutableArray<NSString *> *fallbackCandidates = [NSMutableArray array];
    for (NSString *uuid in roots) {
        NSString *metadataPath = [NSString
            stringWithFormat:@"/var/mobile/Containers/Data/Application/%@"
                             @"/.com.apple.mobile_container_manager.metadata"
                             @".plist",
                             uuid];
        NSDictionary *metadata =
            [NSDictionary dictionaryWithContentsOfFile:metadataPath];
        NSString *identifier = metadata[@"MCMMetadataIdentifier"];
        // 排除 MotoGPS 自己容器：里面那份是 SpringBoard 转发写的结果，
        // 当成采集源会形成自我循环。
        if ([identifier isEqualToString:@"org.example.motogps"]) continue;
        NSString *candidate = [NSString
            stringWithFormat:@"/var/mobile/Containers/Data/Application/%@"
                             @"/Documents/MotoMediaState.plist",
                             uuid];
        if (![fileManager fileExistsAtPath:candidate]) continue;
        // 精确命中 bundle id 的优先，立即采用。
        if ([MotoMusicCaptureBundleIDs() containsObject:identifier]) {
            capturedPath = candidate;
            break;
        }
        // 兜底：metadata 读不到、bundle id 变体或容器元数据被系统改写时，
        // 只要任何第三方容器里有新鲜的采集文件就收进来，最后取最新的一份。
        // 这是「C无文件」的主要修复：不再死依赖 MCMMetadataIdentifier。
        NSDictionary *probe = MotoMediaReadStateFile(candidate);
        if (probe && [probe[@"updatedUptime"] doubleValue] > 0) {
            [fallbackCandidates addObject:candidate];
        }
    }
    if (capturedPath == nil && fallbackCandidates.count > 0) {
        double newestUptime = 0;
        for (NSString *candidate in fallbackCandidates) {
            double t = [MotoMediaReadStateFile(candidate)[@"updatedUptime"] doubleValue];
            if (t > newestUptime) {
                newestUptime = t;
                capturedPath = candidate;
            }
        }
    }
    return capturedPath;
}

static void MotoMediaRefresh(void) {
    NSTimeInterval now = [[NSProcessInfo processInfo] systemUptime];

    // 源 1（最高优先）：音乐 App 进程内采集的镜像（MPNowPlayingInfoCenter）。
    // 这一路最准：采集端已经 hook 了 setNowPlayingInfo:，位置是按「锚点 +
    // 经过的时间」实时算出来的，而不是播放器的一次性快照。必须排在 SB
    // 聚合源前面——否则 SB 那份陈旧快照会一直抢占，位置就永远对不上。
    NSString *capturedPath = MotoMediaLocateCapturedFile();
    if (capturedPath != nil) {
        NSDictionary *captured = MotoMediaReadStateFile(capturedPath);
        NSString *capturedTitle = MotoMediaInfoString(captured, @"trackTitle");
        double updated = [captured[@"updatedUptime"] doubleValue];
        BOOL fresh = updated > 0 && (now - updated) < 15.0;
        gMotoMediaDiagCap = capturedTitle.length > 0 ? @"题" : @"空";
        if (fresh && capturedTitle.length > 0) {
            // 采集文件里已经是本插件自己的 state 字典（trackTitle /
            // positionSeconds / positionUpdatedUptime…），不能再喂给
            // MotoMediaPublishTo 那个只认 MediaRemote 原始键的解析器——
            // 那样标题、位置、时长会被全部解析成 0。这里直接转发原字典，
            // 只刷新 updatedUptime（App 端新鲜度判断用）与诊断字段。
            NSMutableDictionary *publish = [captured mutableCopy];
            publish[@"updatedUptime"] = @(now);
            publish[@"diagSB"] = gMotoMediaDiagSB;
            publish[@"diagCAP"] = gMotoMediaDiagCap;
            MotoMediaPublishState(MotoMediaStatePaths(), publish);
            return;
        }
    } else {
        gMotoMediaDiagCap = @"无文件";
    }

    // 源 2：SpringBoard 聚合源。第三方播放器的正在播放信息会汇入
    // SBMediaController，这里直接读，作为采集源不可用时的兜底。
    // 注意：它的 elapsedPlaybackTime 是快照，位置精度不如采集源。
    NSDictionary *sbInfo = MotoSBMediaNowPlayingInfo();
    NSString *sbTitle = MotoMediaInfoString(sbInfo, @"kMRMediaRemoteNowPlayingInfoTitle");
    if (sbTitle.length == 0) sbTitle = MotoMediaInfoString(sbInfo, @"title");
    if (sbTitle.length == 0) sbTitle = MotoMediaInfoString(sbInfo, @"MPMediaItemPropertyTitle");
    gMotoMediaDiagSB = sbTitle.length > 0 ? @"题" : @"空";
    if (sbTitle.length > 0) {
        MotoMediaPublishTo(MotoMediaStatePaths(), sbInfo);
        return;
    }

    // 源 3：MediaRemote（本机对第三方恒空，保留兼容旧 iOS）。
    MotoMediaRemoteGetNowPlayingInfoFn getInfo = MotoMediaGetNowPlayingInfoFunction();
    if (getInfo == NULL) {
        MotoMediaPublish(nil);
        return;
    }
    getInfo(gMotoMediaQueue, ^(CFDictionaryRef information) {
      MotoMediaPublish((__bridge NSDictionary *)information);
    });
}

static void MotoMediaStart(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
      gMotoMediaQueue = dispatch_queue_create("org.example.motogps.mediastate",
                                              DISPATCH_QUEUE_SERIAL);
      dispatch_async(gMotoMediaQueue, ^{
        // 即使 MediaRemote 当前没有信息，也立即覆盖旧状态。
        MotoMediaPublish(nil);
        MotoMediaRefresh();
      });
      gMotoMediaTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                               gMotoMediaQueue);
      dispatch_source_set_timer(gMotoMediaTimer,
                                dispatch_time(DISPATCH_TIME_NOW,
                                              (int64_t)(1.5 * NSEC_PER_SEC)),
                                (uint64_t)(1.5 * NSEC_PER_SEC),
                                (uint64_t)(0.2 * NSEC_PER_SEC));
      dispatch_source_set_event_handler(gMotoMediaTimer, ^{
        MotoMediaRefresh();
      });
      dispatch_resume(gMotoMediaTimer);
    });
}

// ---- 圆屏触摸手势回传（TouchGesture / 0x21）-------------------------------
// App 收到固件 notify 后转发到这里。坐标转换使用相对位移：注入点固定在屏幕
// 中心，圆屏位移按 466 -> min(屏宽, 屏高) 等比映射。
#define kMotoTouchPort CFSTR("org.example.motogps.touchgesture")
#define kMotoTouchSpoolName "MotoTouchGesture.spool"

typedef struct __IOHIDEvent *IOHIDEventRef;
typedef CFTypeRef IOHIDEventSystemClientRef;
extern "C" {
IOHIDEventRef IOHIDEventCreateDigitizerEvent(CFAllocatorRef allocator,
                                              uint64_t timestamp, uint32_t type,
                                              uint32_t options,
                                              uint32_t touchCount, ...);
IOHIDEventRef IOHIDEventCreateDigitizerFingerEvent(
    CFAllocatorRef allocator, uint64_t timestamp, uint32_t index,
    uint32_t touchMask, uint32_t options, ...);
void IOHIDEventAppendEvent(IOHIDEventRef parent, IOHIDEventRef child);
void IOHIDEventSetIntegerValue(IOHIDEventRef event, uint32_t field, int64_t value);
void IOHIDEventSetFloatValue(IOHIDEventRef event, uint32_t field, float value);
void IOHIDEventSetSenderID(IOHIDEventRef event, uint64_t senderID);
uint64_t IOHIDEventGetSenderID(IOHIDEventRef event);
uint32_t IOHIDEventGetType(IOHIDEventRef event);
IOHIDEventSystemClientRef IOHIDEventSystemClientCreate(CFAllocatorRef allocator);
void IOHIDEventSystemClientDispatchEvent(IOHIDEventSystemClientRef client,
                                         IOHIDEventRef event);
CFTypeRef IOHIDEventSystemClientCopyProperty(IOHIDEventSystemClientRef client,
                                             CFStringRef property);
typedef struct __IOHIDEventQueue *IOHIDEventQueueRef;
void IOHIDEventSystemClientRegisterEventCallback(
    IOHIDEventSystemClientRef client,
    void (*callback)(void *target, void *refcon, IOHIDEventQueueRef queue,
                     IOHIDEventRef event),
    void *target, void *refcon);
void IOHIDEventSystemClientScheduleWithRunLoop(IOHIDEventSystemClientRef client,
                                               CFRunLoopRef runloop,
                                               CFStringRef mode);
}

static IOHIDEventSystemClientRef gMotoTouchHIDClient = NULL;
// 监听专用 client：只用来捕获真实触摸的 senderID，与 dispatch client 分离。
// 参考实现（com.zjx.springboard）的 dispatch client 从不注册回调——给
// dispatch client 注册 event callback / schedule 会把它配成监听者模式，
// 导致 dispatch 失效，这是 1.2.46 有了合法 senderID 却仍不生效的根因。
static IOHIDEventSystemClientRef gMotoTouchListenerClient = NULL;
// backboardd 派发合成触摸必须带一个非 0 的 senderID（对应已注册的 HID
// 服务），否则事件被静默丢弃——这是此前注入计数在涨、地图却毫无反应的
// 根因。真实手指的 senderID 通过监听系统事件流捕获，一次即可复用。
static uint64_t gMotoTouchSenderID = 0;
static BOOL gMotoTouchSenderTried = NO;
static CFMessagePortRef gMotoTouchPort = NULL;
static BOOL gMotoTouchDragging = NO;
static CGFloat gMotoTouchStartX = 0;
static CGFloat gMotoTouchStartY = 0;
static CGPoint gMotoTouchCurrentPoint = CGPointZero;
static NSUInteger gMotoTouchLogCount = 0;

/// App 与 SpringBoard 的共享交接目录。通知 spool 就放在这里且长期工作正常，
/// 证明两边对该目录都有读写权限，手势接力与诊断回报复用同一路径，
/// 不再依赖从 SpringBoard 解析 App 沙盒容器（此前一直解析失败）。
#define kMotoTouchSharedDir "/var/mobile/Documents"
// App 是沙盒的，只有它自己的容器 Documents 可读写（公共目录写不进也读
// 不了：MotoTouchGesture.spool 从未出现在公共目录就是证据）。通知 spool
// 的双写一直靠 LSApplicationProxy 解析容器成功——否则通知早就收不到了。
// 这里复用同一解析，结果缓存一次：30Hz 轮询不能每次都跑 LaunchServices。
static NSString *MotoTouchAppDocuments(void) {
    static NSString *cached = nil;
    static BOOL resolved = NO;
    static NSTimeInterval lastTryAt = 0;
    if (resolved) return cached;
    // ctor 早期 LaunchServices 可能未就绪，解析失败每 5 秒重试一次，
    // 成功后才永久缓存，避免把空结果锁死。
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    if (now - lastTryAt < 5.0) return cached;
    lastTryAt = now;
    Class proxyClass = NSClassFromString(@"LSApplicationProxy");
    if (proxyClass == Nil) return cached;
    LSApplicationProxy *proxy =
        [proxyClass applicationProxyForIdentifier:@"org.example.motogps"];
    NSString *container = proxy.dataContainerURL.path;
    if (container.length > 0) {
        cached = [container stringByAppendingPathComponent:@"Documents"];
        resolved = YES;
        MotoNotifyLog(@"touch app container=%@", cached);
    }
    return cached;
}

static NSString *MotoTouchSpoolPath(void) {
    NSString *docs = MotoTouchAppDocuments();
    if (docs.length > 0) {
        return [docs stringByAppendingPathComponent:@kMotoTouchSpoolName];
    }
    return [NSString stringWithUTF8String:
            kMotoTouchSharedDir "/" kMotoTouchSpoolName];
}

static NSUInteger gMotoTouchInjectCount = 0;
static BOOL gMotoTouchLastDispatchOK = NO;

/// 写一行诊断到 App 容器（App 沙盒内唯一可读）与公共目录，App 投屏页
/// 直接显示，免去取日志。
static void MotoTouchDiag(NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *text = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    NSString *docs = MotoTouchAppDocuments();
    if (docs.length > 0) {
        [text writeToFile:[docs stringByAppendingPathComponent:@"MotoSBTouchDiag.txt"]
               atomically:YES
                 encoding:NSUTF8StringEncoding
                    error:nil];
    }
    // 公共路径保留：非沙盒安装的 App 可直读，也方便 Filza 排障。
    [text writeToFile:[NSString stringWithUTF8String:
                       kMotoTouchSharedDir "/MotoSBTouchDiag.txt"]
           atomically:YES
             encoding:NSUTF8StringEncoding
                error:nil];
}

// 注入参数完全照抄一个确认能在 iOS 真机工作的实现（iosre 实战帖：发帖人
// 的模拟点击已生效，只是和真实手指冲突）。真正的根因不是 type 也不是坐标，
// 而是【必须给事件设一个非 0 的 senderID】，否则 backboardd 静默丢弃——
// 这就是此前注入计数涨到 2803、地图却毫无反应的原因。
static void MotoTouchEventCaptureCallback(void *target, void *refcon,
                                          IOHIDEventQueueRef queue,
                                          IOHIDEventRef event) {
    if (gMotoTouchSenderID != 0) return;
    uint64_t sid = IOHIDEventGetSenderID(event);
    if (sid != 0) {
        gMotoTouchSenderID = sid;
        MotoTouchDiag(@"senderID captured=0x%llx type=%u", sid,
                      IOHIDEventGetType(event));
    }
}

// 兜底：尝试从 client 属性直接取 senderID（不同 iOS 版本 key 名不同，多试几个）。
static void MotoTouchTryPropertySenderID(IOHIDEventSystemClientRef client) {
    if (gMotoTouchSenderID != 0 || client == NULL) return;
    static const char *keys[] = {
        "PrimaryServiceSenderID", "SenderID",
        "kIOHIDEventSystemClientPrimaryServiceSenderID",
        "DefaultTouchSenderID", NULL
    };
    for (int i = 0; keys[i] != NULL; ++i) {
        CFStringRef key = CFStringCreateWithCString(
            kCFAllocatorDefault, keys[i], kCFStringEncodingUTF8);
        CFTypeRef prop = IOHIDEventSystemClientCopyProperty(client, key);
        CFRelease(key);
        if (prop != NULL) {
            if (CFGetTypeID(prop) == CFNumberGetTypeID()) {
                int64_t v = 0;
                if (CFNumberGetValue((CFNumberRef)prop, kCFNumberSInt64Type,
                                     &v) && v != 0) {
                    gMotoTouchSenderID = (uint64_t)v;
                    MotoTouchDiag(@"senderID from property %s = 0x%llx", keys[i],
                                  gMotoTouchSenderID);
                    CFRelease(prop);
                    break;
                }
            }
            CFRelease(prop);
        }
    }
}

static void MotoTouchInject(BOOL down, CGPoint point) {
    // dispatch client 保持纯净：只创建、不注册回调、不 schedule——与
    // 参考实现完全一致。senderID 由独立的监听 client 捕获后共享。
    if (gMotoTouchHIDClient == NULL) {
        gMotoTouchHIDClient = IOHIDEventSystemClientCreate(kCFAllocatorDefault);
    }
    if (gMotoTouchHIDClient == NULL) {
        MotoTouchDiag(@"inject: client=nil");
        return;
    }
    if (!gMotoTouchSenderTried) {
        gMotoTouchSenderTried = YES;
        MotoTouchTryPropertySenderID(gMotoTouchHIDClient);
    }
    CGRect bounds = [UIScreen mainScreen].bounds;
    if (bounds.size.width <= 0 || bounds.size.height <= 0) return;
    CGFloat nx = MIN(1.0, MAX(0.0, point.x / bounds.size.width));
    CGFloat ny = MIN(1.0, MAX(0.0, point.y / bounds.size.height));
    const uint64_t now = mach_absolute_time();

    // 子：手指事件。identity=3, eventMask=3(Range|Touch)。
    IOHIDEventRef child = IOHIDEventCreateDigitizerFingerEvent(
        kCFAllocatorDefault, now, 0, 3, 3,
        (double)nx, (double)ny, 0.0, 0.0, 0.0, 1, down ? 1 : 0, 0);
    if (child == NULL) {
        MotoTouchDiag(@"inject: finger=nil");
        return;
    }
    IOHIDEventSetFloatValue(child, 0xb0014, 0.04f); // MajorRadius
    IOHIDEventSetFloatValue(child, 0xb0015, 0.04f); // MinorRadius

    // 父：Hand 集合容器，带那组必需的私有字段；senderID 设在这里。
    IOHIDEventRef parent = IOHIDEventCreateDigitizerEvent(
        kCFAllocatorDefault, now, 3, 99, 1, 4, 0,
        0.0, 0.0, 0.0, 0.0, 0.0, 0, 0, 0);
    if (parent == NULL) {
        CFRelease(child);
        MotoTouchDiag(@"inject: hand=nil");
        return;
    }
    IOHIDEventSetIntegerValue(parent, 0xb0019, 1);   // IsDisplayIntegrated
    IOHIDEventSetIntegerValue(parent, 0x4, 1);
    IOHIDEventSetIntegerValue(parent, 0xb0007, 0x23);
    IOHIDEventSetIntegerValue(parent, 0xb0008, 0x1);
    IOHIDEventSetIntegerValue(parent, 0xb0009, 0x1);
    IOHIDEventAppendEvent(parent, child);
    if (gMotoTouchSenderID != 0) {
        IOHIDEventSetSenderID(parent, gMotoTouchSenderID);
    }
    IOHIDEventSystemClientDispatchEvent(gMotoTouchHIDClient, parent);
    CFRelease(parent);
    CFRelease(child);

    gMotoTouchLastDispatchOK = YES;
    gMotoTouchInjectCount += 1;
    MotoTouchDiag(@"inject #%lu %@ (%.0f,%.0f)->(%.4f,%.4f) sid=0x%llx",
                  (unsigned long)gMotoTouchInjectCount, down ? @"down" : @"up",
                  point.x, point.y, nx, ny, gMotoTouchSenderID);
}

static void MotoTouchTap(CGPoint point) {
    MotoTouchInject(YES, point);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(60 * NSEC_PER_MSEC)),
                   dispatch_get_main_queue(), ^{
                     MotoTouchInject(NO, point);
                   });
}

static BOOL MotoTouchMirrorEnabled(void) {
    if ([[[NSBundle mainBundle] bundleIdentifier] isEqualToString:@"com.autonavi.amap"]) {
        return gMotoNavTCPReceivedControl && gMotoNavLiveWanted;
    }
    // SpringBoard 侧不再读偏好判断：投屏开关由 App 在发送前把关，这里多读一次
    // cfprefsd 一旦拿到旧值就会把整批手势静默丢掉。
    return YES;
}

static void MotoTouchHandle(const uint8_t *bytes) {
    if (bytes == NULL || !MotoTouchMirrorEnabled()) {
        gMotoTouchDragging = NO;
        return;
    }
    uint8_t kind = bytes[0], phase = bytes[1];
    uint16_t x = (uint16_t)(bytes[2] | ((uint16_t)bytes[3] << 8));
    uint16_t y = (uint16_t)(bytes[4] | ((uint16_t)bytes[5] << 8));
    CGRect bounds = [UIScreen mainScreen].bounds;
    CGPoint center = CGPointMake(CGRectGetMidX(bounds), CGRectGetMidY(bounds));
    if (++gMotoTouchLogCount % 30 == 1 || phase == 0) {
        MotoNotifyLog(@"touch kind=%u phase=%u x=%u y=%u n=%lu", kind, phase, x,
                      y, (unsigned long)gMotoTouchLogCount);
    }
    if (kind == 0) {
        if (phase == 0) {
            gMotoTouchDragging = YES;
            gMotoTouchStartX = x;
            gMotoTouchStartY = y;
            gMotoTouchCurrentPoint = center;
            MotoTouchInject(YES, center);
        } else if (phase == 1 && gMotoTouchDragging) {
            CGFloat scale = MIN(bounds.size.width, bounds.size.height) / 466.0;
            gMotoTouchCurrentPoint = CGPointMake(
                center.x + (x - gMotoTouchStartX) * scale,
                center.y + (y - gMotoTouchStartY) * scale);
            MotoTouchInject(YES, gMotoTouchCurrentPoint);
        } else if (phase == 2 && gMotoTouchDragging) {
            MotoTouchInject(NO, gMotoTouchCurrentPoint);
            gMotoTouchDragging = NO;
        }
        return;
    }
    if (kind == 1 && phase == 2) {
        MotoTouchTap(center);
    } else if (kind == 2) {
        MotoTouchTap(center);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                     (int64_t)(90 * NSEC_PER_MSEC)),
                       dispatch_get_main_queue(), ^{
                         MotoTouchTap(center);
                       });
    }
}

static CFDataRef MotoTouchPortCallback(CFMessagePortRef port, SInt32 messageID,
                                       CFDataRef data, void *info) {
    if (data != NULL && CFDataGetLength(data) == 8) {
        MotoTouchHandle((const uint8_t *)CFDataGetBytePtr(data));
    }
    return NULL;
}

static void MotoTouchDrainSpoolFile(NSString *path) {
    if (path.length == 0) return;
    NSString *readingPath = [path stringByAppendingString:@".reading"];
    NSFileManager *manager = [NSFileManager defaultManager];
    if (![manager fileExistsAtPath:path]) return;
    [manager removeItemAtPath:readingPath error:nil];
    NSError *error = nil;
    if (![manager moveItemAtPath:path toPath:readingPath error:&error]) return;
    NSData *raw = [NSData dataWithContentsOfFile:readingPath];
    [manager removeItemAtPath:readingPath error:nil];
    const uint8_t *bytes = (const uint8_t *)raw.bytes;
    NSUInteger offset = 0;
    while (offset + 12 <= raw.length) {
        uint32_t length = (uint32_t)bytes[offset] |
                          ((uint32_t)bytes[offset + 1] << 8) |
                          ((uint32_t)bytes[offset + 2] << 16) |
                          ((uint32_t)bytes[offset + 3] << 24);
        if (length != 8 || offset + 12 > raw.length) break;
        MotoTouchHandle(bytes + offset + 4);
        offset += 12;
    }
}

static void MotoTouchDrainSpool(void) {
    // 主通道：App 容器 Documents（App 沙盒唯一可写处，一直双写在这）。
    MotoTouchDrainSpoolFile(MotoTouchSpoolPath());
    // 兜底：公共目录（App 非沙盒安装时才写得进，文件不存在即跳过）。
    MotoTouchDrainSpoolFile([NSString stringWithUTF8String:
                             kMotoTouchSharedDir "/" kMotoTouchSpoolName]);
}

static void MotoTouchStart(void) {
    // 独立监听 client：只用于捕获真实触摸的 senderID，不参与 dispatch，
    // 避免污染纯 dispatch client。用户摸一下屏幕就能捕获到。
    if (gMotoTouchListenerClient == NULL) {
        gMotoTouchListenerClient =
            IOHIDEventSystemClientCreate(kCFAllocatorDefault);
        if (gMotoTouchListenerClient != NULL) {
            IOHIDEventSystemClientRegisterEventCallback(
                gMotoTouchListenerClient, MotoTouchEventCaptureCallback, NULL,
                NULL);
            IOHIDEventSystemClientScheduleWithRunLoop(
                gMotoTouchListenerClient, CFRunLoopGetMain(),
                kCFRunLoopCommonModes);
        }
    }
    if (gMotoTouchPort == NULL) {
        gMotoTouchPort = CFMessagePortCreateLocal(
            kCFAllocatorDefault, kMotoTouchPort, MotoTouchPortCallback, NULL,
            NULL);
    }
    if (gMotoTouchPort != NULL) {
        CFRunLoopSourceRef source = CFMessagePortCreateRunLoopSource(
            kCFAllocatorDefault, gMotoTouchPort, 0);
        if (source != NULL) {
            CFRunLoopAddSource(CFRunLoopGetMain(), source, kCFRunLoopCommonModes);
            CFRelease(source);
        }
    }
    // 30Hz 轮询足够跟手，同时减少文件系统与 fd 压力（此前 100Hz 是
    // SpringBoard 文件描述符表出问题的重要诱因）。
    [NSTimer scheduledTimerWithTimeInterval:0.033 repeats:YES
                                     block:^(NSTimer *timer) {
                                       MotoTouchDrainSpool();
                                     }];
    MotoTouchDiag(@"receiver started port=%d", gMotoTouchPort != NULL);
    MotoNotifyLog(@"touch gesture receiver started port=%d spool=%@",
                  gMotoTouchPort != NULL, MotoTouchSpoolPath());
}

%ctor {
    // 同一份 dylib 会注入多个进程（plist 里两个 Bundle），必须按进程分流：
    // 通知/横幅/来电只在 SpringBoard 装，导航抓取只在高德装。否则高德进程
    // 也会发一遍来电事件，圆屏会重复弹两次。
    NSString *bundle = [[NSBundle mainBundle] bundleIdentifier];
    if ([bundle isEqualToString:@"com.apple.springboard"]) {
        MotoNotifyLog(@"tweak loaded pid=%d bundle=%@", (int)getpid(), bundle);
        // A/B 排查：临时关闭触摸初始化与诊断回报，先确认插件本体能否加载。
        MotoTouchDiag(@"sb ctor loaded pid=%d", (int)getpid());
        // 等 SpringBoard 进入主队列后再取类并安装，避免构造阶段私有类尚未加载。
        dispatch_async(dispatch_get_main_queue(), ^{
          %init(MotoNotificationHooks);
          MotoTouchStart();
          MotoNotifyLog(@"notification hooks initialized BBObserver=%@ SBanner=%@",
                        NSClassFromString(@"BBObserver"),
                        NSClassFromString(@"SBNotificationBannerDestination"));
          MotoNotifyLogMethods(NSClassFromString(@"BBObserver"), @"bulletin");
          MotoNotifyLogMethods(NSClassFromString(@"SBNotificationBannerDestination"),
                               @"notification");
          MotoMediaStart();
        });
        [MotoNotifyCallObserver shared];
        return;
    }
    if ([bundle isEqualToString:@"com.autonavi.amap"]) {
        // 这里刻意不调用 MotoNotifyLog（沙盒里写不了 /var/mobile/Documents），
        // 也不初始化 BB/SB 私有类钩子与来电观察。
        NSLog(@"[MotoNav] tweak loaded pid=%d bundle=%@", (int)getpid(), bundle);
        MotoNavDiag([NSString stringWithFormat:@"ctor loaded pid=%d bundle=%@",
                     (int)getpid(), bundle]);
        dispatch_async(dispatch_get_main_queue(), ^{
          %init(MotoNavBackgroundHooks);
          MotoNavStart();
        });
        return;
    }
    if ([MotoMusicCaptureBundleIDs() containsObject:bundle]) {
        // 音乐 App 进程：只采集本进程 NowPlayingInfo 写进自己沙盒，
        // 不装通知/来电/导航钩子，也写不了共享目录（沙盒）。
        NSLog(@"[MotoMedia] capture loaded pid=%d bundle=%@", (int)getpid(), bundle);
        dispatch_async(dispatch_get_main_queue(), ^{
          MotoMusicAppStart();
        });
        return;
    }
    NSLog(@"[MotoNotify] skip pid=%d bundle=%@", (int)getpid(), bundle);
    if (![bundle isEqualToString:@"com.apple.springboard"]) {
        MotoNavDiag([NSString stringWithFormat:@"ctor skip pid=%d bundle=%@",
                     (int)getpid(), bundle]);
    }
}
