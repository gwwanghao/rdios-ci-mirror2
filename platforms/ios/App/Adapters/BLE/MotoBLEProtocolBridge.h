#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@class MotoNavCoreSnapshot;
/// 折线点的既有类型（Adapters/Navigation/MotoNavCoreBridge.h:5-8，绝对经纬度）。
/// GhostRoute 的 points 沿用它，与 encodeRouteGeometryFromSnapshot: 读的同一种点。
@class MotoNavPointValue;

@interface MotoBLENavigationSnapshotInput : NSObject
@property(nonatomic, copy) NSString *stateName;
@property(nonatomic, copy) NSString *networkName;
@property(nonatomic, copy) NSString *displayPageName;
@property(nonatomic, copy) NSString *maneuverName;
@property(nonatomic, copy) NSString *trafficName;
@property(nonatomic) BOOL hasDestination;
@property(nonatomic) BOOL hasFix;
@property(nonatomic) BOOL gnssStale;
@property(nonatomic) BOOL offRoute;
@property(nonatomic) BOOL routeRequestInFlight;
@property(nonatomic) BOOL trafficRequestInFlight;
@property(nonatomic) BOOL hasRouteView;
@property(nonatomic) uint32_t routeToken;
@property(nonatomic) uint32_t routeGeneration;
@property(nonatomic) uint32_t maneuverID;
@property(nonatomic) uint32_t distanceToManeuverM;
@property(nonatomic) uint32_t remainingDistanceM;
@property(nonatomic) uint32_t remainingDurationS;
@property(nonatomic) uint32_t routeProgressM;
@property(nonatomic) uint32_t totalDistanceM;
@property(nonatomic) uint16_t speedDeciKPH;
@property(nonatomic) uint16_t speedLimitKPH;
@property(nonatomic) uint16_t headingCentiDegrees;
@property(nonatomic) uint16_t accuracyDecimeters;
@property(nonatomic) uint16_t crossTrackDecimeters;
@property(nonatomic) uint8_t roundaboutExit;
@property(nonatomic, copy) NSString *roadName;
@property(nonatomic, copy) NSString *instructionText;
@end

/// Average-speed (区间测速) zone state, sent as the separate ZoneState (0x1A)
/// message so the fixed v1 NavigationSnapshot golden payload stays untouched.
@interface MotoBLEZoneStateInput : NSObject
@property(nonatomic) BOOL active;
@property(nonatomic) uint8_t avgKPH;
@property(nonatomic) uint8_t limitKPH;
/// 0...100, share of the zone already travelled.
@property(nonatomic) uint8_t progress;
@end

/// Phone-side projection of the active Apple Music player.  The Objective-C++
/// bridge owns the binary layout so Swift never duplicates the shared v1 wire
/// protocol.
@interface MotoBLEMediaStateInput : NSObject
@property(nonatomic) BOOL connected;
@property(nonatomic) BOOL playing;
@property(nonatomic) BOOL likeAvailable;
@property(nonatomic) BOOL liked;
@property(nonatomic) uint32_t trackToken;
@property(nonatomic) uint16_t positionSeconds;
@property(nonatomic) uint16_t durationSeconds;
@property(nonatomic, copy) NSString *sourceName;
@property(nonatomic, copy) NSString *trackTitle;
@property(nonatomic, copy) NSString *artistName;
@end

/// 主题设置调色盘：theme 0 墨黑 / 20 MotoNav。颜色 0xRRGGBB，0 表示跟随主题。
@interface MotoBLEThemeStyleInput : NSObject
@property(nonatomic) uint8_t theme;
@property(nonatomic) BOOL resetToDefault;
@property(nonatomic) BOOL speedBorderEnabled;
@property(nonatomic) uint8_t positionBorderPx;
@property(nonatomic) uint8_t speedBorderPx;
@property(nonatomic) uint32_t progressArc;
@property(nonatomic) uint32_t roadName;
@property(nonatomic) uint32_t route;
@property(nonatomic) uint32_t roadNet;
@property(nonatomic) uint32_t maneuver;
@property(nonatomic) uint32_t remainDistance;
@property(nonatomic) uint32_t positionMarker;
@property(nonatomic) uint32_t positionBorder;
@property(nonatomic) uint32_t speed;
@property(nonatomic) uint32_t speedBorder;
/// v2 扩展：0 = 跟随默认。粗细按像素，缩放按百分比 50..200。
@property(nonatomic) uint8_t progressArcPx;
@property(nonatomic) uint8_t progressBorderPx;
@property(nonatomic) uint32_t progressBorder;
@property(nonatomic) uint8_t maneuverSize;
@property(nonatomic) uint8_t remainSize;
/// v3 扩展：车速页时间显示。0 = 跟随默认。
@property(nonatomic) uint8_t timeFormat;  // 0 = 24 小时制；1 = 12 小时制
@property(nonatomic) uint8_t timeSize;    // 字号缩放百分比 50..200
@property(nonatomic) uint32_t timeColor;  // 0xRRGGBB
/// v4 扩展：进度弧位置 + MotoNav 元素设置。
@property(nonatomic) uint8_t progressArcPos;  // 0 默认 / 1 上 / 2 下 / 3 左 / 4 右
@property(nonatomic) uint8_t speedSize;       // 车速字号缩放 50..200
@property(nonatomic) uint8_t roadNameSize;    // 路名字号缩放 50..200
@property(nonatomic) uint8_t hideMask;        // MotoNav 元素隐藏位
/// v5 扩展：进度弧端点圆点、弧距边距离、MotoNav 地图配色。
@property(nonatomic) uint8_t arcDotPx;        // 圆点直径 1..24，0 = 固件默认
@property(nonatomic) uint8_t arcMarginPx;     // 弧距边缘 0..40，0 = 固件默认
@property(nonatomic) uint32_t arcDotColor;    // 0xRRGGBB
@property(nonatomic) uint32_t mapBlock;       // MotoNav 地图底色
@property(nonatomic) uint32_t mapPark;        // MotoNav 绿地
@property(nonatomic) uint32_t mapWater;       // MotoNav 水面
@property(nonatomic) uint32_t routeShadow;    // 路径描边色
/// v6 扩展：MotoNav 剩余米数字体描边。
@property(nonatomic) uint8_t remainBorderPx;     // 0 = 固件默认 2px
@property(nonatomic) uint32_t remainBorder;      // 0 = 固件默认黑
/// v7 扩展：路网范围 / 建筑物显隐 / 支路网显示范围。
@property(nonatomic) uint8_t networkMode;        // 0/1 完整路网，2 仅主路网
@property(nonatomic) uint8_t buildingsMode;      // 0/1 显示，2 隐藏
@property(nonatomic) uint8_t branchRoadPct;      // 0..100
@property(nonatomic) BOOL branchRoadExplicit;    // 是否显式设置支路网范围
/// v8 扩展：极简地图（只画路线 + 沿途路口交叉带）。
@property(nonatomic) uint8_t mapMinimal;         // 0 正常地图 / 1 极简地图
/// v9 扩展：导航页元素位置微调。数组下标与 hideMask 的位一致，单位像素，
/// 桥接层钳到 ±80；nil 或长度不足一律按 0（固件默认位置）处理。
@property(nonatomic, copy, nullable) NSArray<NSNumber *> *elemDx;
@property(nonatomic, copy, nullable) NSArray<NSNumber *> *elemDy;
@end

@interface MotoBLEMediaLyricsInput : NSObject
@property(nonatomic) uint32_t trackToken;
@property(nonatomic, copy) NSString *previousLine;
@property(nonatomic, copy) NSString *currentLine;
@property(nonatomic, copy) NSString *nextLine;
@end

/// 越狱端插件通过 CFMessagePort 转发到 App，再由 App 经 BLE 送到圆屏。
typedef NS_ENUM(uint8_t, MotoBLENotificationKind) {
  MotoBLENotificationKindMessage = 0,
  MotoBLENotificationKindCallRinging = 1,
  MotoBLENotificationKindCallAnswered = 2,
  MotoBLENotificationKindCallEnded = 3,
  MotoBLENotificationKindClear = 4,
};

@interface MotoBLEPhoneNotificationInput : NSObject
@property(nonatomic) MotoBLENotificationKind kind;
/// 插件侧自增的事件标识，重复包会被固件按内容去重。
@property(nonatomic) uint32_t token;
/// 事件发生时间（Unix 秒），0 表示未知。
@property(nonatomic) uint32_t eventUnixS;
@property(nonatomic, copy) NSString *app;
@property(nonatomic, copy) NSString *title;
@property(nonatomic, copy) NSString *body;
@end

/// 照片/视频轮播资产的一个分块。像素由手机端预渲染成 200x200 RGB565 帧，
/// 视频按固定帧率抽帧后顺序拼接。
typedef NS_ENUM(uint8_t, MotoBLECarouselKind) {
  MotoBLECarouselKindPhoto = 0,
  MotoBLECarouselKindVideo = 1,
};

typedef NS_ENUM(uint8_t, MotoBLECarouselTransition) {
  MotoBLECarouselTransitionNone = 0,
  MotoBLECarouselTransitionFade = 1,
  MotoBLECarouselTransitionSlide = 2,
  MotoBLECarouselTransitionZoom = 3,
};

@interface MotoBLECarouselAssetInput : NSObject
/// 整套轮播配置的版本号，内容变化时自增。
@property(nonatomic) uint32_t token;
/// 0...4，最多五个槽位。
@property(nonatomic) uint8_t slot;
@property(nonatomic) MotoBLECarouselKind kind;
/// 轮播切换动画，全局设置，随每个分块重复携带。
@property(nonatomic) MotoBLECarouselTransition transition;
/// 照片固定为 1；视频为抽出的总帧数。
@property(nonatomic) uint16_t frameCount;
/// 视频帧间隔毫秒；照片填 0。
@property(nonatomic) uint16_t frameMs;
@property(nonatomic) uint32_t offset;
@property(nonatomic) uint32_t totalBytes;
@property(nonatomic, copy) NSData *data;
@end

/// 通用自定义资产（0x28）：入口图标组(5 槽) 与 表情页视频(3 槽) 共用。
/// 图标是 200x200 小端 RGB565 单帧；表情视频是 128x128 帧顺序拼接（圆屏整层
/// 放大铺满 466 的圆），静态图 1 帧，视频最多 50 帧。旧 App 存下的 160/200 两档
/// 固件也认，下发时按总字节/帧数反推边长。
typedef NS_ENUM(uint8_t, MotoBLECustomAssetCategory) {
  MotoBLECustomAssetCategoryIconGroup = 0,  // 设置/音乐/导航/等待/天气
  MotoBLECustomAssetCategoryFaceVideo = 1,  // 表情页 3 段视频
};

@interface MotoBLECustomAssetInput : NSObject
/// 每次「应用一组/一段」自增；固件据此丢弃旧分块。
@property(nonatomic) uint32_t token;
@property(nonatomic) MotoBLECustomAssetCategory category;
/// 图标组编号 0..2（手机端最多预上传 3 组）；视频填 0。
@property(nonatomic) uint8_t group;
/// 图标 0..4 / 视频 0..2。
@property(nonatomic) uint8_t slot;
/// 图标：本组是否为当前选中组（1=应用）；视频恒 1。
@property(nonatomic) uint8_t selected;
/// 静态图=1，视频=抽帧数。
@property(nonatomic) uint16_t frameCount;
/// 视频帧间隔毫秒；静态图=0。
@property(nonatomic) uint16_t frameMs;
@property(nonatomic) uint32_t offset;
@property(nonatomic) uint32_t totalBytes;
@property(nonatomic, copy) NSData *data;
@end

typedef NS_ENUM(uint8_t, MotoBLECameraBrand) {
  MotoBLECameraBrandUnknown = 0,
  MotoBLECameraBrandDji = 1,
  MotoBLECameraBrandInsta360 = 2,
};

typedef NS_ENUM(uint8_t, MotoBLECameraRecordingState) {
  MotoBLECameraRecordingStateDisconnected = 0,
  MotoBLECameraRecordingStateConnecting = 1,
  MotoBLECameraRecordingStateUnavailable = 2,
  MotoBLECameraRecordingStateIdle = 3,
  MotoBLECameraRecordingStateRecording = 4,
  MotoBLECameraRecordingStateStarting = 5,
  MotoBLECameraRecordingStateStopping = 6,
  MotoBLECameraRecordingStateIdleCommandFailed = 7,
  MotoBLECameraRecordingStateRecordingCommandFailed = 8,
  MotoBLECameraRecordingStateStatusUnknown = 9,
  MotoBLECameraRecordingStateIdleFromCommand = 10,
  MotoBLECameraRecordingStateRecordingFromCommand = 11,
  MotoBLECameraRecordingStatePreRecording = 12,
};

@interface MotoBLEActionCameraStateInput : NSObject
@property(nonatomic) MotoBLECameraBrand brand;
@property(nonatomic) MotoBLECameraRecordingState state;
/// Use 255 until the camera reports its battery percentage.
@property(nonatomic) uint8_t batteryPercent;
/// Use UINT32_MAX when the recording start time is unknown.
@property(nonatomic) uint32_t elapsedSeconds;
@property(nonatomic) uint32_t cameraToken;
@property(nonatomic, copy) NSString *cameraName;
@end

@interface MotoBLEMapPointInput : NSObject
@property(nonatomic) int32_t latitudeE6;
@property(nonatomic) int32_t longitudeE6;
@end

@interface MotoBLEMapRoadInput : NSObject
@property(nonatomic, copy) NSString *className;
@property(nonatomic, copy) NSString *name;
@property(nonatomic, copy) NSArray<MotoBLEMapPointInput *> *points;
@end

@interface MotoBLEMapBuildingInput : NSObject
@property(nonatomic, copy) NSString *className;
@property(nonatomic, copy) NSArray<MotoBLEMapPointInput *> *points;
@end

@interface MotoBLEMapFeatureInput : NSObject
@property(nonatomic, copy) NSString *className;
@property(nonatomic, copy) NSArray<MotoBLEMapPointInput *> *points;
@end

@interface MotoBLEMapSceneInput : NSObject
@property(nonatomic) uint32_t sceneRevision;
@property(nonatomic) int32_t originLatitudeE6;
@property(nonatomic) int32_t originLongitudeE6;
@property(nonatomic) uint16_t radiusM;
@property(nonatomic, copy) NSArray<MotoBLEMapRoadInput *> *roads;
@property(nonatomic, copy) NSArray<MotoBLEMapBuildingInput *> *buildings;
@property(nonatomic, copy) NSArray<MotoBLEMapFeatureInput *> *features;
@end

typedef NS_ENUM(uint8_t, MotoBLELaneTurn) {
  MotoBLELaneTurnUnknown = 0,
  MotoBLELaneTurnLeft = 1,
  MotoBLELaneTurnSlightLeft = 2,
  MotoBLELaneTurnStraight = 3,
  MotoBLELaneTurnSlightRight = 4,
  MotoBLELaneTurnRight = 5,
  MotoBLELaneTurnUTurn = 6,
};

typedef NS_ENUM(uint8_t, MotoBLESignalState) {
  MotoBLESignalStateUnknown = 0,
  MotoBLESignalStateRed = 1,
  MotoBLESignalStateYellow = 2,
  MotoBLESignalStateGreen = 3,
};

/// Upcoming-junction overlay sent as the separate AheadGuidance (0x18)
/// message. The countdown is optional; zero keeps the lamp colour only.
@interface MotoBLEAheadGuidanceInput : NSObject
@property(nonatomic) uint32_t routeToken;
@property(nonatomic) uint32_t routeGeneration;
/// Left-to-right lane turns as MotoBLELaneTurn values, at most five.
@property(nonatomic, copy) NSArray<NSNumber *> *laneTurns;
@property(nonatomic) uint8_t recommendedLaneMask;
@property(nonatomic) MotoBLESignalState signalState;
@property(nonatomic) uint8_t signalCountdownSeconds;
@property(nonatomic) uint16_t signalDistanceMeters;
@end

// ---- T3 扩展（shared/protocol/ble-navigation-v1.md §6.12..§6.16）----
// 结构体成员名一律照抄 shared/ble_protocol/include/moto/ble_protocol/ble_protocol.hpp，
// 二进制布局只在 shared 的 C++ 编码器里存在一份，这里不重复任何线上格式。

/// 0x29 CapabilityExt。ble_protocol.hpp:415-422
///   struct CapabilityExt {
///     EndpointRole role = EndpointRole::Phone;
///     std::uint32_t extensions = 0;
///   };
/// role 由桥接层固定成 Phone：固件只有在收到手机的 CapabilityExt 之后才回送
/// 自己的扩展位（ble-navigation-v1.md:525-529），设备绝不主动广播。
@interface MotoBLECapabilityExtInput : NSObject
/// MotoBLEProtocolCodec 的 *Extension 常量按位或。shared 侧不做掩码校验
/// （未知位由对端按 0 忽略），所以这里原样下发。
@property(nonatomic) NSUInteger extensions;
@end

/// 0x2A RouteCameras 的单条测速点/电子眼。ble_protocol.hpp:711-725
///   struct RouteCamera {
///     CameraKind kind = CameraKind::Other;
///     std::uint8_t limit_kph = 0;
///     std::uint32_t route_offset_m = 0;
///     GeoPointE6 position;
///   };
/// 字节表：kind u8 / limit_kph u8 / route_offset_m u24 /
/// position_lat_e6 i32 / position_lon_e6 i32（ble-navigation-v1.md:546-556）。
@interface MotoBLECameraItem : NSObject
/// CameraKind（ble_protocol.hpp:702-709）：0 Fixed / 1 Mobile / 2 RedLight /
/// 3 Section / 4 Distance / 5 Other。>5 在桥接层就拒绝（shared 报 InvalidEnum）。
@property(nonatomic) uint8_t kind;
/// 限速 km/h，0 = 未知（原版 camLimit=0 不画超速红圈）。线上只有 u8，
/// 因此 >255 视为非法而不是静默截断。
@property(nonatomic) uint16_t limitKPH;
/// 沿整条路线距起点的绝对米，与 NavigationSnapshot.route_progress_m 同基准。
/// 必须有限且 <= 0xFFFFFF（u24 上限，见 ble_protocol.cpp:977）。
@property(nonatomic) double routeOffsetM;
/// 绝对 GCJ-02，供小地图画图标。
@property(nonatomic) double latitudeDeg;
@property(nonatomic) double longitudeDeg;
@end

/// 0x2A RouteCameras。ble_protocol.hpp:727-739
///   struct RouteCameras {
///     CoordinateSystem coordinate_system = CoordinateSystem::Gcj02;
///     std::uint32_t route_token = 0;
///     std::uint32_t route_generation = 0;
///     std::vector<RouteCamera> cameras;
///   };
@interface MotoBLERouteCamerasInput : NSObject
/// 必须与 NavigationSnapshot 完全同源（ESP32BLECentral 里
/// codec.routeToken(forRouteID:) 的返回值），且非 0；routeGeneration 同理非 0。
/// 不匹配当前快照时固件整条丢弃，见 ble-navigation-v1.md:560。
@property(nonatomic) uint32_t routeToken;
@property(nonatomic) uint32_t routeGeneration;
/// 完整替换语义：空数组 = 清空列表。上限 moto::ble::kMaxRouteCameras = 16。
@property(nonatomic, copy) NSArray<MotoBLECameraItem *> *cameras;
@end

/// 0x2B RouteLights 的单个红绿灯。ble_protocol.hpp:744-752
///   struct RouteLight {
///     std::uint32_t route_offset_m = 0;
///     GeoPointE6 position;  // 绝对 GCJ-02
///   };
@interface MotoBLERouteLightItem : NSObject
/// 与 MotoBLECameraItem.routeOffsetM 同基准；小于当前 route_progress_m 的
/// 灯由固件视为已通过。必须有限且 <= 0xFFFFFF。
@property(nonatomic) double routeOffsetM;
@property(nonatomic) double latitudeDeg;
@property(nonatomic) double longitudeDeg;
@end

/// 0x2B RouteLights。ble_protocol.hpp:754-769
///   struct RouteLights {
///     CoordinateSystem coordinate_system = CoordinateSystem::Gcj02;
///     std::uint32_t route_token = 0;
///     std::uint32_t route_generation = 0;
///     std::uint16_t lights_ahead = 0;
///     std::vector<RouteLight> lights;
///   };
@interface MotoBLERouteLightsInput : NSObject
/// 同 MotoBLERouteCamerasInput：与快照同源且非 0。
@property(nonatomic) uint32_t routeToken;
@property(nonatomic) uint32_t routeGeneration;
/// 前方（未通过）红绿灯总数，行程行「灯数」直接用它；可以大于 lights 条数
/// （列表只发前方一段时总数仍准确）。0 = 无或未知。
@property(nonatomic) uint16_t lightsAhead;
/// lights 上限 moto::ble::kMaxRouteLights = 32；空数组 = 清空。
@property(nonatomic, copy) NSArray<MotoBLERouteLightItem *> *lights;
@end

/// 0x2C GhostRoute 的一个分块。ble_protocol.hpp:774-795
///   struct GhostRoute {
///     CoordinateSystem coordinate_system = CoordinateSystem::Gcj02;
///     std::uint32_t ghost_token = 0;
///     std::uint8_t flags = 0;
///     std::uint16_t chunk_index = 0;
///     std::uint16_t chunk_count = 1;
///     std::uint16_t first_point_index = 0;
///     std::uint16_t total_point_count = 0;
///     GeoPointE6 view_origin;
///     std::vector<GeoPointE6> points;
///   };
/// 编码沿用 RouteGeometry：首点绝对 i32，后续点相对前一点 svarint
/// （ble_protocol.cpp:1180-1213）。分块规则见 ble-navigation-v1.md:606-621。
@interface MotoBLEGhostRouteInput : NSObject
/// 本消息自己的原子替换令牌（与 route_token 无关）。非 clear 包必须非 0；
/// clear 包必须为 0。
@property(nonatomic) uint32_t ghostToken;
/// YES = moto::ble::kGhostRouteClear（flags bit0，原版 `#o`）：固件清掉已提交
/// 的 ghost。此时 chunkIndex/chunkCount/firstPointIndex/totalPointCount 必须
/// 为 0/1/0/0 且 points 为空（ble_protocol.cpp:1010-1017）。
@property(nonatomic) BOOL clear;
@property(nonatomic) uint16_t chunkIndex;
@property(nonatomic) uint16_t chunkCount;
@property(nonatomic) uint16_t firstPointIndex;
/// 整条 ghost 的点数：2..6000（kMaxGhostPointsTotal）。
@property(nonatomic) uint16_t totalPointCount;
/// 视口原点（绝对 GCJ-02，度）；固件按 latitude_e6/longitude_e6 逐块比对一致性。
@property(nonatomic) double viewOriginLongitudeDeg;
@property(nonatomic) double viewOriginLatitudeDeg;
/// 本块的点，上限 moto::ble::kMaxGhostPointsPerChunk = 128。类型与
/// encodeRouteGeometryFromSnapshot: 读的 MotoNavPointValue 保持一致。
@property(nonatomic, copy) NSArray<MotoNavPointValue *> *points;
@end

/// 0x2D NavExtras。ble_protocol.hpp:817-836
///   struct NavExtras {
///     std::uint32_t route_token = 0;
///     std::uint32_t route_generation = 0;
///     std::uint16_t flags = 0;
///     std::uint32_t arrival_unix_s = 0;
///     std::uint8_t faster_min = 0;
///   };
@interface MotoBLENavExtrasInput : NSObject
/// 与 routeGeneration 必须同为 0 或同为非 0；token = 0 表示无路线，
/// 此时 arrivalUnixS / fasterMin 必须为 0（ble_protocol.cpp:1048-1067）。
@property(nonatomic) uint32_t routeToken;
@property(nonatomic) uint32_t routeGeneration;
/// NavExtrasFlag（ble_protocol.hpp:802-811）：bit0 curveOn / bit1 progOn /
/// bit2 tripOn / bit3 cleanOn，其余位拒绝。
@property(nonatomic) uint16_t flags;
/// ETA 到达时刻（unix 秒）：0 = 未知，否则必须 >= 1600000000
/// （moto::ble::kMinArrivalUnixS）。手机时钟没同步时发 0，固件退回
/// remaining_duration_s 现算。
@property(nonatomic) uint32_t arrivalUnixS;
/// FASTER ROUTE -Nmin：0 = 无提示，上限 moto::ble::kMaxFasterMin = 240。
@property(nonatomic) uint8_t fasterMin;
@end

/// 0x2E RasterTileChunk：OSM 离线包本地渲染的 512x512 北向底图马赛克中
/// 一块 128x128 JPEG 的分片（flags 含 kRasterFlagReset 时 data 为空）。
@interface MotoBLERasterTileChunkInput : NSObject
@property(nonatomic) uint32_t revision;
@property(nonatomic) uint16_t tileX;
@property(nonatomic) uint16_t tileY;
@property(nonatomic) uint16_t mosaicWidth;
@property(nonatomic) uint16_t mosaicHeight;
@property(nonatomic) uint32_t offset;
@property(nonatomic) uint32_t totalBytes;
@property(nonatomic) int32_t originLatE6;
@property(nonatomic) int32_t originLonE6;
@property(nonatomic) uint16_t pixelsPerMeterX100;
@property(nonatomic) uint8_t format;
@property(nonatomic) uint8_t flags;
@property(nonatomic, copy) NSData *data;
@end

@interface MotoBLEDeviceCommand : NSObject
@property(nonatomic, readonly) uint16_t sequence;
@property(nonatomic, readonly) BOOL ackRequested;
@property(nonatomic, readonly) uint8_t kind;
@property(nonatomic, readonly) uint16_t commandID;
@property(nonatomic, readonly) uint8_t page;
@property(nonatomic, readonly) uint16_t x;
@property(nonatomic, readonly) uint16_t y;
@property(nonatomic, readonly) uint32_t eventTimeMs;
@property(nonatomic, readonly) int32_t browseLatitudeE6;
@property(nonatomic, readonly) int32_t browseLongitudeE6;
@property(nonatomic, readonly) uint32_t cameraToken;
/// SettingChanged 的设置项 ID 和有符号设置值；其他命令固定为 0。
@property(nonatomic, readonly) uint8_t settingID;
@property(nonatomic, readonly) int32_t settingValue;
@end

/// 圆屏上报的触摸手势（TouchGesture / 0x21）。
@interface MotoBLETouchGesture : NSObject
@property(nonatomic, readonly) uint8_t kind;
@property(nonatomic, readonly) uint8_t phase;
@property(nonatomic, readonly) uint16_t x;
@property(nonatomic, readonly) uint16_t y;
@property(nonatomic, readonly) uint8_t scale;
@end

@interface MotoBLEConnectionStatus : NSObject
@property(nonatomic, readonly) uint8_t role;
@property(nonatomic, readonly) uint8_t state;
@property(nonatomic, readonly) uint8_t minimumVersion;
@property(nonatomic, readonly) uint8_t maximumVersion;
@property(nonatomic, readonly) uint32_t capabilities;
@property(nonatomic, readonly) uint32_t sessionID;
@property(nonatomic, readonly) uint16_t maximumFrameSize;
@property(nonatomic, readonly) uint16_t heartbeatIntervalMs;
@end

@interface MotoBLEHeartbeat : NSObject
@property(nonatomic, readonly) uint32_t sessionID;
@end

@interface MotoBLEAcknowledgement : NSObject
@property(nonatomic, readonly) uint16_t acknowledgedSequence;
@property(nonatomic, readonly) uint8_t status;
@end

/// One successfully decoded transport message, or one valid partial/duplicate
/// frame. Sequence and ACK metadata stay attached to the shared decoder output.
@interface MotoBLEInboundMessage : NSObject
@property(nonatomic, readonly) uint16_t sequence;
@property(nonatomic, readonly) BOOL ackRequested;
@property(nonatomic, readonly) BOOL complete;
@property(nonatomic, readonly) BOOL duplicate;
@property(nonatomic, readonly, nullable) MotoBLEConnectionStatus *connectionStatus;
@property(nonatomic, readonly, nullable) MotoBLEHeartbeat *heartbeat;
@property(nonatomic, readonly, nullable) MotoBLEAcknowledgement *acknowledgement;
@property(nonatomic, readonly, nullable) MotoBLEDeviceCommand *deviceCommand;
@property(nonatomic, readonly, nullable) MotoBLETouchGesture *touchGesture;
/// 设备回送的 0x29 CapabilityExt。ble_protocol.hpp:415-422 的
///   std::uint32_t extensions
/// 只有 hasCapabilityExt 为真时 peerExtensions 才有意义。
@property(nonatomic, readonly) BOOL hasCapabilityExt;
/// 未按 moto::ble::kKnownCapabilityExt 掩码，使用方自己逐位取用；
/// 未知位必须当成 0（ble-navigation-v1.md:531）。
@property(nonatomic, readonly) uint32_t peerExtensions;
@end

/// Thin Objective-C++ bridge over shared/ble_protocol. No wire constants or
/// binary payload layouts are reimplemented in Swift.
@interface MotoBLEProtocolCodec : NSObject
@property(nonatomic, readonly) uint16_t lastEncodedSequence;
@property(class, nonatomic, readonly) uint32_t displaySettingsCapability;
@property(class, nonatomic, readonly) uint32_t cameraPreRecordingCapability;
@property(class, nonatomic, readonly) uint32_t actionCameraCapability;
@property(class, nonatomic, readonly) uint32_t mediaArtworkCapability;
@property(class, nonatomic, readonly) uint32_t aheadGuidanceCapability;
@property(class, nonatomic, readonly) uint32_t navigationStyleCapability;
@property(class, nonatomic, readonly) uint32_t bootLogoCapability;
@property(class, nonatomic, readonly) uint32_t bootImageCapability;
@property(class, nonatomic, readonly) uint32_t displayCalibrationCapability;
@property(class, nonatomic, readonly) uint32_t deviceRebootCapability;
@property(class, nonatomic, readonly) uint32_t deviceClockCapability;
@property(class, nonatomic, readonly) uint32_t speedStyleCapability;
@property(class, nonatomic, readonly) uint32_t phoneNotificationCapability;
@property(class, nonatomic, readonly) uint32_t noticeIconCapability;
@property(class, nonatomic, readonly) uint32_t carouselCapability;
@property(class, nonatomic, readonly) uint32_t themeBackgroundCapability;
@property(class, nonatomic, readonly) uint32_t navFrameMirrorCapability;
/// 固件支持设备设置同步及 SettingChanged 命令。
@property(class, nonatomic, readonly) uint32_t deviceSettingsCapability;
@property(class, nonatomic, readonly) uint32_t settingsPageCapability;
/// Firmware accepts the optional notification-banner hold time in DisplaySettings.
@property(class, nonatomic, readonly) uint32_t noticeHoldCapability;
@property(class, nonatomic, readonly) uint32_t notificationPageCapability;
@property(class, nonatomic, readonly) uint32_t navigationThemeGtaCapability;
/// T3 扩展能力位（0x29 CapabilityExt 的 u32 extensions，从 bit0 重新起算）：
/// ConnectionStatus.capabilities 的 bit0..31 已经占满，新能力不在那里。
/// 定义见 ble_protocol.hpp:391-406，全集 kKnownCapabilityExt（hpp:408-411）。
/// 必须等设备的 CapabilityExt 应答落地后按位取用；没应答就按 0 处理。
@property(class, nonatomic, readonly) uint32_t routeCamerasExtension;
@property(class, nonatomic, readonly) uint32_t routeLightsExtension;
@property(class, nonatomic, readonly) uint32_t mapSceneFeaturesExtension;
@property(class, nonatomic, readonly) uint32_t ghostRouteExtension;
@property(class, nonatomic, readonly) uint32_t navExtrasExtension;
@property(class, nonatomic, readonly) uint32_t aheadLaneGroupsExtension;
/// bit6：设备支持 0x2E OSM 离线包瓦片底图。
@property(class, nonatomic, readonly) uint32_t rasterTilesExtension;
/// 本批已定义的扩展位全集：手机先发时只宣告这些，未知位不得自造。
@property(class, nonatomic, readonly) uint32_t knownCapabilityExtensions;
/// 扩展消息的容量与取值下限，全部转发自 moto::ble（ble_protocol.hpp:63-78）。桥接层
/// 在 encode 时就按这些值拒绝超限输入，Swift 侧必须按同一个数截断——线位常量的单一
/// 来源在 shared 侧，Swift 里重抄字面量会随协议升级静默漂移。
@property(class, nonatomic, readonly) NSUInteger maximumRouteCameras;
@property(class, nonatomic, readonly) NSUInteger maximumRouteLights;
@property(class, nonatomic, readonly) NSUInteger maximumGhostPointsPerChunk;
@property(class, nonatomic, readonly) NSUInteger maximumGhostPointsTotal;
@property(class, nonatomic, readonly) uint8_t maximumFasterMin;
/// 0x2D arrival_unix_s 的可信下限：手机时钟没同步（低于它）时必须发 0，让固件退回
/// remaining_duration_s 现算，否则整条 NavExtras 会被 shared validator 拒绝。
@property(class, nonatomic, readonly) uint32_t minimumArrivalUnixS;
/// CameraKind 的最大合法编号（= CameraKind::Other，ble_protocol.hpp:702-709）。
/// 桥接层对 >它 的 kind 直接拒绝整条 0x2A，所以调用方要先收敛到这个值。
@property(class, nonatomic, readonly) uint8_t maximumCameraKind;
/// 线上 `route_offset_m` 只有 u24（MotoBLEProtocolBridge.mm:35 的 kBridgeMaximumU24）。
/// ValidRouteOffsetM 对超界的偏移是「拒绝整条消息」而不是截断，所以调用方要按同一个
/// 数先筛掉，别在 Swift 里重抄 0xFFFFFF。
@property(class, nonatomic, readonly) double maximumRouteOffsetMetres;
@property(class, nonatomic, readonly) uint8_t cameraStartRecordingCommand;
@property(class, nonatomic, readonly) uint8_t cameraStopRecordingCommand;
@property(class, nonatomic, readonly) uint8_t unknownCameraBatteryPercent;
@property(class, nonatomic, readonly) uint32_t unknownCameraElapsedSeconds;

+ (NSString *)serviceUUIDString;
+ (NSString *)phoneToDeviceUUIDString;
+ (NSString *)deviceToPhoneUUIDString;

- (instancetype)initWithMaximumFrameSize:(NSUInteger)maximumFrameSize;

- (void)setMaximumFrameSize:(NSUInteger)maximumFrameSize;

/// Drops only device-to-phone fragment/sequence history. Outbound sequence
/// numbers are deliberately preserved so a new phone session is not mistaken
/// for a retransmission by the peripheral.
- (void)resetInboundState;

- (nullable NSArray<NSData *> *)encodePhoneStartingWithSessionID:(uint32_t)sessionID
                                                          error:(NSError **)error;

- (nullable NSArray<NSData *> *)encodePhoneReadyWithSessionID:(uint32_t)sessionID
                                                        error:(NSError **)error;

- (nullable NSArray<NSData *> *)encodeHeartbeatWithSessionID:(uint32_t)sessionID
                                                  monotonicMs:(uint32_t)monotonicMs
                                                 displayPages:(int16_t)displayPages
                                                        error:(NSError **)error;

- (nullable NSArray<NSData *> *)encodeAckForSequence:(uint16_t)sequence
                                              status:(uint8_t)status
                                           commandID:(uint16_t)commandID
                                               error:(NSError **)error;

- (nullable NSArray<NSData *> *)encodeNavigationSnapshot:(MotoBLENavigationSnapshotInput *)snapshot
                                                    error:(NSError **)error;

/// Encodes the optional average-speed zone overlay for the classic zone card.
- (nullable NSArray<NSData *> *)encodeZoneState:(MotoBLEZoneStateInput *)zone
                                          error:(NSError **)error;

/// Encodes one phone notification popup for the round display. Only send this
/// when the firmware advertises `phoneNotificationCapability`.
- (nullable NSArray<NSData *> *)encodePhoneNotification:
                                      (MotoBLEPhoneNotificationInput *)notification
                                                    error:(NSError **)error;

/// Encodes one chunk of a 48x48 RGB565A8 notification app icon. Only send
/// when the firmware advertises `noticeIconCapability`; chunks must arrive in
/// offset order and complete before the matching PhoneNotification.
- (nullable NSArray<NSData *> *)encodeNoticeIconChunkWithToken:(uint32_t)token
                                                        offset:(uint32_t)offset
                                                    totalBytes:(uint32_t)totalBytes
                                                          data:(NSData *)data
                                                         error:(NSError **)error;

/// Encodes one chunk of a carousel photo/video asset. Only send when the
/// firmware advertises `carouselCapability`; chunks must arrive in offset
/// order.
- (nullable NSArray<NSData *> *)encodeCarouselAsset:
                                     (MotoBLECarouselAssetInput *)asset
                                              error:(NSError **)error;

/// 通用自定义资产分块（0x28）：图标组与表情视频共用一条消息。
- (nullable NSArray<NSData *> *)encodeCustomAssetChunk:
                                     (MotoBLECustomAssetInput *)asset
                                                 error:(NSError **)error;

/// 圆屏主题背景：每个主题（0 墨黑 / 1 暗金 / 2 GTA）可单独设置默认、纯色或
/// 照片。Photo 模式 data 为 466x466 小端 RGB565，需按 offset 顺序分块上传；
/// Color/Default 模式 data 为空且只需一包。仅当固件声明
/// `themeBackgroundCapability` 时发送。
- (nullable NSArray<NSData *> *)encodeThemeBackgroundChunkWithToken:(uint32_t)token
                                                              theme:(uint8_t)theme
                                                               mode:(uint8_t)mode
                                                              color:(uint16_t)color
                                                             offset:(uint32_t)offset
                                                         totalBytes:(uint32_t)totalBytes
                                                               data:(NSData *)data
                                                              error:(NSError **)error;

/// 高德车道级实时画面分块。format=1 为完整 JPEG；format=2 为 MTR1 区域图块
/// （基准 frameID + tile 数 + 各 tile 的 x/y/w/h/JPEG）。flags bit0 = 最后一块，
/// bit1 = 停止镜像（此时 totalBytes/data 传 0/空）。仅当固件声明
/// `navFrameMirrorCapability` 时发送，且各块必须按 offset 顺序到达。
- (nullable NSArray<NSData *> *)encodeNavFrameChunkWithFrameID:(uint32_t)frameID
                                                        offset:(uint32_t)offset
                                                    totalBytes:(uint32_t)totalBytes
                                                         width:(uint16_t)width
                                                        height:(uint16_t)height
                                                        format:(uint8_t)format
                                                         flags:(uint8_t)flags
                                                          data:(NSData *)data
                                                         error:(NSError **)error;

- (nullable NSArray<NSData *> *)encodeRouteGeometryFromSnapshot:(MotoNavCoreSnapshot *)snapshot
                                                           error:(NSError **)error;

- (nullable NSArray<NSData *> *)encodeMediaState:(MotoBLEMediaStateInput *)state
                                           error:(NSError **)error;

- (nullable NSArray<NSData *> *)encodeMediaLyrics:(MotoBLEMediaLyricsInput *)lyrics
                                            error:(NSError **)error;

- (nullable NSArray<NSData *> *)encodeThemeStyle:(MotoBLEThemeStyleInput *)style
                                           error:(NSError **)error;

- (nullable NSArray<NSData *> *)encodeArtworkForTrack:(uint32_t)track
                                            firstRow:(uint8_t)firstRow
                                              pixels:(NSData *)pixels
                                               error:(NSError **)error;

- (nullable NSArray<NSData *> *)encodeDisplaySettingsWithBrightness:(uint8_t)brightness
                                                           pageOrder:(uint16_t)pageOrder
                                                               error:(NSError **)error;
/// Extended variant carrying the navigation map style. Only send this when the
/// firmware advertises `navigationStyleCapability`.
- (nullable NSArray<NSData *> *)encodeDisplaySettingsWithBrightness:(uint8_t)brightness
                                                          pageOrder:(uint16_t)pageOrder
                                                           navStyle:(uint8_t)navStyle
                                                              error:(NSError **)error;
/// Extended variant carrying the boot logo choice as well. Only send this when
/// the firmware advertises `bootLogoCapability`.
- (nullable NSArray<NSData *> *)encodeDisplaySettingsWithBrightness:(uint8_t)brightness
                                                          pageOrder:(uint16_t)pageOrder
                                                           navStyle:(uint8_t)navStyle
                                                           bootLogo:(uint8_t)bootLogo
                                                              error:(NSError **)error;
/// Extended variant carrying the screen-module calibration. Only send this when
/// the firmware advertises `displayCalibrationCapability`. Rotation is signed
/// tenths of a degree; offsets are pixels applied after rotation.
- (nullable NSArray<NSData *> *)encodeDisplaySettingsWithBrightness:(uint8_t)brightness
                                                          pageOrder:(uint16_t)pageOrder
                                                           navStyle:(uint8_t)navStyle
                                                           bootLogo:(uint8_t)bootLogo
                                                   rotationTenthsDeg:(int16_t)rotationTenthsDeg
                                                            offsetX:(int8_t)offsetX
                                                            offsetY:(int8_t)offsetY
                                                              error:(NSError **)error;
/// Same as above plus a one-shot reboot request. Only send this when the
/// firmware advertises `deviceRebootCapability`. `clockUnix` (when non-zero)
/// is appended for firmwares advertising `deviceClockCapability`; pass 0 to
/// keep the legacy payload. The speed-style block (show threshold, recolor
/// threshold, RGB565 ink) follows when `speedShowKph` is non-zero and the
/// clock block is present.
- (nullable NSArray<NSData *> *)encodeDisplaySettingsWithBrightness:(uint8_t)brightness
                                                          pageOrder:(uint16_t)pageOrder
                                                           navStyle:(uint8_t)navStyle
                                                           bootLogo:(uint8_t)bootLogo
                                                   rotationTenthsDeg:(int16_t)rotationTenthsDeg
                                                            offsetX:(int8_t)offsetX
                                                            offsetY:(int8_t)offsetY
                                                             reboot:(BOOL)reboot
                                                          clockUnix:(uint32_t)clockUnix
                                                       speedShowKph:(uint8_t)speedShowKph
                                                      speedColorKph:(uint8_t)speedColorKph
                                                      speedColor565:(uint16_t)speedColor565
                                                       noticeHoldMs:(uint16_t)noticeHoldMs
                                                  amapMirrorEnabled:(BOOL)amapMirrorEnabled
                                                     pageSwipeMode:(uint8_t)pageSwipeMode
                                              includeDeviceSettings:(BOOL)includeDeviceSettings
                                               settingsPageEnabled:(BOOL)settingsPageEnabled
                                                        travelMode:(uint8_t)travelMode
                                             includeSettingsPage:(BOOL)includeSettingsPage
                                                              error:(NSError **)error;
- (nullable NSArray<NSData *> *)encodeActionCameraState:(MotoBLEActionCameraStateInput *)state
                                                  error:(NSError **)error;

/// Encodes one chunk of the raw RGB565 boot image. Only send when the firmware
/// advertises `bootImageCapability`; chunks must arrive in offset order.
- (nullable NSArray<NSData *> *)encodeBootImageWithOffset:(uint32_t)offset
                                               totalBytes:(uint32_t)totalBytes
                                                     data:(NSData *)data
                                                    error:(NSError **)error;

- (nullable NSArray<NSData *> *)encodeMapScene:(MotoBLEMapSceneInput *)scene
                                          error:(NSError **)error;

/// Encodes the optional lane/signal overlay. The shared C++ validator rejects
/// masks that reference lanes outside the supplied list.
- (nullable NSArray<NSData *> *)encodeAheadGuidance:(MotoBLEAheadGuidanceInput *)guidance
                                               error:(NSError **)error;

/// 0x29：宣告手机侧的 T3 扩展位（role 固定 Phone）。握手完成后手机先发这一条，
/// 设备才会回送自己的扩展位；未收到应答前所有 T3 新消息都不发。
- (nullable NSArray<NSData *> *)encodeCapabilityExt:(MotoBLECapabilityExtInput *)input
                                                       error:(NSError **)error;

/// 0x2A：路线测速点/电子眼完整替换。coordinate_system 由桥接层固定成
/// moto::ble::CoordinateSystem::Gcj02，调用方只需保证点确实是 GCJ-02。
/// 条数 > kMaxRouteCameras、route_offset_m 超 u24、坐标非有限都在桥接层拒绝。
- (nullable NSArray<NSData *> *)encodeRouteCameras:(MotoBLERouteCamerasInput *)input
                                                      error:(NSError **)error;

/// 0x2B：路线红绿灯列表 + 前方灯数。校验规则同 encodeRouteCameras:
/// （上限 kMaxRouteLights = 32）。
- (nullable NSArray<NSData *> *)encodeRouteLights:(MotoBLERouteLightsInput *)input
                                                     error:(NSError **)error;

/// 0x2C：ghost 原路线的一个分块。逐字段核对 MotoBLEGhostRouteInput 的注释；
/// 分块首尾不接、点数超限、坐标非法都在桥接层拒绝，不交给 C++ validator。
- (nullable NSArray<NSData *> *)encodeGhostRoute:(MotoBLEGhostRouteInput *)input
                                                    error:(NSError **)error;

/// 0x2D：导航页扩展状态（固定 16 字节）。token/generation 必须同为 0 或同为
/// 非 0，token=0 时 arrivalUnixS/fasterMin 必须为 0，arrival 要么 0 要么
/// >= 1600000000，fasterMin <= 240。
- (nullable NSArray<NSData *> *)encodeNavExtras:(MotoBLENavExtrasInput *)input
                                                   error:(NSError **)error;

/// 0x2E：OSM 底图瓦片 JPEG 分片。单条载荷 <= kMaxRasterChunkBytes(2048)，
/// 由 shared C++ validator 统一校验 revision/tile/offset/flags。
- (nullable NSArray<NSData *> *)encodeRasterTileChunk:(MotoBLERasterTileChunkInput *)input
                                                         error:(NSError **)error;

/// Test hook for checking the shared MapScene payload without duplicating its
/// binary layout in Swift.
- (nullable NSData *)encodeMapScenePayloadForTesting:(MotoBLEMapSceneInput *)scene
                                                error:(NSError **)error;

/// 请求圆屏切换画面通道（0 = 蓝牙，1 = Wi-Fi）。切到 Wi-Fi 时顺带把手机
/// 个人热点凭据发给圆屏：它会存进 NVS、改写启动分区并重启，随后以 Wi-Fi
/// 固件启动并加入这个热点。
- (nullable NSArray<NSData *> *)encodeTransportModeChannel:(uint8_t)channel
                                                     ssid:(NSString *)ssid
                                                 password:(NSString *)password
                                                    error:(NSError **)error;

/// 表情页轮播勾选：bit0..8 依次对应 9 种 NOMI 表情，1 = 参与轮播。
/// 仅当固件已支持 0x23 时才会生效，旧固件会丢弃该消息。
- (nullable NSArray<NSData *> *)encodeFaceSettingsMask:(uint16_t)mask
                                                 error:(NSError **)error;

/// 天气页快照（0x26）。cond 沿用固件侧 weather_cond_t：0 未知 / 1 晴 / 2 多云 /
/// 3 阴 / 4 雨 / 5 雪 / 6 雷；温度是摄氏度，127 表示手机侧没有这个值、圆屏留空。
/// pageEnabled 带「首页设置 → 天气」的勾选，固件据此把天气页加进或摘出页序。
/// ageSeconds 是距手机抓取成功的秒数，圆屏按分钟本地累加顶上断连的情况。
- (nullable NSArray<NSData *> *)encodeWeatherInfoCond:(uint8_t)cond
                                                tempC:(int8_t)tempC
                                               feelsC:(int8_t)feelsC
                                                highC:(int8_t)highC
                                                 lowC:(int8_t)lowC
                                          pageEnabled:(uint8_t)pageEnabled
                                                ageS:(uint32_t)ageS
                                                 city:(NSString *)city
                                                error:(NSError **)error;

/// 车辆信息（OBD）快照（0x2F）。圆屏没有 OBD 口，手机连 ELM327 蓝牙盒读 PID
/// 后下发。数值统一是「物理值 × 10」的 i16（电压 mV、油耗 0.1 L/h、油量
/// 0.1%），noValue（0x7FFF）表示手机侧没有这个 PID、圆屏留空。
/// pageEnabled 带「在圆屏显示车辆信息」的勾选，固件据此把车辆信息页加进或
/// 摘出页序。
- (nullable NSArray<NSData *> *)encodeObdInfoFlags:(uint16_t)flags
                                        connected:(uint8_t)connected
                                             rpm:(int16_t)rpm
                                         speedKph:(int16_t)speedKph
                                       coolantC:(int16_t)coolantC
                                        intakeC:(int16_t)intakeC
                                    throttlePct:(int16_t)throttlePct
                                        loadPct:(int16_t)loadPct
                                          mapKpa:(int16_t)mapKpa
                                      batteryMv:(int16_t)batteryMv
                                        fuelPct:(int16_t)fuelPct
                                    fuelRateLph:(int16_t)fuelRateLph
                                       ambientC:(int16_t)ambientC
                                    odometerKm:(uint32_t)odometerKm
                                       dtcCount:(uint8_t)dtcCount
                                            mil:(uint8_t)mil
                                       fuelType:(uint8_t)fuelType
                                         tripKm:(uint16_t)tripKm
                                          error:(NSError **)error;

/// 音乐页悬浮歌词样式（0x27）。size 取固件已烘的位图字档：0 = 24 / 1 = 28 /
/// 2 = 48，下一句自动降一档，不做连续缩放（位图字体放大会糊）。
/// currentRGB / nextRGB 是 0xRRGGBB，圆屏的「当前句」默认黄、「下一句」默认青。
/// opa 是 10..100 的百分比（低于 10 在圆盘上就看不见了）；tiltDeg 是整块歌词
/// 绕圆心倾斜的度数，0..12；gapPx 是当前块与下一句的间距，0..28。
/// showNext 关掉后圆屏只显示当前句，不再留出下一句的位置。
- (nullable NSArray<NSData *> *)encodeLyricStyleSize:(uint8_t)size
                                          currentRGB:(uint32_t)currentRGB
                                             nextRGB:(uint32_t)nextRGB
                                          currentOpa:(uint8_t)currentOpa
                                             nextOpa:(uint8_t)nextOpa
                                             tiltDeg:(uint8_t)tiltDeg
                                               gapPx:(uint8_t)gapPx
                                            showNext:(uint8_t)showNext
                                               error:(NSError **)error;

/// Exposes the shared payload encoder only for the bundled golden-vector check.
- (nullable NSData *)encodeNavigationPayloadForGoldenCheck:(MotoBLENavigationSnapshotInput *)snapshot
                                                      error:(NSError **)error;

- (nullable MotoBLEInboundMessage *)pushDeviceFrame:(NSData *)frame
                                       receivedAtMs:(uint64_t)receivedAtMs
                                              error:(NSError **)error;

- (uint32_t)routeTokenForRouteID:(NSString *)routeID;

@end

/// Darwin 通知的 Swift 桥接。libnotify 的 C 接口不会自动导入 Swift，
/// 由这里注册/注销，回调统一派发到主队列。
@interface MotoDarwinNotificationBridge : NSObject
+ (void)startWithName:(NSString *)name handler:(dispatch_block_t)handler;
+ (void)stop;
@end

NS_ASSUME_NONNULL_END
