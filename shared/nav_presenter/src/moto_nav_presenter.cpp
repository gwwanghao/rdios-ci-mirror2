#include "moto_nav_presenter.hpp"

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <limits>

namespace moto::nav {
namespace {

constexpr double kEarthRadiusM = 6'371'000.0;
constexpr double kPi = 3.14159265358979323846;
constexpr double kLegacyCanvasSize = 360.0;
constexpr double kUiScale =
    static_cast<double>(MOTO_UI_CANVAS_WIDTH) / kLegacyCanvasSize;
constexpr double kVehicleX = MOTO_UI_CANVAS_WIDTH / 2.0;
constexpr double kVehicleY = 196.0 * kUiScale;
// A navigation minimap is a spatial frame of reference, so it must not jump
// between zoom levels as a maneuver counter crosses an arbitrary threshold.
// This fixed street-scale view shows roughly 400 m ahead on the 466 px round
// display and is shared by the selected route and all context roads.
constexpr double kMapPixelsPerMeter = 0.44 * kUiScale;

double radians(double degrees) { return degrees * kPi / 180.0; }

moto_ui_mode_t map_mode(const NavSnapshot& snapshot) {
  switch (snapshot.state) {
    case NavState::Idle:
    case NavState::Acquiring:
    case NavState::Planning:
      return MOTO_UI_ACQUIRING_FIX;
    case NavState::Navigating:
      return snapshot.network == NetworkState::Offline
                 ? MOTO_UI_OFFLINE
                 : MOTO_UI_NAVIGATING;
    case NavState::Rerouting:
      return MOTO_UI_REROUTING;
    case NavState::Arrived:
      return MOTO_UI_ARRIVED;
  }
  return MOTO_UI_ACQUIRING_FIX;
}

moto_ui_page_t map_page(DisplayPage page) {
  switch(page) {
    case DisplayPage::Navigation: return MOTO_UI_PAGE_NAVIGATION;
    case DisplayPage::Speed: return MOTO_UI_PAGE_SPEED;
    case DisplayPage::Compass: return MOTO_UI_PAGE_COMPASS;
    case DisplayPage::Music: return MOTO_UI_PAGE_MUSIC;
    case DisplayPage::Camera: return MOTO_UI_PAGE_CAMERA;
  }
  return MOTO_UI_PAGE_NAVIGATION;
}

moto_maneuver_t map_maneuver(ManeuverType maneuver) {
  switch (maneuver) {
    case ManeuverType::SlightLeft:
      return MOTO_MANEUVER_SLIGHT_LEFT;
    case ManeuverType::Left:
    case ManeuverType::SharpLeft:
      return MOTO_MANEUVER_LEFT;
    case ManeuverType::SlightRight:
      return MOTO_MANEUVER_SLIGHT_RIGHT;
    case ManeuverType::Right:
    case ManeuverType::SharpRight:
    case ManeuverType::Exit:
      return MOTO_MANEUVER_RIGHT;
    case ManeuverType::UTurnLeft:
    case ManeuverType::UTurnRight:
      return MOTO_MANEUVER_UTURN;
    case ManeuverType::Roundabout:
      return MOTO_MANEUVER_ROUNDABOUT;
    case ManeuverType::Arrive:
      return MOTO_MANEUVER_ARRIVE;
    case ManeuverType::Unknown:
    case ManeuverType::Continue:
      return MOTO_MANEUVER_STRAIGHT;
  }
  return MOTO_MANEUVER_STRAIGHT;
}

moto_traffic_t map_traffic(TrafficLevel traffic) {
  switch (traffic) {
    case TrafficLevel::FreeFlow:
      return MOTO_TRAFFIC_CLEAR;
    case TrafficLevel::Slow:
      return MOTO_TRAFFIC_SLOW;
    case TrafficLevel::Congested:
      return MOTO_TRAFFIC_CONGESTED;
    case TrafficLevel::Severe:
      return MOTO_TRAFFIC_SEVERE;
    case TrafficLevel::Unknown:
      return MOTO_TRAFFIC_UNKNOWN;
  }
  return MOTO_TRAFFIC_UNKNOWN;
}

template <typename Integer>
Integer rounded_saturated(double value) {
  static_assert(std::numeric_limits<Integer>::is_integer,
                "destination must be an integer");
  if (!std::isfinite(value) || value <= 0.0) {
    return 0;
  }
  const double maximum =
      static_cast<double>(std::numeric_limits<Integer>::max());
  if (value >= maximum) {
    return std::numeric_limits<Integer>::max();
  }
  return static_cast<Integer>(std::floor(value + 0.5));
}

// The maneuver countdown is rendered with ~100 px glyphs, so a per-metre value
// repaints the label on nearly every frame at riding speed and dominates the
// frame budget. Commercial navigators snap the readout instead, which both
// keeps the digits legible and lets the label stay untouched between updates.
std::uint32_t snapped_maneuver_distance(std::uint32_t metres) {
  if (metres < 100U) {
    return metres / 5U * 5U;
  }
  if (metres < 1000U) {
    return metres / 10U * 10U;
  }
  return metres / 100U * 100U;
}

std::uint8_t progress_percent(const NavSnapshot& snapshot) {
  if (snapshot.state == NavState::Arrived) {
    return 100;
  }
  if (!std::isfinite(snapshot.total_distance_m) ||
      snapshot.total_distance_m <= 0.0 ||
      !std::isfinite(snapshot.route_progress_m)) {
    return 0;
  }
  const double percent = std::clamp(
      snapshot.route_progress_m / snapshot.total_distance_m * 100.0,
      0.0, 100.0);
  return rounded_saturated<std::uint8_t>(percent);
}

std::uint16_t normalized_heading(float value) {
  if (!std::isfinite(value)) {
    return 0;
  }
  double normalized = std::fmod(static_cast<double>(value), 360.0);
  if (normalized < 0.0) {
    normalized += 360.0;
  }
  return static_cast<std::uint16_t>(std::lround(normalized)) % 360;
}

std::uint32_t route_identity(const std::string& route_id) {
  if (route_id.empty()) return 0;
  std::uint32_t hash = 2'166'136'261U;
  for (const unsigned char byte : route_id) {
    hash ^= byte;
    hash *= 16'777'619U;
  }
  // Zero is reserved for the no-route state.
  return hash == 0 ? 1 : hash;
}

struct MapTransform {
  double origin_latitude_deg = 0.0;
  double origin_longitude_deg = 0.0;
  double longitude_pixels_per_degree = 1.0;
  float sin_heading = 0.0F;
  float cos_heading = 1.0F;
};

/// Squared equirectangular distance (degrees, east scaled by cos_lat) from the
/// rider anchor to segment ab. Used only for comparisons, so units cancel.
double segment_distance_sq(const Gcj02Point& a, const Gcj02Point& b,
                           const Gcj02Point& rider, double cos_lat) {
  const double ax = (a.longitude_deg - rider.longitude_deg) * cos_lat;
  const double ay = a.latitude_deg - rider.latitude_deg;
  const double bx = (b.longitude_deg - rider.longitude_deg) * cos_lat;
  const double by = b.latitude_deg - rider.latitude_deg;
  const double dx = bx - ax;
  const double dy = by - ay;
  const double len2 = dx * dx + dy * dy;
  double t = len2 > 0.0 ? -(ax * dx + ay * dy) / len2 : 0.0;
  t = std::clamp(t, 0.0, 1.0);
  const double cx = ax + dx * t;
  const double cy = ay + dy * t;
  return cx * cx + cy * cy;
}

/// Bearing of segment ab in degrees clockwise from north. NaN for zero-length.
double segment_bearing_deg(const Gcj02Point& a, const Gcj02Point& b,
                           double cos_lat) {
  const double east = (b.longitude_deg - a.longitude_deg) * cos_lat;
  const double north = b.latitude_deg - a.latitude_deg;
  if (std::fabs(east) < 1e-12 && std::fabs(north) < 1e-12) {
    return std::numeric_limits<double>::quiet_NaN();
  }
  const double deg = std::atan2(east, north) * 180.0 / kPi;
  return deg < 0.0 ? deg + 360.0 : deg;
}

/// The map rotates so the street the rider is on points straight up. Raw GNSS
/// course wobbles and lags the road, which leaves the whole scene visibly
/// skewed, so derive the rotation from the polyline segment nearest the rider:
/// the selected route first, then the street context, then the GNSS course.
/// The segment is oriented along the direction of travel so corners cannot
/// flip the view 180 degrees.
double road_snapped_heading_deg(const NavSnapshot& snapshot) {
  const double finite_heading =
      std::isfinite(snapshot.heading_deg) ? snapshot.heading_deg : 0.0;
  const Gcj02Point& rider = snapshot.route_view_origin;
  const double cos_lat = std::cos(radians(rider.latitude_deg));
  double best = std::numeric_limits<double>::max();
  double bearing = std::numeric_limits<double>::quiet_NaN();
  auto consider = [&](const Gcj02Point& a, const Gcj02Point& b) {
    const double distance_sq = segment_distance_sq(a, b, rider, cos_lat);
    if (distance_sq < best) {
      best = distance_sq;
      bearing = segment_bearing_deg(a, b, cos_lat);
    }
  };
  if (snapshot.has_route_view) {
    for (std::size_t i = 0; i + 1 < snapshot.route_view_point_count; ++i) {
      consider(snapshot.route_view_points[i], snapshot.route_view_points[i + 1]);
    }
  }
  if (std::isnan(bearing) && snapshot.has_road_context) {
    for (std::size_t i = 0; i + 1 < snapshot.road_context_point_count; ++i) {
      consider(snapshot.road_context_points[i],
               snapshot.road_context_points[i + 1]);
    }
  }
  if (std::isnan(bearing)) {
    return finite_heading;
  }
  const double diff =
      std::fmod(bearing - finite_heading + 540.0, 360.0) - 180.0;
  if (diff < -90.0 || diff > 90.0) {
    bearing = std::fmod(bearing + 180.0, 360.0);
  }
  return bearing;
}

MapTransform map_transform(const NavSnapshot& snapshot) {
  const double heading = radians(road_snapped_heading_deg(snapshot));
  return {
      snapshot.route_view_origin.latitude_deg,
      snapshot.route_view_origin.longitude_deg,
      std::cos(radians(snapshot.route_view_origin.latitude_deg)) *
          (kPi / 180.0 * kEarthRadiusM * kMapPixelsPerMeter),
      static_cast<float>(std::sin(heading)),
      static_cast<float>(std::cos(heading)),
  };
}

moto_ui_point_t project_map_point(const Gcj02Point& point,
                                  const MapTransform& transform) {
  // Subtract geographic doubles before converting to screen-space floats.
  // Casting lat/lon first would lose metres of precision; after subtraction,
  // float is precise well below one pixel and avoids software-double rotation
  // for hundreds of points on the ESP32-S3's single-precision FPU.
  const float east = static_cast<float>(
      (point.longitude_deg - transform.origin_longitude_deg) *
      transform.longitude_pixels_per_degree);
  const float north = static_cast<float>(
      (point.latitude_deg - transform.origin_latitude_deg) *
      (kPi / 180.0 * kEarthRadiusM * kMapPixelsPerMeter));

  // Heading-up transform: the rider remains fixed and every real street
  // translates/rotates together under it, as on an automotive minimap.
  const float right = east * transform.cos_heading -
                       north * transform.sin_heading;
  const float forward = east * transform.sin_heading +
                         north * transform.cos_heading;
  const float x = static_cast<float>(kVehicleX) + right;
  const float y = static_cast<float>(kVehicleY) - forward;
  return {
      static_cast<std::int16_t>(
          std::clamp(std::lround(x), -2'000L, 2'000L)),
      static_cast<std::int16_t>(
          std::clamp(std::lround(y), -2'000L, 2'000L)),
  };
}

void project_route_view(const NavSnapshot& snapshot,
                        const MapTransform& transform,
                        moto_ui_state_t& output) {
  output.route_point_count = 0;
  if (!snapshot.has_route_view || snapshot.route_view_point_count < 2) {
    return;
  }

  const std::size_t count = std::min<std::size_t>(
      snapshot.route_view_point_count, MOTO_UI_ROUTE_POINT_CAPACITY);
  for (std::size_t i = 0; i < count; ++i) {
    output.route_points[i] =
        project_map_point(snapshot.route_view_points[i], transform);
  }
  output.route_point_count = static_cast<std::uint8_t>(count);
}

void project_road_context(const NavSnapshot& snapshot,
                          const MapTransform& transform,
                          moto_ui_state_t& output) {
  output.road_point_count = 0;
  output.road_polyline_count = 0;
  if (!snapshot.has_route_view || !snapshot.has_road_context ||
      snapshot.road_context_point_count < 2 ||
      snapshot.road_context_polyline_count == 0) {
    return;
  }

  const std::size_t point_count = std::min<std::size_t>(
      snapshot.road_context_point_count, MOTO_UI_ROAD_POINT_CAPACITY);
  const std::size_t polyline_count = std::min<std::size_t>(
      snapshot.road_context_polyline_count,
      MOTO_UI_ROAD_POLYLINE_CAPACITY);
  for (std::size_t index = 0; index < point_count; ++index) {
    output.road_points[index] =
        project_map_point(snapshot.road_context_points[index], transform);
  }

  std::size_t accepted_polylines = 0;
  for (std::size_t index = 0; index < polyline_count; ++index) {
    const RoadContextPolylineSpan& span =
        snapshot.road_context_polylines[index];
    const std::size_t first = span.first_point_index;
    const std::size_t count = span.point_count;
    if (count < 2 || first >= point_count || count > point_count - first) {
      continue;
    }
    output.road_polylines[accepted_polylines] = {};
    output.road_polylines[accepted_polylines].first_point_index =
        static_cast<std::uint8_t>(first);
    output.road_polylines[accepted_polylines].point_count =
        static_cast<std::uint8_t>(count);
    output.road_polylines[accepted_polylines].road_class =
        static_cast<std::uint8_t>(span.road_class);
    std::snprintf(output.road_polylines[accepted_polylines].name,
                  sizeof(output.road_polylines[accepted_polylines].name), "%s",
                  span.name.c_str());
    ++accepted_polylines;
  }
  output.road_point_count = static_cast<std::uint8_t>(point_count);
  output.road_polyline_count =
      static_cast<std::uint8_t>(accepted_polylines);
}

void project_building_context(const NavSnapshot& snapshot,
                              const MapTransform& transform,
                              moto_ui_state_t& output) {
  output.building_point_count = 0;
  output.building_footprint_count = 0;
  if (!snapshot.has_route_view || !snapshot.has_building_context ||
      snapshot.building_context_point_count < 3 ||
      snapshot.building_context_footprint_count == 0) {
    return;
  }

  const std::size_t point_count = std::min<std::size_t>(
      snapshot.building_context_point_count,
      MOTO_UI_BUILDING_POINT_CAPACITY);
  const std::size_t footprint_count = std::min<std::size_t>(
      snapshot.building_context_footprint_count,
      MOTO_UI_BUILDING_FOOTPRINT_CAPACITY);
  for (std::size_t index = 0; index < point_count; ++index) {
    output.building_points[index] = project_map_point(
        snapshot.building_context_points[index], transform);
  }

  std::size_t accepted_footprints = 0;
  for (std::size_t index = 0; index < footprint_count; ++index) {
    const BuildingContextFootprintSpan& span =
        snapshot.building_context_footprints[index];
    const std::size_t first = span.first_point_index;
    const std::size_t count = span.point_count;
    if (count < 3 || first >= point_count || count > point_count - first) {
      continue;
    }
    output.building_footprints[accepted_footprints] = {
        static_cast<std::uint8_t>(first),
        static_cast<std::uint8_t>(count),
        static_cast<std::uint8_t>(span.building_class),
    };
    ++accepted_footprints;
  }
  output.building_point_count = static_cast<std::uint8_t>(point_count);
  output.building_footprint_count =
      static_cast<std::uint8_t>(accepted_footprints);
}

}  // namespace

NavPresenter::NavPresenter() { update(NavSnapshot{}); }

void NavPresenter::update(const NavSnapshot& snapshot) {
  road_name_.clear();
  next_road_name_.clear();
  if (snapshot.has_next_maneuver) {
    // NavSnapshot currently exposes the road associated with the next
    // maneuver, but no separate current-road field. Keep two owned copies so
    // both C pointers have an explicit, stable lifetime. A future current-road
    // field can replace road_name_ without changing moto_ui_state_t.
    road_name_ = snapshot.next_maneuver.road_name;
    next_road_name_ = snapshot.next_maneuver.road_name.empty()
                          ? snapshot.next_maneuver.instruction
                          : snapshot.next_maneuver.road_name;
  }

  ui_state_ = {};
  ui_state_.page = map_page(snapshot.display_page);
  ui_state_.mode = map_mode(snapshot);
  ui_state_.maneuver =
      snapshot.has_next_maneuver
          ? map_maneuver(snapshot.next_maneuver.type)
          : (snapshot.state == NavState::Arrived ? MOTO_MANEUVER_ARRIVE
                                                 : MOTO_MANEUVER_STRAIGHT);
  ui_state_.traffic = map_traffic(snapshot.traffic_ahead);
  // Junction guidance is cleared on arrival so a stale lane/signal overlay
  // cannot survive the end of the route.
  const LaneGuidance& guidance = snapshot.guidance;
  const bool show_lanes =
      guidance.has_lanes && snapshot.state != NavState::Arrived;
  const std::size_t lane_count = std::min<std::size_t>(
      show_lanes ? guidance.lane_count : 0, MOTO_UI_LANE_CAPACITY);
  ui_state_.lane_count = static_cast<std::uint8_t>(lane_count);
  ui_state_.lane_recommended_mask =
      lane_count == 0
          ? 0
          : static_cast<std::uint8_t>(
                guidance.recommended_mask & ((1U << lane_count) - 1U));
  for (std::size_t index = 0; index < MOTO_UI_LANE_CAPACITY; ++index) {
    ui_state_.lane_turns[index] =
        index < lane_count
            ? static_cast<std::uint8_t>(guidance.lanes[index])
            : static_cast<std::uint8_t>(MOTO_UI_LANE_UNKNOWN);
  }
  const bool show_signal =
      guidance.has_signal && snapshot.state != NavState::Arrived;
  ui_state_.signal =
      show_signal ? static_cast<moto_signal_t>(guidance.signal)
                  : MOTO_UI_SIGNAL_UNKNOWN;
  ui_state_.signal_countdown_s =
      show_signal ? guidance.signal_countdown_s : 0;
  ui_state_.signal_distance_m = show_signal ? guidance.signal_distance_m : 0;
  ui_state_.nav_style = static_cast<moto_nav_style_t>(snapshot.map_style);
  ui_state_.night_mode = snapshot.night_mode;
  ui_state_.distance_to_maneuver_m = snapped_maneuver_distance(
      rounded_saturated<std::uint32_t>(
          snapshot.distance_to_next_maneuver_m));
  ui_state_.remaining_distance_m =
      rounded_saturated<std::uint32_t>(snapshot.remaining_distance_m);
  ui_state_.remaining_time_s = snapshot.remaining_duration_s;
  ui_state_.route_progress_percent = progress_percent(snapshot);
  ui_state_.gps_accuracy_m =
      snapshot.has_usable_fix
          ? rounded_saturated<std::uint8_t>(snapshot.horizontal_accuracy_m)
          : 0;
  ui_state_.online = snapshot.network == NetworkState::Online ? 1 : 0;
  ui_state_.has_destination = snapshot.has_destination ? 1 : 0;
  ui_state_.route_request_in_flight =
      snapshot.route_request_in_flight ? 1 : 0;
  ui_state_.route_identity = route_identity(snapshot.route_id);
  ui_state_.route_generation = snapshot.route_generation;
  ui_state_.map_scene_revision = snapshot.map_scene_revision;
  ui_state_.speed_kph = rounded_saturated<std::uint16_t>(
      static_cast<double>(snapshot.speed_mps) * 3.6);
  ui_state_.speed_limit_kph = snapshot.speed_limit_kph;
  ui_state_.heading_deg = normalized_heading(snapshot.heading_deg);
  // Route, roads and buildings share one rider-centred transform. Besides
  // guaranteeing exact layer alignment, this avoids repeating trigonometry
  // hundreds of times on every high-rate IMU frame.
  const MapTransform transform = map_transform(snapshot);
  if (snapshot.has_route_view && std::isfinite(transform.origin_latitude_deg) &&
      std::abs(transform.origin_latitude_deg) < 85.0 &&
      std::isfinite(transform.origin_longitude_deg) && std::abs(transform.origin_longitude_deg) <= 180.0) {
    ui_state_.map_projection = {
        static_cast<std::int32_t>(std::lround(transform.origin_latitude_deg * 1e6)),
        static_cast<std::int32_t>(std::lround(transform.origin_longitude_deg * 1e6)),
        static_cast<float>(kMapPixelsPerMeter),
        static_cast<float>(transform.longitude_pixels_per_degree /
                           (kPi / 180.0 * kEarthRadiusM * kMapPixelsPerMeter)),
        transform.sin_heading, transform.cos_heading};
  }
  ui_state_.moving_fix = snapshot.has_usable_fix && !snapshot.gnss_stale &&
                         ui_state_.speed_kph >= 6;
  project_route_view(snapshot, transform, ui_state_);
  project_road_context(snapshot, transform, ui_state_);
  project_building_context(snapshot, transform, ui_state_);
  ui_state_.road_name = road_name_.empty() ? nullptr : road_name_.c_str();
  ui_state_.next_road_name =
      next_road_name_.empty() ? nullptr : next_road_name_.c_str();
}

const moto_ui_state_t& NavPresenter::ui_state() const { return ui_state_; }

void NavPresenter::apply_to_lvgl() const {
  moto_nav_ui_set_state(&ui_state_);
}

}  // namespace moto::nav
