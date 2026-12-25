#pragma once

#include <stddef.h>
#include <stdint.h>
#include <stdbool.h>

#define MOTO_UI_ROUTE_POINT_CAPACITY 24
#define MOTO_UI_ROAD_POINT_CAPACITY 240
#define MOTO_UI_ROAD_POLYLINE_CAPACITY 40
#define MOTO_UI_BUILDING_POINT_CAPACITY 128
#define MOTO_UI_BUILDING_FOOTPRINT_CAPACITY 16
#define MOTO_UI_CANVAS_WIDTH 466
#define MOTO_UI_CANVAS_HEIGHT 466
#define MOTO_UI_LANE_CAPACITY 5

#ifdef __cplusplus
extern "C" {
#endif

typedef enum {
    MOTO_UI_ACQUIRING_FIX = 0,
    MOTO_UI_NAVIGATING,
    MOTO_UI_REROUTING,
    MOTO_UI_OFFLINE,
    MOTO_UI_ARRIVED,
} moto_ui_mode_t;

/**
 * Phone transport lifecycle is deliberately independent from internet
 * availability.  A phone can remain paired while its mobile network is
 * offline, so the empty navigation page must never infer BLE state from the
 * route provider's online flag.
 */
typedef enum {
    MOTO_UI_PHONE_OFFLINE = 0,
    MOTO_UI_PHONE_CONNECTING,
    MOTO_UI_PHONE_ONLINE,
} moto_ui_phone_connection_t;

typedef enum {
    MOTO_MANEUVER_STRAIGHT = 0,
    MOTO_MANEUVER_LEFT,
    MOTO_MANEUVER_RIGHT,
    MOTO_MANEUVER_SLIGHT_LEFT,
    MOTO_MANEUVER_SLIGHT_RIGHT,
    MOTO_MANEUVER_UTURN,
    MOTO_MANEUVER_ROUNDABOUT,
    MOTO_MANEUVER_ARRIVE,
} moto_maneuver_t;

typedef enum {
    MOTO_TRAFFIC_UNKNOWN = 0,
    MOTO_TRAFFIC_CLEAR,
    MOTO_TRAFFIC_SLOW,
    MOTO_TRAFFIC_CONGESTED,
    MOTO_TRAFFIC_SEVERE,
} moto_traffic_t;

/* Left-to-right lane arrows for the upcoming junction. Values are kept in
   sync with moto::nav::LaneTurn in shared/port_api/nav_types.hpp. */
typedef enum {
    MOTO_UI_LANE_UNKNOWN = 0,
    MOTO_UI_LANE_LEFT,
    MOTO_UI_LANE_SLIGHT_LEFT,
    MOTO_UI_LANE_STRAIGHT,
    MOTO_UI_LANE_SLIGHT_RIGHT,
    MOTO_UI_LANE_RIGHT,
    MOTO_UI_LANE_UTURN,
} moto_lane_turn_t;

typedef enum {
    MOTO_UI_SIGNAL_UNKNOWN = 0,
    MOTO_UI_SIGNAL_RED,
    MOTO_UI_SIGNAL_YELLOW,
    MOTO_UI_SIGNAL_GREEN,
} moto_signal_t;

/* Four visual themes, each with the four reference layouts from the 466 x
   466 design files. The wire value is theme * 4 + layout. */
typedef enum {
    MOTO_NAV_STYLE_NIGHT_MINIMAL = 0,
    MOTO_NAV_STYLE_NIGHT_SPLIT,
    MOTO_NAV_STYLE_NIGHT_HUD,
    MOTO_NAV_STYLE_NIGHT_GRID,
    MOTO_NAV_STYLE_DAWN_MINIMAL,
    MOTO_NAV_STYLE_DAWN_SPLIT,
    MOTO_NAV_STYLE_DAWN_HUD,
    MOTO_NAV_STYLE_DAWN_GRID,
    MOTO_NAV_STYLE_BLACK_MINIMAL,
    MOTO_NAV_STYLE_BLACK_SPLIT,
    MOTO_NAV_STYLE_BLACK_HUD,
    MOTO_NAV_STYLE_BLACK_GRID,
    MOTO_NAV_STYLE_NEON_MINIMAL,
    MOTO_NAV_STYLE_NEON_SPLIT,
    MOTO_NAV_STYLE_NEON_HUD,
    MOTO_NAV_STYLE_NEON_GRID,
    /* 3D 夜：真实 OSM 路网与建筑轮廓按 42° 针孔相机投影，0015 Dark Navy
       色板，HUD 沿用墨黑布局。16/18/19（经典白、3D 白、暗夜象牙）已整体删除，
       取值仍留给历史协议包，落到固件后一律归到墨黑。 */
    MOTO_NAV_STYLE_TILE_3D = 17,
    MOTO_NAV_STYLE_COUNT,
} moto_nav_style_t;

typedef enum {
    MOTO_UI_PAGE_NAVIGATION = 0,
    MOTO_UI_PAGE_SPEED,
    MOTO_UI_PAGE_COMPASS,
    MOTO_UI_PAGE_MUSIC,
    MOTO_UI_PAGE_CAMERA,
    MOTO_UI_PAGE_NOTIFICATION,
    /* 照片/视频轮播页（page id 6），仅在收到素材后进入页序。 */
    MOTO_UI_PAGE_CAROUSEL,
    /* 表情页（page id 7）：NOMI 风格 9 种表情轮播，参与用户自定义页序。 */
    MOTO_UI_PAGE_FACE,
    /* 设置页固定追加在页序末尾，不占用用户自定义页序槽位。 */
    MOTO_UI_PAGE_SETTINGS,
    MOTO_UI_PAGE_COUNT,
} moto_ui_page_t;

typedef enum {
    MOTO_MUSIC_PREVIOUS = 0,
    MOTO_MUSIC_TOGGLE_PLAYBACK,
    MOTO_MUSIC_NEXT,
    MOTO_MUSIC_LIKE,
} moto_music_command_t;

typedef struct {
    /* Native pixel coordinates in the single 466 x 466 shared canvas. */
    int16_t x;
    int16_t y;
} moto_ui_point_t;

/**
 * A span inside moto_ui_state_t::road_points. Background roads are kept as
 * separate polylines so unrelated streets are never joined by a fake line.
 */
typedef struct {
    uint8_t first_point_index;
    uint8_t point_count;
    uint8_t road_class;
    /* Empty when the map source has no name for this segment. */
    char name[32];
} moto_ui_polyline_span_t;

typedef struct {
    uint8_t first_point_index;
    uint8_t point_count;
    uint8_t building_class;
} moto_ui_building_span_t;

typedef struct {
    const char *source_name;
    const char *track_title;
    const char *artist_name;
    const char *previous_lyric;
    const char *current_lyric;
    const char *next_lyric;
    uint8_t connected;
    uint8_t playing;
    uint8_t like_available;
    uint8_t liked;
    uint16_t position_s; /* 0 when unknown */
    uint16_t duration_s; /* 0 when unknown */
} moto_music_state_t;

typedef void (*moto_music_command_callback_t)(moto_music_command_t command,
                                               void *context);

typedef enum {
    MOTO_CAMERA_DISCONNECTED = 0,
    MOTO_CAMERA_CONNECTING,
    MOTO_CAMERA_UNAVAILABLE,
    MOTO_CAMERA_IDLE,
    MOTO_CAMERA_RECORDING,
    MOTO_CAMERA_STARTING,
    MOTO_CAMERA_STOPPING,
    MOTO_CAMERA_START_FAILED,
    MOTO_CAMERA_STOP_FAILED,
    MOTO_CAMERA_STATUS_UNKNOWN,
    MOTO_CAMERA_IDLE_FROM_COMMAND,
    MOTO_CAMERA_RECORDING_FROM_COMMAND,
  MOTO_CAMERA_PRE_RECORDING,
} moto_camera_phase_t;

typedef struct {
    const char *name;
    moto_camera_phase_t phase;
    int battery_percent; /* -1 when unknown */
    uint32_t elapsed_seconds; /* UINT32_MAX when unknown */
    uint32_t token;
} moto_camera_state_t;

typedef bool (*moto_camera_command_callback_t)(bool record, uint32_t token,
                                                void *context);
typedef void (*moto_page_change_callback_t)(moto_ui_page_t page,
                                             void *context);
typedef void (*moto_demo_change_callback_t)(uint8_t enabled,
                                             void *context);

typedef enum {
    MOTO_UI_SETTING_AMAP_MIRROR = 0,
    MOTO_UI_SETTING_THEME = 1,
    MOTO_UI_SETTING_PAGE_SWIPE = 2,
    /* 圆屏设置页新增项，编号保持稳定供手机端解析。 */
    MOTO_UI_SETTING_BRIGHTNESS = 3,
    MOTO_UI_SETTING_NOTICE_HOLD = 4,
    MOTO_UI_SETTING_BOOT_LOGO = 5,
    MOTO_UI_SETTING_REBOOT = 6,
    MOTO_UI_SETTING_TRAVEL_MODE = 7,
    /* 首页「设置」入口开关，与手机端 DisplaySettings.settings_page_enabled 同义。 */
    MOTO_UI_SETTING_SETTINGS_PAGE = 8,
    /* 画面通道（蓝牙 / Wi-Fi）。由圆屏本地直接切槽重启，不上报手机。 */
    MOTO_UI_SETTING_CHANNEL = 9,
} moto_ui_setting_t;

typedef void (*moto_setting_change_callback_t)(moto_ui_setting_t setting,
                                                int32_t value, void *context);

/// 画面通道状态查询：返回 true 表示当前跑在 Wi-Fi 分区。
typedef bool (*moto_nav_ui_channel_state_fn)(void);
/// 画面通道切换：平台层实现为“切到另一个 OTA 槽并重启”。
typedef void (*moto_nav_ui_channel_switch_fn)(void);

/// shared 的 UI 库不直接依赖 esp32 的 transport_mode，由各固件在启动时注入。
void moto_nav_ui_set_channel_handlers(moto_nav_ui_channel_state_fn state,
                                      moto_nav_ui_channel_switch_fn sw);

typedef struct {
    int32_t latitude_e6;
    int32_t longitude_e6;
    float pixels_per_meter;
    float cos_latitude;
    float sin_heading;
    float cos_heading;
} moto_ui_map_projection_t;

typedef bool (*moto_map_focus_callback_t)(bool browsing, int32_t latitude_e6,
                                         int32_t longitude_e6, void *context);
void moto_nav_ui_set_map_focus_callback(moto_map_focus_callback_t callback, void *context);

typedef struct {
    moto_ui_map_projection_t map_projection;
    bool moving_fix;
    moto_ui_page_t page;
    moto_ui_mode_t mode;
    moto_maneuver_t maneuver;
    moto_traffic_t traffic;
    /* Upcoming-junction guidance. lane_count == 0 and signal == UNKNOWN hide
       the whole guidance strip, so older phone builds keep the old look. */
    uint8_t lane_count;
    uint8_t lane_recommended_mask;
    uint8_t lane_turns[MOTO_UI_LANE_CAPACITY];
    moto_signal_t signal;
    uint8_t signal_countdown_s;
    uint16_t signal_distance_m;
    moto_nav_style_t nav_style;
    bool night_mode;
    uint32_t distance_to_maneuver_m;
    uint32_t remaining_distance_m;
    uint32_t remaining_time_s;
    uint8_t route_progress_percent;
    uint8_t gps_accuracy_m;
    uint8_t online;
    uint8_t has_destination;
    uint8_t route_request_in_flight;
    /* Geometry identity, used only to distinguish a reroute/map replacement
       from ordinary high-rate heading and position motion. */
    uint32_t route_identity;
    uint32_t route_generation;
    uint32_t map_scene_revision;
    uint16_t speed_kph;
    uint16_t speed_limit_kph;
    uint16_t heading_deg;
    /* 车载 IMU 加速度模长（G，1G = 9.80665 m/s²）。速度本身来自手机 GPS，
       QMI8658 没有对地速度输出；速度页「距绿」读这个值。 */
    float motion_g;
    uint8_t route_point_count;
    moto_ui_point_t route_points[MOTO_UI_ROUTE_POINT_CAPACITY];
    uint8_t road_point_count;
    moto_ui_point_t road_points[MOTO_UI_ROAD_POINT_CAPACITY];
    uint8_t road_polyline_count;
    moto_ui_polyline_span_t
        road_polylines[MOTO_UI_ROAD_POLYLINE_CAPACITY];
    uint8_t building_point_count;
    moto_ui_point_t building_points[MOTO_UI_BUILDING_POINT_CAPACITY];
    uint8_t building_footprint_count;
    moto_ui_building_span_t
        building_footprints[MOTO_UI_BUILDING_FOOTPRINT_CAPACITY];
    const char *road_name;
    const char *next_road_name;
} moto_ui_state_t;

/* 区间测速卡数据（BLE ZoneState 0x1A）。flags bit0 = 数据可用。 */
typedef struct {
    uint8_t flags;
    uint8_t avg_kph;
    uint8_t limit_kph;
    uint8_t progress;  /* 0..100 */
} moto_ui_zone_state_t;
void moto_nav_ui_set_zone_state(const moto_ui_zone_state_t *state);

void moto_nav_ui_create(void);
void moto_nav_ui_set_battery(int percent, bool charging);
void moto_nav_ui_show_charge_screen(void);
void moto_nav_ui_update_charge_screen(int percent, bool charging, bool usb_present);
typedef enum {
    MOTO_BOOT_LOGO_BRAND = 0,
    MOTO_BOOT_LOGO_CITROEN_TEXT = 1,  /* black background, "CITROEN" wordmark */
    MOTO_BOOT_LOGO_CITROEN_MARK = 2,  /* black background, chevron mark image */
    MOTO_BOOT_LOGO_CUSTOM = 3,        /* uploaded RGB565 image */
    MOTO_BOOT_LOGO_C5X_CAR = 4,       /* black background, C5X car image */
    MOTO_BOOT_LOGO_CAR_OUTLINE = 5,   /* 镂空车模线稿 */
} moto_boot_logo_t;

/** Select the power-on mark; call before moto_nav_ui_show_boot_screen(). */
void moto_nav_ui_set_boot_logo(int logo_style);
/**
 * Supply the uploaded boot image used by MOTO_BOOT_LOGO_CUSTOM.
 * @param rgb565 little-endian RGB565 pixels, width * height * 2 bytes. The
 *               buffer must stay alive while the boot screen is shown.
 * Pass NULL to clear.
 */
void moto_nav_ui_set_boot_image(const void *rgb565, int width, int height);
/** Draw the monochrome power-on wordmark before the full UI is created. */
void moto_nav_ui_show_boot_screen(void);
/** Draw the final monochrome frame before the PMIC removes power. */
void moto_nav_ui_show_power_off_screen(void);
void moto_nav_ui_set_state(const moto_ui_state_t *state);
/** Apply only high-rate route/heading motion to the currently visible page. */
void moto_nav_ui_set_motion_state(const moto_ui_state_t *state);
/** Speed page look: show speed at >= show_kph, recolor digits at >= color_kph
    with color_rgb565 (0 keeps the theme ink). */
void moto_nav_ui_set_speed_style(uint8_t show_kph, uint8_t color_kph,
                                 uint16_t color_rgb565);
/**
 * Show a phone notification card above every page.
 * kind: 0 message, 1 call ringing, 2 call answered, 3 call ended, 4 clear.
 * icon_token pairs the card with an icon pushed via
 * moto_nav_ui_set_notice_icon(); 0 means "no icon".
 * Must be called with the display lock held (same task as other UI setters).
 */
void moto_nav_ui_show_notification(int kind, const char *app,
                                   const char *title, const char *body,
                                   uint32_t event_unix_s, uint32_t icon_token);
/**
 * Override how long a message banner stays on screen, in milliseconds.
 * Clamped to 1000..30000; 0 restores the 5000 ms default. Applies to the next
 * banner, so it never cuts off a card the rider is still reading.
 */
void moto_nav_ui_set_notice_hold_ms(uint32_t hold_ms);
/**
 * Store a 48x48 notification banner icon (kNoticeIconBytes of RGB565A8:
 * little-endian RGB565 plane then alpha plane). pixels are copied; pass
 * pixels == NULL to forget the current icon.
 */
void moto_nav_ui_set_notice_icon(uint32_t token, const uint8_t *pixels);
/**
 * Photo/video carousel page (page id 6). frames must hold frame_count
 * consecutive 200x200 RGB565 frames (photos carry exactly one) and was
 * allocated with heap_caps_malloc(..., MALLOC_CAP_SPIRAM); ownership moves
 * to the UI. kind: 0 photo, 1 video. transition: 0 none, 1 fade, 2 slide,
 * 3 zoom. frame_ms is the video frame interval (0 for photos, which hold
 * for about 4 s). Must be called on the UI task.
 */
void moto_nav_ui_set_carousel_asset(uint8_t slot, uint8_t kind,
                                    uint8_t transition, uint8_t frame_count,
                                    uint16_t frame_ms, void *frames);
/** Drop one carousel slot and free its frames. */
void moto_nav_ui_clear_carousel_slot(uint8_t slot);
/**
 * Per-theme background override pushed from the phone.
 * theme: 0 墨黑/3D 夜共用; 1/2 槽保留给已删除的历史主题.
 * colour is RGB565 (little endian). For mode 2, rgb565 points at
 * 466x466 little-endian RGB565 pixels and is copied into PSRAM (the caller
 * keeps ownership of its buffer). Applies to navigation, demo, waiting and
 * speed pages immediately. Must be called on the UI task.
 */
void moto_nav_ui_set_theme_background(uint8_t theme, uint8_t mode,
                                      uint16_t color, const uint8_t *rgb565);

/**
 * 手机端「主题设置」里的调色盘参数。颜色一律 0xRRGGBB，0 表示跟随主题
 * 默认值（因此「一键恢复默认」就是把整份结构清零）。theme 为 0 墨黑 /
 * 1/2（已删除的浅色主题）。Must be called on the UI task.
 */
typedef struct {
    uint8_t reset;                 /* 1 = 先清空该主题的所有颜色覆盖 */
    uint8_t speed_border_enabled;  /* 当前车速是否画边框 */
    uint8_t position_border_px;    /* 当前位置标记边框粗细 0..8 */
    uint8_t speed_border_px;       /* 当前车速边框粗细 0..8 */
    uint32_t progress_arc;         /* 进度弧 */
    uint32_t road_name;            /* 路名 */
    uint32_t route;                /* 路径 */
    uint32_t road_net;             /* 路网 */
    uint32_t maneuver;             /* 转向箭头 */
    uint32_t remain_distance;      /* 剩余米数 */
    uint32_t position_marker;      /* 当前位置标记箭头 */
    uint32_t position_border;      /* 当前位置标记边框 */
    uint32_t speed;                /* 当前车速 */
    uint32_t speed_border;         /* 当前车速边框 */
} moto_theme_style_t;

void moto_nav_ui_set_theme_style(uint8_t theme,
                                 const moto_theme_style_t *style);

/**
 * 车道级实时画面：把一张 JPEG 解码后直接铺满 466x466 面板，绕过合成器。
 * width/height 为 JPEG 实际尺寸（1..512），固件按最近邻缩放到圆屏。
 * 连续 3 秒没有新帧会自动退回正常导航页。必须在 UI 任务持锁调用。
 */
bool moto_nav_ui_set_mirror_jpeg(const uint8_t *data, size_t size,
                                 uint16_t width, uint16_t height);
/** MTR1 区域帧：逐块解码 JPEG，并仅刷新对应的 466x466 面板矩形。 */
bool moto_nav_ui_set_mirror_regions(const uint8_t *data, size_t size,
                                    uint16_t width, uint16_t height);
void moto_nav_ui_stop_mirror(void);
/** 线程安全：从任意任务请求停止镜像，由 LVGL 定时器线程实际恢复。 */
void moto_nav_ui_request_stop_mirror(void);
/** Drive the full-screen connection/ready lifecycle on the navigation page. */
void moto_nav_ui_set_phone_connection(
    moto_ui_phone_connection_t connection);
void moto_nav_ui_set_reduce_motion(uint8_t reduce_motion);
void moto_nav_ui_set_page(moto_ui_page_t page);
moto_ui_page_t moto_nav_ui_get_page(void);
void moto_nav_ui_set_page_change_callback(
    moto_page_change_callback_t callback,
    void *context);
void moto_nav_ui_set_music_state(const moto_music_state_t *state);
void moto_nav_ui_set_music_page_enabled(uint8_t enabled);
/**
 * 表情页参与轮播的表情掩码：bit0..8 依次对应
 * 墨镜 / 牛仔帽 / 吉他 / 吃面 / 烟斗 / 糖葫芦 / 蛋糕 / 猫须 / 爱心，
 * 1 = 参与轮播；0 按全部 9 种处理。顺序固定为上述设计顺序。
 */
void moto_nav_ui_set_face_mask(uint16_t mask);
void moto_nav_ui_set_camera_state(const moto_camera_state_t *state);
void moto_nav_ui_set_camera_command_callback(moto_camera_command_callback_t callback,
                                             void *context);
// Four three-bit page slots. Navigation is implicit and always first.
void moto_nav_ui_set_display_order(uint16_t order);
// 播放器页设计稿已去掉封面层（ui设计/播放器-墨黑：屏幕只有边缘弧与歌词），
// 推来的封面帧直接丢弃；接口保留是为了不动 bridge 的每帧渲染调用。
#define MOTO_ARTWORK_SIDE 40
void moto_nav_ui_set_artwork(const uint8_t *rgb565_le);
/** Legacy peer order with three 2-bit slots. */
void moto_nav_ui_set_page_order(uint8_t packed_order);
/** 同步手机端设置；页面创建前调用也会保留状态。 */
void moto_nav_ui_set_device_settings(uint8_t amap_mirror_enabled,
                                     uint8_t theme, uint8_t page_swipe_mode);
/**
 * 同步手机端设置（含圆屏设置页扩展项）。
 * brightness_percent: 5..100；notice_hold_ms: 1000..30000；
 * travel_mode: 0 驾车 / 1 步行 / 2 骑行；settings_page_enabled: 0/1。
 */
void moto_nav_ui_set_device_settings_ex(uint8_t amap_mirror_enabled,
                                        uint8_t theme,
                                        uint8_t page_swipe_mode,
                                        uint8_t brightness_percent,
                                        uint16_t notice_hold_ms,
                                        uint8_t travel_mode,
                                        uint8_t settings_page_enabled);
/** 控制圆屏设置页是否进入页序；关闭时若停留该页会退回导航页。 */
void moto_nav_ui_set_settings_page_enabled(uint8_t enabled);
void moto_nav_ui_set_setting_change_callback(
    moto_setting_change_callback_t callback, void *context);
void moto_nav_ui_set_music_command_callback(
    moto_music_command_callback_t callback,
    void *context);
/** Mark the production navigation renderer as being fed by demo snapshots. */
void moto_nav_ui_set_demo_active(uint8_t enabled);
/** Long-pressing the navigation page toggles this test-build demo source. */
void moto_nav_ui_set_demo_change_callback(
    moto_demo_change_callback_t callback,
    void *context);

#ifdef __cplusplus
}
#endif
