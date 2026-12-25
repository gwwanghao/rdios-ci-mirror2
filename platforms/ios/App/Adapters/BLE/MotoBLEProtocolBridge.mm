#import "MotoBLEProtocolBridge.h"
#import "../Navigation/MotoNavCoreBridge.h"

#include <algorithm>
#include <cmath>
#include <memory>
#include <string>
#include <notify.h>

#include "moto/ble_protocol/ble_protocol.hpp"

namespace {

NSString *const kMotoBLEErrorDomain = @"org.example.motogps.ble-protocol";

NSError *ProtocolError(moto::ble::Error error, std::size_t offset = 0) {
  NSString *message = [NSString stringWithFormat:@"BLE v1: %s (offset %zu)",
                                                moto::ble::to_string(error),
                                                offset];
  return [NSError errorWithDomain:kMotoBLEErrorDomain
                             code:static_cast<NSInteger>(error)
                         userInfo:@{NSLocalizedDescriptionKey : message}];
}

std::int32_t CoordinateE6(double value) {
  constexpr double minimum = static_cast<double>(INT32_MIN);
  constexpr double maximum = static_cast<double>(INT32_MAX);
  return static_cast<std::int32_t>(
      std::clamp(std::round(value * 1'000'000.0), minimum, maximum));
}

// ---- T3 扩展（0x29..0x2D）入参闸门 ----
// ble_protocol.cpp:13 的 kMaximumU24 是编译单元私有常量，头文件里没有，
// 所以桥接层自己写死同一个值：u24 是 route_offset_m 的线上宽度。
constexpr std::uint32_t kBridgeMaximumU24 = 0x00FF'FFFFU;

// CoordinateE6 会把越界值静默钳到 int32 边界，等于把「这个点不在地球上」
// 伪装成一个合法坐标。shared 的 valid_geo_point（ble_protocol.cpp:293-298）
// 只认 ±90'000'000 / ±180'000'000，这里在转换成 E6 之前先按同一区间判一次。
bool ValidDegrees(double latitude_deg, double longitude_deg) {
  return std::isfinite(latitude_deg) && std::isfinite(longitude_deg) &&
         latitude_deg >= -90.0 && latitude_deg <= 90.0 &&
         longitude_deg >= -180.0 && longitude_deg <= 180.0;
}

// 沿整条路线的绝对米 → 线上 u24。NaN/Inf/负数/超过 0xFFFFFF 一律拒绝，
// 免得固件拿一个被截断的偏移算「前方距离」。
bool ValidRouteOffsetM(double value, std::uint32_t &out) {
  if (!std::isfinite(value) || value < 0.0 ||
      value > static_cast<double>(kBridgeMaximumU24)) {
    return false;
  }
  out = static_cast<std::uint32_t>(std::round(value));
  return true;
}

// 手机端数据问题（条数超上限、偏移超 u24、坐标非有限）在桥接层就返回 NSError：
// encode_message 一旦跑起来就会消耗一个消息序号，失败还要在 Swift 侧触发一次
// 传输恢复，为一条本该丢掉的脏数据重连整条链路并不划算。
NSError *InputError(moto::ble::Error error, NSString *reason) {
  return [NSError errorWithDomain:kMotoBLEErrorDomain
                             code:static_cast<NSInteger>(error)
                         userInfo:@{
                           NSLocalizedDescriptionKey :
                               [NSString stringWithFormat:@"BLE v1 input: %@",
                                                          reason ?: @"rejected"]
                         }];
}

// 通知正文常被 App 写成几百字节；按协议上限截断到完整 UTF-8 边界，
// 避免 validator 直接拒绝整条消息。
std::string TruncateUTF8(NSString *value, std::size_t limit) {
  std::string text = value.UTF8String ?: "";
  if (text.size() <= limit) return text;
  std::size_t cut = limit;
  while (cut > 0 && (static_cast<unsigned char>(text[cut]) & 0xC0U) == 0x80U) {
    --cut;
  }
  text.resize(cut);
  return text;
}

struct CodecStorage {
  explicit CodecStorage(std::size_t frame_size)
      : maximum_frame_size(std::clamp<std::size_t>(
            frame_size, moto::ble::kFrameOverhead + 1,
            moto::ble::kMaxBleAttributeValueSize)),
        reassembler(moto::ble::ReassemblerConfig{}) {}

  std::size_t maximum_frame_size;
  moto::ble::SequenceGenerator sequence;
  std::uint16_t last_encoded_sequence = 0;
  moto::ble::Reassembler reassembler;
};

moto::ble::NavigationState NavigationStateFromName(NSString *name) {
  if ([name isEqualToString:@"acquiring"]) return moto::ble::NavigationState::Acquiring;
  if ([name isEqualToString:@"planning"]) return moto::ble::NavigationState::Planning;
  if ([name isEqualToString:@"navigating"]) return moto::ble::NavigationState::Navigating;
  if ([name isEqualToString:@"rerouting"]) return moto::ble::NavigationState::Rerouting;
  if ([name isEqualToString:@"arrived"]) return moto::ble::NavigationState::Arrived;
  return moto::ble::NavigationState::Idle;
}

moto::ble::NetworkState NetworkStateFromName(NSString *name) {
  if ([name isEqualToString:@"connecting"]) return moto::ble::NetworkState::Connecting;
  if ([name isEqualToString:@"online"]) return moto::ble::NetworkState::Online;
  return moto::ble::NetworkState::Offline;
}

moto::ble::DisplayPage DisplayPageFromName(NSString *name) {
  if ([name isEqualToString:@"speed"]) return moto::ble::DisplayPage::Speed;
  if ([name isEqualToString:@"compass"]) return moto::ble::DisplayPage::Compass;
  if ([name isEqualToString:@"music"]) return moto::ble::DisplayPage::Music;
  if ([name isEqualToString:@"camera"]) return moto::ble::DisplayPage::Camera;
  if ([name isEqualToString:@"settings"]) return moto::ble::DisplayPage::Settings;
  return moto::ble::DisplayPage::Navigation;
}

moto::ble::Maneuver ManeuverFromName(NSString *name) {
  if ([name isEqualToString:@"continue"]) return moto::ble::Maneuver::Continue;
  if ([name isEqualToString:@"slight_left"]) return moto::ble::Maneuver::SlightLeft;
  if ([name isEqualToString:@"left"]) return moto::ble::Maneuver::Left;
  if ([name isEqualToString:@"sharp_left"]) return moto::ble::Maneuver::SharpLeft;
  if ([name isEqualToString:@"u_turn_left"]) return moto::ble::Maneuver::UTurnLeft;
  if ([name isEqualToString:@"slight_right"]) return moto::ble::Maneuver::SlightRight;
  if ([name isEqualToString:@"right"]) return moto::ble::Maneuver::Right;
  if ([name isEqualToString:@"sharp_right"]) return moto::ble::Maneuver::SharpRight;
  if ([name isEqualToString:@"u_turn_right"]) return moto::ble::Maneuver::UTurnRight;
  if ([name isEqualToString:@"roundabout"]) return moto::ble::Maneuver::Roundabout;
  if ([name isEqualToString:@"exit"]) return moto::ble::Maneuver::Exit;
  if ([name isEqualToString:@"arrive"]) return moto::ble::Maneuver::Arrive;
  return moto::ble::Maneuver::Unknown;
}

moto::ble::TrafficLevel TrafficFromName(NSString *name) {
  if ([name isEqualToString:@"free_flow"]) return moto::ble::TrafficLevel::FreeFlow;
  if ([name isEqualToString:@"slow"]) return moto::ble::TrafficLevel::Slow;
  if ([name isEqualToString:@"congested"]) return moto::ble::TrafficLevel::Congested;
  if ([name isEqualToString:@"severe"]) return moto::ble::TrafficLevel::Severe;
  return moto::ble::TrafficLevel::Unknown;
}

moto::ble::NavigationSnapshot SnapshotFromInput(
    MotoBLENavigationSnapshotInput *input) {
  moto::ble::NavigationSnapshot snapshot;
  snapshot.state = NavigationStateFromName(input.stateName);
  snapshot.network = NetworkStateFromName(input.networkName);
  snapshot.display_page = DisplayPageFromName(input.displayPageName);
  snapshot.maneuver = ManeuverFromName(input.maneuverName);
  snapshot.traffic = TrafficFromName(input.trafficName);
  if (input.hasDestination) {
    snapshot.flags |= moto::ble::NavigationHasDestination;
  }
  if (input.hasFix) snapshot.flags |= moto::ble::NavigationHasFix;
  if (input.gnssStale) snapshot.flags |= moto::ble::NavigationGnssStale;
  if (input.offRoute) snapshot.flags |= moto::ble::NavigationOffRoute;
  if (input.routeRequestInFlight) {
    snapshot.flags |= moto::ble::NavigationRouteRequestInFlight;
  }
  if (input.trafficRequestInFlight) {
    snapshot.flags |= moto::ble::NavigationTrafficRequestInFlight;
  }
  if (input.hasRouteView) snapshot.flags |= moto::ble::NavigationHasRouteView;
  if (input.maneuverName.length > 0 &&
      ![input.maneuverName isEqualToString:@"unknown"]) {
    snapshot.flags |= moto::ble::NavigationHasNextManeuver;
  }
  snapshot.route_token = input.routeToken;
  snapshot.route_generation = input.routeGeneration;
  snapshot.maneuver_id = input.maneuverID;
  snapshot.distance_to_maneuver_m = input.distanceToManeuverM;
  snapshot.remaining_distance_m = input.remainingDistanceM;
  snapshot.remaining_duration_s = input.remainingDurationS;
  snapshot.route_progress_m = input.routeProgressM;
  snapshot.total_distance_m = input.totalDistanceM;
  snapshot.speed_deci_kph = input.speedDeciKPH;
  snapshot.speed_limit_kph = input.speedLimitKPH;
  snapshot.heading_cdeg = input.headingCentiDegrees;
  snapshot.accuracy_dm = input.accuracyDecimeters;
  snapshot.cross_track_dm = input.crossTrackDecimeters;
  snapshot.roundabout_exit = input.roundaboutExit;
  // 高德投屏的中文指令/路名经常超协议上限，超长会让 encode 报
  // StringTooLong，触发 transport recovery 断连重连死循环。
  // 上限与 ble_protocol.cpp 匿名 namespace 的 kMax* 常量对齐。
  snapshot.road_name = TruncateUTF8(input.roadName, 63);
  snapshot.instruction = TruncateUTF8(input.instructionText, 95);
  return snapshot;
}

moto::ble::ZoneState ZoneStateFromInput(MotoBLEZoneStateInput *input) {
  moto::ble::ZoneState zone;
  if (input.active) zone.flags |= moto::ble::ZoneActive;
  zone.avg_kph = input.avgKPH;
  zone.limit_kph = input.limitKPH;
  zone.progress = std::min<uint8_t>(input.progress, 100);
  return zone;
}

moto::ble::PhoneNotification PhoneNotificationFromInput(
    MotoBLEPhoneNotificationInput *input) {
  moto::ble::PhoneNotification notification;
  notification.kind =
      static_cast<moto::ble::NotificationKind>(input.kind);
  notification.token = input.token;
  notification.event_unix_s = input.eventUnixS;
  notification.app = TruncateUTF8(input.app, moto::ble::kMaxNotificationAppBytes);
  notification.title =
      TruncateUTF8(input.title, moto::ble::kMaxNotificationTitleBytes);
  notification.body =
      TruncateUTF8(input.body, moto::ble::kMaxNotificationBodyBytes);
  return notification;
}

moto::ble::PhoneNotificationIconChunk NoticeIconFromParts(
    uint32_t token, uint32_t offset, uint32_t totalBytes, NSData *data) {
  moto::ble::PhoneNotificationIconChunk chunk;
  chunk.token = token;
  chunk.offset = offset;
  chunk.total_bytes = totalBytes;
  const auto *bytes = static_cast<const uint8_t *>(data.bytes);
  chunk.data.assign(bytes, bytes + data.length);
  return chunk;
}

moto::ble::CarouselAssetChunk CarouselFromParts(
    MotoBLECarouselAssetInput *input) {
  moto::ble::CarouselAssetChunk chunk;
  chunk.token = input.token;
  chunk.slot = input.slot;
  chunk.kind = static_cast<moto::ble::CarouselKind>(input.kind);
  chunk.transition =
      static_cast<moto::ble::CarouselTransition>(input.transition);
  chunk.frame_count = input.frameCount;
  chunk.frame_ms = input.frameMs;
  chunk.offset = input.offset;
  chunk.total_bytes = input.totalBytes;
  const auto *bytes = static_cast<const uint8_t *>(input.data.bytes);
  chunk.data.assign(bytes, bytes + input.data.length);
  return chunk;
}

moto::ble::CustomAssetChunk CustomAssetFromParts(MotoBLECustomAssetInput *input) {
  moto::ble::CustomAssetChunk chunk;
  chunk.token = input.token;
  chunk.category =
      static_cast<moto::ble::CustomAssetCategory>(input.category);
  chunk.group = input.group;
  chunk.slot = input.slot;
  chunk.selected = input.selected;
  chunk.frame_count = input.frameCount;
  chunk.frame_ms = input.frameMs;
  chunk.offset = input.offset;
  chunk.total_bytes = input.totalBytes;
  const auto *bytes = static_cast<const uint8_t *>(input.data.bytes);
  chunk.data.assign(bytes, bytes + input.data.length);
  return chunk;
}

moto::ble::ThemeBackgroundChunk ThemeBackgroundFromParts(
    uint32_t token, uint8_t theme, uint8_t mode, uint16_t color,
    uint32_t offset, uint32_t totalBytes, NSData *data) {
  moto::ble::ThemeBackgroundChunk chunk;
  chunk.token = token;
  chunk.theme = theme;
  chunk.mode = static_cast<moto::ble::ThemeBackgroundMode>(mode);
  chunk.color = color;
  chunk.offset = offset;
  chunk.total_bytes = totalBytes;
  const auto *bytes = static_cast<const uint8_t *>(data.bytes);
  chunk.data.assign(bytes, bytes + data.length);
  return chunk;
}

moto::ble::AheadGuidance AheadGuidanceFromInput(
    MotoBLEAheadGuidanceInput *input) {
  moto::ble::AheadGuidance guidance;
  guidance.route_token = input.routeToken;
  guidance.route_generation = input.routeGeneration;
  guidance.recommended_mask = input.recommendedLaneMask;
  guidance.lanes.reserve(input.laneTurns.count);
  for (NSNumber *turn in input.laneTurns) {
    guidance.lanes.push_back(
        static_cast<moto::ble::LaneTurn>(turn.unsignedCharValue));
  }
  if (!guidance.lanes.empty()) {
    guidance.flags |= moto::ble::GuidanceHasLanes;
  }
  guidance.signal = static_cast<moto::ble::SignalState>(input.signalState);
  guidance.signal_countdown_s = input.signalCountdownSeconds;
  guidance.signal_distance_m = input.signalDistanceMeters;
  if (guidance.signal != moto::ble::SignalState::Unknown) {
    guidance.flags |= moto::ble::GuidanceHasSignal;
  }
  return guidance;
}

std::string Utf8Prefix(NSString *value, std::size_t maximum_bytes) {
  std::string bytes = value.UTF8String ?: "";
  if (bytes.size() <= maximum_bytes) return bytes;

  // The BLE payload uses byte-sized UTF-8 lengths.  Trim on a code-point
  // boundary so long Chinese titles cannot make the shared decoder reject an
  // otherwise valid MediaState.
  std::size_t end = maximum_bytes;
  while (end > 0 &&
         (static_cast<unsigned char>(bytes[end]) & 0xC0U) == 0x80U) {
    --end;
  }
  bytes.resize(end);
  return bytes;
}

moto::ble::MediaState MediaStateFromInput(MotoBLEMediaStateInput *input) {
  moto::ble::MediaState state;
  if (input.connected) state.flags |= moto::ble::MediaConnected;
  if (input.playing) state.flags |= moto::ble::MediaPlaying;
  if (input.likeAvailable) state.flags |= moto::ble::MediaLikeAvailable;
  if (input.liked) state.flags |= moto::ble::MediaLiked;
  state.track_token = input.trackToken;
  state.position_s = input.positionSeconds;
  state.duration_s = input.durationSeconds;
  state.source_name = Utf8Prefix(input.sourceName, 31);
  state.track_title = Utf8Prefix(input.trackTitle, 63);
  state.artist_name = Utf8Prefix(input.artistName, 47);
  return state;
}

moto::ble::MediaLyrics MediaLyricsFromInput(MotoBLEMediaLyricsInput *input) {
  moto::ble::MediaLyrics lyrics;
  lyrics.track_token = input.trackToken;
  lyrics.previous_line = Utf8Prefix(input.previousLine, 95);
  lyrics.current_line = Utf8Prefix(input.currentLine, 95);
  lyrics.next_line = Utf8Prefix(input.nextLine, 95);
  return lyrics;
}

moto::ble::ActionCameraState ActionCameraStateFromInput(
    MotoBLEActionCameraStateInput *input) {
  moto::ble::ActionCameraState state;
  state.brand = static_cast<moto::ble::CameraBrand>(input.brand);
  state.state = static_cast<moto::ble::CameraRecordingState>(input.state);
  state.battery_percent = input.batteryPercent;
  state.elapsed_s = input.elapsedSeconds;
  state.camera_token = input.cameraToken;
  state.camera_name = Utf8Prefix(input.cameraName, moto::ble::kMaxCameraNameBytes);
  return state;
}

moto::ble::MapRoadClass MapRoadClassFromName(NSString *name) {
  if ([name isEqualToString:@"motorway"]) return moto::ble::MapRoadClass::Motorway;
  if ([name isEqualToString:@"primary"]) return moto::ble::MapRoadClass::Primary;
  if ([name isEqualToString:@"secondary"]) return moto::ble::MapRoadClass::Secondary;
  if ([name isEqualToString:@"residential"]) return moto::ble::MapRoadClass::Residential;
  if ([name isEqualToString:@"service"]) return moto::ble::MapRoadClass::Service;
  return moto::ble::MapRoadClass::Other;
}

moto::ble::MapBuildingClass MapBuildingClassFromName(NSString *name) {
  if ([name isEqualToString:@"landmark"]) return moto::ble::MapBuildingClass::Landmark;
  if ([name isEqualToString:@"parking"]) return moto::ble::MapBuildingClass::Parking;
  return moto::ble::MapBuildingClass::Generic;
}

moto::ble::MapFeatureClass MapFeatureClassFromName(NSString *name) {
  if ([name isEqualToString:@"green"]) return moto::ble::MapFeatureClass::Green;
  return moto::ble::MapFeatureClass::Water;
}

moto::ble::MapScene MapSceneFromInput(MotoBLEMapSceneInput *input) {
  moto::ble::MapScene scene;
  scene.scene_revision = input.sceneRevision;
  scene.view_origin = {input.originLatitudeE6, input.originLongitudeE6};
  scene.radius_m = input.radiusM;
  scene.roads.reserve(input.roads.count);
  for (MotoBLEMapRoadInput *source in input.roads) {
    moto::ble::MapRoadPolyline road;
    road.road_class = MapRoadClassFromName(source.className);
    road.name = Utf8Prefix(source.name, moto::ble::kMaxMapRoadNameBytes);
    road.points.reserve(source.points.count);
    for (MotoBLEMapPointInput *point in source.points) {
      road.points.push_back({point.latitudeE6, point.longitudeE6});
    }
    scene.roads.push_back(std::move(road));
  }
  scene.buildings.reserve(input.buildings.count);
  for (MotoBLEMapBuildingInput *source in input.buildings) {
    moto::ble::MapBuildingFootprint building;
    building.building_class = MapBuildingClassFromName(source.className);
    building.points.reserve(source.points.count);
    for (MotoBLEMapPointInput *point in source.points) {
      building.points.push_back({point.latitudeE6, point.longitudeE6});
    }
    scene.buildings.push_back(std::move(building));
  }
  scene.features.reserve(input.features.count);
  for (MotoBLEMapFeatureInput *source in input.features) {
    moto::ble::MapFeature feature;
    feature.feature_class = MapFeatureClassFromName(source.className);
    feature.points.reserve(source.points.count);
    for (MotoBLEMapPointInput *point in source.points) {
      feature.points.push_back({point.latitudeE6, point.longitudeE6});
    }
    scene.features.push_back(std::move(feature));
  }
  return scene;
}

NSArray<NSData *> *EncodeMessage(CodecStorage *storage,
                                 const moto::ble::Message &message,
                                 std::uint8_t flags,
                                 NSError **error) {
  auto payload = moto::ble::encode_message(message);
  if (!payload.ok()) {
    if (error != nullptr) *error = ProtocolError(payload.error, payload.offset);
    return nil;
  }
  const auto sequence = storage->sequence.next();
  auto frames = moto::ble::fragment_message(
      moto::ble::message_type(message), sequence,
      moto::ble::ByteView(payload.value), storage->maximum_frame_size, flags);
  if (!frames.ok()) {
    if (error != nullptr) *error = ProtocolError(frames.error, frames.offset);
    return nil;
  }
  storage->last_encoded_sequence = sequence;

  NSMutableArray<NSData *> *result =
      [NSMutableArray arrayWithCapacity:frames.value.size()];
  for (const auto &frame : frames.value) {
    [result addObject:[NSData dataWithBytes:frame.data() length:frame.size()]];
  }
  return result;
}

moto::ble::ConnectionStatus PhoneConnectionStatus(
    CodecStorage *storage,
    moto::ble::ConnectionState state,
    std::uint32_t session_id) {
  moto::ble::ConnectionStatus status;
  status.role = moto::ble::EndpointRole::Phone;
  status.state = state;
  status.capabilities = moto::ble::CapabilityNavigation |
                        moto::ble::CapabilityRouteGeometry |
                        moto::ble::CapabilityTraffic |
                        moto::ble::CapabilityMediaState |
                        moto::ble::CapabilityTouchCommands |
                        moto::ble::CapabilityMusicCommands |
                        moto::ble::CapabilityCameraPreRecording |
                        moto::ble::CapabilityDisplaySettings |
                        moto::ble::CapabilityMediaArtwork |
                        moto::ble::CapabilityCommandAck |
                        moto::ble::CapabilityMapScene |
                        moto::ble::CapabilityDisplayPageOrder |
                        moto::ble::CapabilityMapBrowse |
                        moto::ble::CapabilityActionCamera |
                        moto::ble::CapabilityAheadGuidance |
                        moto::ble::CapabilityNavFrameMirror |
                        moto::ble::CapabilityDeviceSettings;
  status.session_id = session_id;
  status.max_frame_size =
      static_cast<std::uint16_t>(storage->maximum_frame_size);
  status.heartbeat_interval_ms = 1'000;
  return status;
}

// 透明度只认 10..100：再低在圆屏上就是一块看不见的鬼影，不如按最暗档显示。
std::uint8_t ClampLyricOpa(std::uint8_t opa) {
  if (opa < moto::ble::kLyricOpaMin) return moto::ble::kLyricOpaMin;
  if (opa > moto::ble::kLyricOpaMax) return moto::ble::kLyricOpaMax;
  return opa;
}

}  // namespace

@implementation MotoBLENavigationSnapshotInput

- (instancetype)init {
  self = [super init];
  if (self) {
    _stateName = @"idle";
    _networkName = @"offline";
    _displayPageName = @"navigation";
    _maneuverName = @"unknown";
    _trafficName = @"unknown";
    _roadName = @"";
    _instructionText = @"";
  }
  return self;
}

@end

@implementation MotoBLEZoneStateInput
@end

@implementation MotoBLEPhoneNotificationInput
@end

@implementation MotoBLECarouselAssetInput
@end

@implementation MotoBLECustomAssetInput
@end

@implementation MotoBLEMediaStateInput

- (instancetype)init {
  self = [super init];
  if (self) {
    _sourceName = @"APPLE MUSIC";
    _trackTitle = @"";
    _artistName = @"";
  }
  return self;
}

@end

@implementation MotoBLEThemeStyleInput
@end

@implementation MotoBLEMediaLyricsInput

- (instancetype)init {
  self = [super init];
  if (self) {
    _previousLine = @"";
    _currentLine = @"";
    _nextLine = @"";
  }
  return self;
}

@end

@implementation MotoBLEActionCameraStateInput

- (instancetype)init {
  self = [super init];
  if (self) {
    _batteryPercent = moto::ble::kUnknownCameraBatteryPercent;
    _elapsedSeconds = moto::ble::kUnknownCameraElapsedSeconds;
    _cameraName = @"";
  }
  return self;
}

@end

@implementation MotoBLEMapPointInput
@end

@implementation MotoBLEMapRoadInput
- (instancetype)init {
  self = [super init];
  if (self) {
    _className = @"other";
    _name = @"";
    _points = @[];
  }
  return self;
}
@end

@implementation MotoBLEMapBuildingInput
- (instancetype)init {
  self = [super init];
  if (self) {
    _className = @"generic";
    _points = @[];
  }
  return self;
}
@end

@implementation MotoBLEMapFeatureInput
- (instancetype)init {
  self = [super init];
  if (self) {
    _className = @"water";
    _points = @[];
  }
  return self;
}
@end

@implementation MotoBLEAheadGuidanceInput

- (instancetype)init {
  self = [super init];
  if (self) {
    _laneTurns = @[];
    _signalState = MotoBLESignalStateUnknown;
  }
  return self;
}

@end

@implementation MotoBLEMapSceneInput
- (instancetype)init {
  self = [super init];
  if (self) {
    _roads = @[];
    _buildings = @[];
    _features = @[];
  }
  return self;
}
@end

@implementation MotoBLECapabilityExtInput
@end

@implementation MotoBLECameraItem
@end

@implementation MotoBLERouteCamerasInput
- (instancetype)init {
  self = [super init];
  if (self) {
    // 空数组 = 完整替换语义下的「清空列表」（ble-navigation-v1.md:558）。
    _cameras = @[];
  }
  return self;
}
@end

@implementation MotoBLERouteLightItem
@end

@implementation MotoBLERouteLightsInput
- (instancetype)init {
  self = [super init];
  if (self) {
    _lights = @[];
  }
  return self;
}
@end

@implementation MotoBLEGhostRouteInput
- (instancetype)init {
  self = [super init];
  if (self) {
    // 非 clear 包的最小合法分块就是一块装全部点；clear 包这几个字段由
    // encodeGhostRoute: 强制改写成 0/1/0/0。
    _chunkCount = 1;
    _points = @[];
  }
  return self;
}
@end

@implementation MotoBLENavExtrasInput
@end

@implementation MotoBLERasterTileChunkInput
- (instancetype)init {
  self = [super init];
  if (self) {
    _mosaicWidth = moto::ble::kRasterMosaicSize;
    _mosaicHeight = moto::ble::kRasterMosaicSize;
    _pixelsPerMeterX100 = 57;
    _format = 1;
    _data = [NSData data];
  }
  return self;
}
@end

@interface MotoBLEDeviceCommand ()
@property(nonatomic, readwrite) uint16_t sequence;
@property(nonatomic, readwrite) BOOL ackRequested;
@property(nonatomic, readwrite) uint8_t kind;
@property(nonatomic, readwrite) uint16_t commandID;
@property(nonatomic, readwrite) uint8_t page;
@property(nonatomic, readwrite) uint16_t x;
@property(nonatomic, readwrite) uint16_t y;
@property(nonatomic, readwrite) uint32_t eventTimeMs;
@property(nonatomic, readwrite) int32_t browseLatitudeE6;
@property(nonatomic, readwrite) int32_t browseLongitudeE6;
@property(nonatomic, readwrite) uint32_t cameraToken;
@property(nonatomic, readwrite) uint8_t settingID;
@property(nonatomic, readwrite) int32_t settingValue;
@end

@implementation MotoBLEDeviceCommand
@end

@interface MotoBLETouchGesture ()
@property(nonatomic, readwrite) uint8_t kind;
@property(nonatomic, readwrite) uint8_t phase;
@property(nonatomic, readwrite) uint16_t x;
@property(nonatomic, readwrite) uint16_t y;
@property(nonatomic, readwrite) uint8_t scale;
@end

@implementation MotoBLETouchGesture
@end

@interface MotoBLEConnectionStatus ()
@property(nonatomic, readwrite) uint8_t role;
@property(nonatomic, readwrite) uint8_t state;
@property(nonatomic, readwrite) uint8_t minimumVersion;
@property(nonatomic, readwrite) uint8_t maximumVersion;
@property(nonatomic, readwrite) uint32_t capabilities;
@property(nonatomic, readwrite) uint32_t sessionID;
@property(nonatomic, readwrite) uint16_t maximumFrameSize;
@property(nonatomic, readwrite) uint16_t heartbeatIntervalMs;
@end

@implementation MotoBLEConnectionStatus
@end

@interface MotoBLEHeartbeat ()
@property(nonatomic, readwrite) uint32_t sessionID;
@end

@implementation MotoBLEHeartbeat
@end

@interface MotoBLEAcknowledgement ()
@property(nonatomic, readwrite) uint16_t acknowledgedSequence;
@property(nonatomic, readwrite) uint8_t status;
@end

@implementation MotoBLEAcknowledgement
@end

@interface MotoBLEInboundMessage ()
@property(nonatomic, readwrite) uint16_t sequence;
@property(nonatomic, readwrite) BOOL ackRequested;
@property(nonatomic, readwrite) BOOL complete;
@property(nonatomic, readwrite) BOOL duplicate;
@property(nonatomic, readwrite, nullable) MotoBLEConnectionStatus *connectionStatus;
@property(nonatomic, readwrite, nullable) MotoBLEHeartbeat *heartbeat;
@property(nonatomic, readwrite, nullable) MotoBLEAcknowledgement *acknowledgement;
@property(nonatomic, readwrite, nullable) MotoBLEDeviceCommand *deviceCommand;
@property(nonatomic, readwrite, nullable) MotoBLETouchGesture *touchGesture;
@property(nonatomic, readwrite) BOOL hasCapabilityExt;
@property(nonatomic, readwrite) uint32_t peerExtensions;
@end

@implementation MotoBLEInboundMessage
@end

@implementation MotoBLEProtocolCodec {
  void *_storage;
}

- (uint16_t)lastEncodedSequence {
  return static_cast<CodecStorage *>(_storage)->last_encoded_sequence;
}

+ (uint32_t)mediaArtworkCapability {
  return moto::ble::CapabilityMediaArtwork;
}

+ (uint32_t)aheadGuidanceCapability {
  return moto::ble::CapabilityAheadGuidance;
}

+ (uint32_t)displaySettingsCapability {
  return moto::ble::CapabilityDisplaySettings;
}

+ (uint32_t)navigationStyleCapability {
  return moto::ble::CapabilityNavigationStyle;
}

+ (uint32_t)bootLogoCapability {
  return moto::ble::CapabilityBootLogo;
}

+ (uint32_t)bootImageCapability {
  return moto::ble::CapabilityBootImage;
}

+ (uint32_t)displayCalibrationCapability {
  return moto::ble::CapabilityDisplayCalibration;
}

+ (uint32_t)deviceRebootCapability {
  return moto::ble::CapabilityDeviceReboot;
}

+ (uint32_t)deviceClockCapability {
  return moto::ble::CapabilityDeviceClock;
}

+ (uint32_t)speedStyleCapability {
  return moto::ble::CapabilitySpeedStyle;
}

+ (uint32_t)phoneNotificationCapability {
  return moto::ble::CapabilityPhoneNotification;
}

+ (uint32_t)noticeIconCapability {
  return moto::ble::CapabilityNoticeIcon;
}

+ (uint32_t)carouselCapability {
  return moto::ble::CapabilityCarousel;
}

+ (uint32_t)themeBackgroundCapability {
  return moto::ble::CapabilityThemeBackground;
}

+ (uint32_t)navFrameMirrorCapability {
  return moto::ble::CapabilityNavFrameMirror;
}

+ (uint32_t)deviceSettingsCapability {
  return moto::ble::CapabilityDeviceSettings;
}

+ (uint32_t)settingsPageCapability {
  return moto::ble::CapabilitySettingsPage;
}

+ (uint32_t)noticeHoldCapability {
  return moto::ble::CapabilityNoticeHold;
}

+ (uint32_t)notificationPageCapability {
  return moto::ble::CapabilityNotificationPage;
}

+ (uint32_t)navigationThemeGtaCapability {
  return moto::ble::CapabilityNavigationThemeGta;
}

// T3 扩展能力位：0x29 CapabilityExt 的 u32 extensions，编号从 bit0 重新起算
// （ble_protocol.hpp:391-406）。这些位不在 ConnectionStatus.capabilities 里，
// 只有设备回送 CapabilityExt 之后才可以按位取用。
+ (uint32_t)routeCamerasExtension {
  return moto::ble::CapabilityExtRouteCameras;  // hpp:393 bit0
}

+ (uint32_t)routeLightsExtension {
  return moto::ble::CapabilityExtRouteLights;  // hpp:395 bit1
}

+ (uint32_t)mapSceneFeaturesExtension {
  return moto::ble::CapabilityExtMapSceneFeatures;  // hpp:397 bit2
}

+ (uint32_t)ghostRouteExtension {
  return moto::ble::CapabilityExtGhostRoute;  // hpp:399 bit3
}

+ (uint32_t)navExtrasExtension {
  return moto::ble::CapabilityExtNavExtras;  // hpp:402 bit4
}

+ (uint32_t)aheadLaneGroupsExtension {
  return moto::ble::CapabilityExtAheadLaneGroups;  // hpp:404 bit5
}

+ (uint32_t)rasterTilesExtension {
  return moto::ble::CapabilityExtRasterTiles;
}

+ (uint32_t)knownCapabilityExtensions {
  return moto::ble::kKnownCapabilityExt;  // hpp:408-411
}

// 容量与取值下限：与上面 encode 分支里的拒绝判据同源（hpp:63-78），调用方按它们
// 截断，避免整条消息因为多一个点被 validator 丢掉。
+ (NSUInteger)maximumRouteCameras {
  return moto::ble::kMaxRouteCameras;  // hpp:63
}

+ (NSUInteger)maximumRouteLights {
  return moto::ble::kMaxRouteLights;  // hpp:64
}

+ (NSUInteger)maximumGhostPointsPerChunk {
  return moto::ble::kMaxGhostPointsPerChunk;  // hpp:70
}

+ (NSUInteger)maximumGhostPointsTotal {
  return moto::ble::kMaxGhostPointsTotal;  // hpp:71
}

+ (uint8_t)maximumFasterMin {
  return moto::ble::kMaxFasterMin;  // hpp:73
}

+ (uint32_t)minimumArrivalUnixS {
  return moto::ble::kMinArrivalUnixS;  // hpp:78
}

+ (uint8_t)maximumCameraKind {
  return static_cast<uint8_t>(moto::ble::CameraKind::Other);  // hpp:702-709
}

+ (double)maximumRouteOffsetMetres {
  return static_cast<double>(kBridgeMaximumU24);  // 与 ValidRouteOffsetM 同源
}

+ (uint32_t)cameraPreRecordingCapability {
  return moto::ble::CapabilityCameraPreRecording;
}

+ (uint32_t)actionCameraCapability {
  return moto::ble::CapabilityActionCamera;
}

+ (uint8_t)cameraStartRecordingCommand {
  return static_cast<uint8_t>(moto::ble::DeviceCommandKind::CameraStartRecording);
}

+ (uint8_t)cameraStopRecordingCommand {
  return static_cast<uint8_t>(moto::ble::DeviceCommandKind::CameraStopRecording);
}

+ (uint8_t)unknownCameraBatteryPercent {
  return moto::ble::kUnknownCameraBatteryPercent;
}

+ (uint32_t)unknownCameraElapsedSeconds {
  return moto::ble::kUnknownCameraElapsedSeconds;
}

+ (NSString *)serviceUUIDString {
  return [NSString stringWithUTF8String:moto::ble::kServiceUuid];
}

+ (NSString *)phoneToDeviceUUIDString {
  return [NSString stringWithUTF8String:moto::ble::kPhoneToDeviceUuid];
}

+ (NSString *)deviceToPhoneUUIDString {
  return [NSString stringWithUTF8String:moto::ble::kDeviceToPhoneUuid];
}

- (instancetype)initWithMaximumFrameSize:(NSUInteger)maximumFrameSize {
  self = [super init];
  if (self) {
    _storage = new CodecStorage(maximumFrameSize);
  }
  return self;
}

- (void)setMaximumFrameSize:(NSUInteger)maximumFrameSize {
  auto *storage = static_cast<CodecStorage *>(_storage);
  storage->maximum_frame_size = std::clamp<std::size_t>(
      maximumFrameSize, moto::ble::kFrameOverhead + 1,
      moto::ble::kMaxBleAttributeValueSize);
}

- (void)resetInboundState {
  auto *storage = static_cast<CodecStorage *>(_storage);
  storage->reassembler.reset();
}

- (void)dealloc {
  delete static_cast<CodecStorage *>(_storage);
}

- (NSArray<NSData *> *)encodePhoneStartingWithSessionID:(uint32_t)sessionID
                                                   error:(NSError **)error {
  auto *storage = static_cast<CodecStorage *>(_storage);
  const auto status = PhoneConnectionStatus(
      storage, moto::ble::ConnectionState::Starting, sessionID);
  return EncodeMessage(storage, moto::ble::Message{status}, 0, error);
}

- (NSArray<NSData *> *)encodePhoneReadyWithSessionID:(uint32_t)sessionID
                                                error:(NSError **)error {
  auto *storage = static_cast<CodecStorage *>(_storage);
  const auto status = PhoneConnectionStatus(
      storage, moto::ble::ConnectionState::Ready, sessionID);
  return EncodeMessage(storage, moto::ble::Message{status}, 0, error);
}

- (NSArray<NSData *> *)encodeHeartbeatWithSessionID:(uint32_t)sessionID
                                         monotonicMs:(uint32_t)monotonicMs
                                        displayPages:(int16_t)displayPages
                                               error:(NSError **)error {
  auto *storage = static_cast<CodecStorage *>(_storage);
  moto::ble::Heartbeat heartbeat;
  heartbeat.session_id = sessionID;
  heartbeat.monotonic_ms = monotonicMs;
  heartbeat.status_flags = displayPages < 0 ? 0 :
      moto::ble::kDisplayPageOrderPresent | static_cast<std::uint16_t>(displayPages);
  return EncodeMessage(storage, moto::ble::Message{heartbeat}, 0, error);
}

- (NSArray<NSData *> *)encodeAckForSequence:(uint16_t)sequence
                                     status:(uint8_t)status
                                  commandID:(uint16_t)commandID
                                      error:(NSError **)error {
  auto *storage = static_cast<CodecStorage *>(_storage);
  moto::ble::Ack ack;
  ack.acknowledged_sequence = sequence;
  ack.status = static_cast<moto::ble::AckStatus>(status);
  ack.command_id = commandID;
  return EncodeMessage(storage, moto::ble::Message{ack}, 0, error);
}

- (NSArray<NSData *> *)encodeNavigationSnapshot:(MotoBLENavigationSnapshotInput *)input
                                            error:(NSError **)error {
  auto *storage = static_cast<CodecStorage *>(_storage);
  const moto::ble::NavigationSnapshot snapshot = SnapshotFromInput(input);
  return EncodeMessage(storage, moto::ble::Message{snapshot}, 0, error);
}

- (NSArray<NSData *> *)encodeZoneState:(MotoBLEZoneStateInput *)input
                                 error:(NSError **)error {
  auto *storage = static_cast<CodecStorage *>(_storage);
  return EncodeMessage(storage, moto::ble::Message{ZoneStateFromInput(input)},
                       0, error);
}

- (NSArray<NSData *> *)encodePhoneNotification:
                           (MotoBLEPhoneNotificationInput *)input
                                         error:(NSError **)error {
  auto *storage = static_cast<CodecStorage *>(_storage);
  return EncodeMessage(storage,
                       moto::ble::Message{PhoneNotificationFromInput(input)}, 0,
                       error);
}

- (NSArray<NSData *> *)encodeNoticeIconChunkWithToken:(uint32_t)token
                                               offset:(uint32_t)offset
                                           totalBytes:(uint32_t)totalBytes
                                                 data:(NSData *)data
                                                error:(NSError **)error {
  auto *storage = static_cast<CodecStorage *>(_storage);
  return EncodeMessage(
      storage,
      moto::ble::Message{NoticeIconFromParts(token, offset, totalBytes, data)},
      0, error);
}

- (NSArray<NSData *> *)encodeCarouselAsset:(MotoBLECarouselAssetInput *)input
                                     error:(NSError **)error {
  auto *storage = static_cast<CodecStorage *>(_storage);
  return EncodeMessage(storage,
                       moto::ble::Message{CarouselFromParts(input)}, 0, error);
}

- (NSArray<NSData *> *)encodeCustomAssetChunk:(MotoBLECustomAssetInput *)input
                                        error:(NSError **)error {
  auto *storage = static_cast<CodecStorage *>(_storage);
  return EncodeMessage(storage,
                       moto::ble::Message{CustomAssetFromParts(input)}, 0, error);
}

- (NSArray<NSData *> *)encodeThemeBackgroundChunkWithToken:(uint32_t)token
                                                     theme:(uint8_t)theme
                                                      mode:(uint8_t)mode
                                                     color:(uint16_t)color
                                                    offset:(uint32_t)offset
                                                totalBytes:(uint32_t)totalBytes
                                                      data:(NSData *)data
                                                     error:(NSError **)error {
  auto *storage = static_cast<CodecStorage *>(_storage);
  return EncodeMessage(
      storage,
      moto::ble::Message{ThemeBackgroundFromParts(token, theme, mode, color,
                                                  offset, totalBytes, data)},
      0, error);
}

- (NSArray<NSData *> *)encodeNavFrameChunkWithFrameID:(uint32_t)frameID
                                                offset:(uint32_t)offset
                                            totalBytes:(uint32_t)totalBytes
                                                 width:(uint16_t)width
                                                height:(uint16_t)height
                                                format:(uint8_t)format
                                                 flags:(uint8_t)flags
                                                  data:(NSData *)data
                                                 error:(NSError **)error {
  auto *storage = static_cast<CodecStorage *>(_storage);
  moto::ble::NavFrameChunk chunk;
  chunk.frame_id = frameID;
  chunk.offset = offset;
  chunk.total_bytes = totalBytes;
  chunk.width = width;
  chunk.height = height;
  chunk.format = format;
  chunk.flags = flags;
  if (data.length > 0) {
    const auto *bytes = static_cast<const uint8_t *>(data.bytes);
    chunk.data.assign(bytes, bytes + data.length);
  }
  return EncodeMessage(storage, moto::ble::Message{chunk}, 0, error);
}

- (NSArray<NSData *> *)encodeRouteGeometryFromSnapshot:(MotoNavCoreSnapshot *)input
                                                   error:(NSError **)error {
  if (!input.hasRouteView || input.routeViewPoints.count == 0 ||
      input.routeID.length == 0) {
    return @[];
  }
  auto *storage = static_cast<CodecStorage *>(_storage);
  moto::ble::RouteGeometry geometry;
  geometry.route_token = moto::ble::route_token(input.routeID.UTF8String ?: "");
  geometry.route_generation = input.routeGeneration;
  geometry.total_point_count = static_cast<std::uint16_t>(
      std::min<NSUInteger>(input.routeViewPoints.count,
                           moto::ble::kMaxRoutePointsPerChunk));
  geometry.view_origin = {
      CoordinateE6(input.routeViewOriginLatitudeDeg),
      CoordinateE6(input.routeViewOriginLongitudeDeg)};
  geometry.points.reserve(geometry.total_point_count);
  for (NSUInteger index = 0; index < geometry.total_point_count; ++index) {
    MotoNavPointValue *point = input.routeViewPoints[index];
    geometry.points.push_back(
        {CoordinateE6(point.latitudeDeg), CoordinateE6(point.longitudeDeg)});
  }
  return EncodeMessage(storage, moto::ble::Message{geometry}, 0, error);
}

- (NSArray<NSData *> *)encodeMediaState:(MotoBLEMediaStateInput *)input
                                  error:(NSError **)error {
  auto *storage = static_cast<CodecStorage *>(_storage);
  return EncodeMessage(storage,
                       moto::ble::Message{MediaStateFromInput(input)},
                       0, error);
}

- (NSArray<NSData *> *)encodeMediaLyrics:(MotoBLEMediaLyricsInput *)input
                                   error:(NSError **)error {
  auto *storage = static_cast<CodecStorage *>(_storage);
  return EncodeMessage(storage,
                       moto::ble::Message{MediaLyricsFromInput(input)},
                       0, error);
}

- (NSArray<NSData *> *)encodeThemeStyle:(MotoBLEThemeStyleInput *)input
                                  error:(NSError **)error {
  moto::ble::ThemeStyle style;
  style.theme = input.theme;
  style.flags = static_cast<std::uint8_t>(
      (input.speedBorderEnabled ? moto::ble::kThemeSpeedBorderFlag : 0U) |
      (input.resetToDefault ? moto::ble::kThemeStyleResetFlag : 0U) |
      (input.branchRoadExplicit ? moto::ble::kThemeStyleBranchRoadSetFlag : 0U));
  style.position_border_px = input.positionBorderPx;
  style.speed_border_px = input.speedBorderPx;
  style.progress_arc = input.progressArc & 0xFFFFFFU;
  style.road_name = input.roadName & 0xFFFFFFU;
  style.route = input.route & 0xFFFFFFU;
  style.road_net = input.roadNet & 0xFFFFFFU;
  style.maneuver = input.maneuver & 0xFFFFFFU;
  style.remain_distance = input.remainDistance & 0xFFFFFFU;
  style.position_marker = input.positionMarker & 0xFFFFFFU;
  style.position_border = input.positionBorder & 0xFFFFFFU;
  style.speed = input.speed & 0xFFFFFFU;
  style.speed_border = input.speedBorder & 0xFFFFFFU;
  style.progress_arc_px = input.progressArcPx;
  style.progress_border_px = input.progressBorderPx;
  style.progress_border = input.progressBorder & 0xFFFFFFU;
  style.maneuver_size = input.maneuverSize;
  style.remain_size = input.remainSize;
  style.time_format = input.timeFormat;
  style.time_size = input.timeSize;
  style.time_color = input.timeColor & 0xFFFFFFU;
  style.progress_arc_pos = input.progressArcPos;
  style.speed_size = input.speedSize;
  style.road_name_size = input.roadNameSize;
  style.hide_mask = input.hideMask;
  style.arc_dot_px = input.arcDotPx;
  style.arc_margin_px = input.arcMarginPx;
  style.arc_dot_color = input.arcDotColor & 0xFFFFFFU;
  style.map_block = input.mapBlock & 0xFFFFFFU;
  style.map_park = input.mapPark & 0xFFFFFFU;
  style.map_water = input.mapWater & 0xFFFFFFU;
  style.route_shadow = input.routeShadow & 0xFFFFFFU;
  style.remain_border_px = input.remainBorderPx;
  style.remain_border = input.remainBorder & 0xFFFFFFU;
  style.network_mode = input.networkMode;
  style.buildings_mode = input.buildingsMode;
  style.branch_road_pct = input.branchRoadPct;
  style.map_minimal = input.mapMinimal;
  // v9：手机端元素位置微调（下标 = hideMask 位）。缺项按 0，越界钳到 ±80，
  // 与固件 phone_nav_bridge 的钳位保持一致。
  for (std::uint8_t i = 0; i < moto::ble::kThemeStyleElementCount; ++i) {
    const NSInteger dx = i < input.elemDx.count ? input.elemDx[i].integerValue : 0;
    const NSInteger dy = i < input.elemDy.count ? input.elemDy[i].integerValue : 0;
    style.elem_dx[i] = static_cast<std::int8_t>(dx < -80 ? -80 : (dx > 80 ? 80 : dx));
    style.elem_dy[i] = static_cast<std::int8_t>(dy < -80 ? -80 : (dy > 80 ? 80 : dy));
  }
  return EncodeMessage(static_cast<CodecStorage *>(_storage),
                       moto::ble::Message{style},
                       0, error);
}

- (NSArray<NSData *> *)encodeArtworkForTrack:(uint32_t)track
                                    firstRow:(uint8_t)firstRow
                                      pixels:(NSData *)pixels
                                       error:(NSError **)error {
  moto::ble::MediaArtwork chunk;
  chunk.track_token = track;
  chunk.first_row = firstRow;
  if (pixels.length > 0) {
    const auto *bytes = static_cast<const uint8_t *>(pixels.bytes);
    chunk.pixels.assign(bytes, bytes + pixels.length);
  }
  return EncodeMessage(static_cast<CodecStorage *>(_storage),
                       moto::ble::Message{std::move(chunk)}, 0, error);
}

- (NSArray<NSData *> *)encodeDisplaySettingsWithBrightness:(uint8_t)brightness
                                                  pageOrder:(uint16_t)pageOrder
                                                      error:(NSError **)error {
  const moto::ble::DisplaySettings settings{brightness, pageOrder};
  return EncodeMessage(static_cast<CodecStorage *>(_storage),
                       moto::ble::Message{settings}, 0, error);
}

- (NSArray<NSData *> *)encodeDisplaySettingsWithBrightness:(uint8_t)brightness
                                                  pageOrder:(uint16_t)pageOrder
                                                   navStyle:(uint8_t)navStyle
                                                      error:(NSError **)error {
  moto::ble::DisplaySettings settings;
  settings.brightness_percent = brightness;
  settings.page_order = pageOrder;
  settings.nav_style = navStyle;
  settings.has_nav_style = true;
  return EncodeMessage(static_cast<CodecStorage *>(_storage),
                       moto::ble::Message{settings}, 0, error);
}

- (NSArray<NSData *> *)encodeDisplaySettingsWithBrightness:(uint8_t)brightness
                                                  pageOrder:(uint16_t)pageOrder
                                                   navStyle:(uint8_t)navStyle
                                                   bootLogo:(uint8_t)bootLogo
                                                      error:(NSError **)error {
  moto::ble::DisplaySettings settings;
  settings.brightness_percent = brightness;
  settings.page_order = pageOrder;
  settings.nav_style = navStyle;
  settings.has_nav_style = true;
  settings.boot_logo = bootLogo;
  settings.has_boot_logo = true;
  return EncodeMessage(static_cast<CodecStorage *>(_storage),
                       moto::ble::Message{settings}, 0, error);
}

- (NSArray<NSData *> *)encodeDisplaySettingsWithBrightness:(uint8_t)brightness
                                                  pageOrder:(uint16_t)pageOrder
                                                   navStyle:(uint8_t)navStyle
                                                   bootLogo:(uint8_t)bootLogo
                                          rotationTenthsDeg:(int16_t)rotationTenthsDeg
                                                    offsetX:(int8_t)offsetX
                                                    offsetY:(int8_t)offsetY
                                                      error:(NSError **)error {
  moto::ble::DisplaySettings settings;
  settings.brightness_percent = brightness;
  settings.page_order = pageOrder;
  settings.nav_style = navStyle;
  settings.has_nav_style = true;
  settings.boot_logo = bootLogo;
  settings.has_boot_logo = true;
  settings.rotation_tenths_deg = rotationTenthsDeg;
  settings.offset_x = offsetX;
  settings.offset_y = offsetY;
  settings.has_calibration = true;
  return EncodeMessage(static_cast<CodecStorage *>(_storage),
                       moto::ble::Message{settings}, 0, error);
}

- (NSArray<NSData *> *)encodeDisplaySettingsWithBrightness:(uint8_t)brightness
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
                                                      error:(NSError **)error {
  moto::ble::DisplaySettings settings;
  settings.brightness_percent = brightness;
  settings.page_order = pageOrder;
  settings.nav_style = navStyle;
  settings.has_nav_style = true;
  settings.boot_logo = bootLogo;
  settings.has_boot_logo = true;
  settings.rotation_tenths_deg = rotationTenthsDeg;
  settings.offset_x = offsetX;
  settings.offset_y = offsetY;
  settings.has_calibration = true;
  settings.reboot = reboot;
  settings.has_reboot = true;
  settings.clock_unix = clockUnix;
  settings.has_clock = clockUnix != 0U;
  settings.speed_show_kph = speedShowKph;
  settings.speed_color_kph = speedColorKph;
  settings.speed_color_rgb565 = speedColor565;
  settings.has_speed_style = clockUnix != 0U && speedShowKph != 0U;
  // The hold time sits after the speed-style block, so it needs that block too.
  settings.notice_hold_ms = noticeHoldMs;
  settings.has_notice_hold = settings.has_speed_style && noticeHoldMs != 0U;
  // 仅支持 CapabilityDeviceSettings 的固件接收尾部设置块。
  settings.amap_mirror_enabled = amapMirrorEnabled;
  settings.page_swipe_mode = pageSwipeMode;
  settings.has_device_settings = includeDeviceSettings;
  // 设置页同步块紧随设备设置块，仅新固件（CapabilitySettingsPage）解析。
  settings.settings_page_enabled = settingsPageEnabled;
  settings.travel_mode = travelMode;
  settings.has_settings_page = includeSettingsPage;
  return EncodeMessage(static_cast<CodecStorage *>(_storage),
                       moto::ble::Message{settings}, 0, error);
}

- (NSArray<NSData *> *)encodeActionCameraState:(MotoBLEActionCameraStateInput *)input
                                         error:(NSError **)error {
  return EncodeMessage(static_cast<CodecStorage *>(_storage),
                       moto::ble::Message{ActionCameraStateFromInput(input)},
                       0, error);
}

- (NSArray<NSData *> *)encodeBootImageWithOffset:(uint32_t)offset
                                      totalBytes:(uint32_t)totalBytes
                                            data:(NSData *)data
                                           error:(NSError **)error {
  moto::ble::BootImageChunk chunk;
  chunk.offset = offset;
  chunk.total_bytes = totalBytes;
  const auto *bytes = static_cast<const uint8_t *>(data.bytes);
  chunk.data.assign(bytes, bytes + data.length);
  return EncodeMessage(static_cast<CodecStorage *>(_storage),
                       moto::ble::Message{std::move(chunk)}, 0, error);
}

- (NSArray<NSData *> *)encodeTransportModeChannel:(uint8_t)channel
                                             ssid:(NSString *)ssid
                                         password:(NSString *)password
                                            error:(NSError **)error {
  moto::ble::TransportModeCommand command;
  command.channel = channel == 1 ? moto::ble::TransportChannel::Wifi
                                 : moto::ble::TransportChannel::Ble;
  const char *ssidBytes = ssid.UTF8String;
  const char *passwordBytes = password.UTF8String;
  command.ssid.assign(ssidBytes != nullptr ? ssidBytes : "");
  command.password.assign(passwordBytes != nullptr ? passwordBytes : "");
  return EncodeMessage(static_cast<CodecStorage *>(_storage),
                       moto::ble::Message{std::move(command)},
                       moto::ble::AckRequested, error);
}

- (NSArray<NSData *> *)encodeFaceSettingsMask:(uint16_t)mask
                                        error:(NSError **)error {
  moto::ble::FaceSettings settings;
  settings.mask = mask & 0x1FF;
  return EncodeMessage(static_cast<CodecStorage *>(_storage),
                       moto::ble::Message{settings},
                       moto::ble::AckRequested, error);
}

- (NSArray<NSData *> *)encodeWeatherInfoCond:(uint8_t)cond
                                       tempC:(int8_t)tempC
                                      feelsC:(int8_t)feelsC
                                       highC:(int8_t)highC
                                        lowC:(int8_t)lowC
                                 pageEnabled:(uint8_t)pageEnabled
                                        ageS:(uint32_t)ageS
                                        city:(NSString *)city
                                       error:(NSError **)error {
  moto::ble::WeatherInfo info;
  info.cond = cond > moto::ble::kWeatherCondMax ? 0 : cond;
  info.temp_c = tempC;
  info.feels_c = feelsC;
  info.high_c = highC;
  info.low_c = lowC;
  info.page_enabled = pageEnabled != 0 ? 1 : 0;
  info.age_s = ageS;
  const char *cityBytes = city.UTF8String;
  info.city.assign(cityBytes != nullptr ? cityBytes : "");
  return EncodeMessage(static_cast<CodecStorage *>(_storage),
                       moto::ble::Message{std::move(info)},
                       moto::ble::AckRequested, error);
}

- (NSArray<NSData *> *)encodeObdInfoFlags:(uint16_t)flags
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
                                      error:(NSError **)error {
  moto::ble::ObdInfo info;
  info.flags = flags;
  info.connected = connected != 0 ? 1 : 0;
  info.rpm = rpm;
  info.speed_kph = speedKph;
  info.coolant_c = coolantC;
  info.intake_c = intakeC;
  info.throttle_pct = throttlePct;
  info.load_pct = loadPct;
  info.map_kpa = mapKpa;
  info.battery_mv = batteryMv;
  info.fuel_pct = fuelPct;
  info.fuel_rate_lph = fuelRateLph;
  info.ambient_c = ambientC;
  info.odometer_km = odometerKm;
  info.dtc_count = dtcCount;
  info.mil = mil;
  info.fuel_type = fuelType;
  info.trip_km = tripKm;
  return EncodeMessage(static_cast<CodecStorage *>(_storage),
                       moto::ble::Message{std::move(info)},
                       moto::ble::AckRequested, error);
}

- (NSArray<NSData *> *)encodeLyricStyleSize:(uint8_t)size
                                 currentRGB:(uint32_t)currentRGB
                                    nextRGB:(uint32_t)nextRGB
                                 currentOpa:(uint8_t)currentOpa
                                    nextOpa:(uint8_t)nextOpa
                                    tiltDeg:(uint8_t)tiltDeg
                                      gapPx:(uint8_t)gapPx
                                   showNext:(uint8_t)showNext
                                      error:(NSError **)error {
  // 全部先钳到协议合法区间再交给编码器：这里越界是滑杆/取色器的输入问题，
  // 不该升级成一次「传输失败」触发重连。
  moto::ble::LyricStyle style;
  style.size = size > moto::ble::kLyricSizeMax ? moto::ble::kLyricSizeMax : size;
  style.current_rgb = currentRGB & 0xFFFFFFU;
  style.next_rgb = nextRGB & 0xFFFFFFU;
  style.current_opa = ClampLyricOpa(currentOpa);
  style.next_opa = ClampLyricOpa(nextOpa);
  style.tilt_deg = tiltDeg > moto::ble::kLyricTiltDegMax ? moto::ble::kLyricTiltDegMax : tiltDeg;
  style.gap_px = gapPx > moto::ble::kLyricGapPxMax ? moto::ble::kLyricGapPxMax : gapPx;
  style.flags = static_cast<std::uint8_t>(
      showNext != 0 ? moto::ble::kLyricFlagShowNext : 0);
  return EncodeMessage(static_cast<CodecStorage *>(_storage),
                       moto::ble::Message{style},
                       moto::ble::AckRequested, error);
}

- (NSArray<NSData *> *)encodeMapScene:(MotoBLEMapSceneInput *)input
                                 error:(NSError **)error {
  auto *storage = static_cast<CodecStorage *>(_storage);
  return EncodeMessage(storage,
                       moto::ble::Message{MapSceneFromInput(input)},
                       moto::ble::AckRequested, error);
}

- (NSData *)encodeMapScenePayloadForTesting:(MotoBLEMapSceneInput *)input
                                       error:(NSError **)error {
  const auto payload =
      moto::ble::encode_message(moto::ble::Message{MapSceneFromInput(input)});
  if (!payload.ok()) {
    if (error != nullptr) *error = ProtocolError(payload.error, payload.offset);
    return nil;
  }
  return [NSData dataWithBytes:payload.value.data() length:payload.value.size()];
}

- (NSArray<NSData *> *)encodeAheadGuidance:(MotoBLEAheadGuidanceInput *)input
                                      error:(NSError **)error {
  auto *storage = static_cast<CodecStorage *>(_storage);
  return EncodeMessage(storage,
                       moto::ble::Message{AheadGuidanceFromInput(input)}, 0,
                       error);
}

// ---- T3 扩展（0x29..0x2D）编码入口 ----
// 五条消息的二进制拼接全部由 moto::ble::encode_message 完成（见上面的
// EncodeMessage），这里只做 ObjC 输入 → shared 结构体成员的映射与入参闸门。

- (NSArray<NSData *> *)encodeCapabilityExt:(MotoBLECapabilityExtInput *)input
                                              error:(NSError **)error {
  // ble_protocol.hpp:415-422
  //   struct CapabilityExt {
  //     EndpointRole role = EndpointRole::Phone;
  //     std::uint32_t extensions = 0;
  //   };
  moto::ble::CapabilityExt ext;
  // 手机先发是协商的前提：固件只在收到 role=Phone 的本消息后才回送自己的
  // extensions（ble-navigation-v1.md:525-529），且 role 必须落在
  // EndpointRole::Phone/Device 之内（ble_protocol.cpp:956-960）。
  ext.role = moto::ble::EndpointRole::Phone;
  ext.extensions = static_cast<std::uint32_t>(input.extensions);
  return EncodeMessage(static_cast<CodecStorage *>(_storage),
                       moto::ble::Message{ext}, 0, error);
}

- (NSArray<NSData *> *)encodeRouteCameras:(MotoBLERouteCamerasInput *)input
                                             error:(NSError **)error {
  // ble_protocol.hpp:711-739
  //   struct RouteCamera {
  //     CameraKind kind = CameraKind::Other;
  //     std::uint8_t limit_kph = 0;
  //     std::uint32_t route_offset_m = 0;
  //     GeoPointE6 position;
  //   };
  //   struct RouteCameras {
  //     CoordinateSystem coordinate_system = CoordinateSystem::Gcj02;
  //     std::uint32_t route_token = 0;
  //     std::uint32_t route_generation = 0;
  //     std::vector<RouteCamera> cameras;
  //   };
  if (input.routeToken == 0 || input.routeGeneration == 0) {
    // 固件对 token/generation 为 0 或与当前快照不同代的整条消息直接丢弃
    // （ble_protocol.cpp:966-968），所以没有路线时根本不该发这条消息。
    if (error != nullptr) {
      *error = InputError(moto::ble::Error::OutOfRange,
                          @"route cameras needs the snapshot's token/generation");
    }
    return nil;
  }
  if (input.cameras.count > moto::ble::kMaxRouteCameras) {
    if (error != nullptr) {
      *error = InputError(moto::ble::Error::TooManyItems,
                          @"route cameras count exceeds kMaxRouteCameras(16)");
    }
    return nil;
  }
  moto::ble::RouteCameras message;
  message.coordinate_system = moto::ble::CoordinateSystem::Gcj02;
  message.route_token = input.routeToken;
  message.route_generation = input.routeGeneration;
  message.cameras.reserve(input.cameras.count);
  for (MotoBLECameraItem *item in input.cameras) {
    if (item.kind > static_cast<uint8_t>(moto::ble::CameraKind::Other)) {
      if (error != nullptr) {
        *error = InputError(moto::ble::Error::InvalidEnum,
                            @"camera kind must be 0..5 (CameraKind)");
      }
      return nil;
    }
    if (item.limitKPH > 0xFFU) {
      if (error != nullptr) {
        *error = InputError(moto::ble::Error::OutOfRange,
                            @"camera limit_kph does not fit in u8");
      }
      return nil;
    }
    std::uint32_t offset_m = 0;
    if (!ValidRouteOffsetM(item.routeOffsetM, offset_m)) {
      if (error != nullptr) {
        *error = InputError(moto::ble::Error::OutOfRange,
                            @"camera route_offset_m must be finite and <= u24");
      }
      return nil;
    }
    if (!ValidDegrees(item.latitudeDeg, item.longitudeDeg)) {
      if (error != nullptr) {
        *error = InputError(moto::ble::Error::OutOfRange,
                            @"camera position is not a finite GCJ-02 degree pair");
      }
      return nil;
    }
    moto::ble::RouteCamera camera;
    camera.kind = static_cast<moto::ble::CameraKind>(item.kind);
    camera.limit_kph = static_cast<std::uint8_t>(item.limitKPH);
    camera.route_offset_m = offset_m;
    camera.position = {CoordinateE6(item.latitudeDeg),
                       CoordinateE6(item.longitudeDeg)};
    message.cameras.push_back(camera);
  }
  return EncodeMessage(static_cast<CodecStorage *>(_storage),
                       moto::ble::Message{std::move(message)}, 0, error);
}

- (NSArray<NSData *> *)encodeRouteLights:(MotoBLERouteLightsInput *)input
                                            error:(NSError **)error {
  // ble_protocol.hpp:744-769
  //   struct RouteLight {
  //     std::uint32_t route_offset_m = 0;
  //     GeoPointE6 position;  // 绝对 GCJ-02
  //   };
  //   struct RouteLights {
  //     CoordinateSystem coordinate_system = CoordinateSystem::Gcj02;
  //     std::uint32_t route_token = 0;
  //     std::uint32_t route_generation = 0;
  //     std::uint16_t lights_ahead = 0;
  //     std::vector<RouteLight> lights;
  //   };
  if (input.routeToken == 0 || input.routeGeneration == 0) {
    if (error != nullptr) {
      *error = InputError(moto::ble::Error::OutOfRange,
                          @"route lights needs the snapshot's token/generation");
    }
    return nil;
  }
  if (input.lights.count > moto::ble::kMaxRouteLights) {
    if (error != nullptr) {
      *error = InputError(moto::ble::Error::TooManyItems,
                          @"route lights count exceeds kMaxRouteLights(32)");
    }
    return nil;
  }
  moto::ble::RouteLights message;
  message.coordinate_system = moto::ble::CoordinateSystem::Gcj02;
  message.route_token = input.routeToken;
  message.route_generation = input.routeGeneration;
  message.lights_ahead = input.lightsAhead;
  message.lights.reserve(input.lights.count);
  for (MotoBLERouteLightItem *item in input.lights) {
    std::uint32_t offset_m = 0;
    if (!ValidRouteOffsetM(item.routeOffsetM, offset_m)) {
      if (error != nullptr) {
        *error = InputError(moto::ble::Error::OutOfRange,
                            @"light route_offset_m must be finite and <= u24");
      }
      return nil;
    }
    if (!ValidDegrees(item.latitudeDeg, item.longitudeDeg)) {
      if (error != nullptr) {
        *error = InputError(moto::ble::Error::OutOfRange,
                            @"light position is not a finite GCJ-02 degree pair");
      }
      return nil;
    }
    moto::ble::RouteLight light;
    light.route_offset_m = offset_m;
    light.position = {CoordinateE6(item.latitudeDeg),
                      CoordinateE6(item.longitudeDeg)};
    message.lights.push_back(light);
  }
  return EncodeMessage(static_cast<CodecStorage *>(_storage),
                       moto::ble::Message{std::move(message)}, 0, error);
}

- (NSArray<NSData *> *)encodeGhostRoute:(MotoBLEGhostRouteInput *)input
                                           error:(NSError **)error {
  // ble_protocol.hpp:774-795
  //   struct GhostRoute {
  //     CoordinateSystem coordinate_system = CoordinateSystem::Gcj02;
  //     std::uint32_t ghost_token = 0;
  //     std::uint8_t flags = 0;
  //     std::uint16_t chunk_index = 0;
  //     std::uint16_t chunk_count = 1;
  //     std::uint16_t first_point_index = 0;
  //     std::uint16_t total_point_count = 0;
  //     GeoPointE6 view_origin;
  //     std::vector<GeoPointE6> points;
  //   };
  moto::ble::GhostRoute message;
  message.coordinate_system = moto::ble::CoordinateSystem::Gcj02;
  // 两种包在线上都要带 view_origin，所以先统一判一次：非有限的 double 转 E6
  // 是未定义行为，绝不能带着 NaN 进 CoordinateE6。
  if (!ValidDegrees(input.viewOriginLatitudeDeg, input.viewOriginLongitudeDeg)) {
    if (error != nullptr) {
      *error = InputError(moto::ble::Error::OutOfRange,
                          @"ghost view_origin is not a finite GCJ-02 degree pair");
    }
    return nil;
  }
  if (input.clear) {
    // 清空包（原版 `#o`）：ble_protocol.cpp:1010-1017 要求 ghost_token/chunk_index/
    // first_point_index/total_point_count 全为 0、chunk_count = 1、points 为空。
    if (input.points.count != 0 || input.totalPointCount != 0 ||
        input.chunkIndex != 0 || input.chunkCount != 1 ||
        input.firstPointIndex != 0 || input.ghostToken != 0) {
      if (error != nullptr) {
        *error = InputError(moto::ble::Error::OutOfRange,
                            @"ghost clear packet must carry zero point counts");
      }
      return nil;
    }
    message.ghost_token = 0;
    message.flags = moto::ble::kGhostRouteClear;  // hpp:797 bit0
    message.chunk_index = 0;
    message.chunk_count = 1;
    message.first_point_index = 0;
    message.total_point_count = 0;
    message.view_origin = {CoordinateE6(input.viewOriginLatitudeDeg),
                           CoordinateE6(input.viewOriginLongitudeDeg)};
    return EncodeMessage(static_cast<CodecStorage *>(_storage),
                         moto::ble::Message{std::move(message)}, 0, error);
  }

  // 非清空包：分块规则与 RouteGeometry 完全一致，逐条对齐
  // ble_protocol.cpp:1019-1046，任何一条不满足就整块拒绝——固件对失配块
  // 直接 InvalidState 并丢掉整个 staging，半截 ghost 永远不该出门。
  const std::size_t point_count = input.points.count;
  if (input.ghostToken == 0 || input.chunkCount == 0 ||
      input.chunkIndex >= input.chunkCount) {
    if (error != nullptr) {
      *error = InputError(moto::ble::Error::OutOfRange,
                          @"ghost token/chunk_index/chunk_count is invalid");
    }
    return nil;
  }
  if (input.totalPointCount < 2 ||
      input.totalPointCount > moto::ble::kMaxGhostPointsTotal) {
    if (error != nullptr) {
      *error = InputError(moto::ble::Error::OutOfRange,
                          @"ghost total_point_count must be 2..6000");
    }
    return nil;
  }
  if (input.chunkCount > input.totalPointCount ||
      input.firstPointIndex > input.totalPointCount || point_count == 0 ||
      point_count > moto::ble::kMaxGhostPointsPerChunk ||
      static_cast<std::size_t>(input.firstPointIndex) + point_count >
          input.totalPointCount) {
    if (error != nullptr) {
      *error = InputError(moto::ble::Error::OutOfRange,
                          @"ghost chunk window exceeds total_point_count or 128 points");
    }
    return nil;
  }
  const bool is_last_chunk =
      static_cast<std::uint32_t>(input.chunkIndex) + 1 == input.chunkCount;
  const std::size_t end_index =
      static_cast<std::size_t>(input.firstPointIndex) + point_count;
  if ((input.chunkIndex == 0 && input.firstPointIndex != 0) ||
      (input.chunkIndex != 0 && input.firstPointIndex == 0) ||
      (!is_last_chunk && end_index >= input.totalPointCount) ||
      (is_last_chunk && end_index != input.totalPointCount)) {
    if (error != nullptr) {
      *error = InputError(moto::ble::Error::OutOfRange,
                          @"ghost chunks must be contiguous and end exactly at total_point_count");
    }
    return nil;
  }
  message.ghost_token = input.ghostToken;
  message.flags = 0;
  message.chunk_index = input.chunkIndex;
  message.chunk_count = input.chunkCount;
  message.first_point_index = input.firstPointIndex;
  message.total_point_count = input.totalPointCount;
  message.view_origin = {CoordinateE6(input.viewOriginLatitudeDeg),
                         CoordinateE6(input.viewOriginLongitudeDeg)};
  message.points.reserve(point_count);
  for (MotoNavPointValue *point in input.points) {
    if (!ValidDegrees(point.latitudeDeg, point.longitudeDeg)) {
      if (error != nullptr) {
        *error = InputError(moto::ble::Error::OutOfRange,
                            @"ghost point is not a finite GCJ-02 degree pair");
      }
      return nil;
    }
    message.points.push_back(
        {CoordinateE6(point.latitudeDeg), CoordinateE6(point.longitudeDeg)});
  }
  // 请求 ACK：固件装配 ghost 的分块是严格首尾相接的，任何一块错位就返回
  // AckStatus::InvalidState 并清空 staging（phone_nav_bridge.cpp consume_ghost）。
  // 手机只有拿到这个状态才能「整条重发」，静默丢块会让圆屏永远缺一条 ghost。
  return EncodeMessage(static_cast<CodecStorage *>(_storage),
                       moto::ble::Message{std::move(message)},
                       moto::ble::AckRequested, error);
}

- (NSArray<NSData *> *)encodeNavExtras:(MotoBLENavExtrasInput *)input
                                          error:(NSError **)error {
  // ble_protocol.hpp:817-836
  //   struct NavExtras {
  //     std::uint32_t route_token = 0;
  //     std::uint32_t route_generation = 0;
  //     std::uint16_t flags = 0;
  //     std::uint32_t arrival_unix_s = 0;
  //     std::uint8_t faster_min = 0;
  //   };
  if ((input.flags & ~moto::ble::kKnownNavExtrasFlags) != 0U) {
    if (error != nullptr) {
      *error = InputError(moto::ble::Error::OutOfRange,
                          @"nav extras flags has unknown bits (bit0..3 only)");
    }
    return nil;
  }
  if ((input.routeToken == 0) != (input.routeGeneration == 0)) {
    if (error != nullptr) {
      *error = InputError(moto::ble::Error::OutOfRange,
                          @"nav extras token/generation must both be zero or both non-zero");
    }
    return nil;
  }
  if (input.fasterMin > moto::ble::kMaxFasterMin) {
    if (error != nullptr) {
      *error = InputError(moto::ble::Error::OutOfRange,
                          @"nav extras faster_min exceeds kMaxFasterMin(240)");
    }
    return nil;
  }
  // 到达时刻要么 0（未知，固件退回 remaining_duration_s 现算），要么是已经
  // 同步过的 epoch（ble_protocol.cpp:1058-1061）。
  if (input.arrivalUnixS != 0 &&
      input.arrivalUnixS < moto::ble::kMinArrivalUnixS) {
    if (error != nullptr) {
      *error = InputError(moto::ble::Error::OutOfRange,
                          @"nav extras arrival_unix_s must be 0 or >= 1600000000");
    }
    return nil;
  }
  if (input.routeToken == 0 &&
      (input.arrivalUnixS != 0 || input.fasterMin != 0)) {
    if (error != nullptr) {
      *error = InputError(moto::ble::Error::OutOfRange,
                          @"nav extras without a route must not carry arrival/faster");
    }
    return nil;
  }
  moto::ble::NavExtras extras;
  extras.route_token = input.routeToken;
  extras.route_generation = input.routeGeneration;
  extras.flags = input.flags;
  extras.arrival_unix_s = input.arrivalUnixS;
  extras.faster_min = input.fasterMin;
  return EncodeMessage(static_cast<CodecStorage *>(_storage),
                       moto::ble::Message{extras}, 0, error);
}

- (NSArray<NSData *> *)encodeRasterTileChunk:(MotoBLERasterTileChunkInput *)input
                                       error:(NSError **)error {
  if (input == nil) {
    if (error != nullptr) {
      *error = InputError(moto::ble::Error::InvalidArgument,
                          @"raster tile input is nil");
    }
    return nil;
  }
  moto::ble::RasterTileChunk chunk;
  chunk.revision = input.revision;
  chunk.tile_x = input.tileX;
  chunk.tile_y = input.tileY;
  chunk.mosaic_width = input.mosaicWidth;
  chunk.mosaic_height = input.mosaicHeight;
  chunk.offset = input.offset;
  chunk.total_bytes = input.totalBytes;
  chunk.origin_lat_e6 = input.originLatE6;
  chunk.origin_lon_e6 = input.originLonE6;
  chunk.pixels_per_meter_x100 = input.pixelsPerMeterX100;
  chunk.format = input.format;
  chunk.flags = input.flags;
  if (input.data.length > 0) {
    const auto *bytes = static_cast<const std::uint8_t *>(input.data.bytes);
    chunk.data.assign(bytes, bytes + input.data.length);
  }
  return EncodeMessage(static_cast<CodecStorage *>(_storage),
                       moto::ble::Message{chunk}, 0, error);
}

- (NSData *)encodeNavigationPayloadForGoldenCheck:(MotoBLENavigationSnapshotInput *)input
                                              error:(NSError **)error {
  const auto payload =
      moto::ble::encode_message(moto::ble::Message{SnapshotFromInput(input)});
  if (!payload.ok()) {
    if (error != nullptr) *error = ProtocolError(payload.error, payload.offset);
    return nil;
  }
  return [NSData dataWithBytes:payload.value.data() length:payload.value.size()];
}

- (MotoBLEInboundMessage *)pushDeviceFrame:(NSData *)frame
                              receivedAtMs:(uint64_t)receivedAtMs
                                     error:(NSError **)error {
  auto *storage = static_cast<CodecStorage *>(_storage);
  auto result = storage->reassembler.push(
      moto::ble::ByteView(static_cast<const std::uint8_t *>(frame.bytes), frame.length),
      receivedAtMs);
  if (!result.complete()) {
    if (result.state == moto::ble::ReassemblyState::InProgress ||
        result.state == moto::ble::ReassemblyState::DuplicateFragment ||
        result.state == moto::ble::ReassemblyState::DuplicateMessage) {
      MotoBLEInboundMessage *value = [[MotoBLEInboundMessage alloc] init];
      value.sequence = result.message.sequence;
      value.ackRequested =
          (result.message.flags & moto::ble::AckRequested) != 0U;
      value.complete = NO;
      value.duplicate =
          result.state == moto::ble::ReassemblyState::DuplicateMessage;
      return value;
    }
    if (error != nullptr) *error = ProtocolError(result.error, result.error_offset);
    return nil;
  }

  auto decoded = moto::ble::decode_message(
      result.message.type, moto::ble::ByteView(result.message.payload));
  if (!decoded.ok()) {
    if (error != nullptr) *error = ProtocolError(decoded.error, decoded.offset);
    return nil;
  }
  MotoBLEInboundMessage *inbound = [[MotoBLEInboundMessage alloc] init];
  inbound.sequence = result.message.sequence;
  inbound.ackRequested =
      (result.message.flags & moto::ble::AckRequested) != 0U;
  inbound.complete = YES;
  inbound.duplicate = NO;

  if (const auto *status =
          std::get_if<moto::ble::ConnectionStatus>(&decoded.value)) {
    MotoBLEConnectionStatus *value = [[MotoBLEConnectionStatus alloc] init];
    value.role = static_cast<uint8_t>(status->role);
    value.state = static_cast<uint8_t>(status->state);
    value.minimumVersion = status->minimum_version;
    value.maximumVersion = status->maximum_version;
    value.capabilities = status->capabilities;
    value.sessionID = status->session_id;
    value.maximumFrameSize = status->max_frame_size;
    value.heartbeatIntervalMs = status->heartbeat_interval_ms;
    inbound.connectionStatus = value;
    return inbound;
  }

  if (const auto *heartbeat =
          std::get_if<moto::ble::Heartbeat>(&decoded.value)) {
    MotoBLEHeartbeat *value = [[MotoBLEHeartbeat alloc] init];
    value.sessionID = heartbeat->session_id;
    inbound.heartbeat = value;
    return inbound;
  }

  if (const auto *ack = std::get_if<moto::ble::Ack>(&decoded.value)) {
    MotoBLEAcknowledgement *value = [[MotoBLEAcknowledgement alloc] init];
    value.acknowledgedSequence = ack->acknowledged_sequence;
    value.status = static_cast<uint8_t>(ack->status);
    inbound.acknowledgement = value;
    return inbound;
  }

  if (const auto *gesture =
          std::get_if<moto::ble::TouchGesture>(&decoded.value)) {
    MotoBLETouchGesture *value = [[MotoBLETouchGesture alloc] init];
    value.kind = static_cast<uint8_t>(gesture->kind);
    value.phase = static_cast<uint8_t>(gesture->phase);
    value.x = gesture->x;
    value.y = gesture->y;
    value.scale = gesture->scale;
    inbound.touchGesture = value;
    return inbound;
  }

  if (const auto *ext =
          std::get_if<moto::ble::CapabilityExt>(&decoded.value)) {
    // ble_protocol.hpp:415-422
    //   struct CapabilityExt {
    //     EndpointRole role = EndpointRole::Phone;
    //     std::uint32_t extensions = 0;
    //   };
    // 解码由 shared 完成（ble_protocol.cpp:2165-2172 与 dispatch 3025-3026），
    // 这里只取字段。手机的宣告是 role=Phone 自己发的，只有 role=Device 这一份
    // 才是设备的能力清单；万一收到别的 role 就整条忽略，peerExtensions 保持 0。
    if (ext->role == moto::ble::EndpointRole::Device) {
      inbound.hasCapabilityExt = YES;
      inbound.peerExtensions = ext->extensions;
    }
    return inbound;
  }

  const auto *command = std::get_if<moto::ble::DeviceCommand>(&decoded.value);
  if (command == nullptr) return inbound;

  MotoBLEDeviceCommand *value = [[MotoBLEDeviceCommand alloc] init];
  value.sequence = result.message.sequence;
  value.ackRequested = inbound.ackRequested;
  value.kind = static_cast<uint8_t>(command->kind);
  value.commandID = command->command_id;
  value.page = static_cast<uint8_t>(command->page);
  value.x = command->x;
  value.y = command->y;
  value.eventTimeMs = command->event_time_ms;
  value.browseLatitudeE6 = command->browse_focus.latitude_e6;
  value.browseLongitudeE6 = command->browse_focus.longitude_e6;
  value.cameraToken = command->camera_token;
  value.settingID = command->setting_id;
  value.settingValue = command->value;
  inbound.deviceCommand = value;
  return inbound;
}

- (uint32_t)routeTokenForRouteID:(NSString *)routeID {
  const char *bytes = routeID.UTF8String ?: "";
  return moto::ble::route_token(std::string_view(bytes));
}

@end

@implementation MotoDarwinNotificationBridge

static int gMotoDarwinToken = 0;

+ (void)startWithName:(NSString *)name handler:(dispatch_block_t)handler {
  [self stop];
  notify_register_dispatch(name.UTF8String, &gMotoDarwinToken,
                           dispatch_get_main_queue(), ^(int token) {
    (void)token;
    handler();
  });
}

+ (void)stop {
  if (gMotoDarwinToken != 0) {
    notify_cancel(gMotoDarwinToken);
    gMotoDarwinToken = 0;
  }
}

@end
