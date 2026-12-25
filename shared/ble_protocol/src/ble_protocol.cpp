#include "moto/ble_protocol/ble_protocol.hpp"

#include <algorithm>
#include <cstring>
#include <limits>
#include <tuple>
#include <type_traits>
#include <utility>

namespace moto::ble {
namespace {

constexpr std::uint32_t kMaximumU24 = 0x00FF'FFFFU;
constexpr std::size_t kMaxRoadNameBytes = 63;
constexpr std::size_t kMaxInstructionBytes = 95;
constexpr std::size_t kMaxMediaSourceBytes = 31;
constexpr std::size_t kMaxTrackTitleBytes = 63;
constexpr std::size_t kMaxArtistNameBytes = 47;
constexpr std::size_t kMaxMediaLyricLineBytes = 95;
constexpr std::int64_t kMaxMapSceneCoordinateDeltaE6 = 100'000;

class Writer {
 public:
  void u8(std::uint8_t value) { bytes_.push_back(value); }

  void u16(std::uint16_t value) {
    u8(static_cast<std::uint8_t>(value & 0xFFU));
    u8(static_cast<std::uint8_t>((value >> 8U) & 0xFFU));
  }

  void u24(std::uint32_t value) {
    u8(static_cast<std::uint8_t>(value & 0xFFU));
    u8(static_cast<std::uint8_t>((value >> 8U) & 0xFFU));
    u8(static_cast<std::uint8_t>((value >> 16U) & 0xFFU));
  }

  void u32(std::uint32_t value) {
    u16(static_cast<std::uint16_t>(value & 0xFFFFU));
    u16(static_cast<std::uint16_t>((value >> 16U) & 0xFFFFU));
  }

  void s32(std::int32_t value) {
    u32(static_cast<std::uint32_t>(value));
  }

  void s16(std::int16_t value) {
    u16(static_cast<std::uint16_t>(value));
  }

  void signed_varint(std::int32_t value) {
    const std::int64_t wide = value;
    std::uint32_t encoded = wide >= 0
                                ? static_cast<std::uint32_t>(wide * 2)
                                : static_cast<std::uint32_t>((-wide * 2) - 1);
    do {
      std::uint8_t byte = static_cast<std::uint8_t>(encoded & 0x7FU);
      encoded >>= 7U;
      if (encoded != 0U) {
        byte = static_cast<std::uint8_t>(byte | 0x80U);
      }
      u8(byte);
    } while (encoded != 0U);
  }

  void string_u8(const std::string& value) {
    u8(static_cast<std::uint8_t>(value.size()));
    bytes_.insert(bytes_.end(), value.begin(), value.end());
  }

  [[nodiscard]] Bytes take() { return std::move(bytes_); }

 private:
  Bytes bytes_;
};

class Reader {
 public:
  explicit Reader(ByteView bytes) : bytes_(bytes) {
    if (bytes.size > 0 && bytes.data == nullptr) {
      fail(Error::InvalidArgument);
    }
  }

  [[nodiscard]] bool ok() const noexcept { return error_ == Error::None; }
  [[nodiscard]] Error error() const noexcept { return error_; }
  [[nodiscard]] std::size_t offset() const noexcept { return error_offset_; }
  [[nodiscard]] std::size_t remaining() const noexcept {
    return position_ <= bytes_.size ? bytes_.size - position_ : 0;
  }

  std::uint8_t u8() {
    if (!need(1)) {
      return 0;
    }
    return bytes_.data[position_++];
  }

  std::uint16_t u16() {
    const std::uint16_t low = u8();
    const std::uint16_t high = u8();
    return static_cast<std::uint16_t>(low | (high << 8U));
  }

  std::uint32_t u24() {
    const std::uint32_t low = u8();
    const std::uint32_t middle = u8();
    const std::uint32_t high = u8();
    return low | (middle << 8U) | (high << 16U);
  }

  std::uint32_t u32() {
    const std::uint32_t low = u16();
    const std::uint32_t high = u16();
    return low | (high << 16U);
  }

  std::int32_t s32() { return static_cast<std::int32_t>(u32()); }

  std::int16_t s16() { return static_cast<std::int16_t>(u16()); }

  std::int32_t signed_varint() {
    std::uint32_t encoded = 0;
    std::size_t byte_count = 0;
    for (; byte_count < 5; ++byte_count) {
      if (!need(1)) {
        return 0;
      }
      const std::uint8_t byte = bytes_.data[position_++];
      if (byte_count == 4 && (byte & 0xF0U) != 0U) {
        fail(Error::InvalidVarint);
        return 0;
      }
      encoded |= static_cast<std::uint32_t>(byte & 0x7FU)
                 << static_cast<unsigned>(byte_count * 7U);
      if ((byte & 0x80U) == 0U) {
        if (byte_count > 0) {
          const unsigned prior_bits =
              static_cast<unsigned>(byte_count * 7U);
          if (encoded < (std::uint32_t{1} << prior_bits)) {
            fail(Error::InvalidVarint);
            return 0;
          }
        }
        const std::int64_t decoded =
            (encoded & 1U) == 0U
                ? static_cast<std::int64_t>(encoded >> 1U)
                : -static_cast<std::int64_t>((encoded >> 1U) + 1U);
        if (decoded < std::numeric_limits<std::int32_t>::min() ||
            decoded > std::numeric_limits<std::int32_t>::max()) {
          fail(Error::InvalidVarint);
          return 0;
        }
        return static_cast<std::int32_t>(decoded);
      }
    }
    fail(Error::InvalidVarint);
    return 0;
  }

  std::string string_u8(std::size_t maximum_size) {
    const std::size_t length = u8();
    if (!ok()) {
      return {};
    }
    if (length > maximum_size) {
      fail(Error::StringTooLong);
      return {};
    }
    if (!need(length)) {
      return {};
    }
    const auto* begin = reinterpret_cast<const char*>(bytes_.data + position_);
    position_ += length;
    return std::string(begin, length);
  }

  void require_end() {
    if (ok() && position_ != bytes_.size) {
      fail(Error::TrailingPayload);
    }
  }

  void fail(Error error) {
    if (error_ == Error::None) {
      error_ = error;
      error_offset_ = position_;
    }
  }

 private:
  bool need(std::size_t count) {
    if (!ok()) {
      return false;
    }
    if (count > remaining()) {
      fail(Error::TruncatedPayload);
      return false;
    }
    return true;
  }

  ByteView bytes_;
  std::size_t position_ = 0;
  Error error_ = Error::None;
  std::size_t error_offset_ = 0;
};

template <typename Enum>
bool enum_at_most(Enum value, Enum maximum) {
  using Raw = std::underlying_type_t<Enum>;
  return static_cast<Raw>(value) <= static_cast<Raw>(maximum);
}

bool valid_role(EndpointRole role) {
  return role == EndpointRole::Phone || role == EndpointRole::Device;
}

bool valid_connection_state(ConnectionState state) {
  return enum_at_most(state, ConnectionState::Closing);
}

bool valid_ack_status(AckStatus status) {
  return enum_at_most(status, AckStatus::Duplicate);
}

bool valid_navigation_state(NavigationState state) {
  return enum_at_most(state, NavigationState::Arrived);
}

bool valid_maneuver(Maneuver maneuver) {
  return enum_at_most(maneuver, Maneuver::Arrive);
}

bool valid_traffic_level(TrafficLevel level) {
  return enum_at_most(level, TrafficLevel::Severe);
}

bool valid_network_state(NetworkState state) {
  return enum_at_most(state, NetworkState::Online);
}

bool valid_coordinate_system(CoordinateSystem system) {
  return system == CoordinateSystem::Wgs84 ||
         system == CoordinateSystem::Gcj02;
}

bool valid_display_page(DisplayPage page) {
  // Settings 使用保留页号 7、表情页使用 8，不能顺带放开中间未定义页号。
  return page == DisplayPage::Navigation || page == DisplayPage::Speed ||
         page == DisplayPage::Compass || page == DisplayPage::Music ||
         page == DisplayPage::Camera || page == DisplayPage::Settings ||
         page == DisplayPage::Face;
}

bool valid_map_road_class(MapRoadClass road_class) {
  return enum_at_most(road_class, MapRoadClass::Other);
}

bool valid_map_building_class(MapBuildingClass building_class) {
  return enum_at_most(building_class, MapBuildingClass::Parking);
}

bool valid_lane_turn(LaneTurn turn) {
  return enum_at_most(turn, LaneTurn::UTurn);
}

bool valid_signal_state(SignalState state) {
  return enum_at_most(state, SignalState::Green);
}

bool valid_command_kind(DeviceCommandKind kind) {
  switch (kind) {
    case DeviceCommandKind::PageSelected:
    case DeviceCommandKind::Tap:
    case DeviceCommandKind::LongPress:
    case DeviceCommandKind::SwipeLeft:
    case DeviceCommandKind::SwipeRight:
    case DeviceCommandKind::SwipeUp:
    case DeviceCommandKind::SwipeDown:
    case DeviceCommandKind::MusicPrevious:
    case DeviceCommandKind::MusicTogglePlayback:
    case DeviceCommandKind::MusicNext:
    case DeviceCommandKind::MusicLike:
    case DeviceCommandKind::MapBrowse:
    case DeviceCommandKind::MapFollow:
    case DeviceCommandKind::CameraStartRecording:
    case DeviceCommandKind::CameraStopRecording:
    case DeviceCommandKind::SettingChanged:
      return true;
  }
  return false;
}

bool is_camera_command(DeviceCommandKind kind) {
  return kind == DeviceCommandKind::CameraStartRecording ||
         kind == DeviceCommandKind::CameraStopRecording;
}

bool valid_geo_point(const GeoPointE6& point) {
  return point.latitude_e6 >= -90'000'000 &&
         point.latitude_e6 <= 90'000'000 &&
         point.longitude_e6 >= -180'000'000 &&
         point.longitude_e6 <= 180'000'000;
}

Error validate(const ConnectionStatus& value) {
  if (!valid_role(value.role) || !valid_connection_state(value.state)) {
    return Error::InvalidEnum;
  }
  if (value.minimum_version == 0 ||
      value.minimum_version > value.maximum_version ||
      value.session_id == 0 || value.max_frame_size <= kFrameOverhead ||
      value.max_frame_size > kMaxBleAttributeValueSize ||
      value.heartbeat_interval_ms < 250) {
    return Error::OutOfRange;
  }
  return Error::None;
}

Error validate(const Heartbeat& value) {
  const auto flags = value.status_flags;
  const bool valid_flags = flags == 0 ||
      ((flags & ~0x7FU) == 0 && (flags & kDisplayPageOrderPresent) != 0 &&
       valid_display_page_order(static_cast<std::uint8_t>(flags & 0x3FU)));
  return value.session_id == 0 || !valid_flags ? Error::OutOfRange : Error::None;
}

Error validate(const Ack& value) {
  if (value.acknowledged_sequence == 0) {
    return Error::SequenceZero;
  }
  return valid_ack_status(value.status) ? Error::None : Error::InvalidEnum;
}

Error validate(const NavigationSnapshot& value) {
  if (!valid_navigation_state(value.state) ||
      !valid_network_state(value.network) ||
      !valid_display_page(value.display_page) ||
      !valid_maneuver(value.maneuver) ||
      !valid_traffic_level(value.traffic)) {
    return Error::InvalidEnum;
  }
  if ((value.flags & ~kKnownNavigationFlags) != 0U ||
      value.heading_cdeg >= 36'000 || value.roundabout_exit > 32) {
    return Error::OutOfRange;
  }
  if ((value.flags & NavigationHasRouteView) != 0U &&
      (value.route_token == 0 || value.route_generation == 0)) {
    return Error::OutOfRange;
  }
  if (value.road_name.size() > kMaxRoadNameBytes ||
      value.instruction.size() > kMaxInstructionBytes) {
    return Error::StringTooLong;
  }
  return Error::None;
}

Error validate(const ZoneState& value) {
  if ((value.flags & ~kKnownZoneStateFlags) != 0U || value.progress > 100) {
    return Error::OutOfRange;
  }
  return Error::None;
}

Error validate(const PhoneNotification& value) {
  if (static_cast<std::uint8_t>(value.kind) >
      static_cast<std::uint8_t>(NotificationKind::Clear)) {
    return Error::InvalidEnum;
  }
  if (value.app.size() > kMaxNotificationAppBytes ||
      value.title.size() > kMaxNotificationTitleBytes ||
      value.body.size() > kMaxNotificationBodyBytes) {
    return Error::StringTooLong;
  }
  return Error::None;
}

Error validate(const PhoneNotificationIconChunk& value) {
  if (value.total_bytes != kNoticeIconBytes || value.token == 0 ||
      value.data.empty() || value.offset > value.total_bytes ||
      value.data.size() > value.total_bytes - value.offset) {
    return Error::OutOfRange;
  }
  return Error::None;
}

Error validate(const CarouselAssetChunk& value) {
  if (value.token == 0 || value.slot >= kCarouselSlotCount ||
      static_cast<std::uint8_t>(value.kind) > 1 ||
      static_cast<std::uint8_t>(value.transition) > 3 ||
      (value.kind == CarouselKind::Video &&
       (value.frame_ms < 100 || value.frame_ms > 1000)) ||
      value.frame_count == 0 ||
      value.frame_count > kCarouselMaxFrames ||
      value.total_bytes != value.frame_count * kCarouselFrameBytes ||
      value.data.empty() || value.offset > value.total_bytes ||
      value.data.size() > value.total_bytes - value.offset) {
    return Error::OutOfRange;
  }
  return Error::None;
}

Error validate(const CustomAssetChunk& value) {
  if (value.token == 0 ||
      static_cast<std::uint8_t>(value.category) > 1 ||
      value.group >= kCustomAssetMaxGroups ||
      value.selected > 1 || value.frame_count == 0 ||
      value.frame_count > kCustomAssetMaxFrames) {
    return Error::OutOfRange;
  }
  const std::uint8_t max_slot =
      value.category == CustomAssetCategory::IconGroup
          ? kCustomAssetIconSlotCount
          : kCustomAssetFaceSlotCount;
  if (value.slot >= max_slot) return Error::OutOfRange;
  // 视频必须给出合法的帧间隔；静态图只有一帧且帧间隔为 0。
  if (value.category == CustomAssetCategory::FaceVideo) {
    if (value.frame_ms < 100 || value.frame_ms > 1000)
      return Error::OutOfRange;
  } else if (value.frame_count != 1 || value.frame_ms != 0) {
    return Error::OutOfRange;
  }
  // 帧长按类别取，表情还认旧几何 160x160 / 200x200（见 custom_asset_resolve_side）：
  // 只认新尺寸会把已装 App 的整段上传静默丢掉，表情页只剩一片黑。
  const std::uint32_t side = custom_asset_resolve_side(
      value.category, static_cast<std::uint32_t>(value.frame_count),
      value.total_bytes);
  if (side == 0U || value.total_bytes > kCustomAssetMaxBytes ||
      value.data.empty() || value.offset > value.total_bytes ||
      value.data.size() > value.total_bytes - value.offset) {
    return Error::OutOfRange;
  }
  return Error::None;
}

Error validate(const ThemeBackgroundChunk& value) {
  if (value.token == 0 || value.theme >= kThemeBackgroundThemeCount ||
      static_cast<std::uint8_t>(value.mode) > 2) {
    return Error::OutOfRange;
  }
  if (value.mode != ThemeBackgroundMode::Photo) {
    return value.data.empty() ? Error::None : Error::OutOfRange;
  }
  if (value.total_bytes != kThemeBackgroundBytes || value.data.empty() ||
      value.offset > value.total_bytes ||
      value.data.size() > value.total_bytes - value.offset) {
    return Error::OutOfRange;
  }
  return Error::None;
}

Error validate(const NavFrameChunk& value) {
  if ((value.flags & ~0x03U) != 0U ||
      (value.format != 0U && value.format != 1U && value.format != 2U)) {
    return Error::OutOfRange;
  }
  if (value.total_bytes == 0U) {
    return (value.flags & 0x02U) != 0U && value.data.empty()
               ? Error::None
               : Error::OutOfRange;
  }
  if (value.frame_id == 0 || value.total_bytes > kMaxNavFrameBytes ||
      value.width == 0 || value.height == 0 || value.width > 1024 ||
      value.height > 1024 || value.data.empty() ||
      value.offset > value.total_bytes ||
      value.data.size() > value.total_bytes - value.offset) {
    return Error::OutOfRange;
  }
  if ((value.flags & 0x01U) != 0U &&
      value.offset + value.data.size() != value.total_bytes) {
    return Error::OutOfRange;
  }
  return Error::None;
}

Error validate(const AheadGuidance& value) {
  if ((value.flags & ~kKnownAheadGuidanceFlags) != 0U) {
    return Error::OutOfRange;
  }
  if (value.route_token == 0 || value.route_generation == 0) {
    return Error::OutOfRange;
  }
  if (value.lanes.size() > kMaxAheadLanes) {
    return Error::TooManyItems;
  }
  const bool has_lanes = (value.flags & GuidanceHasLanes) != 0U;
  if (has_lanes == value.lanes.empty()) {
    return Error::OutOfRange;
  }
  if (value.lanes.empty()) {
    if (value.recommended_mask != 0U) {
      return Error::OutOfRange;
    }
  } else {
    const unsigned lane_bits = (1U << value.lanes.size()) - 1U;
    if ((value.recommended_mask & ~lane_bits) != 0U) {
      return Error::OutOfRange;
    }
    for (const LaneTurn turn : value.lanes) {
      if (!valid_lane_turn(turn)) {
        return Error::InvalidEnum;
      }
    }
  }

  if (!valid_signal_state(value.signal)) {
    return Error::InvalidEnum;
  }
  if (value.signal_countdown_s > kMaxSignalCountdownS ||
      value.signal_distance_m > kMaxSignalDistanceM) {
    return Error::OutOfRange;
  }
  const bool has_signal = (value.flags & GuidanceHasSignal) != 0U;
  if (has_signal) {
    if (value.signal == SignalState::Unknown) {
      return Error::OutOfRange;
    }
  } else if (value.signal != SignalState::Unknown ||
             value.signal_countdown_s != 0U ||
             value.signal_distance_m != 0U) {
    return Error::OutOfRange;
  }

  // T3 扩展尾部 laneBg/laneFr：要么整段缺失（旧包），要么两组都与 lanes
  // 等长且取值合法。lane_fr 允许 kLaneGroupNotRecommended（本车道不推荐）。
  if (!value.lane_bg.empty()) {
    if (value.lanes.empty() || value.lane_bg.size() != value.lanes.size() ||
        value.lane_fr.size() != value.lanes.size()) {
      return Error::OutOfRange;
    }
    for (std::size_t i = 0; i < value.lane_bg.size(); ++i) {
      if (!valid_lane_turn(static_cast<LaneTurn>(value.lane_bg[i]))) {
        return Error::InvalidEnum;
      }
      const std::uint8_t fr = value.lane_fr[i];
      if (fr != kLaneGroupNotRecommended &&
          !valid_lane_turn(static_cast<LaneTurn>(fr))) {
        return Error::InvalidEnum;
      }
    }
  } else if (!value.lane_fr.empty()) {
    return Error::OutOfRange;
  }
  return Error::None;
}

Error validate(const RouteGeometry& value) {
  if (!valid_coordinate_system(value.coordinate_system)) {
    return Error::InvalidEnum;
  }
  // Existing RouteBundle geometry is explicitly GCJ-02. WGS84 remains a
  // defined enum value for other future point messages, not route geometry.
  if (value.coordinate_system != CoordinateSystem::Gcj02 ||
      value.route_token == 0 || value.route_generation == 0 ||
      value.chunk_count == 0 || value.chunk_index >= value.chunk_count ||
      value.total_point_count == 0 || value.points.empty() ||
      value.total_point_count > kMaxRoutePointsPerChunk ||
      value.chunk_count > value.total_point_count ||
      value.first_point_index > value.total_point_count ||
      value.points.size() > kMaxRoutePointsPerChunk ||
      value.first_point_index + value.points.size() >
          value.total_point_count) {
    return Error::OutOfRange;
  }
  if ((value.chunk_index == 0 && value.first_point_index != 0) ||
      (value.chunk_index != 0 && value.first_point_index == 0) ||
      (value.chunk_index + 1 != value.chunk_count &&
       value.first_point_index + value.points.size() >=
           value.total_point_count) ||
      (value.chunk_index + 1 == value.chunk_count &&
       value.first_point_index + value.points.size() !=
           value.total_point_count)) {
    return Error::OutOfRange;
  }
  for (const GeoPointE6& point : value.points) {
    if (!valid_geo_point(point)) {
      return Error::OutOfRange;
    }
  }
  if (!valid_geo_point(value.view_origin)) {
    return Error::OutOfRange;
  }
  return Error::None;
}

Error validate(const TrafficDeviation& value) {
  if ((value.flags & ~kKnownTrafficDeviationFlags) != 0U) {
    return Error::OutOfRange;
  }
  if (value.segments.size() > kMaxTrafficSegments) {
    return Error::TooManyItems;
  }
  if (value.route_token == 0 || value.route_generation == 0) {
    return Error::OutOfRange;
  }
  std::uint64_t previous_end = 0;
  for (const TrafficSegment& segment : value.segments) {
    if (!valid_traffic_level(segment.level)) {
      return Error::InvalidEnum;
    }
    if (segment.length_m == 0 || segment.start_offset_m > kMaximumU24 ||
        segment.length_m > kMaximumU24 ||
        segment.start_offset_m < previous_end) {
      return Error::OutOfRange;
    }
    previous_end = static_cast<std::uint64_t>(segment.start_offset_m) +
                   segment.length_m;
    if (previous_end > kMaximumU24) {
      return Error::OutOfRange;
    }
  }
  return Error::None;
}

Error validate(const MediaState& value) {
  if ((value.flags & ~kKnownMediaFlags) != 0U) {
    return Error::OutOfRange;
  }
  if (value.source_name.size() > kMaxMediaSourceBytes ||
      value.track_title.size() > kMaxTrackTitleBytes ||
      value.artist_name.size() > kMaxArtistNameBytes) {
    return Error::StringTooLong;
  }
  return Error::None;
}

Error validate(const MediaLyrics& value) {
  if (value.previous_line.size() > kMaxMediaLyricLineBytes ||
      value.current_line.size() > kMaxMediaLyricLineBytes ||
      value.next_line.size() > kMaxMediaLyricLineBytes) {
    return Error::StringTooLong;
  }
  return Error::None;
}

Error validate(const ThemeStyle& value) {
  // 0 = 经典墨黑, 20 = MotoNav（固件桥接再映射到 NVS 槽位 1）
  if (value.theme != 0U && value.theme != 20U) return Error::OutOfRange;
  if ((value.flags & static_cast<std::uint8_t>(
           ~(kThemeSpeedBorderFlag | kThemeStyleResetFlag |
             kThemeStyleBranchRoadSetFlag))) != 0U) {
    return Error::OutOfRange;
  }
  if (value.remain_border_px > 12U) return Error::OutOfRange;
  if (value.network_mode > 2U || value.buildings_mode > 2U ||
      value.branch_road_pct > 100U || value.map_minimal > 1U) {
    return Error::OutOfRange;
  }
  if (value.position_border_px > 12U || value.speed_border_px > 12U) {
    return Error::OutOfRange;
  }
  if (value.progress_arc_pos > 4U) return Error::OutOfRange;
  if (value.arc_dot_px > 24U || value.arc_margin_px > 40U) {
    return Error::OutOfRange;
  }
  const std::uint32_t colors[] = {
      value.progress_arc, value.road_name,     value.route,
      value.road_net,     value.maneuver,      value.remain_distance,
      value.position_marker, value.position_border, value.speed,
      value.speed_border, value.remain_border,
  };
  for (const std::uint32_t color : colors) {
    if (color > 0xFFFFFFU) return Error::OutOfRange;
  }
  return Error::None;
}

Error validate(const MapScene& value) {
  if (value.coordinate_system != CoordinateSystem::Gcj02) {
    return valid_coordinate_system(value.coordinate_system)
               ? Error::OutOfRange
               : Error::InvalidEnum;
  }
  if (value.scene_revision == 0 || value.radius_m < 100 ||
      value.radius_m > 1'500 || !valid_geo_point(value.view_origin)) {
    return Error::OutOfRange;
  }
  if (value.roads.size() > kMaxMapSceneRoads ||
      value.buildings.size() > kMaxMapSceneBuildings) {
    return Error::TooManyItems;
  }

  std::size_t road_points = 0;
  std::size_t building_points = 0;
  const auto validate_point = [&value](const GeoPointE6& point) {
    if (!valid_geo_point(point)) {
      return false;
    }
    const std::int64_t latitude_delta =
        static_cast<std::int64_t>(point.latitude_e6) -
        value.view_origin.latitude_e6;
    const std::int64_t longitude_delta =
        static_cast<std::int64_t>(point.longitude_e6) -
        value.view_origin.longitude_e6;
    return latitude_delta >= -kMaxMapSceneCoordinateDeltaE6 &&
           latitude_delta <= kMaxMapSceneCoordinateDeltaE6 &&
           longitude_delta >= -kMaxMapSceneCoordinateDeltaE6 &&
           longitude_delta <= kMaxMapSceneCoordinateDeltaE6;
  };
  for (const MapRoadPolyline& road : value.roads) {
    if (!valid_map_road_class(road.road_class)) {
      return Error::InvalidEnum;
    }
    if (road.name.size() > kMaxMapRoadNameBytes) {
      return Error::StringTooLong;
    }
    if (road.points.size() < 2 || road.points.size() > 255) {
      return Error::OutOfRange;
    }
    road_points += road.points.size();
    if (road_points > kMaxMapSceneRoadPoints) {
      return Error::TooManyItems;
    }
    for (const GeoPointE6& point : road.points) {
      if (!validate_point(point)) {
        return Error::OutOfRange;
      }
    }
  }
  for (const MapBuildingFootprint& building : value.buildings) {
    if (!valid_map_building_class(building.building_class)) {
      return Error::InvalidEnum;
    }
    if (building.points.size() < 3 || building.points.size() > 255 ||
        building.points.front() == building.points.back()) {
      return Error::OutOfRange;
    }
    building_points += building.points.size();
    if (building_points > kMaxMapSceneBuildingPoints) {
      return Error::TooManyItems;
    }
    for (const GeoPointE6& point : building.points) {
      if (!validate_point(point)) {
        return Error::OutOfRange;
      }
    }
  }
  // T3 扩展：水面/绿地 feature 段。空列表（旧包）天然通过；非空时按与
  // 建筑相同的多边形规则 + 独立的条数/点数预算校验。
  if (value.features.size() > kMaxMapSceneFeatures) {
    return Error::TooManyItems;
  }
  std::size_t feature_points = 0;
  for (const MapFeature& feature : value.features) {
    if (!enum_at_most(feature.feature_class, MapFeatureClass::Green)) {
      return Error::InvalidEnum;
    }
    if (feature.points.size() < 3 || feature.points.size() > 255 ||
        feature.points.front() == feature.points.back()) {
      return Error::OutOfRange;
    }
    feature_points += feature.points.size();
    if (feature_points > kMaxMapSceneFeaturePoints) {
      return Error::TooManyItems;
    }
    for (const GeoPointE6& point : feature.points) {
      if (!validate_point(point)) {
        return Error::OutOfRange;
      }
    }
  }
  return Error::None;
}

Error validate(const DisplaySettings& value) {
  if (value.brightness_percent < 1 || value.brightness_percent > 100)
    return Error::OutOfRange;
  // nav_style 线值白名单：0 = 经典夜（墨黑），17 = 3D 夜——3D 夜主题已从固件整体
  // 删除，收到 17 一律按墨黑处理，保留线值只为兼容旧 App；20 = MotoNav、
  // 24 = monav（Phase B 新增，固件原样渲染）。其余主题均已删除，收到即视为
  // 非法。白名单必须和 app_main 的 NVS 恢复、moto_nav_ui 的
  // set_device_settings_ex / effective_navigation_style 四处一致。
  if (value.has_nav_style && value.nav_style != 0U && value.nav_style != 17U &&
      value.nav_style != 20U)
    return Error::InvalidEnum;
  // 0 品牌 / 1 Citroen 字标 / 2 雪铁龙车标 / 3 自定义 / 4 C5X 车模 / 5 镂空车模。
  if (value.has_boot_logo && value.boot_logo > 5U) return Error::InvalidEnum;
  if (value.has_calibration &&
      (value.rotation_tenths_deg < -100 || value.rotation_tenths_deg > 100 ||
       value.offset_x < -40 || value.offset_x > 40 ||
       value.offset_y < -40 || value.offset_y > 40)) {
    return Error::OutOfRange;
  }
  if (value.has_reboot && !value.has_calibration) return Error::InvalidArgument;
  if (value.has_clock && (!value.has_calibration || !value.has_reboot))
    return Error::InvalidArgument;
  if (value.has_speed_style &&
      (!value.has_clock || value.speed_show_kph < 1U ||
       value.speed_show_kph > 199U || value.speed_color_kph < 1U ||
       value.speed_color_kph > 199U)) {
    return Error::InvalidArgument;
  }
  // Positional payload: the hold time only follows the speed-style block.
  if (value.has_notice_hold &&
      (!value.has_speed_style || value.notice_hold_ms < 1000U ||
       value.notice_hold_ms > 30000U)) {
    return Error::InvalidArgument;
  }
  // 设备设置块位置固定在 notice_hold 后，旧固件可继续省略该块。
  if (value.has_device_settings && !value.has_notice_hold) {
    return Error::InvalidArgument;
  }
  if (value.page_swipe_mode > 1U) return Error::OutOfRange;
  // 设置页同步块位于设备设置块之后：开关只允许 0/1，导航方式只允许 0..2。
  if (value.has_settings_page && !value.has_device_settings) {
    return Error::InvalidArgument;
  }
  if (value.has_settings_page && value.travel_mode > 2U) return Error::InvalidEnum;
  // 新页序格式：bit15=1，bit12..14 为条目数（<=4），bit0..11 为 4 个 3bit
  // 槽位（0=导航 … 7=表情）；设置页(8)由固件固定追加，不占槽位。旧格式
  // bit15=0 仍按 3bit 槽、页号 1..7 校验（页号 0 是旧格式的空槽终止符）。
  if ((value.page_order & 0x8000U) != 0U) {
    const unsigned count = (value.page_order >> 12) & 0x7U;
    if (count > 4U) return Error::OutOfRange;
    unsigned seen = 0;
    for (unsigned i = 0; i < count; ++i) {
      const unsigned page = (value.page_order >> (3U * i)) & 0x7U;
      if ((seen & (1U << page)) != 0U) return Error::OutOfRange;
      seen |= 1U << page;
    }
  } else {
    unsigned seen = 0;
    for (unsigned order = value.page_order; order; order >>= 3U) {
      const unsigned page = order & 7U;
      // Page id 6 is the photo/video carousel; only carousel-capable firmware
      // builds the page, so the phone gates it on CapabilityCarousel instead.
      if (page < 1 || page > 7 || (seen & (1U << page))) return Error::OutOfRange;
      seen |= 1U << page;
    }
  }
  return Error::None;
}

Error validate(const MediaArtwork& value) {
  const auto size = value.pixels.size();
  if (!value.track_token || (size == 0 && value.first_row != 0) ||
      size % kArtworkRowBytes || size > kArtworkRowBytes * kArtworkMaxChunkRows ||
      value.first_row + size / kArtworkRowBytes > kArtworkSide) return Error::OutOfRange;
  return Error::None;
}

Error validate(const BootImageChunk& value) {
  if (value.total_bytes == 0 || value.total_bytes > kMaxBootImageBytes) {
    return Error::OutOfRange;
  }
  if (value.data.empty() || value.offset > value.total_bytes ||
      value.data.size() > value.total_bytes - value.offset) {
    return Error::OutOfRange;
  }
  return Error::None;
}

Error validate(const ActionCameraState& value) {
  if (!enum_at_most(value.brand, CameraBrand::Insta360) ||
      !enum_at_most(value.state, CameraRecordingState::PreRecording)) {
    return Error::InvalidEnum;
  }
  if (value.camera_name.size() > kMaxCameraNameBytes) {
    return Error::StringTooLong;
  }
  if ((value.battery_percent > 100 &&
       value.battery_percent != kUnknownCameraBatteryPercent) ||
      (value.state != CameraRecordingState::Disconnected &&
       value.brand == CameraBrand::Unknown) ||
      (value.state >= CameraRecordingState::Idle && value.camera_token == 0)) {
    return Error::OutOfRange;
  }
  return Error::None;
}

Error validate(const TouchGesture& value) {
  if (static_cast<std::uint8_t>(value.kind) > 3 ||
      static_cast<std::uint8_t>(value.phase) > 2) {
    return Error::InvalidEnum;
  }
  // 面板边界 466（值 0..466 合法）。
  if (value.x > 466 || value.y > 466) return Error::OutOfRange;
  return Error::None;
}

Error validate(const DeviceCommand& value) {
  if (!valid_command_kind(value.kind) || !valid_display_page(value.page)) {
    return Error::InvalidEnum;
  }
  if (value.kind == DeviceCommandKind::MapBrowse && !valid_geo_point(value.browse_focus))
    return Error::OutOfRange;
  if (is_camera_command(value.kind)) {
    if (value.page != DisplayPage::Camera || value.camera_token == 0) {
      return Error::OutOfRange;
    }
  } else if (value.camera_token != 0) {
    return Error::OutOfRange;
  }
  if (value.kind == DeviceCommandKind::SettingChanged) {
    switch (value.setting_id) {
      case 0:  // 高德导航投屏总开关。
      case 2:  // 翻页方式。
        if (value.value != 0 && value.value != 1) return Error::OutOfRange;
        break;
      case 1:  // 主题。
        // 固件本地改主题后会用 SettingChanged 把线值上报手机（encode 也走
        // 这份 validate），所以这里必须与 DisplaySettings 的 nav_style 白名单
        // 一样放行 20 = MotoNav、24 = monav；16/17/18 为历史线值继续兼容。
        if (value.value != 0 && value.value != 16 && value.value != 17 &&
            value.value != 18 && value.value != 20 && value.value != 24)
          return Error::OutOfRange;
        break;
      default:
        return Error::OutOfRange;
    }
  } else if (value.setting_id != 0 || value.value != 0) {
    return Error::OutOfRange;
  }
  return value.command_id == 0 ? Error::OutOfRange : Error::None;
}

Error validate(const TransportModeCommand& value) {
  if (value.channel != TransportChannel::Ble &&
      value.channel != TransportChannel::Wifi) {
    return Error::InvalidEnum;
  }
  if (value.ssid.size() > kMaxHotspotSsidBytes ||
      value.password.size() > kMaxHotspotPasswordBytes) {
    return Error::StringTooLong;
  }
  // 切到 Wi-Fi 必须有热点名；切回蓝牙时两个字段都是空的。
  if (value.channel == TransportChannel::Wifi && value.ssid.empty()) {
    return Error::OutOfRange;
  }
  return Error::None;
}

Error validate(const LyricStyle& value) {
  // 字号只有已烘的三档；颜色是 24 位；透明度给到 10..100 之间才有意义。
  if (value.size > kLyricSizeMax) {
    return Error::OutOfRange;
  }
  if (value.current_rgb > 0xFFFFFFU || value.next_rgb > 0xFFFFFFU) {
    return Error::OutOfRange;
  }
  if (value.current_opa < kLyricOpaMin || value.current_opa > kLyricOpaMax ||
      value.next_opa < kLyricOpaMin || value.next_opa > kLyricOpaMax) {
    return Error::OutOfRange;
  }
  if (value.tilt_deg > kLyricTiltDegMax || value.gap_px > kLyricGapPxMax) {
    return Error::OutOfRange;
  }
  return Error::None;
}

Error validate(const WeatherInfo& value) {
  // 天气码只到 6（雷），越界按未知处理比画错图标好，但宁可在协议层就挡住。
  if (value.cond > kWeatherCondMax) {
    return Error::OutOfRange;
  }
  if (value.city.size() > kMaxWeatherCityBytes) {
    return Error::StringTooLong;
  }
  // 年龄超过 7 天说明手机端算错了，宁可按 0 新鲜处理也不要显示"几百小时前"。
  if (value.age_s > 7U * 24U * 3600U) {
    return Error::OutOfRange;
  }
  return Error::None;
}

Error validate(const ObdInfo& value) {
  // connected / mil 都是布尔量，越界说明手机端算错了，宁可在协议层挡住。
  if (value.connected > 1U) {
    return Error::OutOfRange;
  }
  if (value.mil > 1U) {
    return Error::OutOfRange;
  }
  return Error::None;
}

Error validate(const FaceSettings& value) {
  // 9 种表情占低 9 位；全 0 由固件按「全部」处理，不视为错误。
  return (value.mask & ~0x1FFU) != 0U ? Error::OutOfRange : Error::None;
}

// ---- T3 扩展（Phase C）消息校验 ----

Error validate(const CapabilityExt& value) {
  // extensions 不做掩码校验：未知位必须被对端按 0 忽略（与 ConnectionStatus
  // .capabilities 同惯例），这样后续新增能力位无需两端同时升级才能协商。
  return valid_role(value.role) ? Error::None : Error::InvalidEnum;
}

Error validate(const RouteCameras& value) {
  if (value.coordinate_system != CoordinateSystem::Gcj02) {
    return valid_coordinate_system(value.coordinate_system)
               ? Error::OutOfRange
               : Error::InvalidEnum;
  }
  if (value.route_token == 0 || value.route_generation == 0) {
    return Error::OutOfRange;
  }
  if (value.cameras.size() > kMaxRouteCameras) return Error::TooManyItems;
  for (const RouteCamera& camera : value.cameras) {
    if (!enum_at_most(camera.kind, CameraKind::Other)) {
      return Error::InvalidEnum;
    }
    if (camera.route_offset_m > kMaximumU24 ||
        !valid_geo_point(camera.position)) {
      return Error::OutOfRange;
    }
  }
  return Error::None;
}

Error validate(const RouteLights& value) {
  if (value.coordinate_system != CoordinateSystem::Gcj02) {
    return valid_coordinate_system(value.coordinate_system)
               ? Error::OutOfRange
               : Error::InvalidEnum;
  }
  if (value.route_token == 0 || value.route_generation == 0) {
    return Error::OutOfRange;
  }
  if (value.lights.size() > kMaxRouteLights) return Error::TooManyItems;
  for (const RouteLight& light : value.lights) {
    if (light.route_offset_m > kMaximumU24 ||
        !valid_geo_point(light.position)) {
      return Error::OutOfRange;
    }
  }
  return Error::None;
}

Error validate(const GhostRoute& value) {
  if (value.coordinate_system != CoordinateSystem::Gcj02) {
    return valid_coordinate_system(value.coordinate_system)
               ? Error::OutOfRange
               : Error::InvalidEnum;
  }
  if ((value.flags & ~kKnownGhostRouteFlags) != 0U) return Error::OutOfRange;
  if ((value.flags & kGhostRouteClear) != 0U) {
    // 清空包（原版 `#o`）：点计数必须全为 0，ghost_token 允许为 0。
    if (value.ghost_token != 0 || value.chunk_index != 0 ||
        value.chunk_count != 1 || value.first_point_index != 0 ||
        value.total_point_count != 0 || !value.points.empty()) {
      return Error::OutOfRange;
    }
    return Error::None;
  }
  // 非清空包的分块规则与 RouteGeometry 完全一致。
  if (value.ghost_token == 0 || value.chunk_count == 0 ||
      value.chunk_index >= value.chunk_count ||
      value.total_point_count < 2 ||
      value.total_point_count > kMaxGhostPointsTotal ||
      value.chunk_count > value.total_point_count ||
      value.first_point_index > value.total_point_count ||
      value.points.empty() || value.points.size() > kMaxGhostPointsPerChunk ||
      value.first_point_index + value.points.size() >
          value.total_point_count) {
    return Error::OutOfRange;
  }
  if ((value.chunk_index == 0 && value.first_point_index != 0) ||
      (value.chunk_index != 0 && value.first_point_index == 0) ||
      (value.chunk_index + 1 != value.chunk_count &&
       value.first_point_index + value.points.size() >=
           value.total_point_count) ||
      (value.chunk_index + 1 == value.chunk_count &&
       value.first_point_index + value.points.size() !=
           value.total_point_count)) {
    return Error::OutOfRange;
  }
  for (const GeoPointE6& point : value.points) {
    if (!valid_geo_point(point)) return Error::OutOfRange;
  }
  if (!valid_geo_point(value.view_origin)) return Error::OutOfRange;
  return Error::None;
}

Error validate(const NavExtras& value) {
  if ((value.flags & ~kKnownNavExtrasFlags) != 0U) return Error::OutOfRange;
  if ((value.route_token == 0) != (value.route_generation == 0)) {
    return Error::OutOfRange;
  }
  if (value.faster_min > kMaxFasterMin) return Error::OutOfRange;
  // 到达时刻要么为 0（未知），要么是 2020 年以后的合法 epoch。
  if (value.arrival_unix_s != 0 &&
      value.arrival_unix_s < kMinArrivalUnixS) {
    return Error::OutOfRange;
  }
  // 无路线时不允许携带路线相关字段（到达时刻 / 更快路线提示）。
  if (value.route_token == 0 &&
      (value.arrival_unix_s != 0 || value.faster_min != 0)) {
    return Error::OutOfRange;
  }
  return Error::None;
}

Error validate(const RasterTileChunk& value) {
  if ((value.flags & ~kRasterKnownFlags) != 0U || value.format != 1U) {
    return Error::OutOfRange;
  }
  if (value.mosaic_width != kRasterMosaicSize ||
      value.mosaic_height != kRasterMosaicSize ||
      value.pixels_per_meter_x100 == 0U ||
      value.pixels_per_meter_x100 > 500U) {
    return Error::OutOfRange;
  }
  if (value.tile_x >= kRasterMosaicGrid ||
      value.tile_y >= kRasterMosaicGrid) {
    return Error::OutOfRange;
  }
  if (!valid_geo_point({value.origin_lat_e6, value.origin_lon_e6})) {
    return Error::OutOfRange;
  }
  if (value.data.empty()) {
    // flags=Reset 的空包用于清掉旧底图，不带任何图像载荷。
    return (value.flags & kRasterFlagReset) != 0U &&
                   value.total_bytes == 0U && value.offset == 0U
               ? Error::None
               : Error::OutOfRange;
  }
  if (value.total_bytes == 0U ||
      value.total_bytes > kMaxRasterTileJpegBytes ||
      value.data.size() > kMaxRasterChunkBytes) {
    return Error::OutOfRange;
  }
  if (value.offset > value.total_bytes ||
      value.data.size() > value.total_bytes - value.offset) {
    return Error::OutOfRange;
  }
  return Error::None;
}

template <typename T>
BytesResult encode_payload(const T& value) {
  const Error validation = validate(value);
  if (validation != Error::None) {
    return {{}, validation, 0};
  }

  Writer writer;
  writer.u8(kPayloadRevision);
  if constexpr (std::is_same_v<T, ConnectionStatus>) {
    writer.u8(static_cast<std::uint8_t>(value.role));
    writer.u8(static_cast<std::uint8_t>(value.state));
    writer.u8(value.minimum_version);
    writer.u8(value.maximum_version);
    writer.u32(value.capabilities);
    writer.u32(value.session_id);
    writer.u16(value.max_frame_size);
    writer.u16(value.heartbeat_interval_ms);
  } else if constexpr (std::is_same_v<T, Heartbeat>) {
    writer.u32(value.session_id);
    writer.u32(value.monotonic_ms);
    writer.u16(value.status_flags);
  } else if constexpr (std::is_same_v<T, Ack>) {
    writer.u16(value.acknowledged_sequence);
    writer.u8(static_cast<std::uint8_t>(value.status));
    writer.u16(value.command_id);
  } else if constexpr (std::is_same_v<T, NavigationSnapshot>) {
    writer.u8(static_cast<std::uint8_t>(value.state));
    writer.u8(static_cast<std::uint8_t>(value.network));
    writer.u8(static_cast<std::uint8_t>(value.display_page));
    writer.u8(static_cast<std::uint8_t>(value.maneuver));
    writer.u8(static_cast<std::uint8_t>(value.traffic));
    writer.u16(value.flags);
    writer.u32(value.route_token);
    writer.u32(value.route_generation);
    writer.u32(value.maneuver_id);
    writer.u32(value.distance_to_maneuver_m);
    writer.u32(value.remaining_distance_m);
    writer.u32(value.remaining_duration_s);
    writer.u32(value.route_progress_m);
    writer.u32(value.total_distance_m);
    writer.u16(value.speed_deci_kph);
    writer.u16(value.speed_limit_kph);
    writer.u16(value.heading_cdeg);
    writer.u16(value.accuracy_dm);
    writer.u16(value.cross_track_dm);
    writer.u8(value.roundabout_exit);
    writer.string_u8(value.road_name);
    writer.string_u8(value.instruction);
  } else if constexpr (std::is_same_v<T, ZoneState>) {
    writer.u8(value.flags);
    writer.u8(value.avg_kph);
    writer.u8(value.limit_kph);
    writer.u8(value.progress);
  } else if constexpr (std::is_same_v<T, PhoneNotification>) {
    writer.u8(static_cast<std::uint8_t>(value.kind));
    writer.u32(value.token);
    writer.u32(value.event_unix_s);
    writer.string_u8(value.app);
    writer.string_u8(value.title);
    writer.string_u8(value.body);
  } else if constexpr (std::is_same_v<T, PhoneNotificationIconChunk>) {
    writer.u32(value.token);
    writer.u32(value.offset);
    writer.u32(value.total_bytes);
    for (const auto byte : value.data) writer.u8(byte);
  } else if constexpr (std::is_same_v<T, CarouselAssetChunk>) {
    writer.u32(value.token);
    writer.u8(value.slot);
    writer.u8(static_cast<std::uint8_t>(value.kind));
    writer.u8(static_cast<std::uint8_t>(value.transition));
    writer.u16(value.frame_count);
    writer.u16(value.frame_ms);
    writer.u32(value.offset);
    writer.u32(value.total_bytes);
    for (const auto byte : value.data) writer.u8(byte);
  } else if constexpr (std::is_same_v<T, CustomAssetChunk>) {
    writer.u32(value.token);
    writer.u8(static_cast<std::uint8_t>(value.category));
    writer.u8(value.group);
    writer.u8(value.slot);
    writer.u8(value.selected);
    writer.u16(value.frame_count);
    writer.u16(value.frame_ms);
    writer.u32(value.offset);
    writer.u32(value.total_bytes);
    for (const auto byte : value.data) writer.u8(byte);
  } else if constexpr (std::is_same_v<T, CapabilityExt>) {
    writer.u8(static_cast<std::uint8_t>(value.role));
    writer.u32(value.extensions);
  } else if constexpr (std::is_same_v<T, RouteCameras>) {
    writer.u8(static_cast<std::uint8_t>(value.coordinate_system));
    writer.u32(value.route_token);
    writer.u32(value.route_generation);
    writer.u8(static_cast<std::uint8_t>(value.cameras.size()));
    for (const RouteCamera& camera : value.cameras) {
      writer.u8(static_cast<std::uint8_t>(camera.kind));
      writer.u8(camera.limit_kph);
      writer.u24(camera.route_offset_m);
      writer.s32(camera.position.latitude_e6);
      writer.s32(camera.position.longitude_e6);
    }
  } else if constexpr (std::is_same_v<T, RouteLights>) {
    writer.u8(static_cast<std::uint8_t>(value.coordinate_system));
    writer.u32(value.route_token);
    writer.u32(value.route_generation);
    writer.u16(value.lights_ahead);
    writer.u8(static_cast<std::uint8_t>(value.lights.size()));
    for (const RouteLight& light : value.lights) {
      writer.u24(light.route_offset_m);
      writer.s32(light.position.latitude_e6);
      writer.s32(light.position.longitude_e6);
    }
  } else if constexpr (std::is_same_v<T, GhostRoute>) {
    writer.u8(static_cast<std::uint8_t>(value.coordinate_system));
    writer.u32(value.ghost_token);
    writer.u8(value.flags);
    writer.u16(value.chunk_index);
    writer.u16(value.chunk_count);
    writer.u16(value.first_point_index);
    writer.u16(value.total_point_count);
    writer.s32(value.view_origin.latitude_e6);
    writer.s32(value.view_origin.longitude_e6);
    writer.u8(static_cast<std::uint8_t>(value.points.size()));
    if ((value.flags & kGhostRouteClear) == 0U) {
      // 与 RouteGeometry 相同：首点绝对 GCJ-02，后续点 svarint 相对前一点。
      writer.s32(value.points.front().latitude_e6);
      writer.s32(value.points.front().longitude_e6);
      GeoPointE6 previous = value.points.front();
      for (std::size_t i = 1; i < value.points.size(); ++i) {
        const std::int64_t latitude_delta =
            static_cast<std::int64_t>(value.points[i].latitude_e6) -
            previous.latitude_e6;
        const std::int64_t longitude_delta =
            static_cast<std::int64_t>(value.points[i].longitude_e6) -
            previous.longitude_e6;
        if (latitude_delta < std::numeric_limits<std::int32_t>::min() ||
            latitude_delta > std::numeric_limits<std::int32_t>::max() ||
            longitude_delta < std::numeric_limits<std::int32_t>::min() ||
            longitude_delta > std::numeric_limits<std::int32_t>::max()) {
          return {{}, Error::OutOfRange, i};
        }
        writer.signed_varint(static_cast<std::int32_t>(latitude_delta));
        writer.signed_varint(static_cast<std::int32_t>(longitude_delta));
        previous = value.points[i];
      }
    }
  } else if constexpr (std::is_same_v<T, NavExtras>) {
    writer.u32(value.route_token);
    writer.u32(value.route_generation);
    writer.u16(value.flags);
    writer.u32(value.arrival_unix_s);
    writer.u8(value.faster_min);
  } else if constexpr (std::is_same_v<T, RasterTileChunk>) {
    writer.u32(value.revision);
    writer.u16(value.tile_x);
    writer.u16(value.tile_y);
    writer.u16(value.mosaic_width);
    writer.u16(value.mosaic_height);
    writer.u32(value.offset);
    writer.u32(value.total_bytes);
    writer.s32(value.origin_lat_e6);
    writer.s32(value.origin_lon_e6);
    writer.u16(value.pixels_per_meter_x100);
    writer.u8(value.format);
    writer.u8(value.flags);
    for (const auto byte : value.data) writer.u8(byte);
  } else if constexpr (std::is_same_v<T, ThemeBackgroundChunk>) {
    writer.u32(value.token);
    writer.u8(value.theme);
    writer.u8(static_cast<std::uint8_t>(value.mode));
    writer.u16(value.color);
    writer.u32(value.offset);
    writer.u32(value.total_bytes);
    for (const auto byte : value.data) writer.u8(byte);
  } else if constexpr (std::is_same_v<T, NavFrameChunk>) {
    writer.u32(value.frame_id);
    writer.u32(value.offset);
    writer.u32(value.total_bytes);
    writer.u16(value.width);
    writer.u16(value.height);
    writer.u8(value.format);
    writer.u8(value.flags);
    for (const auto byte : value.data) writer.u8(byte);
  } else if constexpr (std::is_same_v<T, AheadGuidance>) {
    writer.u16(value.flags);
    writer.u32(value.route_token);
    writer.u32(value.route_generation);
    writer.u8(static_cast<std::uint8_t>(value.lanes.size()));
    writer.u8(value.recommended_mask);
    for (const LaneTurn turn : value.lanes) {
      writer.u8(static_cast<std::uint8_t>(turn));
    }
    writer.u8(static_cast<std::uint8_t>(value.signal));
    writer.u8(value.signal_countdown_s);
    writer.u16(value.signal_distance_m);
    // T3 扩展尾部（仅协商 CapabilityExtAheadLaneGroups 后发送）：
    // laneBg[lane_count] + laneFr[lane_count]。不带扩展时与旧包逐字节一致。
    if (!value.lane_bg.empty()) {
      for (const std::uint8_t code : value.lane_bg) writer.u8(code);
      for (const std::uint8_t code : value.lane_fr) writer.u8(code);
    }
  } else if constexpr (std::is_same_v<T, RouteGeometry>) {
    writer.u8(static_cast<std::uint8_t>(value.coordinate_system));
    writer.u32(value.route_token);
    writer.u32(value.route_generation);
    writer.u16(value.chunk_index);
    writer.u16(value.chunk_count);
    writer.u16(value.first_point_index);
    writer.u16(value.total_point_count);
    writer.s32(value.view_origin.latitude_e6);
    writer.s32(value.view_origin.longitude_e6);
    writer.u8(static_cast<std::uint8_t>(value.points.size()));
    writer.s32(value.points.front().latitude_e6);
    writer.s32(value.points.front().longitude_e6);
    GeoPointE6 previous = value.points.front();
    for (std::size_t i = 1; i < value.points.size(); ++i) {
      const std::int64_t latitude_delta =
          static_cast<std::int64_t>(value.points[i].latitude_e6) -
          previous.latitude_e6;
      const std::int64_t longitude_delta =
          static_cast<std::int64_t>(value.points[i].longitude_e6) -
          previous.longitude_e6;
      if (latitude_delta < std::numeric_limits<std::int32_t>::min() ||
          latitude_delta > std::numeric_limits<std::int32_t>::max() ||
          longitude_delta < std::numeric_limits<std::int32_t>::min() ||
          longitude_delta > std::numeric_limits<std::int32_t>::max()) {
        return {{}, Error::OutOfRange, i};
      }
      writer.signed_varint(static_cast<std::int32_t>(latitude_delta));
      writer.signed_varint(static_cast<std::int32_t>(longitude_delta));
      previous = value.points[i];
    }
  } else if constexpr (std::is_same_v<T, TrafficDeviation>) {
    writer.u32(value.route_token);
    writer.u32(value.route_generation);
    writer.u16(value.flags);
    writer.u32(value.observed_at_ms);
    writer.u32(value.remaining_duration_s);
    writer.u16(value.cross_track_dm);
    writer.u8(static_cast<std::uint8_t>(value.segments.size()));
    for (const TrafficSegment& segment : value.segments) {
      writer.u24(segment.start_offset_m);
      writer.u24(segment.length_m);
      writer.u8(static_cast<std::uint8_t>(segment.level));
    }
  } else if constexpr (std::is_same_v<T, MediaState>) {
    writer.u8(value.flags);
    writer.u32(value.track_token);
    writer.u16(value.position_s);
    writer.u16(value.duration_s);
    writer.string_u8(value.source_name);
    writer.string_u8(value.track_title);
    writer.string_u8(value.artist_name);
  } else if constexpr (std::is_same_v<T, MediaLyrics>) {
    writer.u32(value.track_token);
    writer.string_u8(value.previous_line);
    writer.string_u8(value.current_line);
    writer.string_u8(value.next_line);
  } else if constexpr (std::is_same_v<T, ThemeStyle>) {
    writer.u8(value.theme);
    writer.u8(value.flags);
    writer.u8(value.position_border_px);
    writer.u8(value.speed_border_px);
    writer.u24(value.progress_arc);
    writer.u24(value.road_name);
    writer.u24(value.route);
    writer.u24(value.road_net);
    writer.u24(value.maneuver);
    writer.u24(value.remain_distance);
    writer.u24(value.position_marker);
    writer.u24(value.position_border);
    writer.u24(value.speed);
    writer.u24(value.speed_border);
    // v2 扩展尾部：弧身粗细 / 弧描边线宽 / 弧描边颜色 / 转向箭头缩放 / 剩余米数缩放。
    writer.u8(value.progress_arc_px);
    writer.u8(value.progress_border_px);
    writer.u24(value.progress_border);
    writer.u8(value.maneuver_size);
    writer.u8(value.remain_size);
    // v3 扩展尾部：车速页时间显示（24/12 小时制、字号缩放、颜色）。
    writer.u8(value.time_format);
    writer.u8(value.time_size);
    writer.u24(value.time_color);
    // v4 扩展尾部：进度弧位置 + MotoNav 元素设置。
    writer.u8(value.progress_arc_pos);
    writer.u8(value.speed_size);
    writer.u8(value.road_name_size);
    writer.u8(value.hide_mask);
    // v5 扩展尾部：进度弧圆点/边距 + MotoNav 地图配色。
    writer.u8(value.arc_dot_px);
    writer.u8(value.arc_margin_px);
    writer.u24(value.arc_dot_color);
    writer.u24(value.map_block);
    writer.u24(value.map_park);
    writer.u24(value.map_water);
    writer.u24(value.route_shadow);
    // v6 扩展尾部：MotoNav 剩余米数字体描边。
    writer.u8(value.remain_border_px);
    writer.u24(value.remain_border);
    // v7 扩展尾部：路网范围、建筑物显隐、支路网显示范围。
    writer.u8(value.network_mode);
    writer.u8(value.buildings_mode);
    writer.u8(value.branch_road_pct);
    // v8 扩展尾部：极简地图开关。
    writer.u8(value.map_minimal);
    // v9 扩展尾部：导航页元素位置微调（8 槽 × 有符号 dx/dy 像素，0 = 默认）。
    for (std::uint8_t i = 0; i < kThemeStyleElementCount; ++i) {
      writer.u8(static_cast<std::uint8_t>(value.elem_dx[i]));
      writer.u8(static_cast<std::uint8_t>(value.elem_dy[i]));
    }
  } else if constexpr (std::is_same_v<T, MapScene>) {
    writer.u8(static_cast<std::uint8_t>(value.coordinate_system));
    writer.u32(value.scene_revision);
    writer.s32(value.view_origin.latitude_e6);
    writer.s32(value.view_origin.longitude_e6);
    writer.u16(value.radius_m);
    writer.u8(static_cast<std::uint8_t>(value.roads.size()));
    writer.u8(static_cast<std::uint8_t>(value.buildings.size()));
    const auto write_points = [&writer, &value](const auto& points) {
      writer.u8(static_cast<std::uint8_t>(points.size()));
      for (const GeoPointE6& point : points) {
        writer.signed_varint(point.latitude_e6 -
                             value.view_origin.latitude_e6);
        writer.signed_varint(point.longitude_e6 -
                             value.view_origin.longitude_e6);
      }
    };
    for (const MapRoadPolyline& road : value.roads) {
      writer.u8(static_cast<std::uint8_t>(road.road_class));
      writer.string_u8(road.name);
      write_points(road.points);
    }
    for (const MapBuildingFootprint& building : value.buildings) {
      writer.u8(static_cast<std::uint8_t>(building.building_class));
      write_points(building.points);
    }
    // T3 扩展尾部：水面/绿地 feature 段。为空时整段省略，字节与旧包完全
    // 一致；非空时旧固件按既有惯例以 TrailingPayload 拒收整条 MapScene，
    // 因此发送端必须先协商 CapabilityExtMapSceneFeatures。
    if (!value.features.empty()) {
      writer.u8(static_cast<std::uint8_t>(value.features.size()));
      for (const MapFeature& feature : value.features) {
        writer.u8(static_cast<std::uint8_t>(feature.feature_class));
        write_points(feature.points);
      }
    }
  } else if constexpr (std::is_same_v<T, DisplaySettings>) {
    writer.u8(value.brightness_percent);
    writer.u16(value.page_order);
    if (value.has_nav_style) writer.u8(value.nav_style);
    if (value.has_boot_logo) writer.u8(value.boot_logo);
    if (value.has_calibration) {
      writer.u16(static_cast<std::uint16_t>(value.rotation_tenths_deg));
      writer.u8(static_cast<std::uint8_t>(value.offset_x));
      writer.u8(static_cast<std::uint8_t>(value.offset_y));
    }
    if (value.has_reboot) writer.u8(value.reboot ? 1U : 0U);
    if (value.has_clock) writer.u32(value.clock_unix);
    if (value.has_speed_style) {
      writer.u8(value.speed_show_kph);
      writer.u8(value.speed_color_kph);
      writer.u16(value.speed_color_rgb565);
    }
    if (value.has_notice_hold) writer.u16(value.notice_hold_ms);
    if (value.has_device_settings) {
      writer.u8(value.amap_mirror_enabled ? 1U : 0U);
      writer.u8(value.page_swipe_mode);
    }
    if (value.has_settings_page) {
      writer.u8(value.settings_page_enabled ? 1U : 0U);
      writer.u8(value.travel_mode);
    }
  } else if constexpr (std::is_same_v<T, MediaArtwork>) {
    writer.u32(value.track_token);
    writer.u8(value.first_row);
    for (const auto byte : value.pixels) writer.u8(byte);
  } else if constexpr (std::is_same_v<T, BootImageChunk>) {
    writer.u32(value.offset);
    writer.u32(value.total_bytes);
    for (const auto byte : value.data) writer.u8(byte);
  } else if constexpr (std::is_same_v<T, ActionCameraState>) {
    writer.u8(static_cast<std::uint8_t>(value.brand));
    writer.u8(static_cast<std::uint8_t>(value.state));
    writer.u8(value.battery_percent);
    writer.u32(value.elapsed_s);
    writer.u32(value.camera_token);
    writer.string_u8(value.camera_name);
  } else if constexpr (std::is_same_v<T, TouchGesture>) {
    writer.u8(static_cast<std::uint8_t>(value.kind));
    writer.u8(static_cast<std::uint8_t>(value.phase));
    writer.u16(value.x);
    writer.u16(value.y);
    writer.u8(value.scale);
    writer.u8(value.reserved);
  } else if constexpr (std::is_same_v<T, DeviceCommand>) {
    writer.u8(static_cast<std::uint8_t>(value.kind));
    writer.u16(value.command_id);
    writer.u8(static_cast<std::uint8_t>(value.page));
    writer.u16(value.x);
    writer.u16(value.y);
    writer.u32(value.event_time_ms);
    if (value.kind == DeviceCommandKind::MapBrowse) {
      writer.s32(value.browse_focus.latitude_e6);
      writer.s32(value.browse_focus.longitude_e6);
    } else if (is_camera_command(value.kind)) {
      writer.u32(value.camera_token);
    } else if (value.kind == DeviceCommandKind::SettingChanged) {
      writer.u8(value.setting_id);
      writer.s32(value.value);
    }
  } else if constexpr (std::is_same_v<T, TransportModeCommand>) {
    writer.u8(static_cast<std::uint8_t>(value.channel));
    writer.string_u8(value.ssid);
    writer.string_u8(value.password);
  } else if constexpr (std::is_same_v<T, FaceSettings>) {
    writer.u16(value.mask);
  } else if constexpr (std::is_same_v<T, WeatherInfo>) {
    // 有符号温度按 u8 原样收发：-128..127 补码往返，不需要额外偏移。
    writer.u8(value.cond);
    writer.u8(static_cast<std::uint8_t>(value.temp_c));
    writer.u8(static_cast<std::uint8_t>(value.feels_c));
    writer.u8(static_cast<std::uint8_t>(value.high_c));
    writer.u8(static_cast<std::uint8_t>(value.low_c));
    writer.u8(value.page_enabled);
    writer.u32(value.age_s);
    writer.string_u8(value.city);
  } else if constexpr (std::is_same_v<T, ObdInfo>) {
    // 车辆信息快照：flags(u16) + connected + 11 个 i16 + odometer(u32) +
    // dtc_count/mil/fuel_type + trip_km(u16)。
    writer.u16(value.flags);
    writer.u8(value.connected);
    writer.s16(value.rpm);
    writer.s16(value.speed_kph);
    writer.s16(value.coolant_c);
    writer.s16(value.intake_c);
    writer.s16(value.throttle_pct);
    writer.s16(value.load_pct);
    writer.s16(value.map_kpa);
    writer.s16(value.battery_mv);
    writer.s16(value.fuel_pct);
    writer.s16(value.fuel_rate_lph);
    writer.s16(value.ambient_c);
    writer.u32(value.odometer_km);
    writer.u8(value.dtc_count);
    writer.u8(value.mil);
    writer.u8(value.fuel_type);
    writer.u16(value.trip_km);
  } else if constexpr (std::is_same_v<T, LyricStyle>) {
    writer.u8(value.size);
    writer.u24(value.current_rgb);
    writer.u24(value.next_rgb);
    writer.u8(value.current_opa);
    writer.u8(value.next_opa);
    writer.u8(value.tilt_deg);
    writer.u8(value.gap_px);
    writer.u8(value.flags);
  }
  return {writer.take(), Error::None, 0};
}

template <typename T>
MessageResult decoded_result(T value, const Reader& reader) {
  if (!reader.ok()) {
    return {{}, reader.error(), reader.offset()};
  }
  const Error validation = validate(value);
  if (validation != Error::None) {
    return {{}, validation, reader.offset()};
  }
  return {Message{std::move(value)}, Error::None, 0};
}

bool begin_payload(Reader& reader) {
  const std::uint8_t revision = reader.u8();
  if (reader.ok() && revision != kPayloadRevision) {
    reader.fail(Error::UnsupportedPayloadRevision);
  }
  return reader.ok();
}

MessageResult decode_connection_status(ByteView payload) {
  Reader reader(payload);
  ConnectionStatus value;
  if (begin_payload(reader)) {
    value.role = static_cast<EndpointRole>(reader.u8());
    value.state = static_cast<ConnectionState>(reader.u8());
    value.minimum_version = reader.u8();
    value.maximum_version = reader.u8();
    value.capabilities = reader.u32();
    value.session_id = reader.u32();
    value.max_frame_size = reader.u16();
    value.heartbeat_interval_ms = reader.u16();
    reader.require_end();
  }
  return decoded_result(std::move(value), reader);
}

MessageResult decode_heartbeat(ByteView payload) {
  Reader reader(payload);
  Heartbeat value;
  if (begin_payload(reader)) {
    value.session_id = reader.u32();
    value.monotonic_ms = reader.u32();
    value.status_flags = reader.u16();
    reader.require_end();
  }
  return decoded_result(std::move(value), reader);
}

MessageResult decode_ack(ByteView payload) {
  Reader reader(payload);
  Ack value;
  if (begin_payload(reader)) {
    value.acknowledged_sequence = reader.u16();
    value.status = static_cast<AckStatus>(reader.u8());
    value.command_id = reader.u16();
    reader.require_end();
  }
  return decoded_result(std::move(value), reader);
}

MessageResult decode_navigation_snapshot(ByteView payload) {
  Reader reader(payload);
  NavigationSnapshot value;
  if (begin_payload(reader)) {
    value.state = static_cast<NavigationState>(reader.u8());
    value.network = static_cast<NetworkState>(reader.u8());
    value.display_page = static_cast<DisplayPage>(reader.u8());
    value.maneuver = static_cast<Maneuver>(reader.u8());
    value.traffic = static_cast<TrafficLevel>(reader.u8());
    value.flags = reader.u16();
    value.route_token = reader.u32();
    value.route_generation = reader.u32();
    value.maneuver_id = reader.u32();
    value.distance_to_maneuver_m = reader.u32();
    value.remaining_distance_m = reader.u32();
    value.remaining_duration_s = reader.u32();
    value.route_progress_m = reader.u32();
    value.total_distance_m = reader.u32();
    value.speed_deci_kph = reader.u16();
    value.speed_limit_kph = reader.u16();
    value.heading_cdeg = reader.u16();
    value.accuracy_dm = reader.u16();
    value.cross_track_dm = reader.u16();
    value.roundabout_exit = reader.u8();
    value.road_name = reader.string_u8(kMaxRoadNameBytes);
    value.instruction = reader.string_u8(kMaxInstructionBytes);
    reader.require_end();
  }
  return decoded_result(std::move(value), reader);
}

MessageResult decode_zone_state(ByteView payload) {
  Reader reader(payload);
  ZoneState value;
  if (begin_payload(reader)) {
    value.flags = reader.u8();
    value.avg_kph = reader.u8();
    value.limit_kph = reader.u8();
    value.progress = reader.u8();
    reader.require_end();
  }
  return decoded_result(std::move(value), reader);
}

MessageResult decode_phone_notification(ByteView payload) {
  Reader reader(payload);
  PhoneNotification value;
  if (begin_payload(reader)) {
    value.kind = static_cast<NotificationKind>(reader.u8());
    value.token = reader.u32();
    value.event_unix_s = reader.u32();
    value.app = reader.string_u8(kMaxNotificationAppBytes);
    value.title = reader.string_u8(kMaxNotificationTitleBytes);
    value.body = reader.string_u8(kMaxNotificationBodyBytes);
    if (reader.ok() &&
        static_cast<std::uint8_t>(value.kind) >
            static_cast<std::uint8_t>(NotificationKind::Clear)) {
      reader.fail(Error::InvalidEnum);
    }
    reader.require_end();
  }
  return decoded_result(std::move(value), reader);
}

MessageResult decode_phone_notification_icon(ByteView payload) {
  Reader reader(payload);
  PhoneNotificationIconChunk value;
  if (begin_payload(reader)) {
    value.token = reader.u32();
    value.offset = reader.u32();
    value.total_bytes = reader.u32();
    if (reader.remaining() > kNoticeIconBytes) reader.fail(Error::OutOfRange);
    while (reader.ok() && reader.remaining()) value.data.push_back(reader.u8());
  }
  return decoded_result(std::move(value), reader);
}

MessageResult decode_carousel_asset(ByteView payload) {
  Reader reader(payload);
  CarouselAssetChunk value;
  if (begin_payload(reader)) {
    value.token = reader.u32();
    value.slot = reader.u8();
    value.kind = static_cast<CarouselKind>(reader.u8());
    value.transition = static_cast<CarouselTransition>(reader.u8());
    value.frame_count = reader.u16();
    value.frame_ms = reader.u16();
    value.offset = reader.u32();
    value.total_bytes = reader.u32();
    if (reader.remaining() > kCarouselMaxBytes) reader.fail(Error::OutOfRange);
    while (reader.ok() && reader.remaining()) value.data.push_back(reader.u8());
  }
  return decoded_result(std::move(value), reader);
}

MessageResult decode_custom_asset(ByteView payload) {
  Reader reader(payload);
  CustomAssetChunk value;
  if (begin_payload(reader)) {
    value.token = reader.u32();
    value.category = static_cast<CustomAssetCategory>(reader.u8());
    value.group = reader.u8();
    value.slot = reader.u8();
    value.selected = reader.u8();
    value.frame_count = reader.u16();
    value.frame_ms = reader.u16();
    value.offset = reader.u32();
    value.total_bytes = reader.u32();
    const std::uint32_t max_bytes = kCustomAssetMaxBytes;
    if (reader.remaining() > max_bytes) reader.fail(Error::OutOfRange);
    while (reader.ok() && reader.remaining()) value.data.push_back(reader.u8());
  }
  return decoded_result(std::move(value), reader);
}

MessageResult decode_theme_background(ByteView payload) {
  Reader reader(payload);
  ThemeBackgroundChunk value;
  if (begin_payload(reader)) {
    value.token = reader.u32();
    value.theme = reader.u8();
    value.mode = static_cast<ThemeBackgroundMode>(reader.u8());
    value.color = reader.u16();
    value.offset = reader.u32();
    value.total_bytes = reader.u32();
    while (reader.ok() && reader.remaining()) value.data.push_back(reader.u8());
  }
  return decoded_result(std::move(value), reader);
}

MessageResult decode_nav_frame_chunk(ByteView payload) {
  Reader reader(payload);
  NavFrameChunk value;
  if (begin_payload(reader)) {
    value.frame_id = reader.u32();
    value.offset = reader.u32();
    value.total_bytes = reader.u32();
    value.width = reader.u16();
    value.height = reader.u16();
    value.format = reader.u8();
    value.flags = reader.u8();
    if (reader.remaining() > kMaxNavFrameBytes) reader.fail(Error::OutOfRange);
    while (reader.ok() && reader.remaining()) value.data.push_back(reader.u8());
  }
  return decoded_result(std::move(value), reader);
}

MessageResult decode_ahead_guidance(ByteView payload) {
  Reader reader(payload);
  AheadGuidance value;
  if (begin_payload(reader)) {
    value.flags = reader.u16();
    value.route_token = reader.u32();
    value.route_generation = reader.u32();
    const std::size_t lane_count = reader.u8();
    value.recommended_mask = reader.u8();
    if (reader.ok() && lane_count > kMaxAheadLanes) {
      reader.fail(Error::TooManyItems);
    }
    if (reader.ok()) {
      value.lanes.reserve(lane_count);
      for (std::size_t i = 0; i < lane_count && reader.ok(); ++i) {
        value.lanes.push_back(static_cast<LaneTurn>(reader.u8()));
      }
    }
    value.signal = static_cast<SignalState>(reader.u8());
    value.signal_countdown_s = reader.u8();
    value.signal_distance_m = reader.u16();
    // T3 扩展尾部（可选）：laneBg + laneFr 各 lane_count 字节。旧包到这里
    // 就结束（remaining==0），两组保持为空，固件沿用 lanes+recommended_mask。
    if (reader.ok() && lane_count > 0 &&
        reader.remaining() >= 2U * lane_count) {
      value.lane_bg.reserve(lane_count);
      value.lane_fr.reserve(lane_count);
      for (std::size_t i = 0; i < lane_count && reader.ok(); ++i) {
        value.lane_bg.push_back(reader.u8());
      }
      for (std::size_t i = 0; i < lane_count && reader.ok(); ++i) {
        value.lane_fr.push_back(reader.u8());
      }
    }
    reader.require_end();
  }
  return decoded_result(std::move(value), reader);
}

MessageResult decode_route_geometry(ByteView payload) {
  Reader reader(payload);
  RouteGeometry value;
  if (begin_payload(reader)) {
    value.coordinate_system =
        static_cast<CoordinateSystem>(reader.u8());
    value.route_token = reader.u32();
    value.route_generation = reader.u32();
    value.chunk_index = reader.u16();
    value.chunk_count = reader.u16();
    value.first_point_index = reader.u16();
    value.total_point_count = reader.u16();
    value.view_origin = {reader.s32(), reader.s32()};
    const std::size_t point_count = reader.u8();
    if (reader.ok() &&
        (point_count == 0 || point_count > kMaxRoutePointsPerChunk)) {
      reader.fail(point_count == 0 ? Error::OutOfRange
                                   : Error::TooManyItems);
    }
    if (reader.ok()) {
      value.points.reserve(point_count);
      GeoPointE6 point{reader.s32(), reader.s32()};
      if (reader.ok()) {
        value.points.push_back(point);
      }
      for (std::size_t i = 1; i < point_count && reader.ok(); ++i) {
        const std::int32_t latitude_delta = reader.signed_varint();
        const std::int32_t longitude_delta = reader.signed_varint();
        const std::int64_t latitude =
            static_cast<std::int64_t>(point.latitude_e6) + latitude_delta;
        const std::int64_t longitude =
            static_cast<std::int64_t>(point.longitude_e6) + longitude_delta;
        if (latitude < std::numeric_limits<std::int32_t>::min() ||
            latitude > std::numeric_limits<std::int32_t>::max() ||
            longitude < std::numeric_limits<std::int32_t>::min() ||
            longitude > std::numeric_limits<std::int32_t>::max()) {
          reader.fail(Error::OutOfRange);
          break;
        }
        point = {static_cast<std::int32_t>(latitude),
                 static_cast<std::int32_t>(longitude)};
        if (!valid_geo_point(point)) {
          reader.fail(Error::OutOfRange);
          break;
        }
        value.points.push_back(point);
      }
      reader.require_end();
    }
  }
  return decoded_result(std::move(value), reader);
}

MessageResult decode_traffic_deviation(ByteView payload) {
  Reader reader(payload);
  TrafficDeviation value;
  if (begin_payload(reader)) {
    value.route_token = reader.u32();
    value.route_generation = reader.u32();
    value.flags = reader.u16();
    value.observed_at_ms = reader.u32();
    value.remaining_duration_s = reader.u32();
    value.cross_track_dm = reader.u16();
    const std::size_t segment_count = reader.u8();
    if (reader.ok() && segment_count > kMaxTrafficSegments) {
      reader.fail(Error::TooManyItems);
    }
    if (reader.ok()) {
      value.segments.reserve(segment_count);
      for (std::size_t i = 0; i < segment_count; ++i) {
        TrafficSegment segment;
        segment.start_offset_m = reader.u24();
        segment.length_m = reader.u24();
        segment.level = static_cast<TrafficLevel>(reader.u8());
        if (!reader.ok()) {
          break;
        }
        value.segments.push_back(segment);
      }
      reader.require_end();
    }
  }
  return decoded_result(std::move(value), reader);
}

MessageResult decode_media_state(ByteView payload) {
  Reader reader(payload);
  MediaState value;
  if (begin_payload(reader)) {
    value.flags = reader.u8();
    value.track_token = reader.u32();
    value.position_s = reader.u16();
    value.duration_s = reader.u16();
    value.source_name = reader.string_u8(kMaxMediaSourceBytes);
    value.track_title = reader.string_u8(kMaxTrackTitleBytes);
    value.artist_name = reader.string_u8(kMaxArtistNameBytes);
    reader.require_end();
  }
  return decoded_result(std::move(value), reader);
}

MessageResult decode_media_lyrics(ByteView payload) {
  Reader reader(payload);
  MediaLyrics value;
  if (begin_payload(reader)) {
    value.track_token = reader.u32();
    value.previous_line = reader.string_u8(kMaxMediaLyricLineBytes);
    value.current_line = reader.string_u8(kMaxMediaLyricLineBytes);
    value.next_line = reader.string_u8(kMaxMediaLyricLineBytes);
    reader.require_end();
  }
  return decoded_result(std::move(value), reader);
}

MessageResult decode_map_scene(ByteView payload) {
  Reader reader(payload);
  MapScene value;
  if (begin_payload(reader)) {
    value.coordinate_system = static_cast<CoordinateSystem>(reader.u8());
    value.scene_revision = reader.u32();
    value.view_origin = {reader.s32(), reader.s32()};
    value.radius_m = reader.u16();
    const std::size_t road_count = reader.u8();
    const std::size_t building_count = reader.u8();
    if (reader.ok() && (road_count > kMaxMapSceneRoads ||
                        building_count > kMaxMapSceneBuildings)) {
      reader.fail(Error::TooManyItems);
    }
    std::size_t road_point_count = 0;
    std::size_t building_point_count = 0;
    const auto read_points = [&reader, &value](std::size_t count,
                                                auto& points) {
      points.reserve(count);
      for (std::size_t i = 0; i < count && reader.ok(); ++i) {
        const std::int32_t latitude_delta = reader.signed_varint();
        const std::int32_t longitude_delta = reader.signed_varint();
        const std::int64_t latitude =
            static_cast<std::int64_t>(value.view_origin.latitude_e6) +
            latitude_delta;
        const std::int64_t longitude =
            static_cast<std::int64_t>(value.view_origin.longitude_e6) +
            longitude_delta;
        if (latitude < std::numeric_limits<std::int32_t>::min() ||
            latitude > std::numeric_limits<std::int32_t>::max() ||
            longitude < std::numeric_limits<std::int32_t>::min() ||
            longitude > std::numeric_limits<std::int32_t>::max()) {
          reader.fail(Error::OutOfRange);
          break;
        }
        points.push_back({static_cast<std::int32_t>(latitude),
                          static_cast<std::int32_t>(longitude)});
      }
    };
    if (reader.ok()) {
      value.roads.reserve(road_count);
      for (std::size_t i = 0; i < road_count && reader.ok(); ++i) {
        MapRoadPolyline road;
        road.road_class = static_cast<MapRoadClass>(reader.u8());
        road.name = reader.string_u8(kMaxMapRoadNameBytes);
        const std::size_t point_count = reader.u8();
        road_point_count += point_count;
        if (point_count < 2 || road_point_count > kMaxMapSceneRoadPoints) {
          reader.fail(road_point_count > kMaxMapSceneRoadPoints
                          ? Error::TooManyItems
                          : Error::OutOfRange);
          break;
        }
        read_points(point_count, road.points);
        value.roads.push_back(std::move(road));
      }
      value.buildings.reserve(building_count);
      for (std::size_t i = 0; i < building_count && reader.ok(); ++i) {
        MapBuildingFootprint building;
        building.building_class =
            static_cast<MapBuildingClass>(reader.u8());
        const std::size_t point_count = reader.u8();
        building_point_count += point_count;
        if (point_count < 3 ||
            building_point_count > kMaxMapSceneBuildingPoints) {
          reader.fail(building_point_count > kMaxMapSceneBuildingPoints
                          ? Error::TooManyItems
                          : Error::OutOfRange);
          break;
        }
        read_points(point_count, building.points);
        value.buildings.push_back(std::move(building));
      }
      // T3 扩展尾部（可选）：feature 段。旧包到这里就结束（remaining==0），
      // features 保持为空；新包带 feature 时旧固件按既有惯例以 TrailingPayload
      // 拒收整条消息（发送端须先协商 CapabilityExtMapSceneFeatures）。
      if (reader.ok() && reader.remaining() > 0) {
        const std::size_t feature_count = reader.u8();
        if (reader.ok() && feature_count > kMaxMapSceneFeatures) {
          reader.fail(Error::TooManyItems);
        }
        if (reader.ok()) {
          value.features.reserve(feature_count);
          std::size_t feature_point_count = 0;
          for (std::size_t i = 0; i < feature_count && reader.ok(); ++i) {
            MapFeature feature;
            feature.feature_class = static_cast<MapFeatureClass>(reader.u8());
            const std::size_t point_count = reader.u8();
            feature_point_count += point_count;
            if (point_count < 3 ||
                feature_point_count > kMaxMapSceneFeaturePoints) {
              reader.fail(feature_point_count > kMaxMapSceneFeaturePoints
                              ? Error::TooManyItems
                              : Error::OutOfRange);
              break;
            }
            read_points(point_count, feature.points);
            value.features.push_back(std::move(feature));
          }
        }
      }
      reader.require_end();
    }
  }
  return decoded_result(std::move(value), reader);
}

MessageResult decode_display_settings(ByteView payload) {
  Reader reader(payload);
  DisplaySettings value;
  if (begin_payload(reader)) {
    value.brightness_percent = reader.u8();
    value.page_order = reader.u16();
    if (reader.ok() && reader.remaining() > 0) {
      value.nav_style = reader.u8();
      value.has_nav_style = true;
    }
    if (reader.ok() && reader.remaining() > 0) {
      value.boot_logo = reader.u8();
      value.has_boot_logo = true;
    }
    if (reader.ok() && reader.remaining() >= 4) {
      value.rotation_tenths_deg = static_cast<std::int16_t>(reader.u16());
      value.offset_x = static_cast<std::int8_t>(reader.u8());
      value.offset_y = static_cast<std::int8_t>(reader.u8());
      value.has_calibration = true;
    }
    if (reader.ok() && reader.remaining() >= 1) {
      value.reboot = reader.u8() != 0U;
      value.has_reboot = true;
    }
    if (reader.ok() && reader.remaining() >= 4) {
      value.clock_unix = reader.u32();
      value.has_clock = true;
    }
    if (reader.ok() && reader.remaining() >= 4) {
      value.speed_show_kph = reader.u8();
      value.speed_color_kph = reader.u8();
      value.speed_color_rgb565 = reader.u16();
      value.has_speed_style = true;
    }
    if (reader.ok() && reader.remaining() >= 2) {
      value.notice_hold_ms = reader.u16();
      value.has_notice_hold = true;
    }
    if (reader.ok() && reader.remaining() >= 2) {
      value.amap_mirror_enabled = reader.u8() != 0U;
      value.page_swipe_mode = reader.u8();
      value.has_device_settings = true;
    }
    if (reader.ok() && reader.remaining() >= 2) {
      value.settings_page_enabled = reader.u8() != 0U;
      value.travel_mode = reader.u8();
      value.has_settings_page = true;
    }
    reader.require_end();
  }
  return decoded_result(std::move(value), reader);
}

MessageResult decode_media_artwork(ByteView payload) {
  Reader reader(payload);
  MediaArtwork value;
  if (begin_payload(reader)) {
    value.track_token = reader.u32();
    value.first_row = reader.u8();
    if (reader.remaining() > kArtworkRowBytes * kArtworkMaxChunkRows)
      reader.fail(Error::OutOfRange);
    while (reader.ok() && reader.remaining()) value.pixels.push_back(reader.u8());
  }
  return decoded_result(std::move(value), reader);
}

MessageResult decode_boot_image(ByteView payload) {
  Reader reader(payload);
  BootImageChunk value;
  if (begin_payload(reader)) {
    value.offset = reader.u32();
    value.total_bytes = reader.u32();
    if (reader.remaining() > kMaxBootImageBytes) reader.fail(Error::OutOfRange);
    while (reader.ok() && reader.remaining()) value.data.push_back(reader.u8());
  }
  return decoded_result(std::move(value), reader);
}

MessageResult decode_action_camera_state(ByteView payload) {
  Reader reader(payload);
  ActionCameraState value;
  if (begin_payload(reader)) {
    value.brand = static_cast<CameraBrand>(reader.u8());
    value.state = static_cast<CameraRecordingState>(reader.u8());
    value.battery_percent = reader.u8();
    value.elapsed_s = reader.u32();
    value.camera_token = reader.u32();
    value.camera_name = reader.string_u8(kMaxCameraNameBytes);
    reader.require_end();
  }
  return decoded_result(std::move(value), reader);
}

MessageResult decode_touch_gesture(ByteView payload) {
  Reader reader(payload);
  TouchGesture value;
  if (begin_payload(reader)) {
    // 固定载荷：kind(1) phase(1) x(2) y(2) scale(1) reserved(1) = 8 字节
    value.kind = static_cast<TouchGestureKind>(reader.u8());
    value.phase = static_cast<TouchGesturePhase>(reader.u8());
    value.x = reader.u16();
    value.y = reader.u16();
    value.scale = reader.u8();
    value.reserved = reader.u8();
    reader.require_end();
  }
  return decoded_result(std::move(value), reader);
}

MessageResult decode_transport_mode(ByteView payload) {
  Reader reader(payload);
  TransportModeCommand value;
  if (begin_payload(reader)) {
    value.channel = static_cast<TransportChannel>(reader.u8());
    value.ssid = reader.string_u8(kMaxHotspotSsidBytes);
    value.password = reader.string_u8(kMaxHotspotPasswordBytes);
    reader.require_end();
  }
  return decoded_result(std::move(value), reader);
}

MessageResult decode_face_settings(ByteView payload) {
  Reader reader(payload);
  FaceSettings value;
  if (begin_payload(reader)) {
    value.mask = reader.u16();
    reader.require_end();
  }
  return decoded_result(std::move(value), reader);
}

MessageResult decode_weather_info(ByteView payload) {
  Reader reader(payload);
  WeatherInfo value;
  if (begin_payload(reader)) {
    value.cond = reader.u8();
    value.temp_c = static_cast<std::int8_t>(reader.u8());
    value.feels_c = static_cast<std::int8_t>(reader.u8());
    value.high_c = static_cast<std::int8_t>(reader.u8());
    value.low_c = static_cast<std::int8_t>(reader.u8());
    value.page_enabled = reader.u8();
    value.age_s = reader.u32();
    value.city = reader.string_u8(kMaxWeatherCityBytes);
    reader.require_end();
  }
  return decoded_result(std::move(value), reader);
}

MessageResult decode_obd_info(ByteView payload) {
  Reader reader(payload);
  ObdInfo value;
  if (begin_payload(reader)) {
    value.flags = reader.u16();
    value.connected = reader.u8();
    value.rpm = reader.s16();
    value.speed_kph = reader.s16();
    value.coolant_c = reader.s16();
    value.intake_c = reader.s16();
    value.throttle_pct = reader.s16();
    value.load_pct = reader.s16();
    value.map_kpa = reader.s16();
    value.battery_mv = reader.s16();
    value.fuel_pct = reader.s16();
    value.fuel_rate_lph = reader.s16();
    value.ambient_c = reader.s16();
    value.odometer_km = reader.u32();
    value.dtc_count = reader.u8();
    value.mil = reader.u8();
    value.fuel_type = reader.u8();
    value.trip_km = reader.u16();
    reader.require_end();
  }
  return decoded_result(std::move(value), reader);
}

MessageResult decode_lyric_style(ByteView payload) {
  Reader reader(payload);
  LyricStyle value;
  if (begin_payload(reader)) {
    value.size = reader.u8();
    value.current_rgb = reader.u24();
    value.next_rgb = reader.u24();
    value.current_opa = reader.u8();
    value.next_opa = reader.u8();
    value.tilt_deg = reader.u8();
    value.gap_px = reader.u8();
    value.flags = reader.u8();
    reader.require_end();
  }
  return decoded_result(std::move(value), reader);
}

MessageResult decode_theme_style(ByteView payload) {
  Reader reader(payload);
  ThemeStyle value;
  if (begin_payload(reader)) {
    value.theme = reader.u8();
    value.flags = reader.u8();
    value.position_border_px = reader.u8();
    value.speed_border_px = reader.u8();
    value.progress_arc = reader.u24();
    value.road_name = reader.u24();
    value.route = reader.u24();
    value.road_net = reader.u24();
    value.maneuver = reader.u24();
    value.remain_distance = reader.u24();
    value.position_marker = reader.u24();
    value.position_border = reader.u24();
    value.speed = reader.u24();
    value.speed_border = reader.u24();
    // v2 扩展尾部（可选）：旧版手机包到这里就结束了，缺省按 0=默认处理。
    if (reader.ok() && reader.remaining() >= 2) {
      value.progress_arc_px = reader.u8();
      value.progress_border_px = reader.u8();
    }
    if (reader.ok() && reader.remaining() >= 3) {
      value.progress_border = reader.u24();
    }
    if (reader.ok() && reader.remaining() >= 2) {
      value.maneuver_size = reader.u8();
      value.remain_size = reader.u8();
    }
    // v3 扩展尾部（可选）：车速页时间显示，旧包缺省按 0=默认处理。
    if (reader.ok() && reader.remaining() >= 2) {
      value.time_format = reader.u8();
      value.time_size = reader.u8();
    }
    if (reader.ok() && reader.remaining() >= 3) {
      value.time_color = reader.u24();
    }
    // v4 扩展尾部（可选）：逐字节读，旧包缺省按 0=默认处理。
    if (reader.ok() && reader.remaining() >= 1) {
      value.progress_arc_pos = reader.u8();
    }
    if (reader.ok() && reader.remaining() >= 1) {
      value.speed_size = reader.u8();
    }
    if (reader.ok() && reader.remaining() >= 1) {
      value.road_name_size = reader.u8();
    }
    if (reader.ok() && reader.remaining() >= 1) {
      value.hide_mask = reader.u8();
    }
    // v5 扩展尾部（可选）：逐项读，旧包缺省按 0=默认处理。
    if (reader.ok() && reader.remaining() >= 1) {
      value.arc_dot_px = reader.u8();
    }
    if (reader.ok() && reader.remaining() >= 1) {
      value.arc_margin_px = reader.u8();
    }
    if (reader.ok() && reader.remaining() >= 3) {
      value.arc_dot_color = reader.u24();
    }
    if (reader.ok() && reader.remaining() >= 3) {
      value.map_block = reader.u24();
    }
    if (reader.ok() && reader.remaining() >= 3) {
      value.map_park = reader.u24();
    }
    if (reader.ok() && reader.remaining() >= 3) {
      value.map_water = reader.u24();
    }
    if (reader.ok() && reader.remaining() >= 3) {
      value.route_shadow = reader.u24();
    }
    if (reader.ok() && reader.remaining() >= 1) {
      value.remain_border_px = reader.u8();
    }
    if (reader.ok() && reader.remaining() >= 3) {
      value.remain_border = reader.u24();
    }
    // v7 扩展尾部（可选）：旧包缺这些字节按 0 = 默认处理。
    if (reader.ok() && reader.remaining() >= 1) {
      value.network_mode = reader.u8();
    }
    if (reader.ok() && reader.remaining() >= 1) {
      value.buildings_mode = reader.u8();
    }
    if (reader.ok() && reader.remaining() >= 1) {
      value.branch_road_pct = reader.u8();
    }
    // v8 扩展尾部：可选，旧版手机缺这个字节按 0 = 正常地图处理。
    if (reader.ok() && reader.remaining() >= 1) {
      value.map_minimal = reader.u8();
    }
    // v9 扩展尾部：可选，导航页元素位置微调，按 (dx, dy) 成对读，与编码侧
    // 一致。旧包缺这些字节时保持 0 = 固件默认位置。
    for (std::uint8_t i = 0; i < kThemeStyleElementCount; ++i) {
      if (!reader.ok() || reader.remaining() < 2) {
        break;
      }
      value.elem_dx[i] = static_cast<std::int8_t>(reader.u8());
      value.elem_dy[i] = static_cast<std::int8_t>(reader.u8());
    }
    reader.require_end();
  }
  return decoded_result(std::move(value), reader);
}

MessageResult decode_device_command(ByteView payload) {
  Reader reader(payload);
  DeviceCommand value;
  if (begin_payload(reader)) {
    value.kind = static_cast<DeviceCommandKind>(reader.u8());
    value.command_id = reader.u16();
    value.page = static_cast<DisplayPage>(reader.u8());
    value.x = reader.u16();
    value.y = reader.u16();
    value.event_time_ms = reader.u32();
    if (value.kind == DeviceCommandKind::MapBrowse) {
      value.browse_focus = {reader.s32(), reader.s32()};
    } else if (is_camera_command(value.kind)) {
      value.camera_token = reader.u32();
    } else if (value.kind == DeviceCommandKind::SettingChanged) {
      value.setting_id = reader.u8();
      value.value = reader.s32();
    }
    reader.require_end();
  }
  return decoded_result(std::move(value), reader);
}

MessageResult decode_capability_ext(ByteView payload) {
  Reader reader(payload);
  CapabilityExt value;
  if (begin_payload(reader)) {
    value.role = static_cast<EndpointRole>(reader.u8());
    value.extensions = reader.u32();
    reader.require_end();
  }
  return decoded_result(std::move(value), reader);
}

MessageResult decode_route_cameras(ByteView payload) {
  Reader reader(payload);
  RouteCameras value;
  if (begin_payload(reader)) {
    value.coordinate_system = static_cast<CoordinateSystem>(reader.u8());
    value.route_token = reader.u32();
    value.route_generation = reader.u32();
    const std::size_t camera_count = reader.u8();
    if (reader.ok() && camera_count > kMaxRouteCameras) {
      reader.fail(Error::TooManyItems);
    }
    if (reader.ok()) {
      value.cameras.reserve(camera_count);
      for (std::size_t i = 0; i < camera_count && reader.ok(); ++i) {
        RouteCamera camera;
        camera.kind = static_cast<CameraKind>(reader.u8());
        camera.limit_kph = reader.u8();
        camera.route_offset_m = reader.u24();
        camera.position = {reader.s32(), reader.s32()};
        if (!reader.ok()) {
          break;
        }
        value.cameras.push_back(camera);
      }
      reader.require_end();
    }
  }
  return decoded_result(std::move(value), reader);
}

MessageResult decode_route_lights(ByteView payload) {
  Reader reader(payload);
  RouteLights value;
  if (begin_payload(reader)) {
    value.coordinate_system = static_cast<CoordinateSystem>(reader.u8());
    value.route_token = reader.u32();
    value.route_generation = reader.u32();
    value.lights_ahead = reader.u16();
    const std::size_t light_count = reader.u8();
    if (reader.ok() && light_count > kMaxRouteLights) {
      reader.fail(Error::TooManyItems);
    }
    if (reader.ok()) {
      value.lights.reserve(light_count);
      for (std::size_t i = 0; i < light_count && reader.ok(); ++i) {
        RouteLight light;
        light.route_offset_m = reader.u24();
        light.position = {reader.s32(), reader.s32()};
        if (!reader.ok()) {
          break;
        }
        value.lights.push_back(light);
      }
      reader.require_end();
    }
  }
  return decoded_result(std::move(value), reader);
}

MessageResult decode_ghost_route(ByteView payload) {
  Reader reader(payload);
  GhostRoute value;
  if (begin_payload(reader)) {
    value.coordinate_system = static_cast<CoordinateSystem>(reader.u8());
    value.ghost_token = reader.u32();
    value.flags = reader.u8();
    value.chunk_index = reader.u16();
    value.chunk_count = reader.u16();
    value.first_point_index = reader.u16();
    value.total_point_count = reader.u16();
    value.view_origin = {reader.s32(), reader.s32()};
    const std::size_t point_count = reader.u8();
    if (reader.ok() && point_count > kMaxGhostPointsPerChunk) {
      reader.fail(Error::TooManyItems);
    }
    if (reader.ok()) {
      if ((value.flags & kGhostRouteClear) != 0U) {
        // 清空包不携带任何点字节。
        if (point_count != 0) {
          reader.fail(Error::OutOfRange);
        }
      } else if (point_count == 0) {
        reader.fail(Error::OutOfRange);
      } else {
        value.points.reserve(point_count);
        GeoPointE6 point{reader.s32(), reader.s32()};
        if (reader.ok()) {
          value.points.push_back(point);
        }
        for (std::size_t i = 1; i < point_count && reader.ok(); ++i) {
          const std::int32_t latitude_delta = reader.signed_varint();
          const std::int32_t longitude_delta = reader.signed_varint();
          const std::int64_t latitude =
              static_cast<std::int64_t>(point.latitude_e6) + latitude_delta;
          const std::int64_t longitude =
              static_cast<std::int64_t>(point.longitude_e6) + longitude_delta;
          if (latitude < std::numeric_limits<std::int32_t>::min() ||
              latitude > std::numeric_limits<std::int32_t>::max() ||
              longitude < std::numeric_limits<std::int32_t>::min() ||
              longitude > std::numeric_limits<std::int32_t>::max()) {
            reader.fail(Error::OutOfRange);
            break;
          }
          point = {static_cast<std::int32_t>(latitude),
                   static_cast<std::int32_t>(longitude)};
          if (!valid_geo_point(point)) {
            reader.fail(Error::OutOfRange);
            break;
          }
          value.points.push_back(point);
        }
      }
    }
    if (reader.ok()) {
      reader.require_end();
    }
  }
  return decoded_result(std::move(value), reader);
}

MessageResult decode_nav_extras(ByteView payload) {
  Reader reader(payload);
  NavExtras value;
  if (begin_payload(reader)) {
    value.route_token = reader.u32();
    value.route_generation = reader.u32();
    value.flags = reader.u16();
    value.arrival_unix_s = reader.u32();
    value.faster_min = reader.u8();
    reader.require_end();
  }
  return decoded_result(std::move(value), reader);
}

MessageResult decode_raster_tile_chunk(ByteView payload) {
  Reader reader(payload);
  RasterTileChunk value;
  if (begin_payload(reader)) {
    value.revision = reader.u32();
    value.tile_x = reader.u16();
    value.tile_y = reader.u16();
    value.mosaic_width = reader.u16();
    value.mosaic_height = reader.u16();
    value.offset = reader.u32();
    value.total_bytes = reader.u32();
    value.origin_lat_e6 = reader.s32();
    value.origin_lon_e6 = reader.s32();
    value.pixels_per_meter_x100 = reader.u16();
    value.format = reader.u8();
    value.flags = reader.u8();
    if (reader.ok()) {
      if (value.mosaic_width != kRasterMosaicSize ||
          value.mosaic_height != kRasterMosaicSize ||
          value.tile_x >= kRasterMosaicGrid ||
          value.tile_y >= kRasterMosaicGrid ||
          value.pixels_per_meter_x100 == 0U ||
          value.pixels_per_meter_x100 > 500U ||
          (value.flags & ~kRasterKnownFlags) != 0U || value.format != 1U) {
        reader.fail(Error::OutOfRange);
      } else if (!valid_geo_point(
                     {value.origin_lat_e6, value.origin_lon_e6})) {
        reader.fail(Error::OutOfRange);
      } else {
        const std::size_t remaining = reader.remaining();
        if (remaining > kMaxRasterChunkBytes) {
          reader.fail(Error::OutOfRange);
        } else {
          value.data.reserve(remaining);
          while (reader.ok() && reader.remaining()) {
            value.data.push_back(reader.u8());
          }
          if (reader.ok() && (value.flags & kRasterFlagReset) != 0U &&
              value.total_bytes == 0U && value.data.empty()) {
            // 清屏包允许无载荷。
          } else if (reader.ok() &&
                     (value.total_bytes == 0U ||
                      value.total_bytes > kMaxRasterTileJpegBytes ||
                      value.offset > value.total_bytes ||
                      value.data.size() > value.total_bytes - value.offset)) {
            reader.fail(Error::OutOfRange);
          }
        }
      }
    }
    reader.require_end();
  }
  return decoded_result(std::move(value), reader);
}

ReassemblyResult reassembly_error(Error error,
                                  std::size_t offset = 0) {
  ReassemblyResult result;
  result.state = ReassemblyState::Error;
  result.error = error;
  result.error_offset = offset;
  return result;
}

}  // namespace

const char* to_string(Error error) noexcept {
  switch (error) {
    case Error::None: return "none";
    case Error::InvalidArgument: return "invalid_argument";
    case Error::FrameTooShort: return "frame_too_short";
    case Error::FrameTooLarge: return "frame_too_large";
    case Error::BadMagic: return "bad_magic";
    case Error::UnsupportedVersion: return "unsupported_version";
    case Error::ReservedFlags: return "reserved_flags";
    case Error::SequenceZero: return "sequence_zero";
    case Error::InvalidFragment: return "invalid_fragment";
    case Error::LengthMismatch: return "length_mismatch";
    case Error::CrcMismatch: return "crc_mismatch";
    case Error::MessageTooLarge: return "message_too_large";
    case Error::MissingStart: return "missing_start";
    case Error::UnexpectedFragment: return "unexpected_fragment";
    case Error::FragmentConflict: return "fragment_conflict";
    case Error::StaleSequence: return "stale_sequence";
    case Error::ReassemblyTimeout: return "reassembly_timeout";
    case Error::UnknownMessageType: return "unknown_message_type";
    case Error::UnsupportedPayloadRevision:
      return "unsupported_payload_revision";
    case Error::TruncatedPayload: return "truncated_payload";
    case Error::TrailingPayload: return "trailing_payload";
    case Error::InvalidEnum: return "invalid_enum";
    case Error::OutOfRange: return "out_of_range";
    case Error::StringTooLong: return "string_too_long";
    case Error::TooManyItems: return "too_many_items";
    case Error::InvalidVarint: return "invalid_varint";
  }
  return "unknown_error";
}

std::uint16_t crc16_ccitt_false(ByteView bytes) noexcept {
  if (bytes.size > 0 && bytes.data == nullptr) {
    return 0;
  }
  std::uint16_t crc = 0xFFFFU;
  for (std::size_t i = 0; i < bytes.size; ++i) {
    crc ^= static_cast<std::uint16_t>(bytes.data[i]) << 8U;
    for (int bit = 0; bit < 8; ++bit) {
      crc = (crc & 0x8000U) != 0U
                ? static_cast<std::uint16_t>((crc << 1U) ^ 0x1021U)
                : static_cast<std::uint16_t>(crc << 1U);
    }
  }
  return crc;
}

BytesResult encode_frame(const Frame& frame) {
  if (frame.version != kProtocolVersion) {
    return {{}, Error::UnsupportedVersion, 1};
  }
  if ((frame.flags & ~kKnownFrameFlags) != 0U) {
    return {{}, Error::ReservedFlags, 3};
  }
  if (frame.sequence == 0) {
    return {{}, Error::SequenceZero, 4};
  }
  const std::size_t offset = frame.fragment_offset;
  const std::size_t message_length = frame.message_length;
  const std::size_t fragment_end = offset + frame.payload.size();
  const bool starts = (frame.flags & FrameStart) != 0U;
  const bool ends = (frame.flags & FrameEnd) != 0U;
  if (fragment_end > message_length || starts != (offset == 0) ||
      ends != (fragment_end == message_length)) {
    return {{}, Error::InvalidFragment, 6};
  }
  if (kFrameOverhead + frame.payload.size() >
      kMaxBleAttributeValueSize) {
    return {{}, Error::FrameTooLarge, 0};
  }

  Bytes encoded;
  encoded.reserve(kFrameOverhead + frame.payload.size());
  encoded.push_back(kFrameMagic);
  encoded.push_back(frame.version);
  encoded.push_back(static_cast<std::uint8_t>(frame.type));
  encoded.push_back(frame.flags);
  encoded.push_back(static_cast<std::uint8_t>(frame.sequence & 0xFFU));
  encoded.push_back(
      static_cast<std::uint8_t>((frame.sequence >> 8U) & 0xFFU));
  encoded.push_back(
      static_cast<std::uint8_t>(frame.fragment_offset & 0xFFU));
  encoded.push_back(static_cast<std::uint8_t>(
      (frame.fragment_offset >> 8U) & 0xFFU));
  encoded.push_back(
      static_cast<std::uint8_t>(frame.message_length & 0xFFU));
  encoded.push_back(static_cast<std::uint8_t>(
      (frame.message_length >> 8U) & 0xFFU));
  encoded.insert(encoded.end(), frame.payload.begin(), frame.payload.end());
  const std::uint16_t crc = crc16_ccitt_false(ByteView(encoded));
  encoded.push_back(static_cast<std::uint8_t>(crc & 0xFFU));
  encoded.push_back(static_cast<std::uint8_t>((crc >> 8U) & 0xFFU));
  return {std::move(encoded), Error::None, 0};
}

FrameResult decode_frame(ByteView bytes) {
  if (bytes.size > 0 && bytes.data == nullptr) {
    return {{}, Error::InvalidArgument, 0};
  }
  if (bytes.size < kFrameOverhead) {
    return {{}, Error::FrameTooShort, bytes.size};
  }
  if (bytes.size > kMaxBleAttributeValueSize) {
    return {{}, Error::FrameTooLarge, bytes.size};
  }
  if (bytes.data[0] != kFrameMagic) {
    return {{}, Error::BadMagic, 0};
  }

  const std::size_t crc_offset = bytes.size - kFrameCrcSize;
  const std::uint16_t expected_crc =
      static_cast<std::uint16_t>(bytes.data[crc_offset]) |
      (static_cast<std::uint16_t>(bytes.data[crc_offset + 1]) << 8U);
  const std::uint16_t actual_crc =
      crc16_ccitt_false(ByteView(bytes.data, crc_offset));
  if (actual_crc != expected_crc) {
    return {{}, Error::CrcMismatch, crc_offset};
  }
  if (bytes.data[1] != kProtocolVersion) {
    return {{}, Error::UnsupportedVersion, 1};
  }

  Frame frame;
  frame.version = bytes.data[1];
  frame.type = static_cast<MessageType>(bytes.data[2]);
  frame.flags = bytes.data[3];
  frame.sequence = static_cast<std::uint16_t>(bytes.data[4]) |
                   (static_cast<std::uint16_t>(bytes.data[5]) << 8U);
  frame.fragment_offset =
      static_cast<std::uint16_t>(bytes.data[6]) |
      (static_cast<std::uint16_t>(bytes.data[7]) << 8U);
  frame.message_length =
      static_cast<std::uint16_t>(bytes.data[8]) |
      (static_cast<std::uint16_t>(bytes.data[9]) << 8U);

  if ((frame.flags & ~kKnownFrameFlags) != 0U) {
    return {{}, Error::ReservedFlags, 3};
  }
  if (frame.sequence == 0) {
    return {{}, Error::SequenceZero, 4};
  }
  const std::size_t payload_size = bytes.size - kFrameOverhead;
  const std::size_t fragment_end =
      static_cast<std::size_t>(frame.fragment_offset) + payload_size;
  const bool starts = (frame.flags & FrameStart) != 0U;
  const bool ends = (frame.flags & FrameEnd) != 0U;
  if (fragment_end > frame.message_length ||
      starts != (frame.fragment_offset == 0) ||
      ends != (fragment_end == frame.message_length)) {
    return {{}, Error::InvalidFragment, 6};
  }
  frame.payload.assign(bytes.data + kFrameHeaderSize,
                       bytes.data + crc_offset);
  return {std::move(frame), Error::None, 0};
}

FramesResult fragment_message(MessageType type,
                              std::uint16_t sequence,
                              ByteView payload,
                              std::size_t max_frame_size,
                              std::uint8_t application_flags,
                              std::uint8_t version) {
  if (payload.size > 0 && payload.data == nullptr) {
    return {{}, Error::InvalidArgument, 0};
  }
  if (sequence == 0) {
    return {{}, Error::SequenceZero, 0};
  }
  if (version != kProtocolVersion) {
    return {{}, Error::UnsupportedVersion, 0};
  }
  if ((application_flags & ~kApplicationFrameFlags) != 0U) {
    return {{}, Error::ReservedFlags, 0};
  }
  if (payload.size > std::numeric_limits<std::uint16_t>::max()) {
    return {{}, Error::MessageTooLarge, payload.size};
  }
  if (max_frame_size < kFrameOverhead ||
      max_frame_size > kMaxBleAttributeValueSize ||
      (payload.size > 0 && max_frame_size == kFrameOverhead)) {
    return {{}, Error::InvalidArgument, max_frame_size};
  }

  const std::size_t fragment_capacity = max_frame_size - kFrameOverhead;
  const std::size_t frame_count =
      payload.size == 0
          ? 1
          : (payload.size + fragment_capacity - 1) / fragment_capacity;
  std::vector<Bytes> frames;
  frames.reserve(frame_count);
  std::size_t offset = 0;
  do {
    const std::size_t count =
        payload.size == 0
            ? 0
            : std::min(fragment_capacity, payload.size - offset);
    Frame frame;
    frame.version = version;
    frame.type = type;
    frame.flags = application_flags;
    if (offset == 0) {
      frame.flags = static_cast<std::uint8_t>(frame.flags | FrameStart);
    }
    if (offset + count == payload.size) {
      frame.flags = static_cast<std::uint8_t>(frame.flags | FrameEnd);
    }
    frame.sequence = sequence;
    frame.fragment_offset = static_cast<std::uint16_t>(offset);
    frame.message_length = static_cast<std::uint16_t>(payload.size);
    if (count > 0) {
      frame.payload.assign(payload.data + offset,
                           payload.data + offset + count);
    }
    BytesResult encoded = encode_frame(frame);
    if (!encoded.ok()) {
      return {{}, encoded.error, encoded.offset};
    }
    frames.push_back(std::move(encoded.value));
    offset += count;
  } while (offset < payload.size);
  return {std::move(frames), Error::None, 0};
}

bool sequence_is_newer(std::uint16_t candidate,
                       std::uint16_t reference) noexcept {
  if (candidate == 0 || reference == 0 || candidate == reference) {
    return false;
  }
  const std::uint16_t distance =
      static_cast<std::uint16_t>(candidate - reference);
  return distance < 0x8000U;
}

SequenceGenerator::SequenceGenerator(std::uint16_t first) noexcept {
  reset(first);
}

std::uint16_t SequenceGenerator::next() noexcept {
  const std::uint16_t value = next_;
  ++next_;
  if (next_ == 0) {
    next_ = 1;
  }
  return value;
}

void SequenceGenerator::reset(std::uint16_t first) noexcept {
  next_ = first == 0 ? 1 : first;
}

Reassembler::Reassembler(ReassemblerConfig config) : config_(config) {
  if (config_.max_message_size == 0 ||
      config_.max_message_size >
          std::numeric_limits<std::uint16_t>::max()) {
    config_.max_message_size = kDefaultMaxMessageSize;
  }
  if (config_.fragment_timeout_ms == 0) {
    config_.fragment_timeout_ms = 1'000;
  }
  buffer_.reserve(std::min<std::size_t>(config_.max_message_size, 512));
}

ReassemblyResult Reassembler::push(ByteView encoded_frame,
                                   TimestampMs now_ms) {
  const bool timed_out = expire(now_ms);
  FrameResult decoded = decode_frame(encoded_frame);
  if (!decoded.ok()) {
    return reassembly_error(decoded.error, decoded.offset);
  }
  Frame& frame = decoded.value;
  const bool starts = (frame.flags & FrameStart) != 0U;

  ReassemblyResult result;
  result.message.type = frame.type;
  result.message.version = frame.version;
  result.message.flags =
      static_cast<std::uint8_t>(frame.flags & kApplicationFrameFlags);
  result.message.sequence = frame.sequence;
  result.dropped_incomplete = timed_out;

  if (active_ && frame.sequence != active_sequence_) {
    if (!starts) {
      return reassembly_error(Error::UnexpectedFragment,
                              frame.fragment_offset);
    }
    if (config_.enforce_monotonic_sequence &&
        !sequence_is_newer(frame.sequence, active_sequence_)) {
      return reassembly_error(Error::StaleSequence, frame.sequence);
    }
    clear_active();
    result.dropped_incomplete = true;
  }

  if (!active_) {
    // A retransmitted multi-frame message produces a START followed by
    // continuations. Once its sequence has completed, consume each frame as
    // duplicate instead of reporting MissingStart for the continuations.
    if (has_last_sequence_ && frame.sequence == last_sequence_) {
      result.state = ReassemblyState::DuplicateMessage;
      return result;
    }
    if (!starts) {
      return reassembly_error(timed_out ? Error::ReassemblyTimeout
                                        : Error::MissingStart,
                              frame.fragment_offset);
    }
    if (has_last_sequence_) {
      if (config_.enforce_monotonic_sequence &&
          !sequence_is_newer(frame.sequence, last_sequence_)) {
        return reassembly_error(Error::StaleSequence, frame.sequence);
      }
    }
    if (frame.message_length > config_.max_message_size) {
      return reassembly_error(Error::MessageTooLarge,
                              frame.message_length);
    }
    active_ = true;
    active_version_ = frame.version;
    active_type_ = frame.type;
    active_application_flags_ =
        static_cast<std::uint8_t>(frame.flags & kApplicationFrameFlags);
    active_sequence_ = frame.sequence;
    active_message_length_ = frame.message_length;
    expected_offset_ = 0;
    buffer_.clear();
    buffer_.reserve(frame.message_length);
  }

  if (frame.version != active_version_ || frame.type != active_type_ ||
      frame.message_length != active_message_length_ ||
      (frame.flags & kApplicationFrameFlags) !=
          active_application_flags_) {
    return reassembly_error(Error::FragmentConflict,
                            frame.fragment_offset);
  }

  const std::size_t offset = frame.fragment_offset;
  if (offset < expected_offset_) {
    if (offset + frame.payload.size() > buffer_.size() ||
        !std::equal(frame.payload.begin(), frame.payload.end(),
                    buffer_.begin() + static_cast<std::ptrdiff_t>(offset))) {
      return reassembly_error(Error::FragmentConflict, offset);
    }
    result.state = ReassemblyState::DuplicateFragment;
    return result;
  }
  if (offset != expected_offset_) {
    return reassembly_error(Error::UnexpectedFragment, offset);
  }

  buffer_.insert(buffer_.end(), frame.payload.begin(), frame.payload.end());
  expected_offset_ += frame.payload.size();
  last_fragment_at_ms_ = now_ms;

  const bool ends = (frame.flags & FrameEnd) != 0U;
  if (!ends) {
    result.state = ReassemblyState::InProgress;
    return result;
  }
  if (expected_offset_ != active_message_length_) {
    return reassembly_error(Error::LengthMismatch, expected_offset_);
  }

  result.state = ReassemblyState::Complete;
  result.message.type = active_type_;
  result.message.version = active_version_;
  result.message.flags = active_application_flags_;
  result.message.sequence = active_sequence_;
  result.message.payload = std::move(buffer_);
  last_sequence_ = active_sequence_;
  has_last_sequence_ = true;
  clear_active();
  return result;
}

bool Reassembler::expire(TimestampMs now_ms) noexcept {
  if (!active_ || now_ms < last_fragment_at_ms_ ||
      now_ms - last_fragment_at_ms_ < config_.fragment_timeout_ms) {
    return false;
  }
  clear_active();
  return true;
}

void Reassembler::reset() noexcept {
  clear_active();
  has_last_sequence_ = false;
  last_sequence_ = 0;
}

void Reassembler::clear_active() noexcept {
  active_ = false;
  active_version_ = kProtocolVersion;
  active_type_ = MessageType::Heartbeat;
  active_application_flags_ = 0;
  active_sequence_ = 0;
  active_message_length_ = 0;
  expected_offset_ = 0;
  last_fragment_at_ms_ = 0;
  buffer_.clear();
}

LinkWatchdog::LinkWatchdog(TimestampMs timeout_ms) noexcept {
  set_timeout(timeout_ms);
}

void LinkWatchdog::set_timeout(TimestampMs timeout_ms) noexcept {
  timeout_ms_ = timeout_ms == 0 ? 1 : timeout_ms;
}

void LinkWatchdog::note_valid_frame(TimestampMs now_ms) noexcept {
  last_rx_ms_ = now_ms;
  armed_ = true;
}

void LinkWatchdog::reset() noexcept {
  last_rx_ms_ = 0;
  armed_ = false;
}

bool LinkWatchdog::armed() const noexcept { return armed_; }

bool LinkWatchdog::expired(TimestampMs now_ms) const noexcept {
  return armed_ && now_ms >= deadline_ms();
}

TimestampMs LinkWatchdog::deadline_ms() const noexcept {
  if (!armed_) {
    return 0;
  }
  if (timeout_ms_ >
      std::numeric_limits<TimestampMs>::max() - last_rx_ms_) {
    return std::numeric_limits<TimestampMs>::max();
  }
  return last_rx_ms_ + timeout_ms_;
}

bool ConnectionStatus::operator==(const ConnectionStatus& rhs) const noexcept {
  return std::tie(role, state, minimum_version, maximum_version,
                  capabilities, session_id, max_frame_size,
                  heartbeat_interval_ms) ==
         std::tie(rhs.role, rhs.state, rhs.minimum_version,
                  rhs.maximum_version, rhs.capabilities, rhs.session_id,
                  rhs.max_frame_size, rhs.heartbeat_interval_ms);
}

bool Heartbeat::operator==(const Heartbeat& rhs) const noexcept {
  return std::tie(session_id, monotonic_ms, status_flags) ==
         std::tie(rhs.session_id, rhs.monotonic_ms, rhs.status_flags);
}

bool Ack::operator==(const Ack& rhs) const noexcept {
  return std::tie(acknowledged_sequence, status, command_id) ==
         std::tie(rhs.acknowledged_sequence, rhs.status, rhs.command_id);
}

bool NavigationSnapshot::operator==(
    const NavigationSnapshot& rhs) const noexcept {
  return std::tie(state, network, display_page, maneuver, traffic, flags,
                  route_token, route_generation, maneuver_id,
                  distance_to_maneuver_m,
                  remaining_distance_m, remaining_duration_s,
                  route_progress_m, total_distance_m, speed_deci_kph,
                  speed_limit_kph,
                  heading_cdeg, accuracy_dm, cross_track_dm,
                  roundabout_exit, road_name, instruction) ==
         std::tie(rhs.state, rhs.network, rhs.display_page, rhs.maneuver,
                  rhs.traffic, rhs.flags, rhs.route_token,
                  rhs.route_generation, rhs.maneuver_id,
                  rhs.distance_to_maneuver_m, rhs.remaining_distance_m,
                  rhs.remaining_duration_s, rhs.route_progress_m,
                  rhs.total_distance_m, rhs.speed_deci_kph,
                  rhs.speed_limit_kph,
                  rhs.heading_cdeg, rhs.accuracy_dm, rhs.cross_track_dm,
                  rhs.roundabout_exit, rhs.road_name, rhs.instruction);
}

bool ZoneState::operator==(const ZoneState& rhs) const noexcept {
  return std::tie(flags, avg_kph, limit_kph, progress) ==
         std::tie(rhs.flags, rhs.avg_kph, rhs.limit_kph, rhs.progress);
}

bool AheadGuidance::operator==(const AheadGuidance& rhs) const noexcept {
  return std::tie(flags, route_token, route_generation, recommended_mask,
                  lanes, signal, signal_countdown_s, signal_distance_m,
                  lane_bg, lane_fr) ==
         std::tie(rhs.flags, rhs.route_token, rhs.route_generation,
                  rhs.recommended_mask, rhs.lanes, rhs.signal,
                  rhs.signal_countdown_s, rhs.signal_distance_m,
                  rhs.lane_bg, rhs.lane_fr);
}

bool GeoPointE6::operator==(const GeoPointE6& rhs) const noexcept {
  return latitude_e6 == rhs.latitude_e6 &&
         longitude_e6 == rhs.longitude_e6;
}

bool RouteGeometry::operator==(const RouteGeometry& rhs) const noexcept {
  return std::tie(coordinate_system, route_token, route_generation,
                  chunk_index, chunk_count, first_point_index,
                  total_point_count, view_origin, points) ==
         std::tie(rhs.coordinate_system, rhs.route_token,
                  rhs.route_generation, rhs.chunk_index, rhs.chunk_count,
                  rhs.first_point_index, rhs.total_point_count,
                  rhs.view_origin, rhs.points);
}

bool TrafficSegment::operator==(const TrafficSegment& rhs) const noexcept {
  return std::tie(start_offset_m, length_m, level) ==
         std::tie(rhs.start_offset_m, rhs.length_m, rhs.level);
}

bool TrafficDeviation::operator==(
    const TrafficDeviation& rhs) const noexcept {
  return std::tie(route_token, route_generation, flags, observed_at_ms,
                  remaining_duration_s, cross_track_dm, segments) ==
         std::tie(rhs.route_token, rhs.route_generation, rhs.flags,
                  rhs.observed_at_ms, rhs.remaining_duration_s,
                  rhs.cross_track_dm, rhs.segments);
}

bool MediaState::operator==(const MediaState& rhs) const noexcept {
  return std::tie(flags, track_token, position_s, duration_s, source_name,
                  track_title, artist_name) ==
         std::tie(rhs.flags, rhs.track_token, rhs.position_s,
                  rhs.duration_s, rhs.source_name, rhs.track_title,
                  rhs.artist_name);
}

bool MediaLyrics::operator==(const MediaLyrics& rhs) const noexcept {
  return std::tie(track_token, previous_line, current_line, next_line) ==
         std::tie(rhs.track_token, rhs.previous_line, rhs.current_line,
                  rhs.next_line);
}

bool ActionCameraState::operator==(const ActionCameraState& rhs) const noexcept {
  return std::tie(brand, state, battery_percent, elapsed_s, camera_token,
                  camera_name) ==
         std::tie(rhs.brand, rhs.state, rhs.battery_percent, rhs.elapsed_s,
                  rhs.camera_token, rhs.camera_name);
}

bool MapRoadPolyline::operator==(
    const MapRoadPolyline& rhs) const noexcept {
  return road_class == rhs.road_class && name == rhs.name &&
         points == rhs.points;
}

bool MapBuildingFootprint::operator==(
    const MapBuildingFootprint& rhs) const noexcept {
  return building_class == rhs.building_class && points == rhs.points;
}

bool MapScene::operator==(const MapScene& rhs) const noexcept {
  return std::tie(coordinate_system, scene_revision, view_origin, radius_m,
                  roads, buildings, features) ==
         std::tie(rhs.coordinate_system, rhs.scene_revision,
                  rhs.view_origin, rhs.radius_m, rhs.roads, rhs.buildings,
                  rhs.features);
}

bool DeviceCommand::operator==(const DeviceCommand& rhs) const noexcept {
  return std::tie(kind, command_id, page, x, y, event_time_ms, browse_focus,
                  camera_token, setting_id, value) ==
         std::tie(rhs.kind, rhs.command_id, rhs.page, rhs.x, rhs.y,
                  rhs.event_time_ms, rhs.browse_focus, rhs.camera_token,
                  rhs.setting_id, rhs.value);
}

bool TransportModeCommand::operator==(
    const TransportModeCommand& rhs) const noexcept {
  return std::tie(channel, ssid, password) ==
         std::tie(rhs.channel, rhs.ssid, rhs.password);
}

MessageType message_type(const Message& message) noexcept {
  return std::visit(
      [](const auto& value) {
        using T = std::decay_t<decltype(value)>;
        if constexpr (std::is_same_v<T, ConnectionStatus>) {
          return MessageType::ConnectionStatus;
        } else if constexpr (std::is_same_v<T, Heartbeat>) {
          return MessageType::Heartbeat;
        } else if constexpr (std::is_same_v<T, Ack>) {
          return MessageType::Ack;
        } else if constexpr (std::is_same_v<T, NavigationSnapshot>) {
          return MessageType::NavigationSnapshot;
        } else if constexpr (std::is_same_v<T, RouteGeometry>) {
          return MessageType::RouteGeometry;
        } else if constexpr (std::is_same_v<T, TrafficDeviation>) {
          return MessageType::TrafficDeviation;
        } else if constexpr (std::is_same_v<T, MediaState>) {
          return MessageType::MediaState;
        } else if constexpr (std::is_same_v<T, MediaLyrics>) {
          return MessageType::MediaLyrics;
        } else if constexpr (std::is_same_v<T, MapScene>) {
          return MessageType::MapScene;
        } else if constexpr (std::is_same_v<T, ActionCameraState>) {
          return MessageType::ActionCameraState;
        } else if constexpr (std::is_same_v<T, DisplaySettings>) {
          return MessageType::DisplaySettings;
        } else if constexpr (std::is_same_v<T, MediaArtwork>) {
          return MessageType::MediaArtwork;
        } else if constexpr (std::is_same_v<T, AheadGuidance>) {
          return MessageType::AheadGuidance;
        } else if constexpr (std::is_same_v<T, BootImageChunk>) {
          return MessageType::BootImage;
        } else if constexpr (std::is_same_v<T, ZoneState>) {
          return MessageType::ZoneState;
        } else if constexpr (std::is_same_v<T, PhoneNotification>) {
          return MessageType::PhoneNotification;
        } else if constexpr (std::is_same_v<T, PhoneNotificationIconChunk>) {
          return MessageType::PhoneNotificationIcon;
        } else if constexpr (std::is_same_v<T, CarouselAssetChunk>) {
          return MessageType::CarouselAsset;
        } else if constexpr (std::is_same_v<T, ThemeBackgroundChunk>) {
          return MessageType::ThemeBackground;
        } else if constexpr (std::is_same_v<T, ThemeStyle>) {
          return MessageType::ThemeStyle;
        } else if constexpr (std::is_same_v<T, NavFrameChunk>) {
          return MessageType::NavFrameChunk;
        } else if constexpr (std::is_same_v<T, TouchGesture>) {
          return MessageType::TouchGesture;
        } else if constexpr (std::is_same_v<T, TransportModeCommand>) {
          return MessageType::TransportMode;
        } else if constexpr (std::is_same_v<T, FaceSettings>) {
          return MessageType::FaceSettings;
        } else if constexpr (std::is_same_v<T, WeatherInfo>) {
          return MessageType::WeatherInfo;
        } else if constexpr (std::is_same_v<T, ObdInfo>) {
          return MessageType::ObdInfo;
        } else if constexpr (std::is_same_v<T, LyricStyle>) {
          return MessageType::LyricStyle;
        } else if constexpr (std::is_same_v<T, CustomAssetChunk>) {
          return MessageType::CustomAsset;
        } else if constexpr (std::is_same_v<T, CapabilityExt>) {
          return MessageType::CapabilityExt;
        } else if constexpr (std::is_same_v<T, RouteCameras>) {
          return MessageType::RouteCameras;
        } else if constexpr (std::is_same_v<T, RouteLights>) {
          return MessageType::RouteLights;
        } else if constexpr (std::is_same_v<T, GhostRoute>) {
          return MessageType::GhostRoute;
        } else if constexpr (std::is_same_v<T, NavExtras>) {
          return MessageType::NavExtras;
        } else if constexpr (std::is_same_v<T, RasterTileChunk>) {
          return MessageType::RasterTileChunk;
        } else {
          return MessageType::DeviceCommand;
        }
      },
      message);
}

BytesResult encode_message(const Message& message) {
  return std::visit(
      [](const auto& value) { return encode_payload(value); }, message);
}

MessageResult decode_message(MessageType type, ByteView payload) {
  switch (type) {
    case MessageType::ConnectionStatus:
      return decode_connection_status(payload);
    case MessageType::Heartbeat: return decode_heartbeat(payload);
    case MessageType::Ack: return decode_ack(payload);
    case MessageType::NavigationSnapshot:
      return decode_navigation_snapshot(payload);
    case MessageType::RouteGeometry:
      return decode_route_geometry(payload);
    case MessageType::TrafficDeviation:
      return decode_traffic_deviation(payload);
    case MessageType::MediaState: return decode_media_state(payload);
    case MessageType::MediaLyrics: return decode_media_lyrics(payload);
    case MessageType::MapScene: return decode_map_scene(payload);
    case MessageType::DisplaySettings: return decode_display_settings(payload);
    case MessageType::MediaArtwork: return decode_media_artwork(payload);
    case MessageType::AheadGuidance: return decode_ahead_guidance(payload);
    case MessageType::BootImage: return decode_boot_image(payload);
    case MessageType::ActionCameraState: return decode_action_camera_state(payload);
    case MessageType::ZoneState: return decode_zone_state(payload);
    case MessageType::PhoneNotification:
      return decode_phone_notification(payload);
    case MessageType::PhoneNotificationIcon:
      return decode_phone_notification_icon(payload);
    case MessageType::CarouselAsset:
      return decode_carousel_asset(payload);
    case MessageType::ThemeBackground:
      return decode_theme_background(payload);
    case MessageType::NavFrameChunk:
      return decode_nav_frame_chunk(payload);
    case MessageType::TouchGesture:
      return decode_touch_gesture(payload);
    case MessageType::DeviceCommand:
      return decode_device_command(payload);
    case MessageType::TransportMode:
      return decode_transport_mode(payload);
    case MessageType::FaceSettings:
      return decode_face_settings(payload);
    case MessageType::ThemeStyle:
      return decode_theme_style(payload);
    case MessageType::WeatherInfo:
      return decode_weather_info(payload);
    case MessageType::ObdInfo:
      return decode_obd_info(payload);
    case MessageType::LyricStyle:
      return decode_lyric_style(payload);
    case MessageType::CustomAsset:
      return decode_custom_asset(payload);
    case MessageType::CapabilityExt:
      return decode_capability_ext(payload);
    case MessageType::RouteCameras:
      return decode_route_cameras(payload);
    case MessageType::RouteLights:
      return decode_route_lights(payload);
    case MessageType::GhostRoute:
      return decode_ghost_route(payload);
    case MessageType::NavExtras:
      return decode_nav_extras(payload);
    case MessageType::RasterTileChunk:
      return decode_raster_tile_chunk(payload);
  }
  return {{}, Error::UnknownMessageType, 0};
}

std::uint32_t route_token(std::string_view route_id) noexcept {
  std::uint32_t hash = 2'166'136'261U;
  for (const char character : route_id) {
    hash ^= static_cast<std::uint8_t>(character);
    hash *= 16'777'619U;
  }
  return hash == 0 ? 1 : hash;
}

}  // namespace moto::ble
