#pragma once

#include <cstddef>
#include <cstdint>
#include <string>
#include <string_view>
#include <variant>
#include <vector>

namespace moto::ble {

using Bytes = std::vector<std::uint8_t>;
using TimestampMs = std::uint64_t;

constexpr std::uint8_t kFrameMagic = 0xB7;
constexpr std::uint8_t kProtocolVersion = 1;
constexpr std::uint8_t kPayloadRevision = 1;
// ESP32 is the GATT server/peripheral. The phone writes PhoneToDevice and
// subscribes to DeviceToPhone notifications.
inline constexpr char kServiceUuid[] =
    "7e57a000-b50c-4b6a-9c57-40a54e8e1000";
inline constexpr char kPhoneToDeviceUuid[] =
    "7e57a001-b50c-4b6a-9c57-40a54e8e1000";
inline constexpr char kDeviceToPhoneUuid[] =
    "7e57a002-b50c-4b6a-9c57-40a54e8e1000";
inline constexpr char kCccdUuid[] =
    "00002902-0000-1000-8000-00805f9b34fb";

enum GattRequirement : std::uint8_t {
  GattWrite = 1U << 0U,
  GattWriteWithoutResponse = 1U << 1U,
  GattNotify = 1U << 2U,
  GattCccd = 1U << 3U,
  GattEncryptedPermission = 1U << 4U,
};

constexpr std::uint8_t kPhoneToDeviceGattRequirements =
    GattWrite | GattWriteWithoutResponse | GattEncryptedPermission;
constexpr std::uint8_t kDeviceToPhoneGattRequirements =
    GattNotify | GattCccd | GattEncryptedPermission;
constexpr std::size_t kFrameHeaderSize = 10;
constexpr std::size_t kFrameCrcSize = 2;
constexpr std::size_t kFrameOverhead =
    kFrameHeaderSize + kFrameCrcSize;
constexpr std::size_t kMaxBleAttributeValueSize = 512;
constexpr std::size_t kDefaultMaxMessageSize = 4'096;
// Matches nav::kRouteViewPointCapacity. RouteGeometry is the bounded local
// display window, not the phone's complete provider route.
constexpr std::size_t kMaxRoutePointsPerChunk = 24;
constexpr std::size_t kMaxTrafficSegments = 64;
constexpr std::size_t kMaxCameraNameBytes = 31;
constexpr std::size_t kMaxMapRoadNameBytes = 31;
// One replaceable, rider-centred minimap window.  The complete Jinan database
// remains on the phone; these limits bound ESP32 RAM and LVGL object counts.
constexpr std::size_t kMaxMapSceneRoads = 40;
constexpr std::size_t kMaxMapSceneRoadPoints = 240;
constexpr std::size_t kMaxMapSceneBuildings = 16;
constexpr std::size_t kMaxMapSceneBuildingPoints = 128;
constexpr std::size_t kMaxAheadLanes = 5;
constexpr std::uint8_t kMaxSignalCountdownS = 60;
constexpr std::uint16_t kMaxSignalDistanceM = 5'000;
// T3 扩展（ble-navigation-v1.md §6.12..6.16）：路线测速点 / 红绿灯列表条数上限。
constexpr std::size_t kMaxRouteCameras = 16;
constexpr std::size_t kMaxRouteLights = 32;
// MapScene 尾部水面/绿地 feature 段：最多 12 个多边形、合计 96 个点，
// 让扩展后的整包仍留在 4096 B 重组上限以内。
constexpr std::size_t kMaxMapSceneFeatures = 12;
constexpr std::size_t kMaxMapSceneFeaturePoints = 96;
// ghost 原路线：与原版 MotoNav GHOST_PTS 对齐（6000 点），128 点/片分块下发。
constexpr std::size_t kMaxGhostPointsPerChunk = 128;
constexpr std::size_t kMaxGhostPointsTotal = 6'000;
// FASTER ROUTE -Nmin 的分钟数上限（原版无界，协议层给出合理范围）。
constexpr std::uint8_t kMaxFasterMin = 240;
// laneFr 中表示「本车道无推荐方向」的码值（原版 laneFr 用 0xF 表示不推荐）。
constexpr std::uint8_t kLaneGroupNotRecommended = 0x0FU;
// ETA 到达时刻的合法下界：小于该值视为没有可用时钟（沿用固件
// time() < 1600000000 时退回剩余时长的惯例）。
constexpr std::uint32_t kMinArrivalUnixS = 1'600'000'000U;
constexpr std::size_t kMaxNavFrameBytes = 96 * 1024;
// T4 raster 底图：OSM 离线包在手机本地渲染的北向 512x512 马赛克，切成
// 4x4 张 128x128 JPEG。单条消息载荷不超过 2048 B（协议整包重组上限 4096 B），
// 一张 JPEG 分片分多条 RasterTileChunk 发送。
constexpr std::uint16_t kRasterTileSize = 128;
constexpr std::uint8_t kRasterMosaicGrid = 4;
constexpr std::uint16_t kRasterMosaicSize =
    static_cast<std::uint16_t>(kRasterTileSize * kRasterMosaicGrid);
constexpr std::size_t kMaxRasterTileJpegBytes = 16'384;
constexpr std::size_t kMaxRasterChunkBytes = 2'048;
constexpr std::uint8_t kRasterFlagTileEnd = 1U << 0U;
constexpr std::uint8_t kRasterFlagReset = 1U << 1U;
constexpr std::uint8_t kRasterFlagMosaicEnd = 1U << 2U;
constexpr std::uint8_t kRasterKnownFlags =
    kRasterFlagTileEnd | kRasterFlagReset | kRasterFlagMosaicEnd;
// 手机个人热点凭据上限：SSID 32 字节、密码 64 字节（WPA2 上限）。
constexpr std::size_t kMaxHotspotSsidBytes = 32;
constexpr std::size_t kMaxHotspotPasswordBytes = 64;

struct ByteView {
  const std::uint8_t* data = nullptr;
  std::size_t size = 0;

  constexpr ByteView() = default;
  constexpr ByteView(const std::uint8_t* bytes, std::size_t byte_count)
      : data(bytes), size(byte_count) {}
  explicit ByteView(const Bytes& bytes) : data(bytes.data()), size(bytes.size()) {}
};

enum class Error : std::uint8_t {
  None = 0,
  InvalidArgument,
  FrameTooShort,
  FrameTooLarge,
  BadMagic,
  UnsupportedVersion,
  ReservedFlags,
  SequenceZero,
  InvalidFragment,
  LengthMismatch,
  CrcMismatch,
  MessageTooLarge,
  MissingStart,
  UnexpectedFragment,
  FragmentConflict,
  StaleSequence,
  ReassemblyTimeout,
  UnknownMessageType,
  UnsupportedPayloadRevision,
  TruncatedPayload,
  TrailingPayload,
  InvalidEnum,
  OutOfRange,
  StringTooLong,
  TooManyItems,
  InvalidVarint,
};

const char* to_string(Error error) noexcept;

template <typename T>
struct Result {
  T value{};
  Error error = Error::None;
  std::size_t offset = 0;

  [[nodiscard]] constexpr bool ok() const noexcept {
    return error == Error::None;
  }
};

enum class MessageType : std::uint8_t {
  ConnectionStatus = 0x01,
  Heartbeat = 0x02,
  Ack = 0x03,
  NavigationSnapshot = 0x10,
  RouteGeometry = 0x11,
  TrafficDeviation = 0x12,
  MediaState = 0x13,
  MapScene = 0x14,
  ActionCameraState = 0x15,
  DisplaySettings = 0x16,
  MediaArtwork = 0x17,
  AheadGuidance = 0x18,
  BootImage = 0x19,
  ZoneState = 0x1A,
  PhoneNotification = 0x1B,
  PhoneNotificationIcon = 0x1C,
  CarouselAsset = 0x1D,
  ThemeBackground = 0x1E,
  NavFrameChunk = 0x1F,
  DeviceCommand = 0x20,
  // 圆屏→手机的触摸手势上报（8 字节固定载荷）。
  TouchGesture = 0x21,
  // 手机→圆屏的画面通道切换请求，携带手机个人热点凭据。
  TransportMode = 0x22,
  // 手机→圆屏：表情页轮播勾选（u16 掩码，bit0..8 对应 9 种表情）。
  FaceSettings = 0x23,
  MediaLyrics = 0x24,
  // 手机→圆屏：主题设置调色盘（每个主题一套颜色覆盖）。
  ThemeStyle = 0x25,
  // 手机→圆屏：天气页快照（天气码 + 四个温度 + 城市名 + 数据年龄）。
  WeatherInfo = 0x26,
  // 手机→圆屏：音乐页悬浮歌词样式（字号档位、两行配色/透明度、倾角上限、行距）。
  LyricStyle = 0x27,
  // 手机→圆屏：通用自定义资产（图标组的 5 张入口图标 / 表情页的 3 段视频帧），
  // 分块上传。category + slot 决定落到哪个资产位，token 变化表示一次新上传。
  CustomAsset = 0x28,
  // T3 扩展（Phase C，见 ble-navigation-v1.md §6.12..6.16）：
  // 手机↔圆屏的扩展能力协商。ConnectionStatus 的 u32 capabilities 已在
  // bit0..31 全部占用，新能力改经本消息的 u32 extensions 协商。
  CapabilityExt = 0x29,
  // 手机→圆屏：路线测速点/电子眼列表（drawMapCams、测速牌距离行、monav 电子眼卡）。
  RouteCameras = 0x2A,
  // 手机→圆屏：路线红绿灯位置列表 + 前方灯数（drawMapLights、行程行灯数）。
  RouteLights = 0x2B,
  // 手机→圆屏：ghost 原路线折线（原版 #Q routeGhost / parseGhost）。
  GhostRoute = 0x2C,
  // 手机→圆屏：导航页扩展状态（curveOn/progOn/tripOn/cleanOn、ETA 到达时刻、
  // FASTER ROUTE -Nmin 提示）。
  NavExtras = 0x2D,
  // T4：OSM 离线包本地渲染的 raster 底图瓦片（北向 4x4 马赛克，JPEG 分片）。
  RasterTileChunk = 0x2E,
  // 手机→圆屏：车辆信息（OBD）快照。手机侧连 ELM327 蓝牙 OBD 盒读取 PID，
  // 圆屏在「车辆信息」页显示转速/车速/水温/电压/油量与故障码数量。
  ObdInfo = 0x2F,
};

enum FrameFlag : std::uint8_t {
  FrameStart = 1U << 0U,
  FrameEnd = 1U << 1U,
  AckRequested = 1U << 2U,
  Urgent = 1U << 3U,
};

constexpr std::uint8_t kKnownFrameFlags =
    FrameStart | FrameEnd | AckRequested | Urgent;
constexpr std::uint8_t kApplicationFrameFlags = AckRequested | Urgent;

struct Frame {
  std::uint8_t version = kProtocolVersion;
  MessageType type = MessageType::Heartbeat;
  std::uint8_t flags = 0;
  std::uint16_t sequence = 0;
  std::uint16_t fragment_offset = 0;
  std::uint16_t message_length = 0;
  Bytes payload;
};

using BytesResult = Result<Bytes>;
using FrameResult = Result<Frame>;
using FramesResult = Result<std::vector<Bytes>>;

[[nodiscard]] std::uint16_t crc16_ccitt_false(ByteView bytes) noexcept;
[[nodiscard]] BytesResult encode_frame(const Frame& frame);
[[nodiscard]] FrameResult decode_frame(ByteView bytes);

// max_frame_size is the complete GATT characteristic value size, not the ATT
// MTU. For an ATT MTU of 23, pass 20. Start/End are assigned by this function;
// application_flags may contain only AckRequested and Urgent.
[[nodiscard]] FramesResult fragment_message(
    MessageType type,
    std::uint16_t sequence,
    ByteView payload,
    std::size_t max_frame_size,
    std::uint8_t application_flags = 0,
    std::uint8_t version = kProtocolVersion);

[[nodiscard]] bool sequence_is_newer(std::uint16_t candidate,
                                     std::uint16_t reference) noexcept;

class SequenceGenerator {
 public:
  explicit SequenceGenerator(std::uint16_t first = 1) noexcept;
  [[nodiscard]] std::uint16_t next() noexcept;
  void reset(std::uint16_t first = 1) noexcept;

 private:
  std::uint16_t next_ = 1;
};

enum class ReassemblyState : std::uint8_t {
  InProgress,
  Complete,
  DuplicateFragment,
  DuplicateMessage,
  Error,
};

struct ReassembledMessage {
  MessageType type = MessageType::Heartbeat;
  std::uint8_t version = kProtocolVersion;
  std::uint8_t flags = 0;
  std::uint16_t sequence = 0;
  Bytes payload;
};

struct ReassemblyResult {
  ReassemblyState state = ReassemblyState::Error;
  Error error = Error::None;
  std::size_t error_offset = 0;
  bool dropped_incomplete = false;
  ReassembledMessage message;

  [[nodiscard]] bool complete() const noexcept {
    return state == ReassemblyState::Complete;
  }
};

struct ReassemblerConfig {
  std::size_t max_message_size = kDefaultMaxMessageSize;
  TimestampMs fragment_timeout_ms = 1'000;
  bool enforce_monotonic_sequence = true;
};

// BLE preserves notification/write order. Reassembler therefore accepts one
// in-flight logical message per direction and rejects gaps. A newer START may
// supersede an incomplete message so a lost fragment cannot wedge the link.
class Reassembler {
 public:
  explicit Reassembler(ReassemblerConfig config = {});

  [[nodiscard]] ReassemblyResult push(ByteView encoded_frame,
                                      TimestampMs now_ms);
  [[nodiscard]] bool expire(TimestampMs now_ms) noexcept;
  void reset() noexcept;

 private:
  void clear_active() noexcept;

  ReassemblerConfig config_;
  bool active_ = false;
  bool has_last_sequence_ = false;
  std::uint8_t active_version_ = kProtocolVersion;
  MessageType active_type_ = MessageType::Heartbeat;
  std::uint8_t active_application_flags_ = 0;
  std::uint16_t active_sequence_ = 0;
  std::uint16_t active_message_length_ = 0;
  std::size_t expected_offset_ = 0;
  TimestampMs last_fragment_at_ms_ = 0;
  std::uint16_t last_sequence_ = 0;
  Bytes buffer_;
};

class LinkWatchdog {
 public:
  explicit LinkWatchdog(TimestampMs timeout_ms = 3'000) noexcept;

  void set_timeout(TimestampMs timeout_ms) noexcept;
  void note_valid_frame(TimestampMs now_ms) noexcept;
  void reset() noexcept;
  [[nodiscard]] bool armed() const noexcept;
  [[nodiscard]] bool expired(TimestampMs now_ms) const noexcept;
  [[nodiscard]] TimestampMs deadline_ms() const noexcept;

 private:
  TimestampMs timeout_ms_ = 3'000;
  TimestampMs last_rx_ms_ = 0;
  bool armed_ = false;
};

enum class EndpointRole : std::uint8_t {
  Phone = 1,
  Device = 2,
};

enum class ConnectionState : std::uint8_t {
  Starting = 0,
  Ready = 1,
  Degraded = 2,
  Closing = 3,
};

enum Capability : std::uint32_t {
  CapabilityNavigation = 1U << 0U,
  CapabilityRouteGeometry = 1U << 1U,
  CapabilityTraffic = 1U << 2U,
  CapabilityMediaState = 1U << 3U,
  CapabilityTouchCommands = 1U << 4U,
  CapabilityMusicCommands = 1U << 5U,
  CapabilityCommandAck = 1U << 6U,
  CapabilityMapScene = 1U << 7U,
  CapabilityDisplayPageOrder = 1U << 8U,
  CapabilityMapBrowse = 1U << 9U,
  CapabilityActionCamera = 1U << 10U,
  CapabilityDisplaySettings = 1U << 11U,
  CapabilityMediaArtwork = 1U << 12U,
  CapabilityCameraPreRecording = 1U << 13U,
  CapabilityAheadGuidance = 1U << 14U,
  CapabilityNavigationStyle = 1U << 15U,
  CapabilityBootLogo = 1U << 16U,
  CapabilityBootImage = 1U << 17U,
  CapabilityDisplayCalibration = 1U << 18U,
  CapabilityDeviceReboot = 1U << 19U,
  // Accepts a wall-clock epoch so the display can draw its idle clock.
  CapabilityDeviceClock = 1U << 20U,
  // Speed page style: show-speed threshold, recolor threshold, RGB565 ink.
  CapabilitySpeedStyle = 1U << 21U,
  // Phone notification cards (banner text pushed from the jailbroken phone).
  CapabilityPhoneNotification = 1U << 22U,
  // Notification list page (page id 5) in the display page order.
  CapabilityNotificationPage = 1U << 23U,
  // 历史能力位：GTA 黑紫导航主题（nav_style 20）。GTA 已下线、位名保留只为兼容；
  // 线值 20 现由 MotoNav 导航主题（Phase B）占用，本位不再代表 GTA。
  CapabilityNavigationThemeGta = 1U << 24U,
  // Notification banner application icon (PhoneNotificationIcon 0x1C).
  CapabilityNoticeIcon = 1U << 25U,
  // Photo/video carousel page (page id 6) and CarouselAsset transfers.
  CapabilityCarousel = 1U << 26U,
  // Per-theme custom background (color or photo) via ThemeBackground 0x1E.
  CapabilityThemeBackground = 1U << 27U,
  // DisplaySettings carries the notification banner hold time.
  CapabilityNoticeHold = 1U << 28U,
  // Real-time Amap picture frames (NavFrameChunk 0x1F).
  CapabilityNavFrameMirror = 1U << 29U,
  // 设备设置同步能力位。
  CapabilityDeviceSettings = 1U << 30U,
  // 设置页同步：设备设置块末尾追加 settings_page_enabled + travel_mode 两字节。
  CapabilitySettingsPage = 1U << 31U,
};

constexpr std::uint32_t kCapActionCamera = CapabilityActionCamera;

// T3 扩展能力位：ConnectionStatus 的 u32 capabilities 已在 bit0..31 全部占用
// （bit31 = CapabilitySettingsPage），同一条线上已无法继续分配新位。双方改用
// CapabilityExt (0x29) 协商 u32 capabilities_ext，编号从 bit0 重新起算；
// 本批全部为手机→圆屏消息，圆屏只在收到手机的 CapabilityExt 后回送自己的
// 扩展能力——旧手机从不发送本消息，因此永远不会收到设备的应答（设备→手机的
// 未知消息号会让旧 App 走传输恢复，绝不能无条件广播）。
// 对端没有声明的位一律视为 0；未知位必须忽略，与 ConnectionStatus.capabilities
// 的既有惯例一致，因此后续新增能力不需要再动消息格式。
enum CapabilityExtension : std::uint32_t {
  // bit0：RouteCameras (0x2A) 路线测速点/电子眼列表。
  CapabilityExtRouteCameras = 1U << 0U,
  // bit1：RouteLights (0x2B) 路线红绿灯位置列表与前方灯数。
  CapabilityExtRouteLights = 1U << 1U,
  // bit2：MapScene 尾部水面/绿地 feature 段。
  CapabilityExtMapSceneFeatures = 1U << 2U,
  // bit3：GhostRoute (0x2C) ghost 原路线。
  CapabilityExtGhostRoute = 1U << 3U,
  // bit4：NavExtras (0x2D) curveOn/progOn/tripOn/cleanOn、ETA 到达时刻、
  //       FASTER ROUTE -Nmin。
  CapabilityExtNavExtras = 1U << 4U,
  // bit5：AheadGuidance 尾部 laneBg/laneFr 两组车道方向。
  CapabilityExtAheadLaneGroups = 1U << 5U,
  // bit6：T4 raster 瓦片底图（0x2E RasterTileChunk），OSM 离线包本地渲染。
  CapabilityExtRasterTiles = 1U << 6U,
};

// 本批已定义的扩展能力位全集。发送方只应置这些位；接收方对未知位按 0 处理。
constexpr std::uint32_t kKnownCapabilityExt =
    CapabilityExtRouteCameras | CapabilityExtRouteLights |
    CapabilityExtMapSceneFeatures | CapabilityExtGhostRoute |
    CapabilityExtNavExtras | CapabilityExtAheadLaneGroups |
    CapabilityExtRasterTiles;

// 扩展能力协商消息（0x29，双向）。握手完成后手机先发，圆屏仅回送自己的
// extensions；没有任何一侧会向未知对端主动广播本消息。
struct CapabilityExt {
  EndpointRole role = EndpointRole::Phone;
  std::uint32_t extensions = 0;

  bool operator==(const CapabilityExt& rhs) const noexcept {
    return role == rhs.role && extensions == rhs.extensions;
  }
};

struct ConnectionStatus {
  EndpointRole role = EndpointRole::Phone;
  ConnectionState state = ConnectionState::Starting;
  std::uint8_t minimum_version = kProtocolVersion;
  std::uint8_t maximum_version = kProtocolVersion;
  std::uint32_t capabilities = 0;
  std::uint32_t session_id = 0;
  std::uint16_t max_frame_size = 20;
  std::uint16_t heartbeat_interval_ms = 1'000;

  bool operator==(const ConnectionStatus& rhs) const noexcept;
};

// Optional phone-to-device heartbeat extension, gated by the device capability.
// Zero means no update. With the presence bit set, the three pairs encode the
// visible auxiliary pages from left to right. Navigation is implicit and first.
constexpr std::uint16_t kDisplayPageOrderPresent = 1U << 6U;
constexpr std::uint8_t kDefaultDisplayPageOrder = 1U | (2U << 2U) | (3U << 4U);
constexpr bool valid_display_page_order(std::uint8_t packed) noexcept {
  if (packed > 0x3FU) return false;
  unsigned seen = 0U;
  bool end = false;
  for (unsigned i = 0; i < 3; ++i) {
    const unsigned page = (packed >> (i * 2U)) & 3U;
    if (page == 0U) { end = true; continue; }
    if (end || (seen & (1U << page)) != 0U) return false;
    seen |= 1U << page;
  }
  return true;
}

struct Heartbeat {
  std::uint32_t session_id = 0;
  std::uint32_t monotonic_ms = 0;
  std::uint16_t status_flags = 0;

  bool operator==(const Heartbeat& rhs) const noexcept;
};

enum class AckStatus : std::uint8_t {
  Ok = 0,
  Unsupported = 1,
  InvalidState = 2,
  Failed = 3,
  Duplicate = 4,
};

struct Ack {
  std::uint16_t acknowledged_sequence = 0;
  AckStatus status = AckStatus::Ok;
  std::uint16_t command_id = 0;

  bool operator==(const Ack& rhs) const noexcept;
};

enum class NavigationState : std::uint8_t {
  Idle = 0,
  Acquiring = 1,
  Planning = 2,
  Navigating = 3,
  Rerouting = 4,
  Arrived = 5,
};

enum class Maneuver : std::uint8_t {
  Unknown = 0,
  Continue = 1,
  SlightLeft = 2,
  Left = 3,
  SharpLeft = 4,
  UTurnLeft = 5,
  SlightRight = 6,
  Right = 7,
  SharpRight = 8,
  UTurnRight = 9,
  Roundabout = 10,
  Exit = 11,
  Arrive = 12,
};

enum class TrafficLevel : std::uint8_t {
  Unknown = 0,
  FreeFlow = 1,
  Slow = 2,
  Congested = 3,
  Severe = 4,
};

enum class NetworkState : std::uint8_t {
  Offline = 0,
  Connecting = 1,
  Online = 2,
};

enum class DisplayPage : std::uint8_t {
  Navigation = 0,
  Speed = 1,
  Compass = 2,
  Music = 3,
  Camera = 4,
  // 固件设置页固定追加在页序末尾。
  Settings = 7,
  // 表情页：纯固件本地页面，手机只确认选择、不改导航页状态。
  Face = 8,
};

enum NavigationFlag : std::uint16_t {
  NavigationHasDestination = 1U << 0U,
  NavigationHasFix = 1U << 1U,
  NavigationGnssStale = 1U << 2U,
  NavigationOffRoute = 1U << 3U,
  NavigationHasNextManeuver = 1U << 4U,
  NavigationRouteRequestInFlight = 1U << 5U,
  NavigationTrafficRequestInFlight = 1U << 6U,
  NavigationHasRouteView = 1U << 7U,
};

constexpr std::uint16_t kKnownNavigationFlags =
    NavigationHasDestination | NavigationHasFix | NavigationGnssStale |
    NavigationOffRoute | NavigationHasNextManeuver |
    NavigationRouteRequestInFlight | NavigationTrafficRequestInFlight |
    NavigationHasRouteView;

struct NavigationSnapshot {
  NavigationState state = NavigationState::Idle;
  NetworkState network = NetworkState::Offline;
  DisplayPage display_page = DisplayPage::Navigation;
  Maneuver maneuver = Maneuver::Unknown;
  TrafficLevel traffic = TrafficLevel::Unknown;
  std::uint16_t flags = 0;
  std::uint32_t route_token = 0;
  std::uint32_t route_generation = 0;
  std::uint32_t maneuver_id = 0;
  std::uint32_t distance_to_maneuver_m = 0;
  std::uint32_t remaining_distance_m = 0;
  std::uint32_t remaining_duration_s = 0;
  std::uint32_t route_progress_m = 0;
  std::uint32_t total_distance_m = 0;
  std::uint16_t speed_deci_kph = 0;
  std::uint16_t speed_limit_kph = 0;
  std::uint16_t heading_cdeg = 0;
  std::uint16_t accuracy_dm = 0;
  std::uint16_t cross_track_dm = 0;
  std::uint8_t roundabout_exit = 0;
  std::string road_name;
  std::string instruction;

  bool operator==(const NavigationSnapshot& rhs) const noexcept;
};

// Average-speed (区间测速) camera state, sent as the separate low-frequency
// ZoneState (0x1A) message. Keeping it out of NavigationSnapshot preserves the
// fixed v1 golden payload.
enum ZoneStateFlag : std::uint8_t {
  ZoneActive = 1U << 0U,
};

constexpr std::uint8_t kKnownZoneStateFlags = ZoneActive;

struct ZoneState {
  std::uint8_t flags = 0;
  std::uint8_t avg_kph = 0;
  std::uint8_t limit_kph = 0;
  // 0..100, how much of the zone has been travelled.
  std::uint8_t progress = 0;

  bool operator==(const ZoneState& rhs) const noexcept;
};

// The upcoming-junction overlay is deliberately a separate, low-frequency
// message: NavigationSnapshot is a fixed v1 golden payload, and lane/signal
// data only matters for the few hundred metres before a maneuver.
enum class LaneTurn : std::uint8_t {
  Unknown = 0,
  Left = 1,
  SlightLeft = 2,
  Straight = 3,
  SlightRight = 4,
  Right = 5,
  UTurn = 6,
};

enum class SignalState : std::uint8_t {
  Unknown = 0,
  Red = 1,
  Yellow = 2,
  Green = 3,
};

enum AheadGuidanceFlag : std::uint16_t {
  GuidanceHasLanes = 1U << 0U,
  GuidanceHasSignal = 1U << 1U,
};

constexpr std::uint16_t kKnownAheadGuidanceFlags =
    GuidanceHasLanes | GuidanceHasSignal;

struct AheadGuidance {
  std::uint16_t flags = 0;
  std::uint32_t route_token = 0;
  std::uint32_t route_generation = 0;
  // Bit i is set when lane i is the recommended lane for the next maneuver.
  std::uint8_t recommended_mask = 0;
  // Left-to-right as seen by the rider. Bounded by kMaxAheadLanes.
  std::vector<LaneTurn> lanes;
  SignalState signal = SignalState::Unknown;
  // Zero means the lamp colour is known but no countdown is available.
  std::uint8_t signal_countdown_s = 0;
  std::uint16_t signal_distance_m = 0;
  // T3 扩展尾部（仅当双方协商 CapabilityExtAheadLaneGroups 后才发送）：
  // 两组车道方向，对应原版 laneBg[]（这条车道能走的方向，底层灰色）与
  // laneFr[]（推荐方向，白色；kLaneGroupNotRecommended = 本车道不推荐）。
  // 两组都与 lanes 等长；旧包没有这段字节时两端保持现状（两层画同一方向）。
  std::vector<std::uint8_t> lane_bg;
  std::vector<std::uint8_t> lane_fr;

  bool operator==(const AheadGuidance& rhs) const noexcept;
};

enum class CoordinateSystem : std::uint8_t {
  Wgs84 = 1,
  Gcj02 = 2,
};

struct GeoPointE6 {
  std::int32_t latitude_e6 = 0;
  std::int32_t longitude_e6 = 0;

  bool operator==(const GeoPointE6& rhs) const noexcept;
};

struct RouteGeometry {
  CoordinateSystem coordinate_system = CoordinateSystem::Gcj02;
  std::uint32_t route_token = 0;
  std::uint32_t route_generation = 0;
  std::uint16_t chunk_index = 0;
  std::uint16_t chunk_count = 1;
  std::uint16_t first_point_index = 0;
  std::uint16_t total_point_count = 0;
  GeoPointE6 view_origin;
  std::vector<GeoPointE6> points;

  bool operator==(const RouteGeometry& rhs) const noexcept;
};

enum TrafficDeviationFlag : std::uint16_t {
  TrafficChanged = 1U << 0U,
  OffRoute = 1U << 1U,
  Rerouting = 1U << 2U,
  RouteInvalidated = 1U << 3U,
};

constexpr std::uint16_t kKnownTrafficDeviationFlags =
    TrafficChanged | OffRoute | Rerouting | RouteInvalidated;

struct TrafficSegment {
  std::uint32_t start_offset_m = 0;
  std::uint32_t length_m = 0;
  TrafficLevel level = TrafficLevel::Unknown;

  bool operator==(const TrafficSegment& rhs) const noexcept;
};

struct TrafficDeviation {
  std::uint32_t route_token = 0;
  std::uint32_t route_generation = 0;
  std::uint16_t flags = 0;
  std::uint32_t observed_at_ms = 0;
  std::uint32_t remaining_duration_s = 0;
  std::uint16_t cross_track_dm = 0;
  std::vector<TrafficSegment> segments;

  bool operator==(const TrafficDeviation& rhs) const noexcept;
};

// T3 扩展：路线测速点/电子眼列表 (0x2A)。对应原版 `#c`（小地图电子眼图标，
// 最多 6 个）与 `#k`（测速牌限速 + 距离行）；monav 侧供图标、距离与限速牌。
// 类型编号与 monav 的 CamKind 逐项对齐，便于固件直接映射。
enum class CameraKind : std::uint8_t {
  Fixed = 0,     // 固定测速
  Mobile = 1,    // 移动测速
  RedLight = 2,  // 闯红灯 / 电子眼
  Section = 3,   // 区间测速（起点标记）
  Distance = 4,  // 距离测速（区间/移动测速提示牌）
  Other = 5,     // 其他/未分类
};

struct RouteCamera {
  CameraKind kind = CameraKind::Other;
  // 限速 km/h；0 = 未知（原版 camLimit=0 时不画超速红圈）。
  std::uint8_t limit_kph = 0;
  // 沿完整路线距起点的米数，与 NavigationSnapshot.route_progress_m、
  // TrafficDeviation.segments 同一基准；固件用 offset - progress 得到前方距离。
  std::uint32_t route_offset_m = 0;
  // 绝对 GCJ-02，供小地图定位画图标。
  GeoPointE6 position;

  bool operator==(const RouteCamera& rhs) const noexcept {
    return kind == rhs.kind && limit_kph == rhs.limit_kph &&
           route_offset_m == rhs.route_offset_m && position == rhs.position;
  }
};

struct RouteCameras {
  CoordinateSystem coordinate_system = CoordinateSystem::Gcj02;
  std::uint32_t route_token = 0;
  std::uint32_t route_generation = 0;
  // 完整替换语义：camera_count=0 清空列表（原版只有 `#c` 也表示清空）。
  std::vector<RouteCamera> cameras;

  bool operator==(const RouteCameras& rhs) const noexcept {
    return coordinate_system == rhs.coordinate_system &&
           route_token == rhs.route_token &&
           route_generation == rhs.route_generation && cameras == rhs.cameras;
  }
};

// T3 扩展：路线红绿灯位置列表 + 前方灯数 (0x2B)。对应原版路线点尾部的
// 红绿灯段（drawMapLights 画图标、`#e` 行程行的灯数、`#g` 下一个灯距离）。
// 灯的灯色/倒计时仍走 AheadGuidance（只覆盖最近一个灯）。
struct RouteLight {
  // 与 RouteCamera.route_offset_m 同基准；小于当前 route_progress 视为已通过。
  std::uint32_t route_offset_m = 0;
  GeoPointE6 position;  // 绝对 GCJ-02

  bool operator==(const RouteLight& rhs) const noexcept {
    return route_offset_m == rhs.route_offset_m && position == rhs.position;
  }
};

struct RouteLights {
  CoordinateSystem coordinate_system = CoordinateSystem::Gcj02;
  std::uint32_t route_token = 0;
  std::uint32_t route_generation = 0;
  // 前方（未通过）红绿灯总数，行程行「灯数」直接用它；可以大于本消息条数
  // （列表只发前方一段时总数仍准确）。0 = 无或未知。
  std::uint16_t lights_ahead = 0;
  std::vector<RouteLight> lights;

  bool operator==(const RouteLights& rhs) const noexcept {
    return coordinate_system == rhs.coordinate_system &&
           route_token == rhs.route_token &&
           route_generation == rhs.route_generation &&
           lights_ahead == rhs.lights_ahead && lights == rhs.lights;
  }
};

// T3 扩展：ghost 原路线 (0x2C)，原版 `#Q` 的 routeGhost / parseGhost。
// 编码沿用 RouteGeometry 的分块 + 首点绝对、其余 svarint 相对前一点的模式；
// ghost_token 是本消息自己的替换令牌（与 route_token 无关）。
struct GhostRoute {
  CoordinateSystem coordinate_system = CoordinateSystem::Gcj02;
  // 每次新原路线非零；clear 时为 0。
  std::uint32_t ghost_token = 0;
  // bit0 clear：清空已提交的 ghost（原版 `#o`），此时所有点计数必须为 0。
  std::uint8_t flags = 0;
  std::uint16_t chunk_index = 0;
  std::uint16_t chunk_count = 1;
  std::uint16_t first_point_index = 0;
  std::uint16_t total_point_count = 0;
  GeoPointE6 view_origin;
  std::vector<GeoPointE6> points;

  bool operator==(const GhostRoute& rhs) const noexcept {
    return coordinate_system == rhs.coordinate_system &&
           ghost_token == rhs.ghost_token && flags == rhs.flags &&
           chunk_index == rhs.chunk_index && chunk_count == rhs.chunk_count &&
           first_point_index == rhs.first_point_index &&
           total_point_count == rhs.total_point_count &&
           view_origin == rhs.view_origin && points == rhs.points;
  }
};

constexpr std::uint8_t kGhostRouteClear = 1U << 0U;
constexpr std::uint8_t kKnownGhostRouteFlags = kGhostRouteClear;

// T3 扩展：导航页扩展状态 (0x2D)。原版 `#Q curveOn`、`#M1/#M0 progOn`、
// `#e tripOn`、`#w cleanOn`、`#f fasterAt/fasterMin` 与 ETA 到达时刻的落点。
enum NavExtrasFlag : std::uint16_t {
  // 弯道急缓上色（原版 v6.1 curveOn）。
  NavExtrasCurveOn = 1U << 0U,
  // 路程进度环开关（原版 v7.3 progOn）。
  NavExtrasProgOn = 1U << 1U,
  // 底部行程行开关（原版 v3.1 tripOn；行程行的剩余米/全程米/灯数/到达时刻
  // 分别来自 NavigationSnapshot、total_distance_m、RouteLights 与本消息）。
  NavExtrasTripOn = 1U << 2U,
  // 清爽模式（原版 v4.9 cleanOn：藏行程环/超速红圈/测速牌/底部行程）。
  NavExtrasCleanOn = 1U << 3U,
};

constexpr std::uint16_t kKnownNavExtrasFlags =
    NavExtrasCurveOn | NavExtrasProgOn | NavExtrasTripOn | NavExtrasCleanOn;

struct NavExtras {
  // 路线相关字段（arrival/faster）只在与当前快照 token/generation 一致时生效；
  // token = 0 表示无路线，此时只携带全局开关（如 cleanOn）。
  std::uint32_t route_token = 0;
  std::uint32_t route_generation = 0;
  std::uint16_t flags = 0;
  // ETA 到达时刻（unix 秒，手机直接下发）；0 = 未知。设备本地时钟小于
  // kMinArrivalUnixS 时退回 remaining_duration_s 现算（原行为不变）。
  std::uint32_t arrival_unix_s = 0;
  // FASTER ROUTE -Nmin：0 = 无提示。设备把「0 -> 非 0 的跳变」当作 fasterAt
  // 起点（与原版收到 `#f` 即盖时间戳一致），保持同一数值不刷新计时。
  std::uint8_t faster_min = 0;

  bool operator==(const NavExtras& rhs) const noexcept {
    return route_token == rhs.route_token &&
           route_generation == rhs.route_generation && flags == rhs.flags &&
           arrival_unix_s == rhs.arrival_unix_s &&
           faster_min == rhs.faster_min;
  }
};

enum MediaFlag : std::uint8_t {
  MediaConnected = 1U << 0U,
  MediaPlaying = 1U << 1U,
  MediaLikeAvailable = 1U << 2U,
  MediaLiked = 1U << 3U,
};

constexpr std::uint8_t kKnownMediaFlags =
    MediaConnected | MediaPlaying | MediaLikeAvailable | MediaLiked;

struct MediaState {
  std::uint8_t flags = 0;
  std::uint32_t track_token = 0;
  std::uint16_t position_s = 0;
  std::uint16_t duration_s = 0;
  std::string source_name;
  std::string track_title;
  std::string artist_name;

  bool operator==(const MediaState& rhs) const noexcept;
};

struct MediaLyrics {
  std::uint32_t track_token = 0;
  std::string previous_line;
  std::string current_line;
  std::string next_line;

  bool operator==(const MediaLyrics& rhs) const noexcept;
};

// Navigation is always first. Up to four three-bit slots contain page IDs
// 1...4; zero terminates the list. A zero order selects only navigation.
struct DisplaySettings {
  std::uint8_t brightness_percent = 80;
  std::uint16_t page_order = 1U | (3U << 3U);
  // Optional trailing bytes. Firmware that does not advertise the matching
  // capability receives the shorter payload.
  // nav_style 线值白名单：0 = 经典夜（墨黑），17 = 3D 夜（主题已从固件整体删除，
  // 固件收到 17 一律按墨黑处理，保留线值只为兼容旧 App），20 = MotoNav、
  // 24 = monav；其余线值非法。与固件 app_main NVS 恢复、moto_nav_ui
  // set_device_settings_ex / effective_navigation_style 四处保持一致。
  std::uint8_t nav_style = 0;
  bool has_nav_style = false;
// 0 = brand wordmark, 1 = black background + "CITROEN" wordmark, 2 = black
// background + chevron mark image, 3 = uploaded custom boot image. Persisted
// in NVS so the next boot uses it.
  std::uint8_t boot_logo = 0;
  bool has_boot_logo = false;
  // Module calibration for a slightly tilted panel mount. Rotation is signed
  // tenths of a degree (-100..+100, i.e. +/-10 degrees); the offsets shift the
  // whole rendered image by up to +/-40 pixels. Absent from older payloads.
  std::int16_t rotation_tenths_deg = 0;
  std::int8_t offset_x = 0;
  std::int8_t offset_y = 0;
  bool has_calibration = false;
  // One-shot reboot request. Only present after the calibration block when the
  // firmware advertises `CapabilityDeviceReboot`.
  bool reboot = false;
  bool has_reboot = false;
  // Wall-clock epoch (unix seconds). Only present after the calibration and
  // reboot blocks when the firmware advertises `CapabilityDeviceClock`.
  std::uint32_t clock_unix = 0;
  bool has_clock = false;
  // Speed page style, sent after the clock block when the firmware
  // advertises CapabilitySpeedStyle. show_kph: below it the idle clock is
  // drawn; color_kph: from it on the digits use color_rgb565 (0 = theme).
  std::uint8_t speed_show_kph = 15;
  std::uint8_t speed_color_kph = 60;
  std::uint16_t speed_color_rgb565 = 0;
  bool has_speed_style = false;
  // How long a message banner stays on screen, in milliseconds. Sent after the
  // speed-style block only when the firmware advertises CapabilityNoticeHold;
  // zero leaves the firmware default in place.
  std::uint16_t notice_hold_ms = 0;
  bool has_notice_hold = false;
  // 设备设置块紧随 notice_hold：高德导航投屏总开关和翻页方式。
  // 仅 has_device_settings=true 时追加 enabled u8 + page_swipe_mode u8。
  bool amap_mirror_enabled = true;
  std::uint8_t page_swipe_mode = 0;
  bool has_device_settings = false;
  // 设置页同步块紧随设备设置块，仅当固件声明 CapabilitySettingsPage 时追加：
  // settings_page_enabled u8（0/1）+ travel_mode u8（0 驾车 / 1 步行 / 2 骑行）。
  bool settings_page_enabled = true;
  std::uint8_t travel_mode = 0;
  bool has_settings_page = false;
  bool operator==(const DisplaySettings &rhs) const noexcept {
    return brightness_percent == rhs.brightness_percent && page_order == rhs.page_order &&
           nav_style == rhs.nav_style && has_nav_style == rhs.has_nav_style &&
           boot_logo == rhs.boot_logo && has_boot_logo == rhs.has_boot_logo &&
           rotation_tenths_deg == rhs.rotation_tenths_deg &&
           offset_x == rhs.offset_x && offset_y == rhs.offset_y &&
           has_calibration == rhs.has_calibration &&
           reboot == rhs.reboot && has_reboot == rhs.has_reboot &&
           clock_unix == rhs.clock_unix && has_clock == rhs.has_clock &&
           speed_show_kph == rhs.speed_show_kph &&
           speed_color_kph == rhs.speed_color_kph &&
           speed_color_rgb565 == rhs.speed_color_rgb565 &&
           has_speed_style == rhs.has_speed_style &&
           notice_hold_ms == rhs.notice_hold_ms &&
           has_notice_hold == rhs.has_notice_hold &&
           amap_mirror_enabled == rhs.amap_mirror_enabled &&
           page_swipe_mode == rhs.page_swipe_mode &&
           has_device_settings == rhs.has_device_settings &&
           settings_page_enabled == rhs.settings_page_enabled &&
           travel_mode == rhs.travel_mode &&
           has_settings_page == rhs.has_settings_page;
  }
};

// Phone -> device chunk of the raw boot image. `total_bytes` is repeated in
// every chunk so a device can restart cleanly after a dropped session. Pixels
// are little-endian RGB565, row-major, exactly the panel resolution.
constexpr std::uint32_t kMaxBootImageBytes = 512U * 512U * 2U;

struct BootImageChunk {
  std::uint32_t offset = 0;
  std::uint32_t total_bytes = 0;
  Bytes data;
  bool operator==(const BootImageChunk &rhs) const noexcept {
    return offset == rhs.offset && total_bytes == rhs.total_bytes && data == rhs.data;
  }
};

constexpr std::size_t kArtworkSide = 40;
constexpr std::size_t kArtworkRowBytes = kArtworkSide * 2;
constexpr std::size_t kArtworkMaxChunkRows = 8;

struct MediaArtwork {
  std::uint32_t track_token = 0;
  std::uint8_t first_row = 0;
  Bytes pixels;  // RGB565 little endian. Empty row zero clears the cover.
  bool operator==(const MediaArtwork &rhs) const noexcept {
    return track_token == rhs.track_token && first_row == rhs.first_row && pixels == rhs.pixels;
  }
};

enum class CameraBrand : std::uint8_t {
  Unknown = 0,
  Dji = 1,
  Insta360 = 2,
};

enum class CameraRecordingState : std::uint8_t {
  Disconnected = 0,
  Connecting = 1,
  Unavailable = 2,
  Idle = 3,
  Recording = 4,
  Starting = 5,
  Stopping = 6,
  IdleCommandFailed = 7,
  RecordingCommandFailed = 8,
  StatusUnknown = 9,
  IdleFromCommand = 10,
  RecordingFromCommand = 11,
  PreRecording = 12,
};

constexpr std::uint8_t kUnknownCameraBatteryPercent = 0xFFU;
constexpr std::uint32_t kUnknownCameraElapsedSeconds = 0xFFFF'FFFFU;

// The phone publishes confirmed recording state and telemetry. A command
// acknowledgement alone does not change the reported recording state.
struct ActionCameraState {
  CameraBrand brand = CameraBrand::Unknown;
  CameraRecordingState state = CameraRecordingState::Disconnected;
  std::uint8_t battery_percent = kUnknownCameraBatteryPercent;
  std::uint32_t elapsed_s = kUnknownCameraElapsedSeconds;
  std::uint32_t camera_token = 0;  // Identifies the phone's current camera session.
  std::string camera_name;

  bool operator==(const ActionCameraState& rhs) const noexcept;
};

// A low-frequency, atomically replaceable GTA-style local map window.  Points
// use GCJ-02 so they align with the AMap route already rendered by the device.
// The phone clips and simplifies its offline database before encoding this
// message; the ESP32 never performs a city-wide spatial query.
enum class MapRoadClass : std::uint8_t {
  Motorway = 0,
  Primary = 1,
  Secondary = 2,
  Residential = 3,
  Service = 4,
  Other = 5,
};

enum class MapBuildingClass : std::uint8_t {
  Generic = 0,
  Landmark = 1,
  Parking = 2,
};

struct MapRoadPolyline {
  MapRoadClass road_class = MapRoadClass::Other;
  // Empty when the source has no road name for this segment. The compact
  // window keeps at most kMaxMapSceneRoads names inside the BLE budget.
  std::string name;
  std::vector<GeoPointE6> points;

  bool operator==(const MapRoadPolyline& rhs) const noexcept;
};

struct MapBuildingFootprint {
  MapBuildingClass building_class = MapBuildingClass::Generic;
  // The closing point is implicit and must not repeat points.front().
  std::vector<GeoPointE6> points;

  bool operator==(const MapBuildingFootprint& rhs) const noexcept;
};

// T3 扩展：MapScene 尾部的水面/绿地多边形 feature 段（原版地图样式里的
// 水面与绿地图层）。只编码在包尾；features 为空时整段省略，字节与旧包一致。
enum class MapFeatureClass : std::uint8_t {
  Water = 0,  // 水面（河流/湖泊/海）
  Green = 1,  // 绿地（公园/植被/林地）
};

struct MapFeature {
  MapFeatureClass feature_class = MapFeatureClass::Water;
  // 闭合多边形：最后一点不重复第一点，闭合边由渲染器补上（与建筑一致）。
  std::vector<GeoPointE6> points;

  bool operator==(const MapFeature& rhs) const noexcept {
    return feature_class == rhs.feature_class && points == rhs.points;
  }
};

struct MapScene {
  CoordinateSystem coordinate_system = CoordinateSystem::Gcj02;
  std::uint32_t scene_revision = 0;
  GeoPointE6 view_origin;
  std::uint16_t radius_m = 0;
  std::vector<MapRoadPolyline> roads;
  std::vector<MapBuildingFootprint> buildings;
  // 可选 feature 段（需协商 CapabilityExtMapSceneFeatures）；空 = 旧格式。
  std::vector<MapFeature> features;

  bool operator==(const MapScene& rhs) const noexcept;
};

enum class DeviceCommandKind : std::uint8_t {
  PageSelected = 0,
  Tap = 1,
  LongPress = 2,
  SwipeLeft = 3,
  SwipeRight = 4,
  SwipeUp = 5,
  SwipeDown = 6,
  MusicPrevious = 16,
  MusicTogglePlayback = 17,
  MusicNext = 18,
  MusicLike = 19,
  MapBrowse = 20,
  MapFollow = 21,
  CameraStartRecording = 22,
  CameraStopRecording = 23,
  // 设备设置项发生变化。
  SettingChanged = 24,
};

constexpr std::uint16_t kUnknownTouchCoordinate = 0xFFFFU;

struct DeviceCommand {
  DeviceCommandKind kind = DeviceCommandKind::PageSelected;
  std::uint16_t command_id = 0;
  DisplayPage page = DisplayPage::Navigation;
  std::uint16_t x = kUnknownTouchCoordinate;
  std::uint16_t y = kUnknownTouchCoordinate;
  std::uint32_t event_time_ms = 0;
  GeoPointE6 browse_focus{};  // GCJ-02, appended only for MapBrowse.
  std::uint32_t camera_token = 0;  // Appended only for camera start/stop.
  // 仅 SettingChanged 携带：0=高德导航投屏总开关(value 0/1)，
  // 1=主题(value 0/16)，2=翻页方式(value 0=左右滑，1=上下滑)。
  std::uint8_t setting_id = 0;
  std::int32_t value = 0;

  bool operator==(const DeviceCommand& rhs) const noexcept;
};

// 圆屏→手机的触摸手势上报。固定 8 字节载荷（小端）：
//   kind:u8  phase:u8  x:u16  y:u16  scale:u8  reserved:u8
// 坐标取面板坐标原点 (0..466)，手机注入时按相对比例映射到自身屏幕。
enum class TouchGestureKind : std::uint8_t {
  Drag = 0,      // 单指拖动（Begin/Move/End 三阶段）
  Tap = 1,       // 单击（只有 End 阶段）
  DoubleTap = 2, // 双击（两次快速 Tap）
  Pinch = 3,     // 双指捏合（Scale 字段有效）
};

enum class TouchGesturePhase : std::uint8_t {
  Begin = 0,
  Move = 1,
  End = 2,
};

struct TouchGesture {
  TouchGestureKind kind = TouchGestureKind::Drag;
  TouchGesturePhase phase = TouchGesturePhase::Begin;
  std::uint16_t x = 0;        // 面板坐标 0..466
  std::uint16_t y = 0;
  std::uint8_t scale = 0;     // 捏合时的相对比例（0 = 未使用）
  std::uint8_t reserved = 0;

  bool operator==(const TouchGesture& rhs) const noexcept {
    return kind == rhs.kind && phase == rhs.phase && x == rhs.x &&
           y == rhs.y && scale == rhs.scale && reserved == rhs.reserved;
  }
};

// 画面通道：蓝牙固件槽 / Wi-Fi 固件槽。圆屏同一时刻只能跑一套协议栈。
enum class TransportChannel : std::uint8_t {
  Ble = 0,
  Wifi = 1,
};

// 手机→圆屏：请求切换画面通道。切到 Wi-Fi 时顺带下发手机个人热点凭据，
// 圆屏存进 NVS 后改写 otadata 并重启，从另一个固件槽启动。
struct TransportModeCommand {
  TransportChannel channel = TransportChannel::Ble;
  std::string ssid;
  std::string password;

  bool operator==(const TransportModeCommand& rhs) const noexcept;
};

// 手机→圆屏：表情页参与轮播的 9 种表情。mask 的 bit0..8 依次对应
// 墨镜 / 牛仔帽 / 吉他 / 吃面 / 烟斗 / 糖葫芦 / 蛋糕 / 猫须 / 爱心，
// 1 = 参与轮播，0 = 跳过。mask 为 0 时固件按「全部 9 种」处理。
struct FaceSettings {
  std::uint16_t mask = 0x1FFU;

  bool operator==(const FaceSettings& rhs) const noexcept {
    return mask == rhs.mask;
  }
};

// 手机→圆屏：一页天气。天气码沿用固件侧 weather_cond_t：
// 0 未知 / 1 晴 / 2 多云 / 3 阴 / 4 雨 / 5 雪 / 6 雷。
// 温度是摄氏度（有符号，直接按 u8 传，-128..127 原样往返）；>=120 表示手机
// 侧没有这个值，固件据此留空。city 是 UTF-8，和 weather_data_t 的 24 字节
// 缓冲对齐（23 可见字节 + 结尾 0）。
constexpr std::size_t kMaxWeatherCityBytes = 23;
constexpr std::uint8_t kWeatherCondMax = 6;
// 天气缺失值的哨兵，和固件/手机端一致。
constexpr std::int8_t kWeatherNoValue = 127;
struct WeatherInfo {
  std::uint8_t cond = 0;
  std::int8_t temp_c = 0;
  std::int8_t feels_c = kWeatherNoValue;
  std::int8_t high_c = kWeatherNoValue;
  std::int8_t low_c = kWeatherNoValue;
  // 手机端「首页设置 → 天气」的勾选：0 时固件把天气页从页序里摘掉。
  std::uint8_t page_enabled = 1;
  // 距手机侧抓取成功的秒数。圆屏没有可靠挂钟基准去减手机时间戳，所以由
  // 手机算好下发，固件收到后本地按分钟累加顶上断连的情况。
  std::uint32_t age_s = 0;
  std::string city;

  bool operator==(const WeatherInfo& rhs) const noexcept {
    return cond == rhs.cond && temp_c == rhs.temp_c &&
           feels_c == rhs.feels_c && high_c == rhs.high_c &&
           low_c == rhs.low_c && page_enabled == rhs.page_enabled &&
           age_s == rhs.age_s && city == rhs.city;
  }
};

// 手机→圆屏：车辆信息（OBD）快照。
//
// 圆屏本身没有 OBD 口，所有数据由手机连 ELM327 蓝牙盒读取后下发。
// 各字段的缩放倍率各不相同，必须与固件 vehicle_page.cpp 的显示口径一致：
//   · rpm / speed_kph / coolant_c / intake_c / map_kpa / ambient_c / odometer_km
//     —— 原值；
//   · throttle_pct / load_pct / fuel_pct —— ×10（0.1%）；
//   · fuel_rate_lph —— ×10（0.1 L/h）；
//   · battery_mv —— ×1000（mV）。
// 缺失统一用 kObdNoValue 哨兵，圆屏据此留空而不是显示 0。
constexpr std::int16_t kObdNoValue = 0x7FFF;
// 总里程用 u32（可到 429 万 km），单独一个 32 位哨兵。
constexpr std::uint32_t kObdNoValueU32 = 0xFFFFFFFFU;
// flags 比特位。
constexpr std::uint8_t kObdFlagPageEnabled = 1U << 0U;  // 圆屏显示车辆信息页

struct ObdInfo {
  // 12-25（需求 5）：flags 扩成 2 字节。
  // bit0：圆屏是否显示车辆信息（现在恒为 1，车辆信息是设置页的二级详情）。
  // bit8..15：圆屏「车辆信息」详情页要显示哪些字段（位掩码，语义与固件
  //   vehicle_page.h 的 VEHICLE_FIELD_* 一致；bit15 = 进气温度）。
  //   扩位而不是加字段：负载长度不变，旧固件收到高字节会忽略，不破坏兼容。
  std::uint16_t flags = 0;
  std::uint8_t connected = 0;          // 0 = OBD 未连接 / 1 = 已连接
  std::int16_t rpm = kObdNoValue;       // 发动机转速 r/min
  std::int16_t speed_kph = kObdNoValue; // 车速 km/h
  std::int16_t coolant_c = kObdNoValue; // 冷却液温度 ℃
  std::int16_t intake_c = kObdNoValue;  // 进气温度 ℃
  std::int16_t throttle_pct = kObdNoValue; // 节气门开度 0.1%
  std::int16_t load_pct = kObdNoValue;  // 发动机负荷 0.1%
  std::int16_t map_kpa = kObdNoValue;   // 进气歧管压力 kPa
  std::int16_t battery_mv = kObdNoValue;// 控制模块电压 mV
  std::int16_t fuel_pct = kObdNoValue;  // 油量 0.1%
  std::int16_t fuel_rate_lph = kObdNoValue; // 瞬时油耗 0.1 L/h
  std::int16_t ambient_c = kObdNoValue; // 环境温度 ℃
  std::uint32_t odometer_km = kObdNoValueU32; // 总里程 km（u32，可到 429 万 km）
  std::uint8_t dtc_count = 0;           // 故障码数量
  std::uint8_t mil = 0;                 // 故障指示灯：0 灭 / 1 亮
  std::uint8_t fuel_type = 0;           // 燃油类型（ISO 15031-6 编码）
  std::uint16_t trip_km = 0;            // 本次行驶里程 km（u16，长途不会绕回）

  bool operator==(const ObdInfo& rhs) const noexcept {
    return flags == rhs.flags && connected == rhs.connected &&
           rpm == rhs.rpm && speed_kph == rhs.speed_kph &&
           coolant_c == rhs.coolant_c && intake_c == rhs.intake_c &&
           throttle_pct == rhs.throttle_pct && load_pct == rhs.load_pct &&
           map_kpa == rhs.map_kpa && battery_mv == rhs.battery_mv &&
           fuel_pct == rhs.fuel_pct && fuel_rate_lph == rhs.fuel_rate_lph &&
           ambient_c == rhs.ambient_c && odometer_km == rhs.odometer_km &&
           dtc_count == rhs.dtc_count && mil == rhs.mil &&
           fuel_type == rhs.fuel_type && trip_km == rhs.trip_km;
  }
};

// 手机→圆屏：音乐页悬浮歌词样式。圆屏只有已烘进镜像的三档 CJK 位图字体
// （24 / 28 / 48），位图放大重采样会发糊，所以 size 是档位序号而不是像素值；
// 下一句永远自动比当前句低一档，不用单独给大小。
constexpr std::uint8_t kLyricSizeMax = 2;
constexpr std::uint8_t kLyricTiltDegMax = 12;
constexpr std::uint8_t kLyricGapPxMax = 28;
// 透明度下限：低于这个值字就基本看不见了，滑杆也不给到，全隐形会让人以为歌词丢了。
constexpr std::uint8_t kLyricOpaMin = 10;
constexpr std::uint8_t kLyricOpaMax = 100;
// flags 的比特位。目前只用到 bit0，其余留 0。
constexpr std::uint8_t kLyricFlagShowNext = 1U << 0U;

struct LyricStyle {
  std::uint8_t size = kLyricSizeMax;
  std::uint32_t current_rgb = 0xFFC24AU;  // 当前句：琥珀黄
  std::uint32_t next_rgb = 0x6EB0C8U;     // 下一句：青
  std::uint8_t current_opa = kLyricOpaMax;
  std::uint8_t next_opa = 72;
  std::uint8_t tilt_deg = 10;  // 随机微倾的上限，0 = 不倾
  std::uint8_t gap_px = 12;    // 折行行距，也决定与下一句的间距基准
  std::uint8_t flags = kLyricFlagShowNext;

  bool operator==(const LyricStyle& rhs) const noexcept {
    return size == rhs.size && current_rgb == rhs.current_rgb &&
           next_rgb == rhs.next_rgb && current_opa == rhs.current_opa &&
           next_opa == rhs.next_opa && tilt_deg == rhs.tilt_deg &&
           gap_px == rhs.gap_px && flags == rhs.flags;
  }
};

// Banner notification captured by the phone-side hook. `token` identifies the
// bulletin so repeated presentations can be deduplicated; call kinds replace
// an existing call card in place instead of queueing.
constexpr std::size_t kMaxNotificationAppBytes = 47;
constexpr std::size_t kMaxNotificationTitleBytes = 95;
constexpr std::size_t kMaxNotificationBodyBytes = 239;

enum class NotificationKind : std::uint8_t {
  Message = 0,
  CallRinging = 1,
  CallAnswered = 2,
  CallEnded = 3,
  Clear = 4,
};

struct PhoneNotification {
  NotificationKind kind = NotificationKind::Message;
  std::uint32_t token = 0;
  std::uint32_t event_unix_s = 0;
  std::string app;
  std::string title;
  std::string body;
  bool operator==(const PhoneNotification& rhs) const noexcept {
    return kind == rhs.kind && token == rhs.token &&
           event_unix_s == rhs.event_unix_s && app == rhs.app &&
           title == rhs.title && body == rhs.body;
  }
};

// Notification banner application icon, sent before the matching
// PhoneNotification. Pixels are a 48x48 RGB565 (little endian) plane
// immediately followed by a 48x48 alpha plane (RGB565A8), so rounded-corner
// transparency survives the trip.
constexpr std::uint32_t kNoticeIconSide = 48;
constexpr std::uint32_t kNoticeIconBytes =
    kNoticeIconSide * kNoticeIconSide * 3U;

struct PhoneNotificationIconChunk {
  std::uint32_t token = 0;
  std::uint32_t offset = 0;
  std::uint32_t total_bytes = 0;
  Bytes data;
  bool operator==(const PhoneNotificationIconChunk& rhs) const noexcept {
    return token == rhs.token && offset == rhs.offset &&
           total_bytes == rhs.total_bytes && data == rhs.data;
  }
};

// Photo/video carousel asset for the round display's carousel page. Photos
// are single-frame assets; the phone pre-renders videos into fixed-interval
// RGB565 frames so the device only streams pixels. Every frame is exactly
// kCarouselSide*kCarouselSide*2 bytes, concatenated back to back.
constexpr std::uint32_t kCarouselSlotCount = 5;
constexpr std::uint32_t kCarouselSide = 200;
constexpr std::uint32_t kCarouselFrameBytes =
    kCarouselSide * kCarouselSide * 2U;
// 5 s at 5 fps rounds up to 25 frames; keep one spare frame of headroom.
constexpr std::uint32_t kCarouselMaxFrames = 26;
constexpr std::uint32_t kCarouselMaxBytes =
    kCarouselFrameBytes * kCarouselMaxFrames;

enum class CarouselKind : std::uint8_t {
  Photo = 0,
  Video = 1,
};

// Slide-transition effect between carousel items, chosen in the phone app.
enum class CarouselTransition : std::uint8_t {
  None = 0,
  Fade = 1,
  Slide = 2,
  Zoom = 3,
};

struct CarouselAssetChunk {
  std::uint32_t token = 0;      // bumps on every carousel config change
  std::uint8_t slot = 0;        // 0..kCarouselSlotCount-1
  CarouselKind kind = CarouselKind::Photo;
  CarouselTransition transition = CarouselTransition::Fade;
  std::uint16_t frame_count = 1;  // photos always carry exactly one frame
  std::uint16_t frame_ms = 0;     // video frame interval; 0 for photos
  std::uint32_t offset = 0;
  std::uint32_t total_bytes = 0;
  Bytes data;
  bool operator==(const CarouselAssetChunk& rhs) const noexcept {
    return token == rhs.token && slot == rhs.slot && kind == rhs.kind &&
           transition == rhs.transition &&
           frame_count == rhs.frame_count && frame_ms == rhs.frame_ms &&
           offset == rhs.offset && total_bytes == rhs.total_bytes &&
           data == rhs.data;
  }
};

// 通用自定义资产：把「图标组」与「表情页视频」统一到一条消息里分块上传。
// 图标是 200x200 单帧小端 RGB565；表情视频是定长帧序列，圆屏播放时统一放大铺满
// 466 的圆。表情槽的总字节预算是死的（1,638,400 B = 一段视频能占的 PSRAM/storage
// 上限），所以「边长 × 帧数」只能二选一：
//   200x200 → 10 帧 ≈ 2.4fps（首版，明显像幻灯片）
//   160x160 → 32 帧 = 6.4fps（12-22 上午那版）
//   128x128 → 50 帧 = 10fps（本轮）——圆屏是 466 圆盘的放大重绘，单帧清晰度换帧率
//     划算：放大倍数 2.91 提到 3.64，换来帧间隔从 156ms 压到 100ms，卡顿感主要
//     来自间隔而不是边长。渲染侧改用 lv_image 双线性整层放大，不做额外锐化。
constexpr std::uint32_t kCustomAssetSide = 200;
constexpr std::uint32_t kCustomAssetFrameBytes =
    kCustomAssetSide * kCustomAssetSide * 2U;         // 80000 B/帧
constexpr std::uint32_t kCustomAssetFaceSide = 128;   // 表情视频帧边长
constexpr std::uint32_t kCustomAssetFaceFrameBytes =
    kCustomAssetFaceSide * kCustomAssetFaceSide * 2U;  // 32768 B/帧
constexpr std::uint32_t kCustomAssetMaxFrames = 50;  // 5s @ 10fps
// 一段资产的最大字节数：视频（50 帧 x 32768）比图标（单帧 80000）大。
constexpr std::uint32_t kCustomAssetMaxBytes =
    kCustomAssetFaceFrameBytes * kCustomAssetMaxFrames;  // 1638400
constexpr std::uint8_t kCustomAssetMaxGroups = 3;    // 最多预上传 3 组图标
constexpr std::uint8_t kCustomAssetIconSlotCount = 6;  // 设置/音乐/导航/等待/天气/车辆
constexpr std::uint8_t kCustomAssetFaceSlotCount = 3;  // 表情页 3 段视频

enum class CustomAssetCategory : std::uint8_t {
  IconGroup = 0,  // 入口图标组：slot 0..5 = 设置/音乐/导航/等待链接/天气/车辆信息
  FaceVideo = 1,  // 表情页视频：slot 0..2
};

// 按类别取帧长，协议两端都要用它来校验 total_bytes。
constexpr std::uint32_t custom_asset_frame_bytes(CustomAssetCategory category) {
  return category == CustomAssetCategory::FaceVideo ? kCustomAssetFaceFrameBytes
                                                    : kCustomAssetFrameBytes;
}

/// 一类资产的帧边长（正方形，RGB565 小端）。
constexpr std::uint32_t custom_asset_side(CustomAssetCategory category) {
  return category == CustomAssetCategory::FaceVideo ? kCustomAssetFaceSide
                                                    : kCustomAssetSide;
}

// 手机上已经装出去的 App 还在按旧几何推表情：200x200（首版，和图标同尺寸）和
// 160x160（12-22 上午那版）。若只认新尺寸，整段分块会被 validate 全量拒收，表情
// 页一帧都没有、只剩一片黑——看起来就是"上传了却没生效"。所以三档都收，播放侧按
// 反推出来的边长整层放大到 466。
constexpr std::uint32_t kCustomAssetMidFaceSide = 160;
constexpr std::uint32_t kCustomAssetMidFaceFrameBytes =
    kCustomAssetMidFaceSide * kCustomAssetMidFaceSide * 2U;  // 51200 B/帧
constexpr std::uint32_t kCustomAssetLegacyFaceSide = 200;
constexpr std::uint32_t kCustomAssetLegacyFaceFrameBytes =
    kCustomAssetLegacyFaceSide * kCustomAssetLegacyFaceSide * 2U;  // 80000 B/帧

/// 由 (frame_count, total_bytes) 反推帧边长；尺寸不合法返回 0（调用方据此拒收）。
/// 图标只认 200；表情认 128 与旧的 160、200。
constexpr std::uint32_t custom_asset_resolve_side(
    CustomAssetCategory category, std::uint32_t frame_count,
    std::uint32_t total_bytes) {
  if (frame_count == 0U || total_bytes == 0U ||
      total_bytes % frame_count != 0U) {
    return 0U;
  }
  const std::uint32_t per_frame = total_bytes / frame_count;
  if (category == CustomAssetCategory::FaceVideo) {
    if (per_frame == kCustomAssetFaceFrameBytes) return kCustomAssetFaceSide;
    if (per_frame == kCustomAssetMidFaceFrameBytes) return kCustomAssetMidFaceSide;
    if (per_frame == kCustomAssetLegacyFaceFrameBytes)
      return kCustomAssetLegacyFaceSide;
    return 0U;
  }
  return per_frame == kCustomAssetFrameBytes ? kCustomAssetSide : 0U;
}

struct CustomAssetChunk {
  std::uint32_t token = 0;       // 每次「应用一组/一段」自增；固件据此丢弃旧分块
  CustomAssetCategory category = CustomAssetCategory::IconGroup;
  std::uint8_t group = 0;         // 图标组编号 0..2（手机端管理的组，固件按类别+slot 覆盖当前显示）
  std::uint8_t slot = 0;          // 图标 0..4 / 视频 0..2
  std::uint8_t selected = 0;      // 图标：本组是否为当前选中组（1=应用）；视频恒 1
  std::uint16_t frame_count = 1;  // 静态图=1，视频=抽帧数
  std::uint16_t frame_ms = 0;     // 视频帧间隔；静态图=0
  std::uint32_t offset = 0;
  std::uint32_t total_bytes = 0;
  Bytes data;
  bool operator==(const CustomAssetChunk& rhs) const noexcept {
    return token == rhs.token && category == rhs.category &&
           group == rhs.group && slot == rhs.slot &&
           selected == rhs.selected && frame_count == rhs.frame_count &&
           frame_ms == rhs.frame_ms && offset == rhs.offset &&
           total_bytes == rhs.total_bytes && data == rhs.data;
  }
};

// Per-theme round-display background override chosen in the phone app.
// theme: 0 = 经典墨黑, 1 = 已删除的 3D 夜（槽位保留，无人使用）, 2 = 历史保留.
// Default restores the built-in palette, Color carries an RGB565 fill, Photo
// streams a 466x466 RGB565 image (row-major, little endian) in chunks.
constexpr std::uint32_t kThemeBackgroundThemeCount = 3;
constexpr std::uint32_t kThemeBackgroundSide = 466;
constexpr std::uint32_t kThemeBackgroundBytes =
    kThemeBackgroundSide * kThemeBackgroundSide * 2U;

enum class ThemeBackgroundMode : std::uint8_t {
  Default = 0,
  Color = 1,
  Photo = 2,
};

struct ThemeBackgroundChunk {
  std::uint32_t token = 0;
  std::uint8_t theme = 0;
  ThemeBackgroundMode mode = ThemeBackgroundMode::Default;
  std::uint16_t color = 0;      // RGB565 (little endian), Color mode only
  std::uint32_t offset = 0;
  std::uint32_t total_bytes = 0;  // Photo mode: kThemeBackgroundBytes
  Bytes data;
  bool operator==(const ThemeBackgroundChunk& rhs) const noexcept {
    return token == rhs.token && theme == rhs.theme && mode == rhs.mode &&
           color == rhs.color && offset == rhs.offset &&
           total_bytes == rhs.total_bytes && data == rhs.data;
  }
};

// 手机端「主题设置」：theme 0 墨黑 / 1（对应已删除的 3D 夜，槽位保留）；
// 颜色 0xRRGGBB，0 = 跟随主题
// 默认值。reset = 1 时圆屏先清空该主题的全部覆盖再应用本帧。
constexpr std::uint8_t kThemeSpeedBorderFlag = 1U << 0U;
constexpr std::uint8_t kThemeStyleResetFlag = 1U << 1U;
// v7：branch_road_pct 为显式设置值（0..100）而非「跟随默认 100%」。
constexpr std::uint8_t kThemeStyleBranchRoadSetFlag = 1U << 2U;
// v9：导航页元素位置微调的槽位数，序号与 hide_mask 的位一一对应：
// 0 车速、1 路名、2 转向箭头、3 剩余里程与红绿灯、4 车道条、
// 5 进度弧／边缘环、6 测速牌、7 电量（仅 MotoNav）。
constexpr std::uint8_t kThemeStyleElementCount = 8U;

struct ThemeStyle {
  std::uint8_t theme = 0;
  std::uint8_t flags = 0;
  std::uint8_t position_border_px = 0;
  std::uint8_t speed_border_px = 0;
  std::uint32_t progress_arc = 0;
  std::uint32_t road_name = 0;
  std::uint32_t route = 0;
  std::uint32_t road_net = 0;
  std::uint32_t maneuver = 0;
  std::uint32_t remain_distance = 0;
  std::uint32_t position_marker = 0;
  std::uint32_t position_border = 0;
  std::uint32_t speed = 0;
  std::uint32_t speed_border = 0;
  // v2 扩展字段（编码在包尾，旧版手机包缺这些字节时固件按 0=默认处理）：
  // 粗细/线宽按像素计，0 = 跟随固件默认；缩放按百分比 50..200，0 = 默认 100。
  std::uint8_t progress_arc_px = 0;
  std::uint8_t progress_border_px = 0;
  std::uint32_t progress_border = 0;
  std::uint8_t maneuver_size = 0;
  std::uint8_t remain_size = 0;
  // v3 扩展（仍在包尾，旧包缺这些字节按 0=默认处理）：车速页时间显示。
  std::uint8_t time_format = 0;  // 0 = 24 小时制；1 = 12 小时制
  std::uint8_t time_size = 0;    // 字体缩放百分比 50..200，0 = 默认 100
  std::uint32_t time_color = 0;  // 时间颜色 0xRRGGBB，0 = 跟随固件默认
  // v4 扩展（包尾）：墨黑进度弧位置 + MotoNav 元素级设置。
  // progress_arc_pos: 0 = 默认（右上弧），1 = 上，2 = 下，3 = 左，4 = 右。
  // speed_size / road_name_size: 字号缩放百分比 50..200，0 = 默认。
  // hide_mask: MotoNav 元素隐藏位：bit0 车速、bit1 路名、bit2 转向箭头、
  //   bit3 剩余里程与红绿灯、bit4 车道条、bit5 边缘环、bit6 测速牌。
  std::uint8_t progress_arc_pos = 0;
  std::uint8_t speed_size = 0;
  std::uint8_t road_name_size = 0;
  std::uint8_t hide_mask = 0;
  // v5 扩展（包尾）：进度弧端点圆点、弧距边距离、MotoNav 地图配色。
  // arc_dot_px: 端点圆点直径像素 1..24，0 = 不画。
  // arc_margin_px: 弧外缘距屏幕边缘的像素 0..40，0 = 跟随固件默认。
  // arc_dot_color / map_block / map_park / map_water / route_shadow:
  //   0xRRGGBB，0 = 跟随主题默认。
  std::uint8_t arc_dot_px = 0;
  std::uint8_t arc_margin_px = 0;
  std::uint32_t arc_dot_color = 0;
  std::uint32_t map_block = 0;
  std::uint32_t map_park = 0;
  std::uint32_t map_water = 0;
  std::uint32_t route_shadow = 0;
  // v6 扩展（包尾）：MotoNav 底部「剩余米数」字体描边，与车头箭头的
  // position_border_px / position_border 同一套语义。
  // remain_border_px: 描边宽度像素 0..12，0 = 跟随固件默认（2px）。
  // remain_border: 描边颜色 0xRRGGBB，0 = 跟随固件默认（黑）。
  std::uint8_t remain_border_px = 0;
  std::uint32_t remain_border = 0;
  // v7 扩展（包尾）：路网范围、建筑物显隐、支路网显示范围。
  // network_mode:    0/1 = 完整路网（默认），2 = 仅主路网。
  // buildings_mode:  0/1 = 显示建筑物（默认），2 = 隐藏建筑物。
  // branch_road_pct: 0..100，支路网显示范围百分比；0 = 仅显示当前路径沿线
  //                  的路网，100 = 显示完整路网。仅当 kThemeStyleBranchRoadSetFlag
  //                  置位时生效，否则固件按默认 100% 渲染。
  std::uint8_t network_mode = 0;
  std::uint8_t buildings_mode = 0;
  std::uint8_t branch_road_pct = 0;
  // v8 扩展（追加尾部）：极简地图开关。
  // map_minimal: 0 = 正常地图（默认），1 = 只画路线与沿途路口交叉带，
  //              不画水面/绿地/建筑/背景路网与路名。
  std::uint8_t map_minimal = 0;
  // v9 扩展（包尾，16 字节）：导航页元素位置微调，单位像素、有符号，
  // 0 = 固件默认位置。槽位含义见 kThemeStyleElementCount 注释，范围 ±80。
  std::int8_t elem_dx[kThemeStyleElementCount] = {};
  std::int8_t elem_dy[kThemeStyleElementCount] = {};
  bool element_offsets_equal(const ThemeStyle& rhs) const noexcept {
    for (std::uint8_t i = 0; i < kThemeStyleElementCount; ++i) {
      if (elem_dx[i] != rhs.elem_dx[i] || elem_dy[i] != rhs.elem_dy[i]) {
        return false;
      }
    }
    return true;
  }
  bool operator==(const ThemeStyle& rhs) const noexcept {
    return theme == rhs.theme && flags == rhs.flags &&
           position_border_px == rhs.position_border_px &&
           speed_border_px == rhs.speed_border_px &&
           progress_arc == rhs.progress_arc && road_name == rhs.road_name &&
           route == rhs.route && road_net == rhs.road_net &&
           maneuver == rhs.maneuver &&
           remain_distance == rhs.remain_distance &&
           position_marker == rhs.position_marker &&
           position_border == rhs.position_border && speed == rhs.speed &&
           speed_border == rhs.speed_border &&
           progress_arc_px == rhs.progress_arc_px &&
           progress_border_px == rhs.progress_border_px &&
           progress_border == rhs.progress_border &&
           maneuver_size == rhs.maneuver_size &&
           remain_size == rhs.remain_size &&
           time_format == rhs.time_format && time_size == rhs.time_size &&
           time_color == rhs.time_color &&
           progress_arc_pos == rhs.progress_arc_pos &&
           speed_size == rhs.speed_size &&
           road_name_size == rhs.road_name_size && hide_mask == rhs.hide_mask &&
           arc_dot_px == rhs.arc_dot_px &&
           arc_margin_px == rhs.arc_margin_px &&
           arc_dot_color == rhs.arc_dot_color && map_block == rhs.map_block &&
           map_park == rhs.map_park && map_water == rhs.map_water &&
           route_shadow == rhs.route_shadow &&
           remain_border_px == rhs.remain_border_px &&
           remain_border == rhs.remain_border &&
           network_mode == rhs.network_mode &&
           buildings_mode == rhs.buildings_mode &&
           branch_road_pct == rhs.branch_road_pct &&
           map_minimal == rhs.map_minimal && element_offsets_equal(rhs);
  }
};

// 0x2E：512x512 北向 OSM 底图马赛克中的一块 128x128 JPEG 分片。
// origin 是马赛克中心（GCJ-02 E6），pixels_per_meter_x100 是底图分辨率
// （例如 57 = 0.57 px/m，与固件投影的 0.44*466/360 = 0.5698 px/m 对齐）。
// 固件按 (revision, tile_x, tile_y) 重组 JPEG，解码成 RGB565_BE 后写进
// PSRAM 马赛克，再依 ui.map_projection 逆仿射合成到地图画布。
struct RasterTileChunk {
  std::uint32_t revision = 0;
  std::uint16_t tile_x = 0;
  std::uint16_t tile_y = 0;
  std::uint16_t mosaic_width = kRasterMosaicSize;
  std::uint16_t mosaic_height = kRasterMosaicSize;
  std::uint32_t offset = 0;
  std::uint32_t total_bytes = 0;
  std::int32_t origin_lat_e6 = 0;
  std::int32_t origin_lon_e6 = 0;
  std::uint16_t pixels_per_meter_x100 = 57;
  std::uint8_t format = 1;  // 1 = JPEG
  std::uint8_t flags = 0;   // kRasterFlagTileEnd / Reset / MosaicEnd
  Bytes data;
  bool operator==(const RasterTileChunk& rhs) const noexcept {
    return revision == rhs.revision && tile_x == rhs.tile_x &&
           tile_y == rhs.tile_y && mosaic_width == rhs.mosaic_width &&
           mosaic_height == rhs.mosaic_height && offset == rhs.offset &&
           total_bytes == rhs.total_bytes &&
           origin_lat_e6 == rhs.origin_lat_e6 &&
           origin_lon_e6 == rhs.origin_lon_e6 &&
           pixels_per_meter_x100 == rhs.pixels_per_meter_x100 &&
           format == rhs.format && flags == rhs.flags && data == rhs.data;
  }
};

struct NavFrameChunk {
  std::uint32_t frame_id = 0;
  std::uint32_t offset = 0;
  std::uint32_t total_bytes = 0;
  std::uint16_t width = 0;
  std::uint16_t height = 0;
  std::uint8_t format = 1;  // 1 = 完整 JPEG；2 = MTR1 区域图块
  std::uint8_t flags = 0;   // bit0 final, bit1 stop
  Bytes data;
  bool operator==(const NavFrameChunk& rhs) const noexcept {
    return frame_id == rhs.frame_id && offset == rhs.offset &&
           total_bytes == rhs.total_bytes && width == rhs.width &&
           height == rhs.height && format == rhs.format &&
           flags == rhs.flags && data == rhs.data;
  }
};

using Message = std::variant<ConnectionStatus,
                             Heartbeat,
                             Ack,
                             NavigationSnapshot,
                             RouteGeometry,
                             TrafficDeviation,
                             MediaState,
                             MediaLyrics,
                             MapScene,
                             ActionCameraState,
                             DisplaySettings,
                             MediaArtwork,
                             AheadGuidance,
                             BootImageChunk,
                             ZoneState,
                             PhoneNotification,
                             PhoneNotificationIconChunk,
                             CarouselAssetChunk,
                             ThemeBackgroundChunk,
                             ThemeStyle,
                             NavFrameChunk,
                             DeviceCommand,
                             TouchGesture,
                             TransportModeCommand,
                             FaceSettings,
                             WeatherInfo,
                             LyricStyle,
                             CustomAssetChunk,
                             CapabilityExt,
                             RouteCameras,
                             RouteLights,
                             GhostRoute,
                             NavExtras,
                             RasterTileChunk,
                             ObdInfo>;

using MessageResult = Result<Message>;

[[nodiscard]] MessageType message_type(const Message& message) noexcept;
[[nodiscard]] BytesResult encode_message(const Message& message);
[[nodiscard]] MessageResult decode_message(MessageType type,
                                           ByteView payload);

// Stable non-cryptographic association token for the existing string
// RouteBundle::route_id. Both endpoints hash the exact UTF-8 bytes.
[[nodiscard]] std::uint32_t route_token(std::string_view route_id) noexcept;

}  // namespace moto::ble
