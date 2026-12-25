#include "moto_nav_ui.h"
#include "map_camera.hpp"
#include "moto_color_fix.h"
#include "moto_hud_tone.h"
#include "nova_face.h"
// 镂空车模开机动画使用用户提供的 C5X 车模线稿
//（car_outline_logo.c，RGB565 位图，随开机画面一起淡入淡出）。

#include <algorithm>
#include <cmath>
#include <atomic>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <ctime>
#include <cstring>
#include <limits>
#include <type_traits>

#include "lvgl.h"
#include "src/misc/cache/instance/lv_image_cache.h"
// The compositor clears exactly the areas LVGL invalidated on the overlay
// display before letting LVGL redraw them.
#include "src/display/lv_display_private.h"

LV_FONT_DECLARE(moto_font_nav_16);
LV_FONT_DECLARE(moto_font_cjk_16);
LV_FONT_DECLARE(moto_font_cjk_20);
LV_FONT_DECLARE(moto_font_cjk_24);

// 路名/距离/单位/车速等专用烘焙字库（深色主题共用）。
LV_FONT_DECLARE(moto_font_road_24);
LV_FONT_DECLARE(moto_font_distance_102);
LV_FONT_DECLARE(moto_font_unit_30);
LV_FONT_DECLARE(moto_font_speed_196);
LV_FONT_DECLARE(moto_font_lamp_15);
LV_FONT_DECLARE(moto_font_lamp_20);
LV_FONT_DECLARE(moto_font_kmh_17);
LV_FONT_DECLARE(moto_font_limit_26);
extern "C" {
#include "classic_screen.h"
}

namespace {

// Navigation compositor, defined next to the map rasteriser.
void compositor_start(moto_ui_page_t page);
void compositor_stop();
bool compositor_init();
bool compositor_running();
// 导航投屏是否正在占用屏幕（定义在镜像状态之后）。
bool mirror_is_active();
#ifdef ESP_PLATFORM
void mirror_restore_locked();
#endif


constexpr lv_color_t kBlack = LV_COLOR_MAKE(0x05, 0x06, 0x07);
constexpr lv_color_t kWhite = LV_COLOR_MAKE(0xF3, 0xF4, 0xEF);
constexpr lv_color_t kIce = LV_COLOR_MAKE(0xB8, 0xED, 0xF5);
constexpr lv_color_t kGraphite = LV_COLOR_MAKE(0x30, 0x35, 0x39);
// Real surrounding roads need to remain legible on the AMOLED's true-black
// background.  LV_OPA_70 is 70/255 (not 70 percent), which made the previous
// road layer effectively disappear on the physical display.
constexpr lv_color_t kRoadGray = LV_COLOR_MAKE(0x42, 0x47, 0x4B);
constexpr lv_color_t kRoadMajor = LV_COLOR_MAKE(0x62, 0x69, 0x6D);
constexpr lv_color_t kRoadMinor = LV_COLOR_MAKE(0x2B, 0x30, 0x33);
constexpr lv_color_t kBuildingGray = LV_COLOR_MAKE(0x38, 0x3D, 0x40);
constexpr lv_color_t kBuildingFill = LV_COLOR_MAKE(0x1D, 0x22, 0x25);
constexpr lv_color_t kBuildingLandmarkFill = LV_COLOR_MAKE(0x2B, 0x33, 0x36);
constexpr lv_color_t kBuildingLandmark = LV_COLOR_MAKE(0x38, 0x40, 0x44);
constexpr lv_color_t kQuiet = LV_COLOR_MAKE(0x78, 0x7E, 0x7F);
constexpr lv_color_t kSoft = LV_COLOR_MAKE(0xAE, 0xB2, 0xB0);
constexpr lv_color_t kAmber = LV_COLOR_MAKE(0xE6, 0xC8, 0x4F);
constexpr lv_color_t kRed = LV_COLOR_MAKE(0xFF, 0x4B, 0x43);
constexpr lv_color_t kGreen = LV_COLOR_MAKE(0x69, 0xD4, 0x94);

// Theme-dependent ink used by custom draw callbacks (maneuver glyph, lane
// arrows). Updated by apply_navigation_theme() before the page is redrawn.
lv_color_t nav_ink = kWhite;
lv_color_t nav_ink_dim = kQuiet;
// Recommended-lane highlight. Reuses the route accent so each style keeps a
// single visual language (amber, cyan, magenta, neon green...).
lv_color_t nav_ink_accent = kWhite;
// Map-layer inks refreshed with the phone palette. Geometry updates run on
// every scene change, so they must not fall back to the fixed grays.
lv_color_t nav_map_road = kRoadGray;
lv_color_t nav_map_road_major = kRoadMajor;
lv_color_t nav_map_land = kBuildingGray;
// 3D 透视主题专用的三段色（天空 / 地面 / 建筑顶面与侧墙），只在该主题下被
// apply_navigation_theme() 赋成 0015 的深蓝色阶；其余主题保持默认，不参与绘制。
lv_color_t nav_map_sky = LV_COLOR_MAKE(0x0B, 0x11, 0x18);
lv_color_t nav_map_ground = LV_COLOR_MAKE(0x1A, 0x22, 0x2B);
lv_color_t nav_map_building_roof = LV_COLOR_MAKE(0x24, 0x2E, 0x39);
lv_color_t nav_map_building_wall = LV_COLOR_MAKE(0x14, 0x1C, 0x24);
// Theme geometry knobs (466px design units). 墨黑: 9/4px roads, 12px 纯白路线
// 无描边; 3D 夜: 11/5.5px roads, 9px 路线压在 15px 描边上。
float nav_road_major_px = 9.0F;
float nav_road_minor_px = 4.0F;
int nav_route_alpha = 204;
float nav_route_shadow_offset_y = 0.0F;
bool nav_buildings_visible = true;

// ---------------------------------------------------------------------------
// 3D 透视主视图（MOTO_NAV_STYLE_TILE_3D）
//
// 现有主图是正射投影：presenter 已经把真实 OSM 路网/建筑轮廓换算到以车头为
// 原点的屏幕坐标，map_point() 只做旋转 + 平移。这里不改数据链路，只在最后一步
// 把这批地面坐标当成世界坐标，用一台针孔相机重新投一次：
//   · 俯角 45°，相机离地 150 设计 px，位于车后 40 px；
//   · 焦距取「车头处横向缩放正好等于 1」，所以摩托车附近的比例与 2D 主图一致，
//     差别只体现在向远处的透视收缩和建筑侧墙。
// 相机只看得见前方：落在相机后方的深度被夹到极小值，点会被推到屏幕下方，由
// canvas_capsule / canvas_triangle 的 y 边界自然裁掉。
constexpr float k3dCosPitch = 0.7071068F;  // cos 45°
constexpr float k3dSinPitch = 0.7071068F;  // sin 45°
// 俯角保持 45°。12-17 用户反馈「3D 视角和路径/建筑的关系不好」，离线复现
// project_ground() 做了参数扫描（sim_3d_nav.py）：相机从 240 抬到 280、车后从
// 40 抬到 44 后，车头前方 0-300px 这段（≈526m，正是接近转弯点的可用区）从
// 175.6 屏幕 px 涨到 190.4px，前方 300px 处的横向缩放 0.483→0.519，中远景
// 细节多约 8%，而车头处楼高几乎不变（25.6→26.3px），不会把路挡得更死。
// 代价是地平线从 -31 抬到 -88：画面顶部依旧全是地面/建筑，不出现天空
// （用户此前明确要求「3D 导航顶部必须铺满，不能留天空」），整屏无地平线也
// 继续为后续整帧位图旋转提供条件。
constexpr float k3dCameraHeight = 280.0F;  // 设计 px
constexpr float k3dCameraBack = 44.0F;     // 车后（设计 px）
constexpr float k3dFocal =
    k3dCameraBack * k3dCosPitch + k3dCameraHeight * k3dSinPitch;  // ≈229.10
// 车头点相对投影中心的纵向偏移 f*(h·cosθ − back·sinθ)/f。
constexpr float k3dRiderSy =
    k3dCameraHeight * k3dCosPitch - k3dCameraBack * k3dSinPitch;  // ≈166.90
// 地平线落在车头上方 f·tanθ + k3dRiderSy ≈ 396 处，308 - 396 = -88；
// 车头固定 (233, 308)。
constexpr int k3dHorizonY =
    308 - static_cast<int>(k3dFocal * k3dSinPitch / k3dCosPitch +
                           k3dRiderSy + 0.5F);
// 伪建筑高度（世界 px，按 building_class 分两档），屋顶抬升量在渲染时按深度缩放。
constexpr float k3dBuildingRiseLow = 28.0F;
constexpr float k3dBuildingRiseHigh = 44.0F;
// 3D 夜主题用的相机；色板与后期效果只有夜间一套。
bool nav_tile_3d = false;
// 屏幕 y 处的横向像素缩放（1 = 与 2D 主图同比例）、地平线屏幕 y，定义见 map_point 之前。
float perspective_scale_at(float sy);
int horizon_screen_y();

// 手机端为每个圆屏主题单独设置的背景：默认 / 纯色 / 照片。
// 照片缓冲为面板字节序的 466x466 RGB565（PSRAM，归 UI 所有）。
struct ThemeBackgroundOverride {
    std::uint8_t mode = 0;
    std::uint16_t color = 0;
    std::uint16_t *pixels = nullptr;
};
ThemeBackgroundOverride theme_backgrounds[3];
std::uint32_t theme_bg_revision = 0;

// 只剩深色主题，手机调色盘与壁纸固定用 0 号槽（1/2 号槽仍留给协议里的历史取值）。
int nav_theme_index() {
    return 0;
}

// 手机端「主题设置」调色盘：每个主题一份覆盖值，0 表示跟随主题默认。
moto_theme_style_t theme_styles[3]{};
std::uint32_t theme_style_revision = 0;
const moto_theme_style_t &active_theme_style() {
    return theme_styles[nav_theme_index()];
}
[[maybe_unused]] lv_color_t theme_color(std::uint32_t override_hex,
                                        lv_color_t fallback) {
    return override_hex != 0U ? lv_color_hex(override_hex) : fallback;
}
ThemeBackgroundOverride &active_theme_background() {
    return theme_backgrounds[nav_theme_index()];
}
// 主显示（等待页 / 音乐页等 LVGL 页面）随导航主题取色。
// 只剩深色主题，非导航页的前景字色固定为暗底亮字。
lv_color_t page_ink() {
    return LV_COLOR_MAKE(0xF5, 0xF7, 0xFA);
}
lv_color_t page_ink_dim() {
    return LV_COLOR_MAKE(0x8A, 0x91, 0x99);
}
// Route inks and the map visibility flag are read by the single map surface
// draw callback. Keeping them in module scope lets the map be one LVGL object
// instead of dozens of per-polyline objects.
lv_color_t nav_route_ink = kWhite;
lv_color_t nav_route_shadow_ink = kGraphite;
bool nav_map_visible = true;

void music_page_apply_theme();
void settings_page_refresh();
void apply_face_theme();
void update_music_view();

#ifdef ESP_PLATFORM
#include "esp_heap_caps.h"
#include "esp_jpeg_dec.h"
#include "esp_log.h"
#include "esp_timer.h"
std::uint64_t prof_us[8];
[[maybe_unused]] std::uint32_t prof_frames;
std::uint32_t prof_map_renders;
[[maybe_unused]] std::int64_t prof_last_log;
inline std::int64_t prof_now() { return esp_timer_get_time(); }
#define PROF_T0() std::int64_t _prof_t0 = prof_now()
#define PROF_ADD(slot) prof_us[slot] += static_cast<std::uint64_t>(prof_now() - _prof_t0)
#define PROF_SLOT(slot) prof_now() - _prof_t0; (void)0
#else
#define PROF_T0() ((void)0)
#define PROF_ADD(slot) ((void)0)
#endif
// The bundled moto_font_nav_16 only carries ~100 curated CJK glyphs; any other
// codepoint (street names from the phone, 时/限/剩/余 ...) renders as a box.
// LVGL's built-in Source Han Sans SC CJK font is only a ~1400 glyph subset and
// still misses common characters (连/暂/词/播/乐 ...), so fall back to the
// generated GB2312 font instead.
static lv_font_t nav_cjk_font;
static bool nav_cjk_font_ready = false;
static const lv_font_t *ensure_nav_cjk_font() {
    if(!nav_cjk_font_ready) {
        nav_cjk_font = moto_font_nav_16;
        nav_cjk_font.fallback = &moto_font_cjk_16;
        nav_cjk_font_ready = true;
    }
    return &nav_cjk_font;
}

// Montserrat has no CJK glyphs; fall back to the CJK composite font above so
// the remaining-time readout can show 时/分 while digits keep the large size.
static lv_font_t nav_time_font;
static bool nav_time_font_ready = false;
void ensure_nav_time_font() {
    if(nav_time_font_ready) return;
    nav_time_font = lv_font_montserrat_28;
    nav_time_font.fallback = ensure_nav_cjk_font();
    nav_time_font_ready = true;
}

// 路名标注字体：24px 路名字体只收录了常用街道用字，挂上 GB2312 中文字体做
// 兜底，避免生僻字显示成方框。
static lv_font_t nav_road_label_font;
static bool nav_road_label_font_ready = false;
static const lv_font_t *ensure_nav_road_label_font() {
    if(!nav_road_label_font_ready) {
        nav_road_label_font = moto_font_road_24;
        nav_road_label_font.fallback = &moto_font_cjk_16;
        nav_road_label_font_ready = true;
    }
    return &nav_road_label_font;
}

// Touch-selected map style. -1 means "follow the phone snapshot"; a value in
// [0, 3] is a local override cycled by double-tapping the top of the map.
int nav_style_override = -1;
int nav_style_effective = 0;
// 经典 HUD root; non-null while the legacy HUD must stay hidden.
static lv_obj_t *classic_root = nullptr;
// 经典进度的百分比，由合成器画布直接画弧（不走 lv_arc）。手机只按 1% 上报
// 进度，1% 对应 2.4° 弧长，直接跳变会很“跳”，这里用浮点值在 10Hz 更新里
// 向目标值插值，渲染时按小数百分比画弧。
static float classic_arc_progress = 0.0F;
// BLE ZoneState 驱动的区间测速卡（moto_nav_ui_set_zone_state 写入）。
static moto_ui_zone_state_t classic_zone{};
// 退出导航的过渡：路线消失时 Ready 悬层立即淡入，经典 HUD 由 lv_anim 延时
// 淡出（见 update_navigation 注释）。
static bool classic_guidance_had = false;
int boot_logo_style = MOTO_BOOT_LOGO_BRAND;
lv_image_dsc_t boot_image_descriptor{};
bool boot_image_descriptor_ready = false;
/* 开机画面的临时刷新节拍。开机窗口压到 16ms，让 LVGL 按合成器能跑多快就跑多快；
   交回主 UI 时必须恢复，导航动作动画、光迹与 kRouteMotionFrameMs 都按 25ms
   一拍算，留在快节拍会跑得偏快。 */
constexpr std::uint32_t kBootAnimFrameMs = 16;
constexpr std::uint32_t kBootAnimHoldMs = 5'060;
lv_timer_t *boot_refr_timer = nullptr;
lv_timer_t *boot_tempo_timer = nullptr;

void restore_boot_tempo(lv_timer_t *timer) {
    /* 兜底定时器还没跑（timer 不是它）就先删掉，避免它之后把新一次的快节拍
       提前打回去；正在回调自己时不能删，LVGL 会在回调返回后回收它。 */
    if(boot_tempo_timer != nullptr && boot_tempo_timer != timer) {
        lv_timer_delete(boot_tempo_timer);
    }
    boot_tempo_timer = nullptr;
    if(boot_refr_timer != nullptr) {
        lv_timer_set_period(boot_refr_timer, LV_DEF_REFR_PERIOD);
        boot_refr_timer = nullptr;
    }
    /* 镂空车模为静态位图，开机画面让位给主 UI 后无需额外释放。 */
}

void boost_boot_tempo(void) {
    lv_display_t *disp = lv_display_get_default();
    lv_timer_t *refr = disp != nullptr ? lv_display_get_refr_timer(disp) : nullptr;
    if(refr == nullptr || boot_refr_timer == refr) return;
    restore_boot_tempo(nullptr);
    boot_refr_timer = refr;
    lv_timer_set_period(refr, kBootAnimFrameMs);
    boot_tempo_timer = lv_timer_create(restore_boot_tempo, kBootAnimHoldMs,
                                       nullptr);
    lv_timer_set_repeat_count(boot_tempo_timer, 1);
}
// When the phone reconnects right after power-on, the full-screen connection
// success animation fires right behind the boot logo and reads as the logo
// lighting up twice. Suppress it inside this window after UI creation; later
// reconnects during use still play it.
std::int64_t ui_created_us = -1;
constexpr std::int64_t kBootSuccessSuppressUs = 8'000'000;

struct NavigationPalette {
    lv_color_t background;
    lv_color_t map_background;
    lv_color_t land;
    lv_color_t road;
    lv_color_t route;
    lv_color_t route_shadow;
    lv_color_t ink;
    lv_color_t ink_dim;
    lv_color_t panel;
};

// Panel colour compensation: the AMOLED panel renders noticeably more
// saturated than the design mockups, so every navigation palette colour is
// pulled slightly towards its own luma before use. 1.0 = no compensation.
// Note: no brightness scaling — darkening the palette crushed the dark
// themes' backgrounds and road network into invisibility.
constexpr float kPanelSaturationComp = 0.85F;

lv_color_t compensate_panel_color(lv_color_t c) {
    const float luma =
        0.299F * c.red + 0.587F * c.green + 0.114F * c.blue;
    const auto channel = [luma](std::uint8_t value) {
        const float out = luma + (static_cast<float>(value) - luma) *
                                      kPanelSaturationComp;
        return static_cast<std::uint8_t>(std::clamp(out + 0.5F, 0.0F, 255.0F));
    };
    return lv_color_make(channel(c.red), channel(c.green), channel(c.blue));
}

NavigationPalette navigation_palette(moto_nav_style_t style, bool night) {
    (void)night;
    NavigationPalette p{};
    if(style == MOTO_NAV_STYLE_TILE_3D) {
        // 3D 夜（17）：纯黑夜空 + 深蓝路线（按用户要求从 0x2F7BEF 压暗）。
        p.background = lv_color_hex(0x000000);
        p.map_background = p.background;
        p.land = lv_color_hex(0x000000);
        p.road = lv_color_hex(0x333F4C);
        // 12-18 用户「路径的颜色改浅色一点」：0x1F5BB0（亮度 41%）提到 0x4A8AD4
        // （亮度 56%），阴影沿用原来的深蓝，保持「亮线 + 暗晕」的层次。
        p.route = lv_color_hex(0x4A8AD4);
        p.route_shadow = lv_color_hex(0x1F5BB0);
        p.ink = lv_color_hex(0xF2F5F8);
        p.ink_dim = lv_color_hex(0x9AA6B2);
        p.panel = lv_color_hex(0x11161C);
        return p;
    }
    p.background = LV_COLOR_MAKE(0x00, 0x00, 0x00);
    p.land = LV_COLOR_MAKE(0x10, 0x13, 0x17);
    p.road = LV_COLOR_MAKE(0x27, 0x2B, 0x31);
    p.route = LV_COLOR_MAKE(0xFF, 0xFF, 0xFF);  // 用户要求：墨黑路径再白一档
    p.route_shadow = LV_COLOR_MAKE(0x6B, 0x71, 0x78);
    p.ink = LV_COLOR_MAKE(0xF5, 0xF7, 0xFA);
    p.ink_dim = LV_COLOR_MAKE(0x8A, 0x91, 0x99);
    p.panel = LV_COLOR_MAKE(0x10, 0x13, 0x17);
    p.map_background = p.background;
    return p;
}
NavigationPalette nav_palette = navigation_palette(MOTO_NAV_STYLE_NIGHT_MINIMAL, false);
int nav_route_width = 9;
int nav_route_shadow_width = 22;
// Text that sits directly on the map must flip between ink and white with the
// land brightness. The palette's `ink` is tuned for HUD chips, not for the map.
lv_color_t readable_on_map(lv_color_t background) {
    const int luma = (static_cast<int>(background.red) * 299 +
                      static_cast<int>(background.green) * 587 +
                      static_cast<int>(background.blue) * 114) / 1000;
    // LV_COLOR_MAKE expands to a brace initialiser, so it cannot appear inside
    // a conditional expression.
    if(luma >= 140) return LV_COLOR_MAKE(0x1B, 0x26, 0x24);
    return LV_COLOR_MAKE(0xF4, 0xF7, 0xF6);
}

constexpr double kPi = 3.14159265358979323846;
constexpr int kDesignWidth = 360;
constexpr std::uint32_t kPageDotsVisibleMs = 5'000;
constexpr std::uint32_t kCameraStatusLifetimeMs = 7'000;
// Keep LVGL, the UI interpolation timer and IMU presentation on the same
// cadence. 33 ms gives the renderer enough headroom per frame to hold 30 fps;
// the previous 25 ms deadline was missed on almost every frame.
constexpr std::uint32_t kRouteMotionFrameMs = 25;
static_assert(LV_DEF_REFR_PERIOD == kRouteMotionFrameMs,
              "LVGL refresh and map motion must use the same cadence");
constexpr std::uint32_t kConnectionSuccessHoldMs = 920;
// 统一 3 位一格打包（页号 0-7），默认顺序：导航(隐式) → 车速 → 音乐。
constexpr std::uint8_t kPageOrderBits = 3U;
// 新版页序格式：bit15 标记「导航按用户顺序排，不再隐式置顶」，
// bit12..14 存条目数，bit0..11 为 4 个槽位。旧版手机不会置 bit15。
constexpr std::uint16_t kPageOrderFlag = 0x8000U;
constexpr std::uint8_t kPageOrderCountShift = 12U;
constexpr std::uint8_t kPageOrderSlots = 4U;
constexpr std::uint16_t kDefaultPageOrder = MOTO_UI_PAGE_SPEED |
    (MOTO_UI_PAGE_MUSIC << kPageOrderBits);

enum class LifecycleVisual : std::uint8_t {
    Hidden = 0,
    PhoneOffline,
    PhoneConnecting,
    Connected,
    Ready,
    Planning,
};

constexpr int px(int value) {
    return value >= 0
               ? (value * MOTO_UI_CANVAS_WIDTH + kDesignWidth / 2) /
                     kDesignWidth
               : -((-value * MOTO_UI_CANVAS_WIDTH + kDesignWidth / 2) /
                   kDesignWidth);
}

constexpr double px(double value) {
    return value * static_cast<double>(MOTO_UI_CANVAS_WIDTH) /
           static_cast<double>(kDesignWidth);
}

// The USB reference art is authored directly on the physical 466 x 466 canvas.
// Keep this coordinate system independent from px(), whose 360-unit legacy is
// still used by the speed, compass, music and camera pages.
constexpr int nd(int value) { return value; }
constexpr lv_value_precise_t np(double value) {
    return static_cast<lv_value_precise_t>(value);
}

struct NavLayoutSpec {
    int compass_x, compass_y;
    int lane_base_y, lane_gap, lane_height;
    int signal_x, signal_y, signal_w, signal_h;
    int limit_x, limit_y, limit_radius, limit_border, limit_scale;
    const lv_font_t *limit_font;
    int speed_x, speed_y, speed_scale, unit_y, unit_scale;
    int remaining_x, remaining_y, remaining_scale, caption_y;
    int distance_x, distance_y, distance_w;
    const lv_font_t *distance_font;
    lv_text_align_t distance_align;
    int street_x, street_y, street_scale;
    int arrow_tip_x, arrow_tip_y, arrow_wing_x, arrow_wing_y, arrow_shaft_y;
};

NavLayoutSpec navigation_layout() {
    switch(nav_style_effective & 3) {
        case 1:
            return {372,150, 304,30,14, 64,180,120,44,
                    326,352,23,6,256,&lv_font_montserrat_20,
                    140,350,256,377,256, 233,359,272,335,
                    200,62,116,&lv_font_montserrat_24,LV_TEXT_ALIGN_LEFT,
                    200,91,176, 170,68,16,16,100};
        case 2:
            return {98,94, 128,30,20, 52,292,118,40,
                    94,244,33,8,265,&lv_font_montserrat_28,
                    233,315,416,369,224, 353,175,240,157,
                    264,68,120,&lv_font_montserrat_20,LV_TEXT_ALIGN_LEFT,
                    348,246,192, 233,66,18,18,96};
        case 3:
            return {74,84, 102,52,30, 340,168,110,40,
                    121,364,21,5,230,&lv_font_montserrat_20,
                    233,359,224,386,160, 345,365,304,331,
                    26,254,100,&lv_font_montserrat_18,LV_TEXT_ALIGN_CENTER,
                    0,0,256, 76,218,16,16,250};
        case 0:
        default:
            return {372,146, 120,57,34, 148,196,118,40,
                    96,236,34,8,274,&lv_font_montserrat_28,
                    233,323,448,382,240, 246,161,208,0,
                    144,240,120,&lv_font_montserrat_20,LV_TEXT_ALIGN_RIGHT,
                    358,284,192, 290,190,18,18,242};
    }
}

struct MapPolyline {
    const lv_point_precise_t *points = nullptr;
    std::uint16_t count = 0;
    const std::uint8_t *triangles = nullptr;
    std::uint16_t triangle_index_count = 0;
};

// 建筑深度系数：轮廓顶点的屏幕平均 y 对应一个针孔相机深度。
float building_view_scale(const MapPolyline &poly) {
    if(poly.count == 0) return 0.0F;
    float sum = 0.0F;
    for(std::uint16_t i = 0; i < poly.count; ++i) {
        sum += static_cast<float>(poly.points[i].y);
    }
    return perspective_scale_at(sum / static_cast<float>(poly.count));
}

// 在不依赖画布字节序的 24 位颜色空间里混色，光栅与 LVGL 回退保持一致。
lv_color_t mix_color_rgb(lv_color_t base, lv_color_t toward, unsigned alpha) {
    const unsigned inverse = 255U - alpha;
    const auto channel = [alpha, inverse](std::uint8_t a, std::uint8_t b) {
        return static_cast<std::uint8_t>(
            (static_cast<unsigned>(a) * inverse +
             static_cast<unsigned>(b) * alpha + 127U) /
            255U);
    };
    return lv_color_make(channel(base.red, toward.red),
                         channel(base.green, toward.green),
                         channel(base.blue, toward.blue));
}

// 屋顶抬升量（屏幕 px）：f·H·cosθ / depth = H·cosθ·scale。
float building_roof_offset(const MapPolyline &poly, std::uint8_t building_class) {
    if(!nav_tile_3d || poly.count < 3) return 0.0F;
    const float rise =
        building_class <= 1U ? k3dBuildingRiseHigh : k3dBuildingRiseLow;
    return rise * k3dCosPitch * building_view_scale(poly);
}

// 侧墙：底面每条边拉出一个四边形（两个三角形）连到抬升后的屋顶边缘。
// BLE 推送的轮廓首点不重复，这里用取模显式补上 (last → first) 的闭合边；
// dark 标记背光的一侧（右侧），调用方再压 7% 亮度做出体积感。
template <typename Emit>
void for_each_wall_triangle(const MapPolyline &poly, float rise, Emit &&emit) {
    if(rise <= 0.5F || poly.count < 3) return;
    float center_x = 0.0F;
    for(std::uint16_t i = 0; i < poly.count; ++i) {
        center_x += poly.points[i].x;
    }
    center_x /= static_cast<float>(poly.count);
    const std::uint16_t count = poly.count;
    for(std::uint16_t i = 0; i < count; ++i) {
        const lv_point_precise_t b0 = poly.points[i];
        const lv_point_precise_t b1 = poly.points[(i + 1) % count];
        const lv_point_precise_t t0{b0.x, b0.y - rise};
        const lv_point_precise_t t1{b1.x, b1.y - rise};
        const bool dark = (b0.x + b1.x) * 0.5F > center_x;
        emit(b0, b1, t1, dark);
        emit(b0, t1, t0, dark);
    }
}

// 通知页保留最近 5 条消息（用户选定的列表样式）。
constexpr std::size_t kNotifyHistory = 5;

struct NotifySlot {
    lv_obj_t *card = nullptr;
    lv_obj_t *bar = nullptr;
    lv_obj_t *icon = nullptr;
    lv_obj_t *badge = nullptr;
    lv_obj_t *app = nullptr;
    lv_obj_t *time = nullptr;
    lv_obj_t *title = nullptr;
    lv_obj_t *body = nullptr;
};

enum class MapGesture { Pending, Pan, Hold, Zoom, Rotate };

struct Ui {
    lv_obj_t *screen = nullptr;
    lv_obj_t *page_veil = nullptr;  // 非导航页的纯黑垫层
    lv_obj_t *pages[MOTO_UI_PAGE_COUNT]{};
    lv_obj_t *page_dots[MOTO_UI_PAGE_COUNT]{};
    lv_timer_t *page_dots_timer = nullptr;
    moto_ui_page_t page = MOTO_UI_PAGE_NAVIGATION;
    bool page_dots_visible = true;
    std::uint16_t page_order = kDefaultPageOrder;
    bool explicit_page_order = false;

    lv_obj_t *battery = nullptr;
    lv_obj_t *charge_value = nullptr;
    lv_obj_t *charge_status = nullptr;
    lv_obj_t *charge_icon = nullptr;
    lv_point_t touch_start{}, touch_last{};
    lv_point_t page_swipe_start{};
    bool page_swipe_active = false;
    bool page_swiped = false;
    bool map_owns_touch = false;
    MapGesture map_gesture = MapGesture::Pending;
    std::uint32_t touch_started_ms = 0;
    std::uint32_t map_activity_ms = 0;
    std::uint32_t last_tap_ms = 0;
    lv_point_t last_tap{};
    bool tap_pending = false;
    bool touch_left_tap_zone = false;
    bool pinching = false;
    float pinch_last_scale = 1;
    moto_ui_map_projection_t map_projection{};
    float map_follow_scale = 1;
    // Double-tap toggles the close follow view and a route overview.
    bool map_overview = false;
    // Animated multiplier so the switch is a smooth zoom, not a jump.
    float map_overview_scale = 1;
    int map_ahead_y = 0;
    // 时间基准平滑用：route_motion_tick 的实测节奏。合成器的长帧会把定时器
    // 挤后，固定“每帧走 18%”在掉帧时等于把动画拖成连续的整屏重投影。
    std::uint32_t motion_last_ms = 0;
    std::uint32_t motion_dt_ms = kRouteMotionFrameMs;
    moto::ui::FollowView follow_target{};
    bool moving_fix = false;
    moto_map_focus_callback_t focus_callback = nullptr;
    void* focus_context = nullptr;
    bool phone_browsing = false;
    std::int32_t last_focus_latitude = 0, last_focus_longitude = 0;
    std::uint32_t focus_attempt_at = 0;
    int map_pan_x = 0, map_pan_y = 0;
    int map_angle = 0;  // Tenths of a degree, like LVGL transforms.
    float map_zoom_step = 0;
    float map_cos = 1, map_sin = 0;  // Scaled rotation.
    lv_obj_t *nav_map = nullptr;
    lv_obj_t *nav_map_surface = nullptr;
    lv_obj_t *nav_buildings[MOTO_UI_BUILDING_FOOTPRINT_CAPACITY]{};
    MapPolyline nav_building_lines[MOTO_UI_BUILDING_FOOTPRINT_CAPACITY]{};
    std::uint8_t nav_building_triangles[MOTO_UI_BUILDING_POINT_CAPACITY * 3]{};
    lv_point_precise_t nav_building_points[
        MOTO_UI_BUILDING_POINT_CAPACITY +
        MOTO_UI_BUILDING_FOOTPRINT_CAPACITY]{};
    float nav_building_x[MOTO_UI_BUILDING_POINT_CAPACITY]{};
    float nav_building_y[MOTO_UI_BUILDING_POINT_CAPACITY]{};
    float nav_building_target_x[MOTO_UI_BUILDING_POINT_CAPACITY]{};
    float nav_building_target_y[MOTO_UI_BUILDING_POINT_CAPACITY]{};
    moto_ui_building_span_t
        nav_building_spans[MOTO_UI_BUILDING_FOOTPRINT_CAPACITY]{};
    std::uint8_t nav_building_point_count = 0;
    std::uint8_t nav_building_footprint_count = 0;
    std::uint32_t nav_building_scene_revision = 0;
    lv_obj_t *nav_roads[MOTO_UI_ROAD_POLYLINE_CAPACITY]{};
    MapPolyline nav_road_lines[MOTO_UI_ROAD_POLYLINE_CAPACITY]{};
    lv_point_precise_t nav_road_points[MOTO_UI_ROAD_POINT_CAPACITY]{};
    float nav_road_x[MOTO_UI_ROAD_POINT_CAPACITY]{};
    float nav_road_y[MOTO_UI_ROAD_POINT_CAPACITY]{};
    float nav_road_target_x[MOTO_UI_ROAD_POINT_CAPACITY]{};
    float nav_road_target_y[MOTO_UI_ROAD_POINT_CAPACITY]{};
    moto_ui_polyline_span_t
        nav_road_spans[MOTO_UI_ROAD_POLYLINE_CAPACITY]{};
    std::uint8_t nav_road_point_count = 0;
    std::uint8_t nav_road_polyline_count = 0;
    std::uint32_t nav_road_scene_revision = 0;
    lv_obj_t *nav_road_name_labels[3]{};
    std::uint8_t nav_road_label_span[3]{};
    // Anchor on the closest point of a road segment, not only a vertex, so
    // long straight roads with sparse points still get a nearby label.
    float nav_road_label_x[3]{};
    float nav_road_label_y[3]{};
    std::uint8_t nav_road_label_count = 0;
    lv_obj_t *nav_route_shadow = nullptr;
    lv_obj_t *nav_route = nullptr;
    MapPolyline nav_route_shadow_line{};
    MapPolyline nav_route_line{};    lv_point_precise_t nav_route_points[MOTO_UI_ROUTE_POINT_CAPACITY]{};
    float nav_route_x[MOTO_UI_ROUTE_POINT_CAPACITY]{};
    float nav_route_y[MOTO_UI_ROUTE_POINT_CAPACITY]{};
    float nav_route_target_x[MOTO_UI_ROUTE_POINT_CAPACITY]{};
    float nav_route_target_y[MOTO_UI_ROUTE_POINT_CAPACITY]{};
    std::uint8_t nav_route_point_count = 0;
    std::uint8_t nav_route_target_count = 0;
    std::uint32_t nav_route_identity = 0;
    std::uint32_t nav_route_generation = 0;
    lv_timer_t *nav_route_motion_timer = nullptr;
    lv_obj_t *nav_marker = nullptr;
    lv_obj_t *nav_pixel_grid = nullptr;
    lv_obj_t *nav_chrome = nullptr;
    lv_obj_t *nav_status = nullptr;
    lv_obj_t *nav_distance = nullptr;
    lv_obj_t *nav_distance_shadow = nullptr;
    lv_obj_t *nav_unit = nullptr;
    lv_obj_t *nav_unit_shadow = nullptr;
    lv_obj_t *nav_maneuver = nullptr;
    moto_maneuver_t nav_maneuver_type = MOTO_MANEUVER_STRAIGHT;
    lv_obj_t *nav_limit = nullptr;
    lv_obj_t *nav_limit_value = nullptr;
    lv_obj_t *nav_speed_gauge = nullptr;
    lv_obj_t *nav_speed = nullptr;
    lv_obj_t *nav_speed_unit = nullptr;
    lv_obj_t *nav_street = nullptr;
    lv_obj_t *nav_remaining_panel = nullptr;
    lv_obj_t *nav_remaining = nullptr;
    lv_obj_t *nav_remaining_caption = nullptr;
    lv_obj_t *nav_compass_label = nullptr;
    lv_obj_t *nav_limit_caption = nullptr;
    lv_obj_t *nav_speed_caption = nullptr;
    lv_obj_t *nav_progress = nullptr;
    std::uint8_t nav_progress_percent = 0;
    lv_color_t nav_progress_color = kIce;

    // Upcoming-junction strip: one lamp plus up to five lane arrows. It is a
    // single drawing surface so a lane count change costs one invalidation
    // instead of creating and destroying LVGL objects at 40 Hz.
    lv_obj_t *nav_lane_panel = nullptr;
    lv_obj_t *nav_signal_ring = nullptr;
    lv_obj_t *nav_signal_value = nullptr;
    // Slim two-tone compass needle mirrored to the left of the traffic light.
    // It turns with the fused heading so north stays correct on the map.
    lv_obj_t *nav_compass_ring = nullptr;
    float nav_compass_heading_rad = 0;
    // The fused heading repeats for many consecutive ticks; invalidating the
    // compass ring for an unchanged angle repaints it at the frame rate.
    int nav_compass_heading_deg = -1;
    uint8_t nav_lane_count = 0;
    uint8_t nav_lane_recommended_mask = 0;
    uint8_t nav_lane_turns[MOTO_UI_LANE_CAPACITY]{};
    moto_signal_t nav_signal = MOTO_UI_SIGNAL_UNKNOWN;

    // A full-screen empty-state surface replaces the old tiny
    // WAITING FOR PHONE / WAITING FOR ROUTE caption. It is kept inside the
    // navigation page so the speed and compass tools remain independently
    // usable while the phone is disconnected.
    lv_obj_t *nav_lifecycle = nullptr;
    lv_obj_t *nav_lifecycle_brand = nullptr;
    lv_obj_t *nav_lifecycle_symbol = nullptr;
    lv_obj_t *nav_lifecycle_title = nullptr;
    lv_obj_t *nav_lifecycle_subtitle = nullptr;
    lv_timer_t *nav_lifecycle_timer = nullptr;
    lv_timer_t *nav_success_timer = nullptr;
    moto_ui_phone_connection_t phone_connection = MOTO_UI_PHONE_OFFLINE;
    LifecycleVisual lifecycle_visual = LifecycleVisual::Hidden;
    LifecycleVisual lifecycle_target = LifecycleVisual::Hidden;
    std::uint16_t lifecycle_phase_deg = 0;
    bool lifecycle_success_active = false;
    bool navigation_has_guidance = false;
    bool navigation_route_request_in_flight = false;

    lv_obj_t *recording_dot = nullptr;
    // 播放器页（ui设计/播放器-墨黑）：屏幕只有边缘进度弧 r214、
    // 发丝轨 r203、游标和三行居中歌词，没有封面、曲名歌手、时间读数与按钮。
    lv_obj_t *music_rim = nullptr;        // 屏缘暗环 / 细环
    lv_obj_t *music_arc = nullptr;        // 边缘进度弧（MAIN 底轨 + INDICATOR 进度）
    lv_obj_t *music_hair = nullptr;       // 发丝轨 r203
    lv_obj_t *music_head = nullptr;       // 游标
    lv_obj_t *music_lyrics[3]{};          // 上行 / 当前行 / 下行
    lv_obj_t *music_title_bold = nullptr;  // 当前行右下 1px 的假粗层
    lv_obj_t *music_hint = nullptr;       // 等待音源推送歌词
    lv_obj_t *music_zones[3]{};           // 隐形播控热区（上一首/播放/下一首）
    // 播放器页整屏重绘实测约 170ms（三个同心 AA 圆环占 100ms），手机每秒都推
    // 一条播放状态过来，无条件下发样式等于每秒白掉六帧。这两个字段记录真正写进
    // LVGL 的状态，只有变化的那部分才下发；create_music_page 里重置为 -1。
    int music_applied_key = -1;
    int music_applied_progress = -1;
    moto_music_state_t music{};
    char music_source_text[32]{};
    char music_title_text[64]{};
    char music_artist_text[48]{};
    char music_previous_lyric_text[96]{};
    char music_current_lyric_text[96]{};
    char music_next_lyric_text[96]{};

    lv_obj_t *camera_name = nullptr;
    lv_obj_t *camera_status = nullptr;
    lv_obj_t *camera_time = nullptr;
    lv_obj_t *camera_battery = nullptr;
    lv_obj_t *camera_buttons[2]{};
    lv_timer_t *camera_timer = nullptr;
    char camera_name_text[32]{};
    moto_camera_state_t camera{};
    std::uint32_t camera_received_ms = 0;
    bool camera_page_enabled = false;
    moto_camera_command_callback_t camera_callback = nullptr;
    void *camera_callback_context = nullptr;

    moto_music_command_callback_t music_callback = nullptr;
    void *music_callback_context = nullptr;

    lv_obj_t *notify_list = nullptr;
    lv_obj_t *notify_content = nullptr;
    lv_obj_t *notify_count = nullptr;
    lv_obj_t *notify_empty = nullptr;
    lv_obj_t *notify_clear = nullptr;
    NotifySlot notify_slots[kNotifyHistory]{};
    moto_page_change_callback_t page_callback = nullptr;
    void *page_callback_context = nullptr;
    moto_demo_change_callback_t demo_callback = nullptr;
    void *demo_callback_context = nullptr;
    moto_setting_change_callback_t setting_callback = nullptr;
    void *setting_callback_context = nullptr;
    bool amap_mirror_enabled = true;
    int32_t settings_theme = MOTO_NAV_STYLE_NIGHT_MINIMAL;
    uint8_t page_swipe_mode = 0;
    lv_obj_t *settings_list = nullptr;
    lv_obj_t *settings_title = nullptr;
    lv_obj_t *settings_rows[9]{};
    lv_obj_t *settings_names[9]{};
    lv_obj_t *settings_values[9]{};
    lv_obj_t *settings_detail_value = nullptr;
    /* 设置页扩展项：亮度、消息停留、开机画面、导航方式、页序开关。 */
    uint8_t settings_brightness = 75;
    uint16_t settings_notice_ms = 5000;
    uint8_t settings_boot_logo = 0;
    uint8_t settings_travel_mode = 0;
    bool settings_page_enabled = true;
    lv_obj_t *settings_detail = nullptr;
    lv_obj_t *settings_detail_title = nullptr;
    lv_obj_t *settings_detail_list = nullptr;
    lv_obj_t *settings_toast = nullptr;
    int settings_detail_row = -1;
    bool music_page_enabled = true;
    /* 表情页勾选掩码（bit0..8），0 表示全部 9 种。 */
    uint16_t face_mask = 0x1FF;
    bool demo_active = false;
    bool reduce_motion = false;
} ui;

void reset_ui_state() {
    static_assert(std::is_trivially_copyable_v<Ui>,
                  "Ui must remain safe to reset without a stack temporary");

    // `ui = {}` materializes the complete aggregate as a temporary.  The
    // offline map buffers make Ui about 15 KiB, so that temporary can consume
    // nearly the whole ESP-IDF main-task stack before LVGL is called.  Clear
    // the retained instance in place and restore the two non-zero defaults.
    std::memset(&ui, 0, sizeof(ui));
    ui.page = MOTO_UI_PAGE_NAVIGATION;
    ui.page_dots_visible = true;
    ui.page_order = kDefaultPageOrder;
    ui.map_cos = 1;
    ui.map_follow_scale = 1;
    ui.follow_target.scale = 1;
    ui.nav_maneuver_type = MOTO_MANEUVER_STRAIGHT;
    ui.phone_connection = MOTO_UI_PHONE_OFFLINE;
    ui.lifecycle_visual = LifecycleVisual::Hidden;
    ui.lifecycle_target = LifecycleVisual::Hidden;
    ui.music_page_enabled = true;
    ui.face_mask = 0x1FF;
    ui.amap_mirror_enabled = true;
    ui.settings_theme = MOTO_NAV_STYLE_NIGHT_MINIMAL;
    // memset 会把带默认值的成员清零，这几个非零默认值需要显式恢复。
    ui.settings_brightness = 100;
    ui.settings_notice_ms = 5000;
    ui.settings_page_enabled = true;
    // Force the first geometry payload to bind every mutable LVGL line even
    // when its protocol revision happens to start at zero.
    ui.nav_route_generation = ~std::uint32_t{0};
    ui.nav_route_identity = ~std::uint32_t{0};
    ui.nav_road_scene_revision = ~std::uint32_t{0};
    ui.nav_building_scene_revision = ~std::uint32_t{0};
}

lv_obj_t *make_layer(lv_obj_t *parent) {
    lv_obj_t *layer = lv_obj_create(parent);
    lv_obj_remove_style_all(layer);
    lv_obj_set_size(layer, MOTO_UI_CANVAS_WIDTH, MOTO_UI_CANVAS_HEIGHT);
    lv_obj_set_pos(layer, 0, 0);
    lv_obj_remove_flag(layer, LV_OBJ_FLAG_SCROLLABLE);
    return layer;
}

lv_obj_t *make_label(lv_obj_t *parent, const lv_font_t *font,
                     lv_color_t color, const char *text) {
    lv_obj_t *label = lv_label_create(parent);
    lv_obj_set_style_text_font(label, font, 0);
    lv_obj_set_style_text_color(label, color, 0);
    lv_label_set_text(label, text);
    return label;
}

void copy_text(char *destination, std::size_t capacity, const char *source,
               const char *fallback) {
    if(capacity == 0) return;
    const char *value = source != nullptr && source[0] != '\0' ? source : fallback;
    std::snprintf(destination, capacity, "%s", value != nullptr ? value : "");
}

lv_color_t traffic_color(moto_traffic_t traffic) {
    switch(traffic) {
        case MOTO_TRAFFIC_SLOW: return kAmber;
        case MOTO_TRAFFIC_CONGESTED:
        case MOTO_TRAFFIC_SEVERE: return kRed;
        // The phone mirror keeps the style's route colour when traffic is
        // clear or unknown.
        default: return nav_ink_accent;
    }
}

void draw_vehicle_marker(lv_event_t *event) {
    lv_obj_t *object = lv_event_get_target_obj(event);
    lv_area_t area;
    lv_obj_get_coords(object, &area);
    lv_layer_t *layer = lv_event_get_layer(event);
    const int cx = area.x1 + lv_area_get_width(&area) / 2;
    const int cy = area.y1 + lv_area_get_height(&area) / 2;
    const int layout = nav_style_effective & 3;
    // Heading arrow with the apex pointing toward the direction of travel. The
    // marker object is rotated by ui.map_angle (the map is heading-up), so an
    // arrow drawn pointing "up" in local space always leads the rider.
    const int half = layout == 3 ? px(8) : layout == 0 ? px(10) : px(11);
    const int tip = half + px(4);   // apex above the centre
    const int tail = px(5);         // base sits slightly below the centre

    auto tri = [&](int h, int t, int tl, lv_color_t color) {
        lv_draw_triangle_dsc_t dsc;
        lv_draw_triangle_dsc_init(&dsc);
        dsc.color = color;
        dsc.opa = LV_OPA_COVER;
        dsc.p[0] = {static_cast<lv_value_precise_t>(cx),
                    static_cast<lv_value_precise_t>(cy - t)};
        dsc.p[1] = {static_cast<lv_value_precise_t>(cx - h),
                    static_cast<lv_value_precise_t>(cy + tl)};
        dsc.p[2] = {static_cast<lv_value_precise_t>(cx + h),
                    static_cast<lv_value_precise_t>(cy + tl)};
        lv_draw_triangle(layer, &dsc);
    };
    // 位置箭头统一成深灰外框 + 纯白芯（12-17 用户要求），和 classic HUD 那枚贴图
    // 一样不再跟主题色；经典 HUD 存在时这枚三角标记是隐藏的，只有回退路径用得到。
    tri(half + px(2), tip + px(2), tail + px(2), lv_color_hex(0x333333));
    tri(half, tip, tail, lv_color_hex(0xFFFFFF));
}

/// Two sharp blades meeting at the centre, matching the reference compass:
/// red points north, dark slate points south, with a small light pin.
void draw_nav_compass_needle(lv_event_t *event) {
    PROF_T0();
    lv_layer_t *layer = lv_event_get_layer(event);
    lv_obj_t *object = lv_event_get_target_obj(event);
    lv_area_t area;
    lv_obj_get_coords(object, &area);
    const float cx = area.x1 + lv_area_get_width(&area) * 0.5F;
    const float cy = area.y1 + lv_area_get_height(&area) * 0.5F;
    const float heading = ui.nav_compass_heading_rad;
    const float ux = std::sin(-heading);
    const float uy = -std::cos(-heading);
    const float vx = -uy, vy = ux;

    // Widest at the joint, tapering to a sharp tip.
    auto blade = [&](float sign, float length, float half_width,
                     lv_color_t color, lv_opa_t opa) {
        const float dx = ux * sign, dy = uy * sign;
        lv_draw_triangle_dsc_t triangle;
        lv_draw_triangle_dsc_init(&triangle);
        triangle.color = color;
        triangle.opa = opa;
        triangle.p[0] = {static_cast<lv_value_precise_t>(cx + dx * length),
                         static_cast<lv_value_precise_t>(cy + dy * length)};
        triangle.p[1] = {static_cast<lv_value_precise_t>(cx + vx * half_width),
                         static_cast<lv_value_precise_t>(cy + vy * half_width)};
        triangle.p[2] = {static_cast<lv_value_precise_t>(cx - vx * half_width),
                         static_cast<lv_value_precise_t>(cy - vy * half_width)};
        lv_draw_triangle(layer, &triangle);
    };
    // A slightly larger white pass leaves a clean rim around the needle.
    blade(1.0F, px(21.1), px(5.3), kWhite, LV_OPA_70);
    blade(-1.0F, px(22.1), px(5.3), kWhite, LV_OPA_70);
    blade(1.0F, px(23.8), px(4.8), LV_COLOR_MAKE(0xE2, 0x23, 0x1F),
          LV_OPA_COVER);
    blade(-1.0F, px(21.1), px(4.8), LV_COLOR_MAKE(0x6E, 0x74, 0x7C),
          LV_OPA_COVER);
    PROF_ADD(5);
}

// 通知页在文件下方的通知模块里创建；进入页面时标记已读并刷新列表。
void notice_page_shown();

// 通知横幅挂在合成器 overlay 层，overlay 没有输入设备，触摸只落在主屏的
// 页面/地图对象上。上滑删除必须由主屏触摸管道转交。
bool notice_banner_active();
void notice_banner_dismiss();

// 轮播页在文件末尾的轮播模块里实现；素材到位前不进入页序。
bool carousel_any();
void carousel_restart();

int visible_pages(moto_ui_page_t (&pages)[MOTO_UI_PAGE_COUNT]) {
    int count = 0;
    unsigned seen = 0U;
    // 新页序格式：bit15=1，bit12..14 为条目数，bit0..11 为 4 个 3bit 槽位。
    // 导航可以作为普通条目出现在任意位置，也可以被隐藏；旧格式（bit15=0）
    // 仍然把导航固定在最前，保持和旧版手机一致。
    const bool explicit_order = (ui.page_order & kPageOrderFlag) != 0U;
    const unsigned slot_count = explicit_order
        ? std::min<unsigned>((ui.page_order >> kPageOrderCountShift) & 0x7U,
                             kPageOrderSlots)
        : 5U;
    for(unsigned i = 0; i < slot_count; ++i) {
        const auto page = static_cast<moto_ui_page_t>(
            (ui.page_order >> (kPageOrderBits * i)) & ((1U << kPageOrderBits) - 1U));
        // 旧格式用 0 当空槽终止符；新格式里 0 就是导航页本身。
        if(!explicit_order && page == MOTO_UI_PAGE_NAVIGATION) break;
        if(page >= MOTO_UI_PAGE_COUNT || (seen & (1U << page)) != 0U ||
           // 通知页已下线：通知仍以横幅呈现，页面与页序入口全部关闭。
           page == MOTO_UI_PAGE_NOTIFICATION ||
           // 指南针页从未创建：手机端旧配置仍可能把 compass（枚举值 2）写进
           // 页序，放行就会出现一个全黑的空页，必须在这里跳过。
           page == MOTO_UI_PAGE_COMPASS ||
           // 轮播页只在收到素材后出现。
           (page == MOTO_UI_PAGE_CAROUSEL && !carousel_any()) ||
           // 音乐页只在旧格式（手机没发过明确页序）时跟随媒体能力位。新格式
           // 里页序本身就是用户在手机设置里勾的：媒体能力握手偶发缺一次就把
           // 音乐页从页序里摘掉，人正停在音乐页会被踢回导航，看起来就是"音乐
           // 界面有时消失"。
           (page == MOTO_UI_PAGE_MUSIC && !ui.explicit_page_order &&
            !ui.music_page_enabled)) continue;
        seen |= 1U << page;
        pages[count++] = page;
    }
    // 旧格式手机从不下发导航页，补在最前；新格式完全按用户页序。
    if(!explicit_order && (seen & 1U) == 0U) {
        std::memmove(pages + 1, pages, sizeof(pages[0]) * count);
        pages[0] = MOTO_UI_PAGE_NAVIGATION;
        ++count;
    }
    if(!ui.explicit_page_order && ui.camera_page_enabled) pages[count++] = MOTO_UI_PAGE_CAMERA;
    // 设置页不占用户页序的槽位，仅在手机端允许时追加到末尾。
    if(ui.settings_page_enabled &&
       std::find(pages, pages + count, MOTO_UI_PAGE_SETTINGS) == pages + count &&
       count < MOTO_UI_PAGE_COUNT) pages[count++] = MOTO_UI_PAGE_SETTINGS;
    return count;
}

bool page_visible(moto_ui_page_t page) {
    moto_ui_page_t pages[MOTO_UI_PAGE_COUNT];
    const int count = visible_pages(pages);
    return std::find(pages, pages + count, page) != pages + count;
}

void update_page_dots() {
    moto_ui_page_t pages[MOTO_UI_PAGE_COUNT];
    const int count = visible_pages(pages);
    for(int i = 0; i < MOTO_UI_PAGE_COUNT; ++i) {
        const bool active = i < count && pages[i] == ui.page;
        lv_obj_set_size(ui.page_dots[i], px(active ? 16 : 5), px(5));
        lv_obj_set_style_radius(ui.page_dots[i], px(3), 0);
        lv_obj_set_style_bg_color(ui.page_dots[i], active ? kWhite : kGraphite, 0);
        lv_obj_set_x(ui.page_dots[i], px(178 + (i * 2 - count + 1) * 11 - (active ? 5 : 0)));
        if(false) {  // page tabs removed per product request
            lv_obj_remove_flag(ui.page_dots[i], LV_OBJ_FLAG_HIDDEN);
        } else {
            lv_obj_add_flag(ui.page_dots[i], LV_OBJ_FLAG_HIDDEN);
        }
    }
}

void hide_page_dots(lv_timer_t *) {
    ui.page_dots_visible = false;
    update_page_dots();
    if(ui.page_dots_timer != nullptr) lv_timer_pause(ui.page_dots_timer);
}

void reveal_page_dots() {
    if(ui.screen == nullptr || ui.page_dots[0] == nullptr) return;
    ui.page_dots_visible = true;
    update_page_dots();
    if(ui.page_dots_timer != nullptr) {
        lv_timer_set_period(ui.page_dots_timer, kPageDotsVisibleMs);
        lv_timer_reset(ui.page_dots_timer);
        lv_timer_resume(ui.page_dots_timer);
    }
}

// 切页不做滑入动画：466×466 面板一次整屏重绘实测 49–78ms（5 段 QSPI 推送、
// 每帧 434KB），而 LV_DEF_REFR_PERIOD 只有 25ms，380ms 的位移动画一帧都追不上，
// 只会渲染出 6 帧左右位移跳变——用户反馈的“切换掉帧”就是它。硬切反而一次到位。
void show_page(moto_ui_page_t page, bool reveal_on_same_page = false) {
    if(page < MOTO_UI_PAGE_NAVIGATION || page >= MOTO_UI_PAGE_COUNT) return;
    if(!page_visible(page)) {
        // 请求的页被用户隐藏：当前页仍可见就留在原地（手机每帧都会把
        // state.page=导航 推进来，不能因此把用户从其它页拽回首页）；
        // 当前页也不可见时才回退到页序里的第一个可见页。
        if(page_visible(ui.page)) {
            page = ui.page;
        } else {
            moto_ui_page_t visible[MOTO_UI_PAGE_COUNT];
            const int visible_count = visible_pages(visible);
            page = visible_count > 0 ? visible[0] : MOTO_UI_PAGE_NAVIGATION;
        }
    }
    const bool changed = page != ui.page;
    ui.page = page;
    if(changed) {
#ifdef ESP_PLATFORM
        // 车道级画面镜像只属于导航页；用户滑到其他页面立即交还 LVGL。
        if(page != MOTO_UI_PAGE_NAVIGATION) mirror_restore_locked();
#endif
        ui.map_owns_touch = false;
        ui.tap_pending = false;
        if(ui.battery) {
            const bool battery_at_top = page == MOTO_UI_PAGE_MUSIC ||
                                        page == MOTO_UI_PAGE_CAMERA ||
                                        page == MOTO_UI_PAGE_NOTIFICATION;
            lv_obj_align(ui.battery, battery_at_top ? LV_ALIGN_TOP_MID : LV_ALIGN_BOTTOM_MID,
                         0, battery_at_top ? px(12) : px(-28));
        }
        if(page == MOTO_UI_PAGE_NOTIFICATION) notice_page_shown();
        if(page == MOTO_UI_PAGE_CAROUSEL) carousel_restart();
        // 表情页只在可见时跑动画：离开时停表省电，也避免隐藏页持续重绘。
        nova_face_set_paused(page != MOTO_UI_PAGE_FACE);
    }
    for(int i = 0; i < MOTO_UI_PAGE_COUNT; ++i) {
        if(i == static_cast<int>(page)) {
            lv_obj_remove_flag(ui.pages[i], LV_OBJ_FLAG_HIDDEN);
        } else {
            lv_obj_add_flag(ui.pages[i], LV_OBJ_FLAG_HIDDEN);
            lv_obj_set_x(ui.pages[i], 0);
        }
    }
    // 只有导航页保留主题底色（地图/3D 夜都靠它），其余页面垫纯黑。
    if(ui.page_veil != nullptr) {
        lv_obj_set_flag(ui.page_veil, LV_OBJ_FLAG_HIDDEN,
                        page == MOTO_UI_PAGE_NAVIGATION);
    }
    // The navigation page owns the panel through the compositor; every other
    // page is rendered by LVGL.
    if(page == MOTO_UI_PAGE_NAVIGATION || page == MOTO_UI_PAGE_SPEED) {
        compositor_start(page);
    } else {
        compositor_stop();
    }
    update_page_dots();
    if(changed) lv_obj_set_x(ui.pages[page], 0);
    // Navigation state arrives continuously. Only a real page transition or
    // user action may restart the five-second affordance timer.
    if(changed || reveal_on_same_page) reveal_page_dots();
}

void step_page(bool next, lv_indev_t *indev) {
    moto_ui_page_t pages[MOTO_UI_PAGE_COUNT];
    const int count = visible_pages(pages);
    const int current = static_cast<int>(std::find(pages, pages + count, ui.page) - pages);
    const auto requested = pages[(current + (next ? 1 : count - 1)) % count];
    if(requested != ui.page) {
        show_page(requested, true);
        if(ui.page_callback) ui.page_callback(requested, ui.page_callback_context);
    }
    reveal_page_dots();
    if(lv_indev_get_state(indev) == LV_INDEV_STATE_PRESSED) lv_indev_wait_release(indev);
}

// 导航锁：高德投屏镜像与 app 内导航（路线已下发）期间导航页整体锁定，
// 不允许滑动翻页——投屏画面直接写屏，一次误滑就把用户从实时画面切走；
// app 内导航同样需要锁定，避免骑行中误触切到其它页面。唯一出口是长按
// 2 秒跳车速页。
// 用 LV_EVENT_PRESSING 判定而不是定时器：按住时 LVGL 每轮 indev 采样都会
// 派发一次 PRESSING，松开/丢失时清标志即可，不需要管理定时器生命周期。
constexpr std::uint32_t kNavUnlockHoldMs = 2'000;
std::uint32_t nav_hold_tick = 0;
bool nav_hold_active = false;

// 投屏镜像中，或 app 内导航正在引导（路线点 >= 2）时，导航页锁定。
bool nav_lock_active() {
    if(mirror_is_active()) return true;
    return ui.page == MOTO_UI_PAGE_NAVIGATION && ui.nav_route_point_count >= 2;
}

void page_touch_event(lv_event_t *event) {
    auto *target = lv_event_get_target_obj(event);
    if(target != lv_event_get_current_target_obj(event)) return;
    auto *indev = lv_indev_active();
    if(!indev) return;
    const auto code = lv_event_get_code(event);
    lv_point_t point;
    lv_indev_get_point(indev, &point);
    if(code == LV_EVENT_PRESSED) {
        reveal_page_dots();
        ui.page_swiped = false;
        if(nav_lock_active()) {
            ui.page_swipe_active = false;
            nav_hold_active = true;
            nav_hold_tick = lv_tick_get();
            return;
        }
        const bool map_target = target == ui.nav_map;
        // 设置页也允许左右滑动翻页；垂直手势仍留给列表滚动。
        ui.page_swipe_active =
            !(ui.page == MOTO_UI_PAGE_NAVIGATION &&
              ui.nav_route_point_count >= 2 && map_target);
        ui.page_swipe_start = point;
    } else if(nav_hold_active) {
        if(code == LV_EVENT_PRESSING) {
            const std::uint32_t held_ms = lv_tick_elaps(nav_hold_tick);
            if(held_ms >= kNavUnlockHoldMs) {
                nav_hold_active = false;
                if(page_visible(MOTO_UI_PAGE_SPEED)) {
                    show_page(MOTO_UI_PAGE_SPEED, true);
                    if(ui.page_callback)
                        ui.page_callback(MOTO_UI_PAGE_SPEED, ui.page_callback_context);
                    reveal_page_dots();
                    if(lv_indev_get_state(indev) == LV_INDEV_STATE_PRESSED) {
                        lv_indev_wait_release(indev);
                    }
                } else {
                    // 页序里没有车速页时退化成翻到下一页，保证一定有出口。
                    step_page(false, indev);
                }
            }
            return;
        }
        if(code == LV_EVENT_RELEASED || code == LV_EVENT_PRESS_LOST) {
            nav_hold_active = false;
        }
        return;
    } else if(ui.page_swipe_active) {
        const int dx = point.x - ui.page_swipe_start.x;
        const int dy = point.y - ui.page_swipe_start.y;
        // 横幅显示时，垂直滑动优先删除横幅（横幅在 overlay 层收不到触摸，
        // 这是圆屏上唯一能滑掉它的入口）。水平滑动仍用于翻页。
        if(code != LV_EVENT_PRESS_LOST && notice_banner_active() &&
           std::abs(dy) >= px(46) && std::abs(dy) * 10 >= std::abs(dx) * 14) {
            ui.page_swipe_active = false;
            notice_banner_dismiss();
            if(lv_indev_get_state(indev) == LV_INDEV_STATE_PRESSED)
                lv_indev_wait_release(indev);
            return;
        }
        // Real controllers can repeat the same coordinate between new samples.
        // Count total displacement rather than consecutive high-velocity samples.
        if(code != LV_EVENT_PRESS_LOST && std::abs(dx) >= px(50) &&
           std::abs(dx) * 10 >= std::abs(dy) * 14) {
            ui.page_swiped = true;
            ui.page_swipe_active = false;
            step_page(dx < 0, indev);
        } else if(code != LV_EVENT_PRESS_LOST && ui.page != MOTO_UI_PAGE_SETTINGS &&
                  ui.page_swipe_mode != 0 && std::abs(dy) >= px(58) &&
                  std::abs(dy) * 10 >= std::abs(dx) * 14) {
            ui.page_swiped = true;
            ui.page_swipe_active = false;
            step_page(dy < 0, indev);
        } else if(code == LV_EVENT_RELEASED || code == LV_EVENT_PRESS_LOST) {
            ui.page_swipe_active = false;
        }
    }
}

void install_page_touch(lv_obj_t *object) {
    for(auto code : {LV_EVENT_PRESSED, LV_EVENT_PRESSING, LV_EVENT_RELEASED, LV_EVENT_PRESS_LOST})
        lv_obj_add_event_cb(object, page_touch_event, code, nullptr);
    const std::uint32_t count = lv_obj_get_child_count(object);
    for(std::uint32_t i = 0; i < count; ++i)
        install_page_touch(lv_obj_get_child(object, static_cast<int32_t>(i)));
}

void draw_map_line(lv_layer_t *layer, const lv_draw_line_dsc_t &line) {
    // Draw each segment as one anti-aliased stroke. Splitting long diagonals
    // into clipped bands used to leave visible seams and stepped edges, which
    // read as jaggies on the round display.
    lv_draw_line(layer, &line);
}

void draw_map_polyline(lv_event_t *event) {
    PROF_T0();
    lv_obj_t *object = lv_event_get_target_obj(event);
    const auto code = lv_event_get_code(event);
    if(code == LV_EVENT_REFR_EXT_DRAW_SIZE) {
        auto *size = static_cast<int32_t *>(lv_event_get_param(event));
        *size = std::max(*size, lv_obj_get_style_line_width(object, LV_PART_MAIN));
        return;
    }
    if(code != LV_EVENT_DRAW_MAIN) return;
    const auto *polyline = static_cast<const MapPolyline *>(
        lv_event_get_user_data(event));
    if(polyline->points == nullptr || polyline->count < 2) return;
    lv_layer_t *layer = lv_event_get_layer(event);
    lv_area_t object_area;
    lv_obj_get_coords(object, &object_area);
    lv_draw_line_dsc_t line;
    lv_draw_line_dsc_init(&line);
    line.base.layer = layer;
    lv_obj_init_draw_line_dsc(object, LV_PART_MAIN, &line);
    if(polyline->triangle_index_count != 0) {
        lv_draw_triangle_dsc_t fill;
        lv_draw_triangle_dsc_init(&fill);
        fill.color = lv_obj_get_style_bg_color(object, LV_PART_MAIN);
        // Footprints are a translucent land wash; honour the object's alpha.
        fill.opa = lv_obj_get_style_bg_opa(object, LV_PART_MAIN);
        for(std::uint16_t i = 0; i < polyline->triangle_index_count; i += 3) {
            for(int corner = 0; corner < 3; ++corner) {
                fill.p[corner] = polyline->points[polyline->triangles[i + corner]];
                fill.p[corner].x += object_area.x1;
                fill.p[corner].y += object_area.y1;
            }
            lv_draw_triangle(layer, &fill);
        }
    }
    for(std::uint16_t index = 1; index < polyline->count; ++index) {
        line.p1 = polyline->points[index - 1];
        line.p2 = polyline->points[index];
        line.p1.x += object_area.x1;
        line.p2.x += object_area.x1;
        line.p1.y += object_area.y1;
        line.p2.y += object_area.y1;
        draw_map_line(layer, line);
        line.round_start = 0;
    }
    PROF_ADD(0);
}

#if defined(ESP_PLATFORM)
// ---------------------------------------------------------------------------
// Map rasteriser.
//
// LVGL's anti-aliased skew-line rasteriser builds four per-row masks over the
// segment bounding box. On a rotating map almost every road segment is a
// diagonal, so the cost grew with the bbox area and dominated the frame
// (~170-215 ms of a ~350 ms frame). The map is only a 466x466 window of short
// segments, so a purpose-built capsule/triangle rasteriser into one persistent
// canvas is far cheaper: work is proportional to the painted pixels, not to
// the bounding boxes.
//
// The canvas is kept in the CO5300's wire byte order (RGB565_SWAPPED). The
// display itself renders in that format, so the LVGL image blit per strip is
// a straight memcpy with no swap or per-pixel conversion.
// ---------------------------------------------------------------------------
struct MapCanvas {
    lv_image_dsc_t dsc{};
    std::uint16_t *pixels = nullptr;
    std::uint32_t signature = 0;
    bool rendered = false;
};

MapCanvas map_canvas;

inline std::uint16_t canvas_swapped(std::uint16_t native) {
    return static_cast<std::uint16_t>((native >> 8) | (native << 8));
}

// GCC keeps libm calls for ceil/floor on xtensa even with -ffinite-math-only,
// and the capsule rasteriser asks four times per row. A truncating conversion
// plus a sign fix is a handful of cycles and stays exact over the canvas
// range, which is all this code ever sees.
inline int fast_floor(float value) {
    const int truncated = static_cast<int>(value);
    return truncated - (value < static_cast<float>(truncated) ? 1 : 0);
}

inline int fast_ceil(float value) {
    const int truncated = static_cast<int>(value);
    return truncated + (value > static_cast<float>(truncated) ? 1 : 0);
}

inline std::uint16_t canvas_pixel(lv_color_t color) {
    return canvas_swapped(lv_color_to_u16(color));
}

inline std::uint16_t canvas_mix(std::uint16_t dst_native,
                                std::uint16_t src_native, unsigned alpha) {
    // Multiply-and-shift instead of three divisions by 255: the anti-aliased
    // fringe of every road and footprint goes through here, and a division
    // costs an order of magnitude more than the rest of the pixel.
    // Red and blue MUST be blended separately: blending them through the
    // joint 0xF81F mask lets the red product's low bits (left-shifted by 11)
    // spill into the blue field after the >>8, tinting every mixed pixel
    // towards blue (or clipping it towards yellow when blue overflows).
    const unsigned inverse = 255U - alpha;
    const unsigned red =
        ((((src_native >> 11) & 0x1FU) * alpha +
          ((dst_native >> 11) & 0x1FU) * inverse) >> 8) & 0x1FU;
    const unsigned green =
        ((((src_native >> 5) & 0x3FU) * alpha +
          ((dst_native >> 5) & 0x3FU) * inverse) >> 8) & 0x3FU;
    const unsigned blue =
        (((src_native & 0x1FU) * alpha +
          (dst_native & 0x1FU) * inverse) >> 8) & 0x1FU;
    return static_cast<std::uint16_t>((red << 11) | (green << 5) | blue);
}

// The rasteriser writes into a window of a full-screen canvas. The navigation
// compositor renders the map band by band straight into internal SRAM, where a
// pixel costs a couple of nanoseconds instead of the ~250 ns a random 16-bit
// read-modify-write takes in PSRAM; the legacy LVGL map surface still renders
// the whole canvas at once.
struct CanvasTarget {
    std::uint16_t *pixels = nullptr;
    int origin_y = 0;
    int rows = MOTO_UI_CANVAS_HEIGHT;
    // Non-null while drawing the translucent route: writes land in an 8-bit
    // coverage plane (max-blended) instead of the 565 canvas.
    std::uint8_t *mask = nullptr;
};

// Band height shared by the compositor band buffers and the route coverage
// plane. Eight rows keep the 565 pair at 14.9 KB: the BLE controller eats
// ~34 KB of internal SRAM, leaving ~26 KB free, so the previous 16-row pair
// (29.8 KB) could never fit once BLE was up — that was the blank speed page.
constexpr int kBandRows = 8;

CanvasTarget canvas_target;
std::uint8_t route_mask[kBandRows * MOTO_UI_CANVAS_WIDTH];
std::int16_t route_mask_min_x[kBandRows];
std::int16_t route_mask_max_x[kBandRows];

// The compositor's band buffers are pushed straight to the panel, so the
// neutral-grey dither is applied at draw time. The legacy LVGL map surface is
// blitted through the board port flush, which applies the same correction, so
// it must stay uncorrected here to avoid doing it twice.
inline bool canvas_color_fix_active() {
    return canvas_target.pixels != map_canvas.pixels;
}

inline std::uint16_t canvas_fix_wire(std::uint16_t wire, int x, int y) {
    return canvas_color_fix_active() ? moto_color::fix565_wire_at(wire, x, y)
                                     : wire;
}

inline int canvas_min_y() { return canvas_target.origin_y; }

inline int canvas_max_y() {
    return canvas_target.origin_y + canvas_target.rows - 1;
}

inline std::uint16_t *canvas_row(int y) {
    return canvas_target.pixels +
           static_cast<std::size_t>(y - canvas_target.origin_y) *
               MOTO_UI_CANVAS_WIDTH;
}

inline std::uint8_t *mask_row(int y) {
    return canvas_target.mask +
           static_cast<std::size_t>(y - canvas_target.origin_y) *
               MOTO_UI_CANVAS_WIDTH;
}

// The bezel rings are baked into a block-averaged alpha plane, so the background
// fill applies them with one lookup per 4x4 block instead of streaming a 147 KB
// ring mask through the geometry pass.
constexpr int kRingQShift = 2;
constexpr int kRingQCols =
    (MOTO_UI_CANVAS_WIDTH + (1 << kRingQShift) - 1) >> kRingQShift;
constexpr int kRingQRows =
    (MOTO_UI_CANVAS_HEIGHT + (1 << kRingQShift) - 1) >> kRingQShift;

// The bezel rings are four narrow annuli close to the rim, so they only ever
// cover the background: baking them into the same block plane lets the fill
// apply them for free and takes the 147 KB ring stream out of the geometry
// pass. Blocks are averaged, so a block straddling an annulus edge lands
// halfway between the inside and outside tint.
std::uint8_t ring_alpha_q[kRingQCols * kRingQRows];
bool ring_alpha_q_ready = false;

// Darkens a native-order pixel towards black; alpha 0 is the identity.
inline std::uint16_t canvas_darken(std::uint16_t native, unsigned alpha) {
    const unsigned inverse = 256U - alpha;
    // Red and blue blended separately — see canvas_mix for why the joint
    // 0xF81F mask spills red's low product bits into the blue field.
    const unsigned red =
        ((((native >> 11) & 0x1FU) * inverse) >> 8) & 0x1FU;
    const unsigned green =
        ((((native >> 5) & 0x3FU) * inverse) >> 8) & 0x3FU;
    const unsigned blue =
        (((native & 0x1FU) * inverse) >> 8) & 0x1FU;
    return static_cast<std::uint16_t>((red << 11) | (green << 5) | blue);
}

inline void canvas_put(int x, int y, std::uint16_t src, unsigned alpha) {
    if(x < 0 || y < canvas_min_y() || x >= MOTO_UI_CANVAS_WIDTH ||
       y > canvas_max_y()) {
        return;
    }
    if((nav_style_effective & 3) == 3) {
        const int dx = x - 233;
        const int dy = y - 226;
        if(dx * dx + dy * dy > 96 * 96) return;
    }
    if(canvas_target.mask != nullptr) {
        if(alpha == 0U) return;
        const int r = y - canvas_target.origin_y;
        std::uint8_t &m = mask_row(y)[x];
        const std::uint8_t v =
            static_cast<std::uint8_t>(alpha > 255U ? 255U : alpha);
        if(v > m) {
            m = v;
            if(x < route_mask_min_x[r]) {
                route_mask_min_x[r] = static_cast<std::int16_t>(x);
            }
            if(x > route_mask_max_x[r]) {
                route_mask_max_x[r] = static_cast<std::int16_t>(x);
            }
        }
        return;
    }
    std::uint16_t &pixel = canvas_row(y)[x];
    if(alpha >= 255U) {
        pixel = canvas_fix_wire(src, x, y);
    } else if(alpha != 0) {
        const std::uint16_t mixed = canvas_mix(
            canvas_swapped(pixel), canvas_swapped(src), alpha);
        pixel = canvas_swapped(canvas_color_fix_active()
                                   ? moto_color::fix565_at(mixed, x, y)
                                   : mixed);
    }
}


inline void canvas_fill_span(int y, int first, int last, std::uint16_t src) {
    if((nav_style_effective & 3) == 3) {
        const int dy = y - 226;
        if(std::abs(dy) > 96) return;
        const int reach = static_cast<int>(std::sqrt(96 * 96 - dy * dy));
        first = std::max(first, 233 - reach);
        last = std::min(last, 233 + reach);
    }
    if(last < first) return;
    if(canvas_target.mask != nullptr) {
        const int r = y - canvas_target.origin_y;
        std::memset(mask_row(y) + first, 255,
                    static_cast<std::size_t>(last - first + 1));
        if(first < route_mask_min_x[r]) {
            route_mask_min_x[r] = static_cast<std::int16_t>(first);
        }
        if(last > route_mask_max_x[r]) {
            route_mask_max_x[r] = static_cast<std::int16_t>(last);
        }
        return;
    }
    std::uint16_t *row = canvas_row(y);
    if(canvas_color_fix_active()) {
        for(int x = first; x <= last; ++x) {
            row[x] = moto_color::fix565_wire_at(src, x, y);
        }
    } else {
        for(int x = first; x <= last; ++x) row[x] = src;
    }
}

// Anti-aliased capsule: a thick segment with round caps. Each row is solved as
// an interval, so only the two boundary pixels need the square root and the
// interior is a straight span fill.
//
// `solid` paints a slightly inflated, fully opaque capsule instead. The
// incremental repaint erases the previous frame's geometry with it: the extra
// pixel guarantees the anti-aliased fringe of the earlier pass is overwritten.
// A round cap's half width only depends on dy/radius, so the square root is
// replaced by a 1/64 ramp lookup: the caps ask for it up to four times per
// row, and an inlined sqrt call costs ~100 cycles on this part.
float cap_arch[65];
bool cap_arch_ready = false;

void build_cap_arch() {
    for(int i = 0; i <= 64; ++i) {
        const float t = static_cast<float>(i) * (1.0F / 64.0F);
        cap_arch[i] = std::sqrt(1.0F - t * t);
    }
    cap_arch_ready = true;
}

inline float cap_half_width(float radius, float inverse_radius, float dy) {
    int step = static_cast<int>(std::fabs(dy) * inverse_radius * 64.0F + 0.5F);
    if(step < 0) step = 0;
    if(step > 64) step = 64;
    return radius * cap_arch[step];
}

void canvas_capsule(float x0, float y0, float x1, float y1, float radius,
                    std::uint16_t src, bool solid = false) {
    const float extent = solid ? radius + 1.0F : radius;
    const float outer = extent + 0.5F;
    const float inner = outer - 1.0F;
    const float dx = x1 - x0;
    const float dy = y1 - y0;
    const float length_squared = dx * dx + dy * dy;
    const int min_y = std::max(
        canvas_min_y(), fast_floor(std::fmin(y0, y1) - outer));
    const int max_y = std::min(
        canvas_max_y(), fast_ceil(std::fmax(y0, y1) + outer));
    if(max_y < min_y) return;
    const float length = std::sqrt(length_squared);

    const float top = std::fmin(y0, y1);
    const float bottom = std::fmax(y0, y1);
    const bool slanted = std::fabs(dy) > 1e-3F;
    const bool sheared = std::fabs(dx) > 1e-3F;
    const float slope = slanted ? dx / dy : 0.0F;
    const float outer_reach = slanted ? outer * length / std::fabs(dy) : 0.0F;
    const float inner_reach = slanted ? inner * length / std::fabs(dy) : 0.0F;
    const float inverse_dx = sheared ? 1.0F / dx : 0.0F;
    const float left_x = std::fmin(x0, x1);
    const float right_x = std::fmax(x0, x1);
    if(!cap_arch_ready) build_cap_arch();
    const float inverse_outer = 1.0F / outer;
    const float inverse_inner = inner > 1e-3F ? 1.0F / inner : 0.0F;

    // The fringe pixel's coverage is its true distance to the capsule, not the
    // horizontal distance to the row interval. The horizontal estimate
    // over-covered steep edges and completely ignored the top/bottom fringe of
    // shallow segments, which showed as jaggies whenever the route moved.
    // Body pixels need one cross product; the square root is only paid near
    // the round caps.
    const float inverse_length = length > 1e-3F ? 1.0F / length : 0.0F;
    const auto edge_put = [&](int x, int y) {
        const float px = static_cast<float>(x) + 0.5F;
        const float py = static_cast<float>(y) + 0.5F;
        float coverage;
        if(!sheared) {
            const float cy = std::fmin(std::fmax(py, top), bottom);
            const float ddx = px - x0;
            const float ddy = py - cy;
            coverage = outer - std::sqrt(ddx * ddx + ddy * ddy);
        } else {
            const float t = (px - x0) * dx + (py - y0) * dy;
            if(t <= 0.0F) {
                const float ddx = px - x0;
                const float ddy = py - y0;
                coverage = outer - std::sqrt(ddx * ddx + ddy * ddy);
            } else if(t >= length_squared) {
                const float ddx = px - x1;
                const float ddy = py - y1;
                coverage = outer - std::sqrt(ddx * ddx + ddy * ddy);
            } else {
                const float cross = (px - x0) * dy - (py - y0) * dx;
                coverage = outer - std::fabs(cross) * inverse_length;
            }
        }
        if(coverage <= 0.0F) return;
        canvas_put(x, y, src, static_cast<unsigned>(
            (coverage < 1.0F ? coverage : 1.0F) * 255.0F + 0.5F));
    };

    for(int y = min_y; y <= max_y; ++y) {
        const float py = static_cast<float>(y) + 0.5F;
        float lo = 1e30F;
        float hi = -1e30F;
        float core_lo = 1e30F;
        float core_hi = -1e30F;

        // The part of the row whose foot on the segment line lies on the
        // segment itself.
        float t_lo = -1e30F;
        float t_hi = 1e30F;
        bool window = true;
        if(sheared) {
            const float t0 = x0 - (py - y0) * dy * inverse_dx;
            const float t1 = x0 + (length_squared - (py - y0) * dy) * inverse_dx;
            t_lo = std::fmin(t0, t1);
            t_hi = std::fmax(t0, t1);
        } else if(py < top || py > bottom) {
            window = false;
        }

        if(window) {
            if(slanted) {
                const float centre = x0 + (py - y0) * slope;
                const float a = std::fmax(centre - outer_reach, t_lo);
                const float b = std::fmin(centre + outer_reach, t_hi);
                if(a <= b) {
                    lo = std::fmin(lo, a);
                    hi = std::fmax(hi, b);
                }
                const float c = std::fmax(centre - inner_reach, t_lo);
                const float d = std::fmin(centre + inner_reach, t_hi);
                if(c <= d) {
                    core_lo = std::fmin(core_lo, c);
                    core_hi = std::fmax(core_hi, d);
                }
            } else if(std::fabs(py - y0) <= outer) {
                const float a = std::fmax(left_x, t_lo);
                const float b = std::fmin(right_x, t_hi);
                if(a <= b) {
                    lo = std::fmin(lo, a);
                    hi = std::fmax(hi, b);
                    if(std::fabs(py - y0) <= inner) {
                        core_lo = std::fmin(core_lo, a);
                        core_hi = std::fmax(core_hi, b);
                    }
                }
            }
        }

        const float dy0 = py - y0;
        if(std::fabs(dy0) <= outer) {
            const float half = cap_half_width(outer, inverse_outer, dy0);
            lo = std::fmin(lo, x0 - half);
            hi = std::fmax(hi, x0 + half);
            if(std::fabs(dy0) <= inner) {
                const float core_half =
                    cap_half_width(inner, inverse_inner, dy0);
                core_lo = std::fmin(core_lo, x0 - core_half);
                core_hi = std::fmax(core_hi, x0 + core_half);
            }
        }
        const float dy1 = py - y1;
        if(std::fabs(dy1) <= outer) {
            const float half = cap_half_width(outer, inverse_outer, dy1);
            lo = std::fmin(lo, x1 - half);
            hi = std::fmax(hi, x1 + half);
            if(std::fabs(dy1) <= inner) {
                const float core_half =
                    cap_half_width(inner, inverse_inner, dy1);
                core_lo = std::fmin(core_lo, x1 - core_half);
                core_hi = std::fmax(core_hi, x1 + core_half);
            }
        }

        if(hi < lo) continue;
        const int first = std::max(0, fast_ceil(lo - 0.5F));
        const int last = std::min(
            MOTO_UI_CANVAS_WIDTH - 1, fast_floor(hi - 0.5F));
        if(last < first) {
            continue;
        }
        if(solid) {
            canvas_fill_span(y, first, last, src);
            continue;
        }
        int core_first = 1;
        int core_last = 0;
        if(core_lo <= core_hi) {
            core_first = std::max(first, fast_ceil(core_lo - 0.5F));
            core_last = std::min(last, fast_floor(core_hi - 0.5F));
        }
        if(core_first > core_last) {
            for(int x = first; x <= last; ++x) {
                edge_put(x, y);
            }
            continue;
        }
        for(int x = first; x < core_first; ++x) {
            edge_put(x, y);
        }
        canvas_fill_span(y, core_first, core_last, src);
        for(int x = core_last + 1; x <= last; ++x) {
            edge_put(x, y);
        }
    }
}

// Scanline triangle fill with anti-aliased horizontal edges. Footprints are a
// translucent wash, so only the row ends need fractional coverage.
void canvas_triangle(const lv_point_precise_t *points, std::uint16_t src,
                     unsigned opa) {
    const float vx[3] = {static_cast<float>(points[0].x),
                         static_cast<float>(points[1].x),
                         static_cast<float>(points[2].x)};
    const float vy[3] = {static_cast<float>(points[0].y),
                         static_cast<float>(points[1].y),
                         static_cast<float>(points[2].y)};
    const int min_y = std::max(
        canvas_min_y(), static_cast<int>(std::floor(
               std::fmin(std::fmin(vy[0], vy[1]), vy[2]) - 0.5F)));
    const int max_y = std::min(
        canvas_max_y(), static_cast<int>(std::ceil(
               std::fmax(std::fmax(vy[0], vy[1]), vy[2]) - 0.5F)));
    for(int y = min_y; y <= max_y; ++y) {
        const float py = static_cast<float>(y) + 0.5F;
        float crossings[3];
        int count = 0;
        for(int edge = 0; edge < 3; ++edge) {
            const int a = edge;
            const int b = (edge + 1) % 3;
            if((py < vy[a]) == (py < vy[b])) continue;
            crossings[count++] =
                vx[a] + (py - vy[a]) * (vx[b] - vx[a]) / (vy[b] - vy[a]);
        }
        if(count < 2) continue;
        float lo = crossings[0];
        float hi = crossings[0];
        for(int i = 1; i < count; ++i) {
            lo = std::fmin(lo, crossings[i]);
            hi = std::fmax(hi, crossings[i]);
        }
        const int min_x = std::max(0, static_cast<int>(std::floor(lo)));
        const int max_x = std::min(
            MOTO_UI_CANVAS_WIDTH - 1,
            static_cast<int>(std::ceil(hi)) - 1);
        if(opa >= 255U) {
            // Only the two row ends carry fractional coverage; the interior is
            // a plain span fill instead of a per-pixel float blend.
            const int core_first = std::max(
                min_x, static_cast<int>(std::ceil(lo)));
            const int core_last = std::min(
                max_x, static_cast<int>(std::floor(hi)) - 1);
            for(int x = min_x; x < core_first && x <= max_x; ++x) {
                const float right = std::fmin(hi, static_cast<float>(x) + 1.0F);
                const float left = std::fmax(lo, static_cast<float>(x));
                if(right <= left) continue;
                canvas_put(x, y, src, static_cast<unsigned>(
                    (right - left) * 255.0F + 0.5F));
            }
            canvas_fill_span(y, core_first, core_last, src);
            for(int x = std::max(core_last + 1, core_first);
                x <= max_x; ++x) {
                const float right = std::fmin(hi, static_cast<float>(x) + 1.0F);
                const float left = std::fmax(lo, static_cast<float>(x));
                if(right <= left) continue;
                canvas_put(x, y, src, static_cast<unsigned>(
                    (right - left) * 255.0F + 0.5F));
            }
            continue;
        }
        for(int x = min_x; x <= max_x; ++x) {
            const float left = std::fmax(lo, static_cast<float>(x));
            const float right =
                std::fmin(hi, static_cast<float>(x) + 1.0F);
            if(right <= left) continue;
            const unsigned alpha = static_cast<unsigned>(
                (right - left) * static_cast<float>(opa) + 0.5F);
            canvas_put(x, y, src, alpha);
        }
    }
}

// Anti-aliased annulus used for the four recessed bezel rings: LVGL clamps the
// huge border radius to half the square, so each rounded-rect border is a
// circle of radius (466 - 2 * inset) / 2.
//
// The per-pixel sqrt/division comes out to ~11 ms per frame on the device, so
// the coverage of every ring pixel is baked into a table once
// (x << 8 | alpha), bucketed per row so a band can pull only its own rows.
struct RingPixelTable {
    std::uint32_t *entries = nullptr;
    std::uint32_t *row_start = nullptr;
    std::uint32_t count = 0;
};

RingPixelTable ring_table;

template <typename Visitor>
void for_each_ring_pixel(Visitor &&visit) {
    const float cx = MOTO_UI_CANVAS_WIDTH * 0.5F;
    const float cy = MOTO_UI_CANVAS_HEIGHT * 0.5F;
    for(int band = 0; band < 4; ++band) {
        const float inset = static_cast<float>(band * px(4));
        const float outer_radius =
            (static_cast<float>(MOTO_UI_CANVAS_WIDTH) - 2.0F * inset) * 0.5F;
        const float width = static_cast<float>(px(5));
        const float inner = outer_radius - width;
        const float opa = static_cast<float>(26 - band * 6);
        const int min_y = std::max(
            0, static_cast<int>(std::ceil(cy - outer_radius - 0.5F)));
        const int max_y = std::min(
            MOTO_UI_CANVAS_HEIGHT - 1,
            static_cast<int>(std::floor(cy + outer_radius + 0.5F)));
        for(int y = min_y; y <= max_y; ++y) {
            const float dy = static_cast<float>(y) + 0.5F - cy;
            const float radial_squared = outer_radius * outer_radius - dy * dy;
            if(radial_squared <= 0.0F) continue;
            const float half_span = std::sqrt(radial_squared);
            for(int side = -1; side <= 1; side += 2) {
                const float centre = cx + static_cast<float>(side) * half_span;
                const int min_x = std::max(
                    0, static_cast<int>(std::floor(centre - width - 1.5F)));
                const int max_x = std::min(
                    MOTO_UI_CANVAS_WIDTH - 1,
                    static_cast<int>(std::ceil(centre + 1.5F)));
                for(int x = min_x; x <= max_x; ++x) {
                    const float dx = static_cast<float>(x) + 0.5F - cx;
                    const float distance = std::sqrt(dx * dx + dy * dy);
                    const float outside = std::clamp(
                        outer_radius + 0.5F - distance, 0.0F, 1.0F);
                    const float inside =
                        std::clamp(distance - inner + 0.5F, 0.0F, 1.0F);
                    const unsigned alpha = static_cast<unsigned>(
                        outside * inside * opa + 0.5F);
                    if(alpha == 0) continue;
                    visit(y, x, alpha);
                }
            }
        }
    }
}

void build_ring_alpha_q() {
    std::memset(ring_alpha_q, 0, sizeof(ring_alpha_q));
    if(ring_table.entries == nullptr) return;
    constexpr std::size_t kBlocks =
        static_cast<std::size_t>(kRingQCols) * kRingQRows;
    auto *sums = static_cast<std::uint32_t *>(heap_caps_malloc(
        kBlocks * sizeof(std::uint32_t), MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT));
    if(sums == nullptr) return;
    std::memset(sums, 0, kBlocks * sizeof(std::uint32_t));
    for_each_ring_pixel([&](int y, int x, unsigned alpha) {
        sums[(y >> kRingQShift) * kRingQCols + (x >> kRingQShift)] += alpha;
    });
    constexpr int kBlock = 1 << kRingQShift;
    for(int qy = 0; qy < kRingQRows; ++qy) {
        const int rows =
            std::min(kBlock, MOTO_UI_CANVAS_HEIGHT - (qy << kRingQShift));
        for(int qx = 0; qx < kRingQCols; ++qx) {
            const int cols =
                std::min(kBlock, MOTO_UI_CANVAS_WIDTH - (qx << kRingQShift));
            const std::uint32_t area =
                static_cast<std::uint32_t>(rows * cols);
            ring_alpha_q[qy * kRingQCols + qx] = static_cast<std::uint8_t>(
                (sums[qy * kRingQCols + qx] + area / 2U) / area);
        }
    }
    heap_caps_free(sums);
    ring_alpha_q_ready = true;
}

bool build_ring_table() {
    if(ring_table.entries != nullptr) return true;
    constexpr std::uint32_t kCapacity = 64U * 1024U;
    auto *entries = static_cast<std::uint32_t *>(
        heap_caps_malloc(kCapacity * sizeof(std::uint32_t),
                         MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT));
    if(entries == nullptr) return false;
    auto *row_start = static_cast<std::uint32_t *>(
        heap_caps_malloc((MOTO_UI_CANVAS_HEIGHT + 1) * sizeof(std::uint32_t),
                         MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT));
    if(row_start == nullptr) {
        heap_caps_free(entries);
        return false;
    }
    std::memset(row_start, 0,
                (MOTO_UI_CANVAS_HEIGHT + 1) * sizeof(std::uint32_t));
    std::uint32_t total = 0;
    for_each_ring_pixel([&](int y, int, unsigned) {
        ++row_start[y + 1];
        ++total;
    });
    if(total > kCapacity) {
        ESP_LOGW("moto_ui", "ring table overflow");
        total = kCapacity;
    }
    for(int y = 0; y < MOTO_UI_CANVAS_HEIGHT; ++y) {
        row_start[y + 1] += row_start[y];
    }
    std::uint32_t *cursor = static_cast<std::uint32_t *>(
        heap_caps_malloc((MOTO_UI_CANVAS_HEIGHT + 1) * sizeof(std::uint32_t),
                         MALLOC_CAP_INTERNAL | MALLOC_CAP_8BIT));
    if(cursor == nullptr) {
        heap_caps_free(entries);
        heap_caps_free(row_start);
        return false;
    }
    std::memcpy(cursor, row_start,
                (MOTO_UI_CANVAS_HEIGHT + 1) * sizeof(std::uint32_t));
    for_each_ring_pixel([&](int y, int x, unsigned alpha) {
        if(cursor[y] >= row_start[y + 1]) return;
        entries[cursor[y]++] = static_cast<std::uint32_t>(x) << 8 | alpha;
    });
    heap_caps_free(cursor);
    ring_table.entries = entries;
    ring_table.row_start = row_start;
    ring_table.count = total;
    return true;
}

void canvas_rings() {
    if(ring_table.entries == nullptr) return;
    const std::uint32_t *entries = ring_table.entries;
    const int first_row = std::max(canvas_min_y(), 0);
    const int last_row = std::min(canvas_max_y(), MOTO_UI_CANVAS_HEIGHT - 1);
    for(int y = first_row; y <= last_row; ++y) {
        std::uint16_t *row = canvas_row(y);
        const std::uint32_t end = ring_table.row_start[y + 1];
        for(std::uint32_t i = ring_table.row_start[y]; i < end; ++i) {
            const std::uint32_t entry = entries[i];
            const unsigned inverse = 255U - (entry & 0xFFU);
            std::uint16_t &pixel = row[entry >> 8];
            const std::uint16_t native = canvas_swapped(pixel);
            const unsigned r =
                (((native >> 11) & 0x1FU) * inverse * 257U) >> 16;
            const unsigned g =
                (((native >> 5) & 0x3FU) * inverse * 257U) >> 16;
            const unsigned b = ((native & 0x1FU) * inverse * 257U) >> 16;
            pixel = canvas_swapped(
                static_cast<std::uint16_t>((r << 11) | (g << 5) | b));
        }
    }
}

// The ring pass blends black over whatever the map left there, so it is not
// idempotent: painting it again over its own output compounds the tint. The
// ring band is therefore reset to the background before the geometry pass.
void canvas_reset_ring_pixels(std::uint16_t background) {
    if(ring_table.entries == nullptr) return;
    const std::uint32_t *entries = ring_table.entries;
    const int first_row = std::max(canvas_min_y(), 0);
    const int last_row = std::min(canvas_max_y(), MOTO_UI_CANVAS_HEIGHT - 1);
    for(int y = first_row; y <= last_row; ++y) {
        std::uint16_t *row = canvas_row(y);
        const std::uint32_t end = ring_table.row_start[y + 1];
        for(std::uint32_t i = ring_table.row_start[y]; i < end; ++i) {
            row[entries[i] >> 8] = background;
        }
    }
}

bool map_canvas_init() {
    if(map_canvas.pixels != nullptr) return true;
    constexpr std::uint32_t kBytes =
        static_cast<std::uint32_t>(MOTO_UI_CANVAS_WIDTH) *
        static_cast<std::uint32_t>(MOTO_UI_CANVAS_HEIGHT) * 2U;
    auto *pixels = static_cast<std::uint16_t *>(
        heap_caps_malloc(kBytes, MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT));
    if(pixels == nullptr) return false;
    map_canvas.pixels = pixels;
    lv_image_dsc_t &dsc = map_canvas.dsc;
    dsc.header.magic = LV_IMAGE_HEADER_MAGIC;
    dsc.header.cf = LV_COLOR_FORMAT_RGB565_SWAPPED;
    dsc.header.w = MOTO_UI_CANVAS_WIDTH;
    dsc.header.h = MOTO_UI_CANVAS_HEIGHT;
    dsc.header.stride = MOTO_UI_CANVAS_WIDTH * 2U;
    dsc.data_size = kBytes;
    dsc.data = reinterpret_cast<const std::uint8_t *>(pixels);
    build_ring_table();
    return true;
}

// Everything the canvas pixels depend on. The map surface is also redrawn when
// objects above it invalidate overlapping areas, so the rasteriser must not
// run unless the inputs really changed.
//
// Split in two: the structure (visibility, palette, spans, triangle topology)
// and the point positions. When only the positions move, the renderer erases
// the previous frame's geometry instead of clearing the whole 455 KB face.
std::uint32_t map_canvas_structure() {
    std::uint32_t hash = 2166136261U;
    const auto mix = [&hash](std::uint32_t value) {
        hash = (hash ^ value) * 16777619U;
    };
    mix(nav_map_visible ? 1U : 0U);
    mix(static_cast<std::uint32_t>(nav_style_effective));
    mix(lv_color_to_u16(nav_map_road));
    mix(lv_color_to_u16(nav_map_road_major));
    mix(lv_color_to_u16(nav_map_land));
    mix(lv_color_to_u16(nav_route_ink));
    mix(lv_color_to_u16(nav_route_shadow_ink));
    mix(lv_color_to_u16(
        lv_obj_get_style_bg_color(ui.screen, LV_PART_MAIN)));
    mix(ui.nav_road_point_count);
    mix(ui.nav_road_polyline_count);
    mix(ui.nav_route_point_count);
    mix(ui.nav_building_point_count);
    mix(ui.nav_building_footprint_count);
    for(std::uint8_t i = 0; i < ui.nav_road_polyline_count; ++i) {
        mix(ui.nav_road_spans[i].first_point_index);
        mix(ui.nav_road_spans[i].point_count);
        mix(ui.nav_road_spans[i].road_class);
    }
    for(std::uint8_t i = 0; i < ui.nav_building_footprint_count; ++i) {
        mix(ui.nav_building_spans[i].first_point_index);
        mix(ui.nav_building_spans[i].point_count);
        mix(ui.nav_building_spans[i].building_class);
        const MapPolyline &poly = ui.nav_building_lines[i];
        mix(poly.triangle_index_count);
        for(std::uint16_t t = 0; t < poly.triangle_index_count; ++t) {
            mix(poly.triangles[t]);
        }
    }
    return hash;
}

std::uint32_t map_canvas_signature(std::uint32_t structure) {
    std::uint32_t hash = structure;
    const auto mix = [&hash](std::uint32_t value) {
        hash = (hash ^ value) * 16777619U;
    };
    for(std::uint8_t i = 0; i < ui.nav_road_point_count; ++i) {
        mix(static_cast<std::uint32_t>(ui.nav_road_points[i].x));
        mix(static_cast<std::uint32_t>(ui.nav_road_points[i].y));
    }
    for(std::uint8_t i = 0; i < ui.nav_route_point_count; ++i) {
        mix(static_cast<std::uint32_t>(ui.nav_route_points[i].x));
        mix(static_cast<std::uint32_t>(ui.nav_route_points[i].y));
    }
    for(std::uint8_t i = 0; i < ui.nav_building_point_count; ++i) {
        mix(static_cast<std::uint32_t>(ui.nav_building_points[i].x));
        mix(static_cast<std::uint32_t>(ui.nav_building_points[i].y));
    }
    return hash;
}

// 3D 静态地图层的失效判据：地图点集/配色签名 + 视角（平移、缩放、旋转）+
// 日夜。手机约 1Hz 推送地图，稳定期命中率很高，每帧省掉整屏几何光栅化。
std::uint32_t map3d_static_key() {
    std::uint32_t hash = map_canvas_signature(map_canvas_structure());
    const auto mix = [&hash](std::uint32_t value) {
        hash = (hash ^ value) * 16777619U;
    };
    mix(static_cast<std::uint32_t>(ui.map_pan_x));
    mix(static_cast<std::uint32_t>(ui.map_pan_y));
    // map_ahead_y 是跟随相机随车速缓动的纵向偏移（follow_view 给到 0.085 屏高
    // ≈40px），project_ground()/horizon_screen_y() 都吃它。之前漏进 key 会让
    // 静态层在加减速期间判成「没变」而继续 memcpy 旧画面，等手机 1Hz 推新地图
    // 时才整屏跳回去——就是「画面隔几秒跳一下再还原」的那一路。
    mix(static_cast<std::uint32_t>(ui.map_ahead_y));
    std::uint32_t bits = 0;
    std::memcpy(&bits, &ui.map_cos, sizeof(bits));
    mix(bits);
    std::memcpy(&bits, &ui.map_sin, sizeof(bits));
    mix(bits);
    mix(1U);
    return hash;
}

// Geometry of the frame that is currently in the canvas, so the next raster
// pass can repaint just those shapes with the background colour.
struct MapCanvasHistory {
    bool valid = false;
    std::uint32_t structure = 0;
    std::uint8_t road_point_count = 0;
    std::uint8_t route_point_count = 0;
    lv_point_precise_t road[MOTO_UI_ROAD_POINT_CAPACITY];
    lv_point_precise_t route[MOTO_UI_ROUTE_POINT_CAPACITY];
    // Footprint polygons share one array and include per-footprint closing
    // points, so the whole pool is kept.
    static constexpr int kBuildings =
        MOTO_UI_BUILDING_POINT_CAPACITY + MOTO_UI_BUILDING_FOOTPRINT_CAPACITY;
    lv_point_precise_t building[kBuildings];
};

MapCanvasHistory map_history;

void canvas_fill(std::uint16_t background) {
    // 白色主题不做底色削红/抖动，深色主题也保持纯色整行写入。
    const std::uint32_t background_pair =
        static_cast<std::uint32_t>(background) |
        (static_cast<std::uint32_t>(background) << 16);
    auto *words = reinterpret_cast<std::uint32_t *>(canvas_target.pixels);
    constexpr int kWordsPerRow = MOTO_UI_CANVAS_WIDTH / 2;
    static_assert(MOTO_UI_CANVAS_WIDTH % 2 == 0, "row must fill 32-bit words");
    std::fill(words, words + kWordsPerRow * canvas_target.rows,
              background_pair);
}

void canvas_fill_blocks(std::uint16_t background) {
    std::uint16_t table[256];
    const std::uint16_t native = canvas_swapped(background);
    for(int a = 0; a < 256; ++a) {
        table[a] = canvas_swapped(canvas_darken(native, static_cast<unsigned>(a)));
    }
    constexpr int kBlock = 1 << kRingQShift;
    for(int y = canvas_min_y(); y <= canvas_max_y(); ++y) {
        std::uint16_t *row = canvas_row(y);
        const std::uint8_t *const rrow =
            ring_alpha_q + (y >> kRingQShift) * kRingQCols;
        int x = 0;
        for(int qx = 0; qx < kRingQCols; ++qx) {
            const std::uint16_t value = table[rrow[qx]];
            const int run = std::min(kBlock, MOTO_UI_CANVAS_WIDTH - x);
            if(run == kBlock && (x & 1) == 0) {
                // Two 32-bit stores cover a whole block.
                const std::uint32_t pair =
                    static_cast<std::uint32_t>(value) |
                    (static_cast<std::uint32_t>(value) << 16);
                auto *words = reinterpret_cast<std::uint32_t *>(row + x);
                words[0] = pair;
                words[1] = pair;
            } else {
                for(int i = 0; i < run; ++i) row[x + i] = value;
            }
            x += run;
        }
    }
}

float canvas_road_radius(const moto_ui_polyline_span_t &span, float sy) {
    float width = span.road_class <= 2U ? nav_road_major_px
                                        : nav_road_minor_px;
    // 3D 主题下道路宽度跟着透视收缩：屏幕越靠上（越远）越细，否则近处和远处
    // 的路一样粗会让整张图看起来只是被斜切了一下。
    if(nav_tile_3d) {
        width *= std::clamp(perspective_scale_at(sy), 0.30F, 1.15F);
    }
    return width * 0.5F;
}

// 3D 主题的背景：天空在上、地面在下。所有主题都按色板原色整行写入，
// 两套白色主题不再额外做中性色削红或 4×4 抖动。
void canvas_raw_fill_rows(int first_y, int last_y, std::uint16_t color) {
    const std::uint32_t pair = static_cast<std::uint32_t>(color) |
                               (static_cast<std::uint32_t>(color) << 16);
    first_y = std::max(first_y, canvas_min_y());
    last_y = std::min(last_y, canvas_max_y());
    for(int y = first_y; y <= last_y; ++y) {
        auto *words = reinterpret_cast<std::uint32_t *>(canvas_row(y));
        std::fill(words, words + MOTO_UI_CANVAS_WIDTH / 2, pair);
    }
}

int canvas_horizon_y() {
    // 手动平移/缩放时地平线跟着画面一起走，和几何用的是同一组偏移。
    return horizon_screen_y();
}

void canvas_3d_backdrop() {
    const int horizon = canvas_horizon_y();
    canvas_raw_fill_rows(canvas_min_y(), horizon, canvas_pixel(nav_map_sky));
    canvas_raw_fill_rows(horizon + 1, canvas_max_y(),
                         canvas_pixel(nav_map_ground));
    canvas_raw_fill_rows(horizon, horizon, canvas_pixel(lv_color_mix(
                              nav_map_road, nav_map_ground, LV_OPA_30)));
}

// 折线拐角倒圆角（用户要求「拐弯改成圆直角」）：大角度拐点两侧各收 t=ρ·tan(δ/2)
// 的切线长，中间铺 3 段二次贝塞尔弦（控制点就是角点，与两段直线相切，视觉上等价
// 于圆弧倒角）。canvas_capsule 本身带圆帽，弦段首尾相接即连续描边。
// δ<25° 的缓弯靠圆帽就已经是圆的，不倒角：geo_segments 只有 320 槽，路段和 casing
// 都要占，多铺的弦段会把末段挤掉。
constexpr float kRouteFilletRadius = 9.0F;     // 倒角半径（屏幕像素）
constexpr float kRouteFilletMinCos = 0.9063F;  // cos(25°)

template <typename Pusher>
void geo_walk_filleted(const lv_point_precise_t *pts, int count, float dy,
                       float radius, std::uint16_t color, Pusher &&push) {
    if(count < 2) return;
    float cx = static_cast<float>(pts[0].x);
    float cy = static_cast<float>(pts[0].y) + dy;
    for(int i = 1; i < count; ++i) {
        const float ax = static_cast<float>(pts[i].x);
        const float ay = static_cast<float>(pts[i].y) + dy;
        if(i == count - 1) {
            push(cx, cy, ax, ay, radius, color);
            return;
        }
        const float bx = static_cast<float>(pts[i + 1].x);
        const float by = static_cast<float>(pts[i + 1].y) + dy;
        float d1x = ax - cx, d1y = ay - cy;
        float d2x = bx - ax, d2y = by - ay;
        const float len1 = std::hypot(d1x, d1y);
        const float len2 = std::hypot(d2x, d2y);
        if(len1 < 0.01F || len2 < 0.01F) {
            push(cx, cy, ax, ay, radius, color);
            cx = ax; cy = ay;
            continue;
        }
        d1x /= len1; d1y /= len1; d2x /= len2; d2y /= len2;
        const float dot = d1x * d2x + d1y * d2y;
        if(dot > kRouteFilletMinCos) {
            push(cx, cy, ax, ay, radius, color);
            cx = ax; cy = ay;
            continue;
        }
        float tangent = kRouteFilletRadius *
                        std::tan(std::acos(std::max(-1.0F, std::min(1.0F, dot))) *
                                 0.5F);
        tangent = std::min(tangent, len1 * 0.45F);
        tangent = std::min(tangent, len2 * 0.45F);
        const float t1x = ax - d1x * tangent, t1y = ay - d1y * tangent;
        const float t2x = ax + d2x * tangent, t2y = ay + d2y * tangent;
        push(cx, cy, t1x, t1y, radius, color);
        float px = t1x, py = t1y;
        for(int step = 1; step <= 3; ++step) {
            const float u = static_cast<float>(step) / 3.0F;
            const float w0 = (1.0F - u) * (1.0F - u);
            const float w1 = 2.0F * (1.0F - u) * u;
            const float w2 = u * u;
            const float sx = w0 * t1x + w1 * ax + w2 * t2x;
            const float sy = w0 * t1y + w1 * ay + w2 * t2y;
            push(px, py, sx, sy, radius, color);
            px = sx; py = sy;
        }
        cx = t2x; cy = t2y;
    }
}

// Repaints the previous frame's shapes with the background. Solid capsules are
// a pixel wider than the drawn ones so the old anti-aliased fringe is covered;
// the overlap lands on pixels whose original alpha was near zero.
void map_canvas_erase_previous(std::uint16_t background) {
    for(std::uint8_t footprint = 0;
        footprint < ui.nav_building_footprint_count; ++footprint) {
        const MapPolyline &poly = ui.nav_building_lines[footprint];
        if(poly.points == nullptr) continue;
        // Triangle indices are relative to the polygon's start inside the
        // packed point pool; the history mirrors that pool one to one.
        const std::ptrdiff_t base = poly.points - ui.nav_building_points;
        if(base < 0 || base >= MapCanvasHistory::kBuildings) continue;
        for(std::uint16_t i = 0; i < poly.triangle_index_count; i += 3) {
            const std::ptrdiff_t a = base + poly.triangles[i];
            const std::ptrdiff_t b = base + poly.triangles[i + 1];
            const std::ptrdiff_t c = base + poly.triangles[i + 2];
            if(a >= MapCanvasHistory::kBuildings ||
               b >= MapCanvasHistory::kBuildings ||
               c >= MapCanvasHistory::kBuildings) {
                continue;
            }
            lv_point_precise_t triangle[3] = {
                map_history.building[a], map_history.building[b],
                map_history.building[c]};
            canvas_triangle(triangle, background, 255);
        }
    }

    if(map_history.road_point_count >= 2) {
        for(std::uint8_t polyline = 0;
            polyline < ui.nav_road_polyline_count; ++polyline) {
            const moto_ui_polyline_span_t span = ui.nav_road_spans[polyline];
            if(span.point_count < 2) continue;
            const std::uint16_t first = span.first_point_index;
            const std::uint16_t last = static_cast<std::uint16_t>(
                std::min<int>(first + span.point_count,
                              map_history.road_point_count));
            if(last <= first + 1) continue;
            for(std::uint16_t i = first + 1; i < last; ++i) {
                // 3D 主题下每段按自身屏幕位置取宽度；擦除带必须和画线用的是
                // 同一个半径，否则远处细线的旧像素会残留。
                const float radius = canvas_road_radius(
                    span, 0.5F * static_cast<float>(map_history.road[i - 1].y +
                                                    map_history.road[i].y));
                canvas_capsule(
                    static_cast<float>(map_history.road[i - 1].x),
                    static_cast<float>(map_history.road[i - 1].y),
                    static_cast<float>(map_history.road[i].x),
                    static_cast<float>(map_history.road[i].y), radius,
                    background, true);
            }
        }
    }

    if(map_history.route_point_count >= 2) {
        // One pass wide enough for the shadow also covers the ink stroke.
        const float route_erase_radius =
            static_cast<float>(std::max(nav_route_shadow_width,
                                        nav_route_width)) * 0.5F + 1.0F;
        // 倒角和画线那两遍用同一个半径，擦除带才能刚好盖住新的圆角轮廓。
        geo_walk_filleted(map_history.route, map_history.route_point_count, 0.0F,
                          route_erase_radius, background,
                          [](float x0, float y0, float x1, float y1, float r,
                             std::uint16_t c) {
                              canvas_capsule(x0, y0, x1, y1, r, c, true);
                          });
    }
}

// Footprints, streets, route and the bezel rings. `opaque_land` bakes the
// translucent land wash into one flat colour: the compositor always repaints
// from a cleared background, so the per-pixel blend of the wash is pure
// overhead there.
//
// The streets and the route are collected once per frame and replayed per band.
// The compositor draws twenty bands, and a capsule that misses the band still
// paid for its whole setup (a square root and five divisions) before bailing
// out; replaying a pre-screened list costs two comparisons instead.
struct GeoSegment {
    float x0, y0, x1, y1;
    float radius;
    std::uint16_t color;
    std::int16_t y_min, y_max;
};

constexpr int kGeoSegmentCapacity = 320;
GeoSegment geo_segments[kGeoSegmentCapacity];
int geo_segment_count;
int geo_route_start;
// 路线里 casing（外圈投影）与线身的分界：没有 casing 时等于 geo_route_start。
// 分带渲染要按这两段各混合一次，见 map_render_geometry 的 route_masked。
int geo_route_casing_end;

void geo_collect() {
    geo_segment_count = 0;
    geo_route_start = 0;
    if(!nav_map_visible) return;

    const auto push = [](float x0, float y0, float x1, float y1, float radius,
                         std::uint16_t color) {
        if(geo_segment_count >= kGeoSegmentCapacity) return;
        GeoSegment &segment = geo_segments[geo_segment_count++];
        segment.x0 = x0;
        segment.y0 = y0;
        segment.x1 = x1;
        segment.y1 = y1;
        segment.radius = radius;
        segment.color = color;
        const float reach = radius + 1.0F;
        segment.y_min = static_cast<std::int16_t>(std::max(
            0.0F, std::floor(std::fmin(y0, y1) - reach)));
        segment.y_max = static_cast<std::int16_t>(std::min(
            static_cast<float>(MOTO_UI_CANVAS_HEIGHT - 1),
            std::ceil(std::fmax(y0, y1) + reach)));
    };

    if(ui.nav_road_polyline_count != 0 && ui.nav_road_point_count >= 2) {
        const std::uint16_t road_minor = canvas_pixel(nav_map_road);
        const std::uint16_t road_major = canvas_pixel(nav_map_road_major);
        for(std::uint8_t polyline = 0;
            polyline < ui.nav_road_polyline_count; ++polyline) {
            const moto_ui_polyline_span_t span = ui.nav_road_spans[polyline];
            if(span.point_count < 2) continue;
            const std::uint16_t first = span.first_point_index;
            const std::uint16_t last = static_cast<std::uint16_t>(
                std::min<int>(first + span.point_count,
                              ui.nav_road_point_count));
            if(last <= first + 1) continue;
            const std::uint16_t road =
                span.road_class <= 2U ? road_major : road_minor;
            for(std::uint16_t i = first + 1; i < last; ++i) {
                const float radius = canvas_road_radius(
                    span, 0.5F * (static_cast<float>(ui.nav_road_points[i - 1].y) +
                                  static_cast<float>(ui.nav_road_points[i].y)));
                push(static_cast<float>(ui.nav_road_points[i - 1].x),
                     static_cast<float>(ui.nav_road_points[i - 1].y),
                     static_cast<float>(ui.nav_road_points[i].x),
                     static_cast<float>(ui.nav_road_points[i].y), radius, road);
            }
        }
    }

    geo_route_start = geo_segment_count;
    geo_route_casing_end = geo_segment_count;

    if(ui.nav_route_point_count >= 2) {
        // 经典主题 casing 与线宽相同（10px），投影层完全被线身盖住，跳过省一遍。
        const bool casing = nav_route_shadow_width > nav_route_width;
        if(casing) {
            const std::uint16_t shadow = canvas_pixel(nav_route_shadow_ink);
            const float radius =
                static_cast<float>(nav_route_shadow_width) * 0.5F;
            geo_walk_filleted(ui.nav_route_points, ui.nav_route_point_count,
                              nav_route_shadow_offset_y, radius, shadow, push);
        }
        geo_route_casing_end = geo_segment_count;
        const std::uint16_t ink = canvas_pixel(nav_route_ink);
        const float radius = static_cast<float>(nav_route_width) * 0.5F;
        geo_walk_filleted(ui.nav_route_points, ui.nav_route_point_count, 0.0F,
                          radius, ink, push);
    }
}

// 进度弧：顶部一段胶囊弧。整条弧的边框线半宽 1.4px（2.8px 宽）常驻，与进度无关；
// 里面的实心胶囊（半宽 4px，共 8px，浅灰）表示*剩余路程*。边框带心到中心线的距离是
// kHalf + kLine，且按*无符号*距离算，于是它同时构成胶囊轮廓的上半边、下半边和两端
// 的整圈——是一个闭合的药丸框，不是单侧描边（改成单侧会在端头留下开口钩子，12-17
// 用户反馈「两端圆角错位」）。外缘含抗锯齿约到 r224.0，离屏缘约 9px；扫描窗口的内缘
// 要和外缘一样收 band_outer（约 r206.7），只按填充外扩收会把下半边裁掉、上下粗细不一。
//   · 出发时满填充 + 完整弧框；随路程推进端头从右端往左退，退掉的区段只剩空弧框；
//     走完就是一条空框。环心始终是空的（12-17 用户第二轮纠正：「一开始就要有完整
//     进度弧框和内容填充，填充随路程减少」，此前框只跟已走段走，出发时框是缺的）；
//   · 不画辉光——外扩的柔和光晕会往环心弥散，把「空心」糊成一片，用户明确要求去掉；
//   · 跨度 84°（以 12 点为中心左右各 42°），比上一版 78° 再加一点点（12-17 用户要求）；
//   · 抗锯齿斜坡 1.4px（平台宽度不变，只把平台外的过渡拉长），且边框与填充叠着画
//     而不是互斥，否则接合处会塌成一条虚线暗缝（用户反馈的「锯齿」）；
//   · 每个像素按 ±0.25 取 4 个子点求平均（2x2 超采样）。1.4px 解析斜坡在 12 点那种
//     近水平边上够用（边本身就是水平的，没有台阶可言），但弧的两端是 40° 以上的
//     斜边：单点采样时边界像素只会落到 0.25 或 1.0 两档，中间没有过渡灰，斜边就
//     直接啃成台阶——12-17 用户反馈「顶部没有锯齿 但是底部有」正是这个（顶部=水平段，
//     底部=两端斜切段）。离线把 1x 与 8x 同公式真值对比过：1x 的 RMS 0.021、
//     2x2 降到 0.004，3x3 只再降到 0.002 但要多花一倍算力，不值。整条弧每帧约
//     2400 像素，4 倍采样约 2ms，在 16-25ms 的几何预算里吃得下。
//   · 12-18 起弧身两主题统一浅灰 0xC4C8CC；边框线仍按 12-17 要求保持纯白满不透明度。
//   · 胶囊帽必须坐在跨度*内侧*：路径端点按帽宽对应的角度回缩，圆帽正好顶到端点。
//     之前端点不缩、圆帽判定又用「整圆」，两端各自往外多伸 8px 还套出一个空心圆环，
//     看着就是「两端的圆角错位」（12-17 用户反馈）。
// 性能：仍然一次 atan2 都不用。弧段角度单调、跨度 <180°，「角度在不在区间里」
// 等价于像素相对两端点的切向点积同号；只有落在区间外的像素才取端点距离，
// 于是圆帽天然就是半圆，实心段与描边共用同一套胶囊 SDF。
void canvas_progress_arc() {
    constexpr float kCx = 233.0F;
    constexpr float kCy = 233.0F;
    constexpr float kMid = 216.5F;
    constexpr float kHalf = 4.0F;      // 实心胶囊半宽（12-18 用户「整体细一点」5.0→4.0）
    constexpr float kLine = 1.4F;      // 平台半宽 → 线宽 2.8（1.8→1.4）
    constexpr float kRamp = 1.4F;    // 平台外的抗锯齿斜坡（原先隐含 1.0px，太短）
    constexpr float kRad = 0.0174532925199F;
    constexpr float kStart = 312.0F;
    constexpr float kSpan = 84.0F;
    // 轨道中心线挪到实心段外侧。
    constexpr float band_off = kHalf + kLine;
    const float anchor = kStart - kSpan;  // 弧的左端
    const float cap_deg = kHalf / kMid / kRad;  // 帽宽折算成的角度 ≈1.06°
    const float path_from = anchor + cap_deg;
    const float path_to = kStart - cap_deg;
    // 实心段表示*剩余*路程：出发时铺满整条弧，之后端头 head 从右端往左退，退掉的
    // 区段只剩常驻弧框（12-17 用户要求「一开始就有完整进度弧框和填充，随路程
    // 推进内部填充减少」）。
    const float head =
        path_from + (path_to - path_from) *
                        (100.0F - static_cast<float>(classic_arc_progress)) / 100.0F;
    const bool has_solid = head > path_from + 0.01F;
    auto ring_x = [&](float deg) {
        return kCx + kMid * std::cos(deg * kRad);
    };
    auto ring_y = [&](float deg) {
        return kCy + kMid * std::sin(deg * kRad);
    };
    // θ 增大方向（屏幕坐标里即顺时针）的单位切向。
    auto tan_x = [&](float deg) { return -std::sin(deg * kRad); };
    auto tan_y = [&](float deg) { return std::cos(deg * kRad); };
    const float ax = ring_x(path_from), ay = ring_y(path_from);
    const float bx = ring_x(path_to), by = ring_y(path_to);
    const float hx = ring_x(head), hy = ring_y(head);
    const float atx = tan_x(path_from), aty = tan_y(path_from);
    const float btx = tan_x(path_to), bty = tan_y(path_to);
    const float htx = tan_x(head), hty = tan_y(head);
    // 进度弧颜色：12-18 先要「浅灰加细」，随后指定 HUD 统一 #F1E7D6，弧身（填充物）
    // 跟着走这档暖象牙白。只剩墨黑 0 与 3D 夜 17 两个深色主题，不再按 nav_tile_3d
    // 分支；手机端调色盘只有一个 progress_arc 覆盖槽、两主题共用，跟着主题走拿不到
    // 确定色，所以这里和路网/建筑一样直接定色。设计色 #F1E7D6 也不能直出：565 取整
    // 把 r=241 抬到 246、面板高亮度档再叠约 5 级红，moto_color_fix 又只管红蓝码相等的
    // 中性像素，上屏就是发红的珊瑚色。这里和 classic HUD 共用 moto_hud_tone 的同一个旋钮。
    constexpr std::uint32_t hud_ivory = moto_hud_tone(0xF1E7D6U);
    const std::uint16_t route_ink = canvas_pixel(lv_color_hex(hud_ivory));
    constexpr unsigned route_opa = 255U;
    // 边框线不吃调色盘也不跟随弧身，保持纯白（12-17 用户要求「边框线也是纯黑或
    // 纯白的」，12-18 两轮都只改弧身），空弧段靠它撑出轮廓。
    // 用满不透明度：半透明白压黑出来的暗灰正是 565 下发紫/发绿的区段，纯白
    // 会被色彩校正直接跳过，观感才立得住。
    const std::uint16_t ring_ink = canvas_pixel(lv_color_hex(0xFFFFFFU));
    // 环带最外缘 = 平台外沿 + 半个斜坡；扫描框按它算，否则两端圆帽最外那 0.2px
    // 会被 y_last 切掉，看着就是帽形不圆。
    const float band_outer = band_off + kLine + 0.5F * kRamp;
    const float outer_radius = kMid + band_outer;
    // 内缘必须和外缘对称地按 band_outer 收，不能只按填充的外扩（kHalf + kRamp）算。
    // 边框带是无符号距离 |d-kMid| = kHalf+kLine，它在中心线两侧各出现一次，靠圆心
    // 那一圈就是框的下半边，最内要到 kMid - band_outer。此前 hole_radius 取的是
    // kMid - kHalf - kRamp（只到填充的外沿），于是下边框从 kMid-band_outer 到
    // hole_radius 那 2.9px 根本没被扫描，画出来的下边线只剩不到半像素、上边线却有
    // 1.8px——12-17 用户反馈「上弧线粗 下弧线细」。多留 0.5px 给子采样点。
    const float hole_radius = kMid - band_outer - 0.5F;
    const float end_y = std::max(ay, by);  // 两端点关于竖直轴对称

    auto disc_dist = [](float px, float py, float ox, float oy) {
        const float dx = px - ox, dy = py - oy;
        return std::sqrt(dx * dx + dy * dy);
    };
    auto clamp01 = [](float v) {
        if(v <= 0.0F) return 0.0F;
        return v >= 1.0F ? 1.0F : v;
    };

    const int y_first = std::max(
        canvas_min_y(), static_cast<int>(std::floor(kCy - outer_radius)));
    const int y_last = std::min(
        canvas_max_y(),
        static_cast<int>(std::ceil(end_y + band_outer)));
    for(int y = y_first; y <= y_last; ++y) {
        const float py = static_cast<float>(y) + 0.5F;
        const float dy = py - kCy;
        const float ady = std::fabs(dy);
        if(ady >= outer_radius) continue;
        const float outer_x = std::sqrt(outer_radius * outer_radius - dy * dy);
        const bool crosses_hole = ady < hole_radius;
        const float inner_x = crosses_hole
            ? std::sqrt(hole_radius * hole_radius - dy * dy)
            : 0.0F;
        auto paint_span = [&](float from_offset, float to_offset) {
            int x_first = std::max(
                0, static_cast<int>(std::floor(kCx + from_offset)));
            const int x_last = std::min(
                MOTO_UI_CANVAS_WIDTH - 1,
                static_cast<int>(std::ceil(kCx + to_offset)));
            for(int x = x_first; x <= x_last; ++x) {
                // 2x2 超采样：4 个子点各自算一遍覆盖度，再按均值落一次笔。
                float ring_sum = 0.0F;
                float solid_sum = 0.0F;
                for(int sy = 0; sy < 2; ++sy) {
                    const float qy = static_cast<float>(y) + (sy == 0 ? 0.25F : 0.75F);
                    const float qdy = qy - kCy;
                    for(int sx = 0; sx < 2; ++sx) {
                        const float qx = static_cast<float>(x) + (sx == 0 ? 0.25F : 0.75F);
                        const float qdx = qx - kCx;
                        const float d = std::sqrt(qdx * qdx + qdy * qdy);
                        const float radial = std::fabs(d - kMid);
                        // 剩余段（实心）：胶囊 [A, H]，区间外取端点距离 => 两端都是圆帽。
                        float d_solid = 1.0e6F;
                        if(has_solid) {
                            const bool inside =
                                (qx - ax) * atx + (qy - ay) * aty >= 0.0F &&
                                (qx - hx) * htx + (qy - hy) * hty <= 0.0F;
                            d_solid = inside
                                ? radial
                                : std::min(disc_dist(qx, qy, ax, ay),
                                           disc_dist(qx, qy, hx, hy));
                        }
                        // 边框是「整条弧常驻的轨道」：胶囊 [A, B] 的轮廓，与进度无关。
                        // 之前它只覆盖已走段 [H, B]，于是出发时（H=B）整圈框消失，屏幕上
                        // 只剩一根实心胶囊——用户要的是一开始就有完整弧框 + 满填充。
                        // 带位置用的是到中心线的*无符号*距离 |d-kMid|，所以这条带在中心线
                        // 两侧各有一次，两端再绕着圆帽转一整圈——合起来就是胶囊的*闭合*轮廓
                        // （药丸形）。12-17 下一轮曾把它当成「空弧框变成两条同心细线」的缺陷
                        // 改成只描外侧（有符号距离），结果端头绕到切线方向就断掉，留下一个
                        // 开口的钩子，用户立刻反馈「两端圆角有点错位」。内侧那一圈不是多余的，
                        // 它就是框的下半边，必须保留。
                        const bool ring_inside =
                            (qx - ax) * atx + (qy - ay) * aty >= 0.0F &&
                            (qx - bx) * btx + (qy - by) * bty <= 0.0F;
                        const float d_ring = ring_inside
                            ? radial
                            : std::min(disc_dist(qx, qy, ax, ay),
                                       disc_dist(qx, qy, bx, by));
                        solid_sum += has_solid
                            ? clamp01((kHalf + kRamp - d_solid) / kRamp) : 0.0F;
                        ring_sum += clamp01(
                            (kLine + 0.5F * kRamp -
                             std::fabs(d_ring - band_off)) /
                            (0.5F + 0.5F * kRamp));
                    }
                }
                // 先画常驻边框、再把实心填充压上去，两条都要落笔。之前是
                // 「填充有覆盖就跳过边框」，而填充的平台只到 d=4.5、边框的平台从
                // d=5.5 才开始，中间那一圈像素既拿不到边框（被 else 跳过）、填充
                // 自己又只剩斜坡尾巴 —— 沿弧出一条 1px 的虚线暗缝，就是 12-17 用户
                // 反馈的「进度弧有锯齿」。填充的平台外缘（d=5.0）与边框平台
                // （d=5.5）重叠，canvas_put 本身是 alpha over，叠上去天然连续。
                const unsigned ring_alpha =
                    static_cast<unsigned>(ring_sum * 63.75F + 0.5F);
                const unsigned solid_alpha =
                    static_cast<unsigned>(solid_sum * 63.75F *
                                              static_cast<float>(route_opa) / 255.0F +
                                          0.5F);
                if(ring_alpha > 0U) {
                    canvas_put(x, y, ring_ink, ring_alpha);
                }
                if(solid_alpha > 0U) {
                    canvas_put(x, y, route_ink, solid_alpha);
                }
            }
        };
        if(crosses_hole) {
            paint_span(-outer_x, -inner_x);
            paint_span(inner_x, outer_x);
        } else {
            paint_span(-outer_x, outer_x);
        }
    }
}

// 3D 主题的建筑：由远到近排序（远的顶面先铺，近处的侧墙才会压住远处的顶面），
// 每栋先画侧墙再画抬升后的顶面。屋顶只是把同一组三角形整体上移一个与深度相关
// 的像素量，不需要重做三角剖分。
void render_3d_buildings() {
    std::uint8_t order[MOTO_UI_BUILDING_FOOTPRINT_CAPACITY];
    float nearest_y[MOTO_UI_BUILDING_FOOTPRINT_CAPACITY];
    int count = 0;
    for(std::uint8_t footprint = 0;
        footprint < ui.nav_building_footprint_count &&
        count < MOTO_UI_BUILDING_FOOTPRINT_CAPACITY; ++footprint) {
        const MapPolyline &poly = ui.nav_building_lines[footprint];
        if(poly.points == nullptr || poly.count < 3) continue;
        float nearest = -1.0e9F;
        for(std::uint16_t i = 0; i < poly.count; ++i) {
            nearest = std::max(nearest, static_cast<float>(poly.points[i].y));
        }
        int slot = count;
        while(slot > 0 && nearest_y[slot - 1] > nearest) {
            nearest_y[slot] = nearest_y[slot - 1];
            order[slot] = order[slot - 1];
            --slot;
        }
        nearest_y[slot] = nearest;
        order[slot] = footprint;
        ++count;
    }

    for(int i = 0; i < count; ++i) {
        const std::uint8_t footprint = order[i];
        const MapPolyline &poly = ui.nav_building_lines[footprint];
        lv_color_t wall_ink = nav_map_building_wall;
        lv_color_t roof_ink = nav_map_building_roof;
        // 远景雾化：越远的楼越往地面色靠，把画面顶部那条被极度压缩的「楼墙」
        // 拆出层次。12-17 用户嫌 3D 的路径/建筑关系不好，夜间也开，但上限压到
        // 0.18，否则墨黑整屏发灰、对比没了。
        const float haze = std::clamp(
            (1.0F - building_view_scale(poly)) * 0.26F, 0.0F, 0.18F);
        const unsigned alpha = static_cast<unsigned>(haze * 255.0F);
        wall_ink = mix_color_rgb(wall_ink, nav_map_ground, alpha);
        roof_ink = mix_color_rgb(roof_ink, nav_map_ground, alpha);
        const std::uint16_t wall = canvas_pixel(wall_ink);
        // 背光侧再压 7%（文档 §4.4），让四棱柱在平面上有体积感。
        const std::uint16_t wall_dark = canvas_pixel(
            mix_color_rgb(wall_ink, LV_COLOR_MAKE(0x00, 0x00, 0x00), 18));
        const std::uint16_t roof = canvas_pixel(roof_ink);
        const float rise = building_roof_offset(
            poly, ui.nav_building_spans[footprint].building_class);
        for_each_wall_triangle(
            poly, rise,
            [wall, wall_dark](const lv_point_precise_t &a,
                              const lv_point_precise_t &b,
                              const lv_point_precise_t &c, bool dark) {
                lv_point_precise_t triangle[3] = {a, b, c};
                canvas_triangle(triangle, dark ? wall_dark : wall, 255);
            });
        for(std::uint16_t t = 0; t < poly.triangle_index_count; t += 3) {
            lv_point_precise_t triangle[3];
            for(int corner = 0; corner < 3; ++corner) {
                triangle[corner] = poly.points[poly.triangles[t + corner]];
                triangle[corner].y -= rise;
            }
            canvas_triangle(triangle, roof, 255);
        }
    }
}

void map_render_geometry(bool opaque_land) {
    if(!nav_map_visible) return;

    if((nav_style_effective & 3) == 3) {
        const std::uint16_t map_background = canvas_pixel(nav_palette.map_background);
        const int first_y = std::max(canvas_min_y(), 130);
        const int last_y = std::min(canvas_max_y(), 322);
        for(int y = first_y; y <= last_y; ++y) {
            canvas_fill_span(y, 137, 329, map_background);
        }
    }

    const int band_min = canvas_min_y();
    const int band_max = canvas_max_y();
    const auto draw_background_roads = [&]() {
        for(int i = 0; i < geo_route_start; ++i) {
            const GeoSegment &segment = geo_segments[i];
            if(segment.y_max < band_min || segment.y_min > band_max) continue;
            canvas_capsule(segment.x0, segment.y0, segment.x1, segment.y1,
                           segment.radius, segment.color);
        }
    };
    // 3D：道路先贴地，建筑再以挤出体积压上来，才有街景的遮挡层次；
    // 2D 主题保持「建筑在下、道路在上」的原语义（见下方 else 分支）。
    if(nav_tile_3d) draw_background_roads();

    if(!nav_tile_3d && nav_buildings_visible &&
       ui.nav_building_footprint_count != 0) {
        const std::uint16_t background =
            canvas_pixel(lv_obj_get_style_bg_color(ui.screen, LV_PART_MAIN));
        const std::uint16_t land = canvas_pixel(nav_map_land);
        const unsigned mix = 140U;
        const std::uint16_t fill = opaque_land
            ? canvas_swapped(canvas_mix(canvas_swapped(background),
                                        canvas_swapped(land), mix))
            : land;
        const unsigned opa = opaque_land ? 255U : 140U;
        for(std::uint8_t footprint = 0;
            footprint < ui.nav_building_footprint_count; ++footprint) {
            const MapPolyline &poly = ui.nav_building_lines[footprint];
            if(poly.points == nullptr) continue;
            for(std::uint16_t i = 0; i < poly.triangle_index_count;
                i += 3) {
                lv_point_precise_t triangle[3];
                triangle[0] = poly.points[poly.triangles[i]];
                triangle[1] = poly.points[poly.triangles[i + 1]];
                triangle[2] = poly.points[poly.triangles[i + 2]];
                canvas_triangle(triangle, fill, opa);
            }
        }
    }

    if(nav_tile_3d) {
        // 主干道中线虚线：3D 透视下给出明确的车道指向，次干道不画。
        const std::uint16_t lane_ink = canvas_pixel(lv_color_hex(0x5A6878));
        for(int i = 0; i < geo_route_start; ++i) {
            const GeoSegment &segment = geo_segments[i];
            if(segment.radius < 4.5F) continue;
            if(segment.y_max < band_min || segment.y_min > band_max) continue;
            const float dx = segment.x1 - segment.x0;
            const float dy = segment.y1 - segment.y0;
            const float length = std::sqrt(dx * dx + dy * dy);
            if(length < 2.0F) continue;
            const float ux = dx / length;
            const float uy = dy / length;
            for(float t = 3.0F; t < length; t += 14.0F) {
                const float end = std::fmin(t + 7.0F, length);
                canvas_capsule(segment.x0 + ux * t, segment.y0 + uy * t,
                               segment.x0 + ux * end, segment.y0 + uy * end,
                               0.9F, lane_ink);
            }
        }
    } else {
        draw_background_roads();
    }
    // 3D：建筑改到路线之前画（12-17 用户反馈「画面路径和建筑物的关系不好」）。
    // 原来是建筑最后压上来，离线复现 map_render_geometry() 的绘制顺序实测有
    // ~9% 的路线像素被楼体盖成断线，而那些楼几乎都在路线之后（更远）——遮挡
    // 方向本身就不对。圆屏上路线是唯一必须连续可读的元素，所以让它压过楼体，
    // 空间关系改由接触阴影、背光侧墙压暗和随距离收窄的路宽来表达。
    if(nav_tile_3d && nav_buildings_visible &&
       ui.nav_building_footprint_count != 0) {
        render_3d_buildings();
    }
    // 路线整体按 nav_route_alpha 给定不透明度（12-18 用户「路径加 20% 透明度」
    // -> 两主题都取 204/255）。相邻段圆头重叠处若逐段混合会叠加出更亮的圆斑
    // （折点越多越明显），所以先画进 8 位覆盖掩码（重叠取 max），再整带统一混合
    // 一次。casing 与线身是两个颜色，必须各清各的掩码分别混合，否则会退化成
    // 单色；掩码只占 kBandRows 行，多清一次的成本比折点亮斑便宜。整幅画布
    // （非合成器回退路径）仍直接不透明绘制。
    const bool route_masked = geo_route_start < geo_segment_count &&
                              canvas_target.rows <= kBandRows;
    if(route_masked) {
        const int rows = canvas_target.rows;
        const int bounds[3] = {geo_route_start, geo_route_casing_end,
                               geo_segment_count};
        for(int pass = 0; pass + 1 < 3; ++pass) {
            const int from = bounds[pass];
            const int to = bounds[pass + 1];
            if(from >= to) continue;
            std::memset(route_mask, 0,
                        static_cast<std::size_t>(rows) * MOTO_UI_CANVAS_WIDTH);
            for(int r = 0; r < rows; ++r) {
                route_mask_min_x[r] = MOTO_UI_CANVAS_WIDTH;
                route_mask_max_x[r] = -1;
            }
            canvas_target.mask = route_mask;
            for(int i = from; i < to; ++i) {
                const GeoSegment &segment = geo_segments[i];
                if(segment.y_max < band_min || segment.y_min > band_max) continue;
                canvas_capsule(segment.x0, segment.y0, segment.x1, segment.y1,
                               segment.radius, segment.color);
            }
            canvas_target.mask = nullptr;
            const std::uint16_t ink = geo_segments[from].color;
            for(int r = 0; r < rows; ++r) {
                const int lo = route_mask_min_x[r];
                const int hi = route_mask_max_x[r];
                if(hi < lo) continue;
                const std::uint8_t *const mask_row =
                    route_mask + static_cast<std::size_t>(r) * MOTO_UI_CANVAS_WIDTH;
                const int y = band_min + r;
                for(int x = lo; x <= hi; ++x) {
                    const unsigned m = mask_row[x];
                    if(m != 0U) {
                        canvas_put(x, y, ink,
                                   (m * static_cast<unsigned>(nav_route_alpha) +
                                    127U) /
                                       255U);
                    }
                }
            }
        }
    } else {
        for(int i = geo_route_start; i < geo_segment_count; ++i) {
            const GeoSegment &segment = geo_segments[i];
            if(segment.y_max < band_min || segment.y_min > band_max) continue;
            canvas_capsule(segment.x0, segment.y0, segment.x1, segment.y1,
                           segment.radius, segment.color);
        }
    }

    // In compositor mode the rings are part of the background fill, which
    // already visits every pixel.
    if(!opaque_land) canvas_rings();
}

void map_canvas_render() {
    canvas_target.pixels = map_canvas.pixels;
    canvas_target.origin_y = 0;
    canvas_target.rows = MOTO_UI_CANVAS_HEIGHT;
    const std::uint16_t background =
        canvas_pixel(lv_obj_get_style_bg_color(ui.screen, LV_PART_MAIN));
    const std::uint32_t structure = map_canvas_structure();
    // 3D 主题不做增量擦除：天空/地面/地平线是整屏两段底色，按旧几何反擦无法
    // 复原这两段色带，直接整幅重画（canvas_fill 是 32 位字填充，代价可控）。
    const bool erasing = !nav_tile_3d && map_history.valid &&
                         structure == map_history.structure;
    if(erasing) {
        canvas_reset_ring_pixels(background);
        map_canvas_erase_previous(background);
    } else {
        canvas_fill(background);
    }
    map_history.valid = false;
    if(!nav_map_visible) return;
    if(nav_tile_3d) canvas_3d_backdrop();

    geo_collect();
    map_render_geometry(false);

    map_history.road_point_count = ui.nav_road_point_count;
    map_history.route_point_count = ui.nav_route_point_count;
    std::memcpy(map_history.road, ui.nav_road_points,
                sizeof(lv_point_precise_t) * ui.nav_road_point_count);
    std::memcpy(map_history.route, ui.nav_route_points,
                sizeof(lv_point_precise_t) * ui.nav_route_point_count);
    std::memcpy(map_history.building, ui.nav_building_points,
                sizeof(map_history.building));
    map_history.structure = structure;
    map_history.valid = true;
}

void map_canvas_draw(lv_layer_t *layer) {
    lv_draw_image_dsc_t image;
    lv_draw_image_dsc_init(&image);
    image.src = &map_canvas.dsc;
    image.opa = LV_OPA_COVER;
    const lv_area_t coords = {0, 0, MOTO_UI_CANVAS_WIDTH - 1,
                              MOTO_UI_CANVAS_HEIGHT - 1};
    lv_draw_image(layer, &image, &coords);
}
#endif  // ESP_PLATFORM

// 3D 主题的几何辅助：画布栅格路径和 LVGL 矢量回退路径都要用，所以放在 ESP
// 条件编译之外（只有 nav_tile_3d 为真时才会被调用）。
int horizon_screen_y() {
    // 手动平移/缩放时地平线跟着画面一起走，和几何用的是同一组偏移。
    return k3dHorizonY + static_cast<int>(ui.map_pan_y + ui.map_ahead_y);
}

// One surface draws the whole street network, route and footprints. With a
// single object the renderer pays per-object setup once per frame instead of
// once per road per vertical strip, which was the dominant cost of a moving
// map.
void draw_map_surface(lv_event_t *event) {
    PROF_T0();
    if(lv_event_get_code(event) != LV_EVENT_DRAW_MAIN || !nav_map_visible) {
        return;
    }
#if defined(ESP_PLATFORM)
    // Rasterise into the persistent canvas and let LVGL blit it. If PSRAM is
    // exhausted, fall through to the LVGL vector path below.
    if(map_canvas_init()) {
        const std::int64_t raster_start = prof_now();
        const std::uint32_t structure = map_canvas_structure();
        const std::uint32_t signature = map_canvas_signature(structure);
        if(!map_canvas.rendered || signature != map_canvas.signature) {
            map_canvas_render();
            map_canvas.signature = signature;
            map_canvas.rendered = true;
            ++prof_map_renders;
        }
        prof_us[4] +=
            static_cast<std::uint64_t>(prof_now() - raster_start);
        map_canvas_draw(lv_event_get_layer(event));
        PROF_ADD(0);
        return;
    }
    ESP_LOGW("moto_ui", "map canvas allocation failed; using vector map");
#endif
    lv_layer_t *layer = lv_event_get_layer(event);
    lv_obj_t *object = lv_event_get_target_obj(event);
    lv_area_t object_area;
    lv_obj_get_coords(object, &object_area);

    if((nav_style_effective & 3) == 3) {
        lv_draw_rect_dsc_t map_background;
        lv_draw_rect_dsc_init(&map_background);
        map_background.radius = LV_RADIUS_CIRCLE;
        map_background.bg_color = nav_palette.map_background;
        map_background.bg_opa = LV_OPA_COVER;
        map_background.border_opa = LV_OPA_TRANSP;
        const lv_area_t circle{137,130,329,322};
        lv_draw_rect(layer, &map_background, &circle);
    }

    if(nav_tile_3d) {
        // 3D 主题：天空 / 地平线 / 地面两段底色，几何由 map_point() 的透视投影
        // 直接给出，这里只负责铺底。
        lv_draw_rect_dsc_t band;
        lv_draw_rect_dsc_init(&band);
        band.radius = 0;
        band.bg_opa = LV_OPA_COVER;
        band.border_opa = LV_OPA_TRANSP;
        const int horizon = horizon_screen_y();
        band.bg_color = nav_map_sky;
        lv_area_t sky{object_area.x1, object_area.y1, object_area.x2, horizon - 1};
        if(sky.y2 >= sky.y1) lv_draw_rect(layer, &band, &sky);
        band.bg_color = nav_map_ground;
        lv_area_t ground{object_area.x1, horizon + 1, object_area.x2,
                         object_area.y2};
        if(ground.y2 >= ground.y1) lv_draw_rect(layer, &band, &ground);
        band.bg_color = lv_color_mix(nav_map_road, nav_map_ground, LV_OPA_30);
        lv_area_t line{object_area.x1, horizon, object_area.x2, horizon};
        lv_draw_rect(layer, &band, &line);
    }

    // Footprints are a translucent land wash with no outline, matching the
    // phone mirror. 3D 主题改成「侧墙 + 抬升后的顶面」，和不透明地面一起
    // 给出体积感。
    if(ui.nav_building_footprint_count != 0) {
        lv_draw_triangle_dsc_t fill;
        lv_draw_triangle_dsc_init(&fill);
        fill.color = nav_map_land;
        fill.opa = 140;
        for(std::uint8_t footprint = 0;
            footprint < ui.nav_building_footprint_count; ++footprint) {
            const MapPolyline &poly = ui.nav_building_lines[footprint];
            const float rise = building_roof_offset(
                poly, ui.nav_building_spans[footprint].building_class);
            if(nav_tile_3d) {
                lv_color_t wall_color = nav_map_building_wall;
                lv_color_t roof_color = nav_map_building_roof;
                const lv_color_t wall_dark = mix_color_rgb(
                    wall_color, LV_COLOR_MAKE(0x00, 0x00, 0x00), 18);
                fill.opa = LV_OPA_COVER;
                for_each_wall_triangle(
                    poly, rise,
                    [&fill, &layer, &object_area, wall_color, wall_dark](
                        const lv_point_precise_t &a,
                        const lv_point_precise_t &b,
                        const lv_point_precise_t &c, bool dark) {
                        fill.color = dark ? wall_dark : wall_color;
                        const lv_point_precise_t corners[3] = {a, b, c};
                        for(int corner = 0; corner < 3; ++corner) {
                            fill.p[corner] = corners[corner];
                            fill.p[corner].x += object_area.x1;
                            fill.p[corner].y += object_area.y1;
                        }
                        lv_draw_triangle(layer, &fill);
                    });
                fill.color = roof_color;
            }
            for(std::uint16_t i = 0; i < poly.triangle_index_count; i += 3) {
                for(int corner = 0; corner < 3; ++corner) {
                    fill.p[corner] = poly.points[poly.triangles[i + corner]];
                    fill.p[corner].x += object_area.x1;
                    fill.p[corner].y += object_area.y1 - rise;
                }
                lv_draw_triangle(layer, &fill);
            }
        }
    }

    // Submit one draw task per polyline instead of one per segment. LVGL copies
    // the point array and rasterises the same segments, but the per-task area
    // setup and clipping that dominated the 40 Hz moving map disappear.
    static lv_point_precise_t map_draw_points[MOTO_UI_ROAD_POINT_CAPACITY];
    if(ui.nav_road_polyline_count != 0 && ui.nav_road_point_count >= 2) {
        for(std::uint8_t polyline = 0;
            polyline < ui.nav_road_polyline_count; ++polyline) {
            const moto_ui_polyline_span_t span = ui.nav_road_spans[polyline];
            if(span.point_count < 2) continue;
            const bool major = span.road_class <= 2U;
            const std::uint16_t first = span.first_point_index;
            const std::uint16_t last = static_cast<std::uint16_t>(
                std::min<int>(first + span.point_count, ui.nav_road_point_count));
            if(last <= first + 1) continue;
            if(nav_tile_3d) {
                // LVGL 回退也逐段按中点深度收窄，不能退成整张图同一笔宽。
                for(std::uint16_t i = first + 1; i < last; ++i) {
                    map_draw_points[0] = ui.nav_road_points[i - 1];
                    map_draw_points[1] = ui.nav_road_points[i];
                    map_draw_points[0].x += object_area.x1;
                    map_draw_points[0].y += object_area.y1;
                    map_draw_points[1].x += object_area.x1;
                    map_draw_points[1].y += object_area.y1;
                    const float mid_y = 0.5F *
                        (static_cast<float>(ui.nav_road_points[i - 1].y) +
                         static_cast<float>(ui.nav_road_points[i].y));
                    const float base = major ? nav_road_major_px : nav_road_minor_px;
                    const float scale = std::clamp(
                        perspective_scale_at(mid_y), 0.30F, 1.15F);
                    lv_draw_line_dsc_t line;
                    lv_draw_line_dsc_init(&line);
                    line.base.layer = layer;
                    line.color = major ? nav_map_road_major : nav_map_road;
                    line.width = std::max(1, static_cast<int>(std::lround(base * scale)));
                    line.round_start = 1;
                    line.round_end = 1;
                    line.points = map_draw_points;
                    line.point_cnt = 2;
                    draw_map_line(layer, line);
                }
                continue;
            }
            const std::uint16_t count =
                static_cast<std::uint16_t>(last - first);
            for(std::uint16_t i = 0; i < count; ++i) {
                map_draw_points[i] = ui.nav_road_points[first + i];
                map_draw_points[i].x += object_area.x1;
                map_draw_points[i].y += object_area.y1;
            }
            lv_draw_line_dsc_t line;
            lv_draw_line_dsc_init(&line);
            line.base.layer = layer;
            line.color = major ? nav_map_road_major : nav_map_road;
            line.width = std::max(1, static_cast<int>(std::lround(
                major ? nav_road_major_px : nav_road_minor_px)));
            line.round_start = 1;
            line.round_end = 1;
            line.points = map_draw_points;
            line.point_cnt = count;
            draw_map_line(layer, line);
        }
    }

    if(ui.nav_route_point_count >= 2) {
        for(std::uint8_t i = 0; i < ui.nav_route_point_count; ++i) {
            map_draw_points[i] = ui.nav_route_points[i];
            map_draw_points[i].x += object_area.x1;
            map_draw_points[i].y += object_area.y1;
        }
        const auto draw_route = [&](lv_color_t color, int width) {
            lv_draw_line_dsc_t line;
            lv_draw_line_dsc_init(&line);
            line.base.layer = layer;
            line.color = color;
            line.width = width;
            line.round_start = 1;
            line.round_end = 1;
            line.points = map_draw_points;
            line.point_cnt = ui.nav_route_point_count;
            draw_map_line(layer, line);
        };
        draw_route(nav_route_shadow_ink, nav_route_shadow_width);
        draw_route(nav_route_ink, nav_route_width);
    }

    // Recessed-glass edge: four concentric anti-aliased borders approximate a
    // soft inner shadow around the bezel. Cheaper than a baked full-screen
    // mask and gives the flat map a little depth.
    for(int band = 0; band < 4; ++band) {
        lv_draw_rect_dsc_t shade;
        lv_draw_rect_dsc_init(&shade);
        shade.bg_opa = LV_OPA_TRANSP;
        shade.border_color = lv_color_black();
        shade.border_opa = static_cast<lv_opa_t>(26 - band * 6);
        shade.border_width = px(5);
        shade.radius = px(233) - band * px(4);
        lv_area_t ring = object_area;
        const int inset = band * px(4);
        ring.x1 += inset;
        ring.y1 += inset;
        ring.x2 -= inset;
        ring.y2 -= inset;
        lv_draw_rect(layer, &shade, &ring);
    }
    PROF_ADD(0);
}

lv_obj_t *create_map_polyline(lv_obj_t *parent, MapPolyline &polyline) {
    lv_obj_t *object = lv_obj_create(parent);
    lv_obj_remove_style_all(object);
    lv_obj_remove_flag(object, LV_OBJ_FLAG_SCROLLABLE);
    lv_obj_remove_flag(object, LV_OBJ_FLAG_CLICKABLE);
    lv_obj_set_user_data(object, &polyline);
    lv_obj_add_event_cb(object, draw_map_polyline, LV_EVENT_ALL, &polyline);
    return object;
}

void set_map_polyline_points(lv_obj_t *object, const lv_point_precise_t *points,
                            std::uint16_t count) {
    auto *polyline = static_cast<MapPolyline *>(lv_obj_get_user_data(object));
    polyline->points = points;
    polyline->count = count;
    lv_obj_invalidate(object);
}

// The classic HUD (shared/nav_classic, 墨黑/3D 夜 references) draws the rider
// arrow at native (233, 308). The presenter still projects geometry into the
// legacy 360-unit frame (rider at px(196) = 253.7), so re-anchor the whole
// scene onto the classic arrow; otherwise the route floats ~54px above it.
constexpr int kClassicRiderX = 233;
constexpr int kClassicRiderY = 308;

struct GroundProjection {
    float x;
    float y;
    float scale;  // 该点处的横向像素缩放（1 = 与 2D 主图同比例）
};

// 把一张 2D 主图的地面坐标投到 3D 相机里：输入是 presenter 给出的屏幕坐标
// （车头为原点，单位就是像素），先按现有平移/旋转/缩放变换成「车头坐标系」的
// 前向/横向距离，再过一遍针孔相机。
GroundProjection project_ground(float x, float y) {
    const float dx = x - static_cast<float>(px(180));
    const float dy = y - static_cast<float>(px(196));
    const float right = dx * ui.map_cos - dy * ui.map_sin;
    const float forward = -(dx * ui.map_sin + dy * ui.map_cos);
    const float z = forward + k3dCameraBack;
    // 相机后方的点没有成像，夹一个极小深度把它们推到屏幕下方由绘制层裁掉。
    const float depth = std::max(z * k3dCosPitch + k3dCameraHeight * k3dSinPitch,
                                 6.0F);
    const float sy_rel =
        k3dFocal * (k3dCameraHeight * k3dCosPitch - z * k3dSinPitch) / depth;
    GroundProjection out{};
    out.x = static_cast<float>(kClassicRiderX) + static_cast<float>(ui.map_pan_x) +
            k3dFocal * right / depth;
    out.y = static_cast<float>(kClassicRiderY) + static_cast<float>(ui.map_pan_y) +
            static_cast<float>(ui.map_ahead_y) + (sy_rel - k3dRiderSy);
    out.scale = k3dFocal / depth;
    return out;
}

// 屏幕 y → 深度缩放的反函数（无滚转时屏幕 y 只由前向距离决定），用来给道路
// 取随距离收窄的线宽、给建筑算随距离缩短的侧墙高度。
float perspective_scale_at(float sy) {
    // u = f·(h·cosθ − z·sinθ)/(z·cosθ + h·sinθ) 平移回投影中心后反解 z。
    const float u = (sy - static_cast<float>(kClassicRiderY) +
                     (k3dCameraHeight * k3dCosPitch - k3dCameraBack * k3dSinPitch)) /
                    k3dFocal;
    const float denom = u * k3dCosPitch + k3dSinPitch;
    if(denom <= 0.02F) return 0.0F;
    const float z = k3dCameraHeight * (k3dCosPitch - u * k3dSinPitch) / denom;
    const float depth = std::max(z * k3dCosPitch + k3dCameraHeight * k3dSinPitch,
                                 6.0F);
    return k3dFocal / depth;
}

lv_point_precise_t map_point(float x, float y) {
    if(nav_tile_3d) {
        const GroundProjection projected = project_ground(x, y);
        const float horizon = static_cast<float>(horizon_screen_y()) + 1.0F;
        return {
            static_cast<lv_value_precise_t>(
                std::lround(std::clamp(projected.x, -2'000.0F, 2'000.0F))),
            static_cast<lv_value_precise_t>(
                std::lround(std::clamp(projected.y, horizon, 1'400.0F)))
        };
    }
    const float dx = x - px(180), dy = y - px(196);
    return {
        static_cast<lv_value_precise_t>(std::lround(kClassicRiderX + ui.map_pan_x +
                                         dx * ui.map_cos - dy * ui.map_sin)),
        static_cast<lv_value_precise_t>(std::lround(kClassicRiderY + ui.map_pan_y + ui.map_ahead_y +
                                         dx * ui.map_sin + dy * ui.map_cos))
    };
}

// Pick up to three named streets from the current window, anchored at the
// point closest to the rider. Names are deduplicated so a long road split into
// several polylines still produces one label.
void rebuild_road_labels() {
    ui.nav_road_label_count = 0;
    for(std::uint8_t label = 0; label < 3; ++label) {
        if(ui.nav_road_name_labels[label])
            lv_obj_add_flag(ui.nav_road_name_labels[label], LV_OBJ_FLAG_HIDDEN);
    }
    if(ui.nav_road_point_count < 2 || ui.nav_road_polyline_count == 0) return;
    char used[3][32]{};
    float chosen_x[3]{};
    float chosen_y[3]{};
    const float focus_x = px(180), focus_y = px(196);
    for(std::uint8_t span_index = 0;
        span_index < ui.nav_road_polyline_count &&
        ui.nav_road_label_count < 3; ++span_index) {
        const moto_ui_polyline_span_t &span = ui.nav_road_spans[span_index];
        if(span.name[0] == '\0' || span.point_count < 2) continue;
        // The bottom banner already shows the current road; don't repeat the
        // same name on the map as a second, overlapping label.
        const char *banner =
            ui.nav_street ? lv_label_get_text(ui.nav_street) : nullptr;
        if(banner != nullptr && banner[0] != '\0' &&
           std::strcmp(banner, span.name) == 0) continue;
        bool duplicate = false;
        for(std::uint8_t i = 0; i < ui.nav_road_label_count; ++i)
            duplicate = duplicate || std::strcmp(used[i], span.name) == 0;
        if(duplicate) continue;
        float best = std::numeric_limits<float>::max();
        float anchor_x = focus_x;
        float anchor_y = focus_y;
        for(std::uint8_t index = 1; index < span.point_count; ++index) {
            const std::uint16_t start_index =
                static_cast<std::uint16_t>(span.first_point_index + index - 1);
            const std::uint16_t end_index = static_cast<std::uint16_t>(start_index + 1);
            if(end_index >= ui.nav_road_point_count) break;
            const float ax = ui.nav_road_x[start_index] - focus_x;
            const float ay = ui.nav_road_y[start_index] - focus_y;
            const float bx = ui.nav_road_x[end_index] - focus_x;
            const float by = ui.nav_road_y[end_index] - focus_y;
            const float dx = bx - ax;
            const float dy = by - ay;
            const float length_squared = dx * dx + dy * dy;
            const float t = length_squared == 0
                ? 0
                : std::clamp(-(ax * dx + ay * dy) / length_squared, 0.0F, 1.0F);
            const float closest_x = ax + t * dx;
            const float closest_y = ay + t * dy;
            const float distance = closest_x * closest_x + closest_y * closest_y;
            if(distance < best) {
                best = distance;
                anchor_x = focus_x + closest_x;
                anchor_y = focus_y + closest_y;
            }
        }
        // Anything farther than half the canvas is not a readable neighbour.
        if(best > px(185) * px(185)) continue;
        // Skip labels that would sit on top of an already chosen name. Two
        // parallel or crossing streets often share almost the same anchor.
        bool collides = false;
        for(std::uint8_t i = 0; i < ui.nav_road_label_count; ++i) {
            collides = collides ||
                (std::abs(anchor_x - chosen_x[i]) < px(110) &&
                 std::abs(anchor_y - chosen_y[i]) < px(30));
        }
        if(collides) continue;
        const std::uint8_t label = ui.nav_road_label_count++;
        ui.nav_road_label_span[label] = span_index;
        ui.nav_road_label_x[label] = anchor_x;
        ui.nav_road_label_y[label] = anchor_y;
        chosen_x[label] = anchor_x;
        chosen_y[label] = anchor_y;
        std::snprintf(used[label], sizeof(used[label]), "%s", span.name);
    }
}

void position_road_labels() {
    // 路名显隐加迟滞：只用一个半径阈值时，标签随车移动在阈值附近来回越界，
    // 每来一帧手机数据就「冒出来 / 消失」一次，看上去就是画面隔几秒跳一下。
    const float limit_show = px(193);
    const float limit_hide = px(217);
    // 经典 HUD 下把路网名称作为 60% 白的轻量标注显示在地图上；未启用经典
    // HUD（旧主题）时保持隐藏。
    const bool map_hidden = classic_root == nullptr;
    static std::uint8_t road_label_visible[3] = {0, 0, 0};
    struct LabelRect { int32_t x1, y1, x2, y2; };
    LabelRect placed[3]{};
    std::uint8_t placed_count = 0;
    for(std::uint8_t label = 0; label < 3; ++label) {
        lv_obj_t *object = ui.nav_road_name_labels[label];
        if(!object) continue;
        if(map_hidden || label >= ui.nav_road_label_count) {
            road_label_visible[label] = 0;
            lv_obj_add_flag(object, LV_OBJ_FLAG_HIDDEN);
            continue;
        }
        const moto_ui_polyline_span_t &span =
            ui.nav_road_spans[ui.nav_road_label_span[label]];
        if(lv_label_get_text(object)[0] == '\0' ||
           std::strcmp(lv_label_get_text(object), span.name) != 0) {
            lv_label_set_text(object, span.name);
            lv_obj_update_layout(object);
        }
        const auto [x, y] = map_point(ui.nav_road_label_x[label],
                                      ui.nav_road_label_y[label]);
        const float dx = x - px(233), dy = y - px(233);
        const float radius2 = dx * dx + dy * dy;
        const float threshold = road_label_visible[label] ? limit_hide : limit_show;
        if(radius2 > threshold * threshold) {
            road_label_visible[label] = 0;
            lv_obj_add_flag(object, LV_OBJ_FLAG_HIDDEN);
            continue;
        }
        road_label_visible[label] = 1;
        lv_obj_remove_flag(object, LV_OBJ_FLAG_HIDDEN);
        const int32_t width = lv_obj_get_width(object);
        const int32_t height = lv_obj_get_height(object);
        // Scale around the label centre so the enlarged text stays anchored
        // where it was measured. 320/256 = 1.25×: about 30px Latin and 20px
        // CJK, one notch larger than the raw 24px/16px font pair.
        constexpr int32_t scale = 320;
        lv_obj_set_style_transform_scale(object, scale, 0);
        lv_obj_set_style_transform_pivot_x(object, width / 2, 0);
        lv_obj_set_style_transform_pivot_y(object, height / 2, 0);
        // Sit clearly above the road; the label is about 45 px tall.
        int32_t label_y = static_cast<int32_t>(y) - height / 2 - px(14);
        if(label_y < px(6)) {
            label_y = static_cast<int32_t>(y) + height / 2 + px(14);
        }
        const int32_t visual_width = width * scale / 256;
        const int32_t visual_height = height * scale / 256;
        const int32_t left = static_cast<int32_t>(x) - visual_width / 2;
        const int32_t top = label_y + height / 2 - visual_height / 2;
        // Keep clear of the bottom street-name banner and remaining-time pill.
        if(top + visual_height > px(262)) {
            lv_obj_add_flag(object, LV_OBJ_FLAG_HIDDEN);
            continue;
        }
        // Use the real rendered size to reject overlapping names; long street
        // names are much wider than their anchor spacing suggests.
        bool overlaps = false;
        for(std::uint8_t i = 0; i < placed_count; ++i) {
            overlaps = overlaps ||
                !(left + visual_width < placed[i].x1 ||
                  left > placed[i].x2 ||
                  top + visual_height < placed[i].y1 ||
                  top > placed[i].y2);
        }
        if(overlaps) {
            lv_obj_add_flag(object, LV_OBJ_FLAG_HIDDEN);
            continue;
        }
        placed[placed_count++] = {
            left, top, left + visual_width, top + visual_height};
        lv_obj_set_pos(object, static_cast<int32_t>(x) - width / 2, label_y);
    }
}

bool apply_route_geometry_frame(bool rebind_lines = true) {
    if(ui.nav_route_point_count < 2) return false;
    bool pixels_changed = false;
    for(std::uint8_t i = 0; i < ui.nav_route_point_count; ++i) {
        const auto [x, y] = map_point(ui.nav_route_x[i], ui.nav_route_y[i]);
        pixels_changed = pixels_changed || ui.nav_route_points[i].x != x ||
                         ui.nav_route_points[i].y != y;
        ui.nav_route_points[i] = {x, y};
    }
    return pixels_changed || rebind_lines;
}

bool apply_road_geometry_frame(bool rebind_lines = true) {
    if(ui.nav_road_point_count < 2 || ui.nav_road_polyline_count == 0) {
        return false;
    }
    bool pixels_changed = false;
    for(std::uint8_t i = 0; i < ui.nav_road_point_count; ++i) {
        const auto [x, y] = map_point(ui.nav_road_x[i], ui.nav_road_y[i]);
        pixels_changed = pixels_changed || ui.nav_road_points[i].x != x ||
                         ui.nav_road_points[i].y != y;
        ui.nav_road_points[i] = {x, y};
    }
    if(rebind_lines) {
        for(std::uint8_t i = 0; i < ui.nav_road_polyline_count; ++i) {
            const moto_ui_polyline_span_t span = ui.nav_road_spans[i];
            ui.nav_road_lines[i].points =
                &ui.nav_road_points[span.first_point_index];
            ui.nav_road_lines[i].count = span.point_count;
        }
    }
    return pixels_changed || rebind_lines;
}

// Ear clipping preserves L/U-shaped footprints. Compute topology only when
// the map window changes; rotate the same vertices with the existing motion
// interpolation. Degenerate rings keep their outline instead of a fake fill.
std::uint16_t triangulate_footprint(const lv_point_precise_t *points,
                                   std::uint8_t count, std::uint8_t *output) {
    std::uint8_t remaining[MOTO_UI_BUILDING_POINT_CAPACITY];
    const auto cross = [&](std::uint8_t a, std::uint8_t b, std::uint8_t c) {
        const auto x = static_cast<std::int64_t>(points[b].x - points[a].x);
        const auto y = static_cast<std::int64_t>(points[b].y - points[a].y);
        return x * (points[c].y - points[a].y) - y * (points[c].x - points[a].x);
    };
    std::int64_t area = 0;
    for(std::uint8_t i = 0; i < count; ++i) {
        remaining[i] = i;
        area += cross(0, i, static_cast<std::uint8_t>((i + 1) % count));
    }
    if(area == 0) return 0;
    const int winding = area > 0 ? 1 : -1;
    std::uint16_t written = 0;
    for(int length = count; length >= 3;) {
        bool found = false;
        for(int i = 0; i < length; ++i) {
            const auto a = remaining[(i + length - 1) % length];
            const auto b = remaining[i];
            const auto c = remaining[(i + 1) % length];
            const auto turn = winding * cross(a, b, c);
            if(turn < 0) continue;
            if(turn != 0) {
                bool contains_vertex = false;
                for(int k = 0; k < length; ++k) {
                    const auto q = remaining[k];
                    if(q == a || q == b || q == c) continue;
                    if(winding * cross(a, b, q) >= 0 && winding * cross(b, c, q) >= 0 &&
                       winding * cross(c, a, q) >= 0) {
                        contains_vertex = true;
                        break;
                    }
                }
                if(contains_vertex) continue;
                output[written++] = a;
                output[written++] = b;
                output[written++] = c;
            }
            for(int j = i + 1; j < length; ++j) remaining[j - 1] = remaining[j];
            --length;
            found = true;
            break;
        }
        if(!found) return 0;
    }
    return written;
}

bool apply_building_geometry_frame(bool rebind_lines = true) {
    if(ui.nav_building_point_count < 3 ||
       ui.nav_building_footprint_count == 0) return false;
    bool pixels_changed = false;
    std::size_t packed_index = 0;
    std::size_t triangle_offset = 0;
    for(std::uint8_t footprint_index = 0;
        footprint_index < ui.nav_building_footprint_count;
        ++footprint_index) {
        const moto_ui_building_span_t span =
            ui.nav_building_spans[footprint_index];
        for(std::uint8_t point_index = 0; point_index < span.point_count;
            ++point_index) {
            const std::size_t source = span.first_point_index + point_index;
            const auto [x, y] = map_point(ui.nav_building_x[source], ui.nav_building_y[source]);
            pixels_changed = pixels_changed ||
                ui.nav_building_points[packed_index].x != x ||
                ui.nav_building_points[packed_index].y != y;
            ui.nav_building_points[packed_index++] = {x, y};
        }
        // BLE omits the duplicate closing point; LVGL needs it explicitly.
        const auto closing =
            ui.nav_building_points[packed_index - span.point_count];
        pixels_changed = pixels_changed ||
            ui.nav_building_points[packed_index].x != closing.x ||
            ui.nav_building_points[packed_index].y != closing.y;
        ui.nav_building_points[packed_index] = closing;
        if(rebind_lines) {
            const auto *points = &ui.nav_building_points[packed_index - span.point_count];
            auto &outline = ui.nav_building_lines[footprint_index];
            auto *triangles = &ui.nav_building_triangles[triangle_offset];
            outline.triangles = triangles;
            outline.triangle_index_count = triangulate_footprint(points, span.point_count, triangles);
            triangle_offset += outline.triangle_index_count;
            outline.points = points;
            outline.count = static_cast<std::uint16_t>(span.point_count + 1U);
        }
        ++packed_index;
    }
    return pixels_changed || rebind_lines;
}

void apply_map_view() {
    const float zoom = ui.map_follow_scale * ui.map_overview_scale *
                       std::exp2(ui.map_zoom_step * 0.5F);
    const float angle = ui.map_angle * static_cast<float>(kPi / 1800.0);
    ui.map_cos = zoom * std::cos(angle);
    ui.map_sin = zoom * std::sin(angle);
    apply_building_geometry_frame(false);
    apply_road_geometry_frame(false);
    apply_route_geometry_frame(false);
    // Marker centre must land on the route's rider point, which map_point()
    // now re-anchors onto the classic HUD's native (233, 308).
    lv_obj_set_pos(ui.nav_marker,
                   kClassicRiderX - lv_obj_get_width(ui.nav_marker) / 2 +
                       ui.map_pan_x,
                   kClassicRiderY - lv_obj_get_height(ui.nav_marker) / 2 +
                       ui.map_pan_y + ui.map_ahead_y);
    lv_obj_set_style_transform_rotation(ui.nav_marker, ui.map_angle, 0);
    position_road_labels();
    lv_obj_invalidate(ui.nav_map);
}

void reset_map_view() {
    ui.map_pan_x = ui.map_pan_y = ui.map_angle = ui.map_zoom_step = 0;
    ui.map_overview = false;
    apply_map_view();
}

/// Zooms out to show the surrounding route network, or returns to the close
/// follow view. The state is independent of the manual pan/zoom gesture so it
/// is not cancelled by the idle reset.
void toggle_map_overview() {
    ui.map_overview = !ui.map_overview;
    ui.map_pan_x = ui.map_pan_y = ui.map_angle = ui.map_zoom_step = 0;
    apply_map_view();
}
void constrain_map_pan(float zoom) {
    // Leave room to request roads outside the current scene. The limit is a
    // geographic radius, so zooming in does not shrink the browsable area.
    const float ppm = ui.map_projection.pixels_per_meter > 0
                        ? ui.map_projection.pixels_per_meter : 0.57F;
    const float radius = 1200.0F * ppm * zoom;
    const float distance = std::hypot(static_cast<float>(ui.map_pan_x),
                                      static_cast<float>(ui.map_pan_y));
    if(distance > radius) {
        ui.map_pan_x = std::lround(ui.map_pan_x * radius / distance);
        ui.map_pan_y = std::lround(ui.map_pan_y * radius / distance);
    }
}

void change_map_transform(float steps, int rotation) {
    const float new_steps = std::clamp(ui.map_zoom_step + steps, -4.0F, 4.0F);
    const float ratio = std::exp2((new_steps - ui.map_zoom_step) * 0.5F);
    const float angle = rotation * static_cast<float>(kPi / 1800.0);
    const float c = ratio * std::cos(angle), s = ratio * std::sin(angle);
    const int x = ui.map_pan_x, y = ui.map_pan_y;
    ui.map_pan_x = std::lround(c * x - s * y);
    ui.map_pan_y = std::lround(s * x + c * y);
    ui.map_zoom_step = new_steps;
    ui.map_angle = (ui.map_angle + rotation) % 3600;
    constrain_map_pan(ui.map_follow_scale * std::exp2(new_steps * 0.5F));
    apply_map_view();
}

void map_tap(lv_point_t point) {
    if(ui.tap_pending && lv_tick_elaps(ui.last_tap_ms) <= 550 &&
              std::abs(point.x - ui.last_tap.x) <= px(52) &&
              std::abs(point.y - ui.last_tap.y) <= px(52)) {
        ui.tap_pending = false;
        // Double-tap swaps between the close follow view and route overview.
        toggle_map_overview();
        return;
    } else {
        ui.last_tap = point;
        ui.last_tap_ms = lv_tick_get();
        ui.tap_pending = true;
        return;
    }
}

// Two real fingers zoom the road network around the map centre. LVGL's own
// pinch recognizer is fed from the CST9217 multi-touch samples, so no extra
// pointer device or firmware-side touch polling is needed.
void map_gesture_event(lv_event_t *event) {
#if LV_USE_GESTURE_RECOGNITION
    if(lv_event_get_gesture_type(event) != LV_INDEV_GESTURE_PINCH) return;
    const auto state = lv_event_get_gesture_state(event, LV_INDEV_GESTURE_PINCH);
    if(state == LV_INDEV_GESTURE_STATE_RECOGNIZED) {
        const float scale = lv_event_get_pinch_scale(event);
        if(!(scale > 0)) return;
        if(!ui.pinching) {
            ui.pinching = true;
            ui.pinch_last_scale = 1;
            ui.map_owns_touch = false;
            ui.tap_pending = false;
        }
        const float ratio = scale / ui.pinch_last_scale;
        if(ratio > 0.02F && std::abs(ratio - 1.0F) > 0.005F) {
            ui.pinch_last_scale = scale;
            change_map_transform(std::log2(ratio) * 2.0F, 0);
        }
    } else if(state == LV_INDEV_GESTURE_STATE_ENDED ||
              state == LV_INDEV_GESTURE_STATE_CANCELED) {
        ui.pinching = false;
        ui.pinch_last_scale = 1;
    }
#endif
}

void map_touch_event(lv_event_t *event) {
    const auto code = lv_event_get_code(event);
    auto *indev = lv_indev_active();
    if(code == LV_EVENT_PRESS_LOST || !indev || ui.nav_route_point_count < 2) {
        ui.map_owns_touch = false;
        ui.tap_pending = false;
        if(code == LV_EVENT_PRESS_LOST) ui.pinching = false;
        return;
    }
    lv_point_t point;
    lv_indev_get_point(indev, &point);
    if(code == LV_EVENT_PRESSED) {
        // A fresh touch always starts a new gesture, even if a previous pinch
        // end event was lost with the second finger.
        ui.pinching = false;
        ui.pinch_last_scale = 1;
        ui.map_owns_touch = true;
        ui.touch_started_ms = ui.map_activity_ms = lv_tick_get();
        ui.map_gesture = MapGesture::Pending;
        ui.touch_left_tap_zone = false;
        ui.touch_start = ui.touch_last = point;
        return;
    }
    if(ui.pinching) {
        ui.map_owns_touch = false;
        return;
    }
    if(!ui.map_owns_touch) return;
    const bool released = code == LV_EVENT_RELEASED;
    const int dx = point.x - ui.touch_start.x, dy = point.y - ui.touch_start.y;
    const int ax = std::abs(dx), ay = std::abs(dy);
    const int delta_x = point.x - ui.touch_last.x, delta_y = point.y - ui.touch_last.y;
    const auto elapsed = lv_tick_elaps(ui.touch_started_ms);
    ui.map_activity_ms = lv_tick_get();
    if(ui.map_gesture == MapGesture::Pending) {
        // 横幅可见时垂直滑动先删横幅（横幅在 overlay 层、收不到触摸）。
        if(notice_banner_active() && ay >= px(46) && ay > ax * 1.4F) {
            ui.map_owns_touch = ui.tap_pending = false;
            notice_banner_dismiss();
            return;
        }
        // Defer a horizontal drag briefly so a glove swipe can commit the page
        // without first shifting the map. The lower HUD also accepts slow swipes.
        const bool horizontal = ax > ay * 1.4F;
        const bool page_swipe = horizontal && ax >= px(50) &&
                                (elapsed <= 300 || ui.touch_start.y >= px(280));
        // 锁定时不能让地图自己的快捷翻页绕过 page_touch_event；step_page
        // 会等待本次触摸释放，连长按 2 秒进入车速页的出口也会被打断。
        if(page_swipe && !nav_lock_active()) {
            ui.map_owns_touch = ui.tap_pending = false;
            step_page(dx < 0, indev);
            return;
        }
        if(ax > px(9) || ay > px(9)) ui.touch_left_tap_zone = true;
        if(!ui.touch_left_tap_zone && elapsed >= 350 && ui.touch_start.y < px(280)) {
            ui.map_gesture = MapGesture::Hold;
            ui.tap_pending = false;
            ui.touch_last = point;
        } else if(ui.touch_left_tap_zone &&
                  (released || !horizontal || (elapsed > 300 && ui.touch_start.y < px(280)))) {
            ui.map_gesture = MapGesture::Pan;
            ui.tap_pending = false;
        }
    }
    if(ui.map_gesture == MapGesture::Hold && std::max(ax, ay) >= px(12))
        // 只有明显水平的拖动才判定为旋转；贴着对角线的缩放手势一旦分进
        // 旋转支路，delta_x*灵敏度 会把地图转过上百度假装“方向反了”。
        ui.map_gesture = ax >= ay * 1.3F ? MapGesture::Rotate
                                         : MapGesture::Zoom;

    if(ui.map_gesture == MapGesture::Pan) {
        if(delta_x || delta_y) {
            ui.map_pan_x += delta_x;
            ui.map_pan_y += delta_y;
            constrain_map_pan(ui.map_follow_scale * std::exp2(ui.map_zoom_step * 0.5F));
            apply_map_view();
        }
        ui.touch_last = point;
    } else if(ui.map_gesture == MapGesture::Zoom || ui.map_gesture == MapGesture::Rotate) {
        if(ui.map_gesture == MapGesture::Zoom && delta_y)
            change_map_transform(-static_cast<float>(delta_y) / px(50), 0);
        if(ui.map_gesture == MapGesture::Rotate && delta_x)
            change_map_transform(0, delta_x * 3);
        ui.touch_last = point;
    }
    if(released) {
        ui.map_owns_touch = false;
        if(!ui.touch_left_tap_zone && ui.map_gesture == MapGesture::Pending) map_tap(point);
    }
}

void install_map_touch(lv_obj_t *object) {
    lv_obj_add_flag(object, LV_OBJ_FLAG_PRESS_LOCK);
    for(auto code : {LV_EVENT_PRESSED, LV_EVENT_PRESSING, LV_EVENT_RELEASED, LV_EVENT_PRESS_LOST})
        lv_obj_add_event_cb(object, map_touch_event, code, nullptr);
    lv_obj_add_event_cb(object, map_gesture_event, LV_EVENT_GESTURE, nullptr);
}

bool manual_map_view() {
    return ui.map_pan_x || ui.map_pan_y || ui.map_angle || ui.map_zoom_step;
}

void update_phone_focus(bool browsing) {
    if(!ui.focus_callback || lv_tick_elaps(ui.focus_attempt_at) < 650) return;
    const auto& projection = ui.map_projection;
    const float norm = ui.map_cos * ui.map_cos + ui.map_sin * ui.map_sin;
    const float min_offset = 100.0F * projection.pixels_per_meter;
    const float offset2 = static_cast<float>(ui.map_pan_x) * ui.map_pan_x +
                          static_cast<float>(ui.map_pan_y) * ui.map_pan_y;
    if(!browsing || projection.pixels_per_meter <= 0 || offset2 < min_offset * min_offset * norm) {
        if(ui.phone_browsing) {
            ui.focus_attempt_at = lv_tick_get();
            if(ui.focus_callback(false, 0, 0, ui.focus_context)) ui.phone_browsing = false;
        }
        return;
    }
    std::int32_t latitude, longitude;
    if(!moto::ui::browse_point(projection, -ui.map_pan_x, -ui.map_pan_y,
                               ui.map_cos, ui.map_sin, latitude, longitude)) return;
    const float dx = (static_cast<double>(longitude) - ui.last_focus_longitude) *
                     projection.cos_latitude * 0.111195;
    const float dy = (static_cast<double>(latitude) - ui.last_focus_latitude) * 0.111195;
    if(ui.phone_browsing && dx * dx + dy * dy < 80.0F * 80.0F) return;
    ui.focus_attempt_at = lv_tick_get();
    if(ui.focus_callback(true, latitude, longitude, ui.focus_context)) {
        ui.phone_browsing = true;
        ui.last_focus_latitude = latitude;
        ui.last_focus_longitude = longitude;
    }
}

// 时间基准平滑：k = 1 - exp(-dt/τ)，τ 取旧“每帧固定比例”在 25ms 节奏下的
// 等效时间常数（0.18→126ms、0.15→144ms、0.39→51ms），远近景与跟随缩放再收
// 紧一点，让双击缩放约 0.35s 收敛，而不是被长帧拖成 0.7s 的连续整屏重投影。
constexpr float kOverviewTauMs = 90.0F;
constexpr float kFollowTauMs = 110.0F;
constexpr float kRouteTauMs = 51.0F;
constexpr float kAheadPxPerMs = 0.08F;  // 旧写法：每帧最多 2px / 25ms

inline float ease_alpha(float dt_ms, float tau_ms) {
    return 1.0F - std::exp(-dt_ms / tau_ms);
}

void update_follow_camera() {
    if(ui.page != MOTO_UI_PAGE_NAVIGATION) return;
    const float dt = static_cast<float>(ui.motion_dt_ms);
    const bool guiding = ui.nav_route_point_count >= 2;
    // Ease the overview zoom so a double-tap reads as a smooth map gesture.
    const float overview_target = ui.map_overview ? 0.45F : 1.0F;
    const float overview_delta = overview_target - ui.map_overview_scale;
    if(std::abs(overview_delta) > 0.002F) {
        if(ui.reduce_motion) ui.map_overview_scale = overview_target;
        else
            ui.map_overview_scale += overview_delta * ease_alpha(dt, kOverviewTauMs);
        apply_map_view();
    } else if(ui.map_overview_scale != overview_target) {
        ui.map_overview_scale = overview_target;
        apply_map_view();
    }
    if(manual_map_view() && (!guiding ||
       (!ui.map_owns_touch && lv_tick_elaps(ui.map_activity_ms) >= (ui.moving_fix ? 2500U : 8000U))))
        reset_map_view();
    update_phone_focus(guiding && manual_map_view());
    if(!guiding || manual_map_view() || ui.map_owns_touch) return;
    const int target_y = std::lround(MOTO_UI_CANVAS_HEIGHT * ui.follow_target.ahead);
    const float delta = ui.follow_target.scale - ui.map_follow_scale;
    if(std::abs(delta) < 0.001F && target_y == ui.map_ahead_y) return;
    if(ui.reduce_motion || std::abs(delta) < 0.01F) ui.map_follow_scale = ui.follow_target.scale;
    else ui.map_follow_scale += delta * ease_alpha(dt, kFollowTauMs);
    if(ui.reduce_motion) ui.map_ahead_y = target_y;
    else {
        const int cap = std::max(1, static_cast<int>(std::lround(dt * kAheadPxPerMs)));
        ui.map_ahead_y += std::clamp(target_y - ui.map_ahead_y, -cap, cap);
    }
    apply_map_view();
}

void route_motion_tick(lv_timer_t *) {
    // 先量出这一帧真实隔了多久：合成器一帧可能吃掉 30-40ms，定时器会被挤后，
    // 后面的所有平滑步进都按 dt 换算，动画时长才与帧率无关。上限 4 个周期，
    // 防止长时间停表（切页、断链）后一步跳到位。
    const std::uint32_t now = lv_tick_get();
    const std::uint32_t raw_dt =
        ui.motion_last_ms ? now - ui.motion_last_ms : kRouteMotionFrameMs;
    ui.motion_last_ms = now;
    ui.motion_dt_ms = std::min<std::uint32_t>(raw_dt, 4u * kRouteMotionFrameMs);
    update_follow_camera();
    if(ui.nav_route_target_count < 2 || ui.nav_route_point_count < 2) return;
    // τ=51ms 与旧的 0.39@25ms 等效，但步长跟着真实帧间隔走。
    // Screen coordinates need subpixel precision, not geographic doubles.
    // Float uses the ESP32-S3 FPU for every point in this 40 Hz hot loop.
    const float blend = ui.reduce_motion ? 1.0F
                                         : ease_alpha(static_cast<float>(ui.motion_dt_ms),
                                                      kRouteTauMs);
    bool route_moved = false;
    for(std::uint8_t i = 0; i < ui.nav_route_point_count; ++i) {
        const float dx = ui.nav_route_target_x[i] - ui.nav_route_x[i];
        const float dy = ui.nav_route_target_y[i] - ui.nav_route_y[i];
        if(std::abs(dx) < 0.08F && std::abs(dy) < 0.08F) {
            ui.nav_route_x[i] = ui.nav_route_target_x[i];
            ui.nav_route_y[i] = ui.nav_route_target_y[i];
            continue;
        }
        ui.nav_route_x[i] += dx * blend;
        ui.nav_route_y[i] += dy * blend;
        route_moved = true;
    }
    bool roads_moved = false;
    for(std::uint8_t i = 0; i < ui.nav_road_point_count; ++i) {
        const float dx = ui.nav_road_target_x[i] - ui.nav_road_x[i];
        const float dy = ui.nav_road_target_y[i] - ui.nav_road_y[i];
        if(std::abs(dx) < 0.08F && std::abs(dy) < 0.08F) {
            ui.nav_road_x[i] = ui.nav_road_target_x[i];
            ui.nav_road_y[i] = ui.nav_road_target_y[i];
            continue;
        }
        ui.nav_road_x[i] += dx * blend;
        ui.nav_road_y[i] += dy * blend;
        roads_moved = true;
    }
    bool buildings_moved = false;
    for(std::uint8_t i = 0; i < ui.nav_building_point_count; ++i) {
        const float dx = ui.nav_building_target_x[i] - ui.nav_building_x[i];
        const float dy = ui.nav_building_target_y[i] - ui.nav_building_y[i];
        if(std::abs(dx) < 0.08F && std::abs(dy) < 0.08F) {
            ui.nav_building_x[i] = ui.nav_building_target_x[i];
            ui.nav_building_y[i] = ui.nav_building_target_y[i];
            continue;
        }
        ui.nav_building_x[i] += dx * blend;
        ui.nav_building_y[i] += dy * blend;
        buildings_moved = true;
    }
    // The line objects retain pointers to the mutable point arrays. Ordinary
    // animation therefore only changes those arrays and invalidates the one
    // common map layer. Rebinding every road/building used to invalidate the
    // same 466x232 region dozens of times per frame.
    bool pixels_changed = false;
    if(buildings_moved) {
        pixels_changed = apply_building_geometry_frame(false) || pixels_changed;
    }
    if(roads_moved) {
        pixels_changed = apply_road_geometry_frame(false) || pixels_changed;
    }
    if(route_moved) {
        pixels_changed = apply_route_geometry_frame(false) || pixels_changed;
    }
    if(pixels_changed) lv_obj_invalidate(ui.nav_map);
}

void update_road_geometry(const moto_ui_state_t *state) {
    const std::uint8_t point_count = std::min<std::uint8_t>(
        state->road_point_count, MOTO_UI_ROAD_POINT_CAPACITY);
    const std::uint8_t polyline_count = std::min<std::uint8_t>(
        state->road_polyline_count, MOTO_UI_ROAD_POLYLINE_CAPACITY);
    if(point_count < 2 || polyline_count == 0) {
        ui.nav_road_point_count = 0;
        ui.nav_road_polyline_count = 0;
        ui.nav_road_scene_revision = state->map_scene_revision;
        rebuild_road_labels();
        lv_obj_invalidate(ui.nav_map_surface);
        return;
    }

    bool spans_changed =
        ui.nav_road_scene_revision != state->map_scene_revision ||
        ui.nav_road_point_count != point_count ||
        ui.nav_road_polyline_count != polyline_count;
    for(std::uint8_t i = 0; i < point_count; ++i) {
        ui.nav_road_target_x[i] = state->road_points[i].x;
        ui.nav_road_target_y[i] = state->road_points[i].y;
    }
    for(std::uint8_t i = 0; i < polyline_count; ++i) {
        const moto_ui_polyline_span_t next = state->road_polylines[i];
        spans_changed = spans_changed ||
                        ui.nav_road_spans[i].first_point_index !=
                            next.first_point_index ||
                        ui.nav_road_spans[i].point_count != next.point_count ||
                        ui.nav_road_spans[i].road_class != next.road_class;
        ui.nav_road_spans[i] = next;
    }

    // A wide point can move more than 96 px during a perfectly ordinary fast
    // yaw. Treating screen-space distance as a route replacement made the
    // whole map jump. Only topology/revision changes snap; motion interpolates.
    const bool snap = spans_changed || ui.reduce_motion;
    ui.nav_road_point_count = point_count;
    ui.nav_road_polyline_count = polyline_count;
    ui.nav_road_scene_revision = state->map_scene_revision;
    if(snap) {
        for(std::uint8_t i = 0; i < point_count; ++i) {
            ui.nav_road_x[i] = ui.nav_road_target_x[i];
            ui.nav_road_y[i] = ui.nav_road_target_y[i];
        }
    }
    if(spans_changed) {
        rebuild_road_labels();
    }
    if(snap) apply_road_geometry_frame();
    position_road_labels();
}


void update_building_geometry(const moto_ui_state_t *state) {
    const std::uint8_t point_count = std::min<std::uint8_t>(
        state->building_point_count, MOTO_UI_BUILDING_POINT_CAPACITY);
    const std::uint8_t footprint_count = std::min<std::uint8_t>(
        state->building_footprint_count,
        MOTO_UI_BUILDING_FOOTPRINT_CAPACITY);
    if(point_count < 3 || footprint_count == 0) {
        ui.nav_building_point_count = 0;
        ui.nav_building_footprint_count = 0;
        ui.nav_building_scene_revision = state->map_scene_revision;
        lv_obj_invalidate(ui.nav_map_surface);
        return;
    }

    bool spans_changed =
        ui.nav_building_scene_revision != state->map_scene_revision ||
        ui.nav_building_point_count != point_count ||
        ui.nav_building_footprint_count != footprint_count;
    for(std::uint8_t i = 0; i < point_count; ++i) {
        ui.nav_building_target_x[i] = state->building_points[i].x;
        ui.nav_building_target_y[i] = state->building_points[i].y;
    }
    for(std::uint8_t i = 0; i < footprint_count; ++i) {
        const moto_ui_building_span_t next = state->building_footprints[i];
        spans_changed = spans_changed ||
                        ui.nav_building_spans[i].first_point_index !=
                            next.first_point_index ||
                        ui.nav_building_spans[i].point_count !=
                            next.point_count ||
                        ui.nav_building_spans[i].building_class !=
                            next.building_class;
        ui.nav_building_spans[i] = next;
    }

    const bool snap = spans_changed || ui.reduce_motion;
    ui.nav_building_point_count = point_count;
    ui.nav_building_footprint_count = footprint_count;
    ui.nav_building_scene_revision = state->map_scene_revision;
    if(snap) {
        for(std::uint8_t i = 0; i < point_count; ++i) {
            ui.nav_building_x[i] = ui.nav_building_target_x[i];
            ui.nav_building_y[i] = ui.nav_building_target_y[i];
        }
    }
    if(spans_changed) {
        // The footprint fill colour follows the active palette through
        // nav_map_land; the single surface reads it at draw time.
        lv_obj_invalidate(ui.nav_map_surface);
    }
    if(snap) apply_building_geometry_frame();
}

void update_route_geometry(const moto_ui_state_t *state) {
    ui.map_projection = state->map_projection;
    const std::uint8_t count = std::min<std::uint8_t>(
        state->route_point_count, MOTO_UI_ROUTE_POINT_CAPACITY);
    if((count < 2 || state->route_identity != ui.nav_route_identity) &&
       (ui.map_pan_x || ui.map_pan_y || ui.map_angle || ui.map_zoom_step))
        reset_map_view();
    if(count < 2) {
        ui.nav_route_point_count = 0;
        ui.nav_route_target_count = 0;
        ui.nav_route_identity = state->route_identity;
        ui.nav_route_generation = state->route_generation;
        lv_obj_add_flag(ui.nav_marker, LV_OBJ_FLAG_HIDDEN);
        lv_obj_invalidate(ui.nav_map_surface);
        return;
    }

    for(std::uint8_t i = 0; i < count; ++i) {
        ui.nav_route_target_x[i] = state->route_points[i].x;
        ui.nav_route_target_y[i] = state->route_points[i].y;
    }

    // A new route or a wholesale reroute should appear immediately. Ordinary
    // GNSS/IMU updates are blended at 40 Hz so the road glides under the fixed
    // rider marker instead of jumping from one phone fix to the next.
    const bool snap = ui.nav_route_identity != state->route_identity ||
                      ui.nav_route_generation != state->route_generation ||
                      ui.nav_route_point_count != count || ui.reduce_motion;
    ui.nav_route_target_count = count;
    ui.nav_route_point_count = count;
    ui.nav_route_identity = state->route_identity;
    ui.nav_route_generation = state->route_generation;
    if(snap) {
        for(std::uint8_t i = 0; i < count; ++i) {
            ui.nav_route_x[i] = ui.nav_route_target_x[i];
            ui.nav_route_y[i] = ui.nav_route_target_y[i];
        }
    }

    if(!classic_root) lv_obj_remove_flag(ui.nav_marker, LV_OBJ_FLAG_HIDDEN);
    if(snap) apply_route_geometry_frame();
}

// Maneuver glyphs are authored in design units. One factor scales every
// coordinate and stroke so the whole prompt can grow uniformly. The hero
// glyph sits at design (59, 60) and uses 0.95x of the 110-unit geometry.
constexpr double kManeuverScale = 1.0;
constexpr int mg(double value) {
    return nd(static_cast<int>(value * kManeuverScale + 0.5));
}

lv_point_precise_t arrow_base(const lv_point_precise_t& previous,
                              const lv_point_precise_t& tip,
                              double head_length = mg(20.0)) {
    const double dx = static_cast<double>(tip.x - previous.x);
    const double dy = static_cast<double>(tip.y - previous.y);
    const double length = std::max(1.0, std::hypot(dx, dy));
    const double ux = dx / length;
    const double uy = dy / length;
    return {
        static_cast<lv_value_precise_t>(tip.x - ux * head_length),
        static_cast<lv_value_precise_t>(tip.y - uy * head_length),
    };
}

// Chevron head: two round-capped strokes meeting at the tip. The reference
// art uses an open, rounded head instead of a filled triangle, so the whole
// arrow keeps a soft silhouette with no sharp angles.
void draw_round_polyline(lv_layer_t *layer, lv_color_t color, lv_opa_t opa,
                         int width, const lv_point_precise_t *points,
                         int count);

void draw_arrowhead(lv_layer_t *layer, const lv_area_t& area,
                    const lv_point_precise_t& previous,
                    const lv_point_precise_t& tip, int width,
                    lv_color_t color, lv_opa_t opa = LV_OPA_COVER) {
    const double dx = static_cast<double>(tip.x - previous.x);
    const double dy = static_cast<double>(tip.y - previous.y);
    const double length = std::max(1.0, std::hypot(dx, dy));
    const double ux = dx / length;
    const double uy = dy / length;
    const auto base = arrow_base(previous, tip);
    const double wing = mg(18.0);
    const lv_point_precise_t wings[2] = {
        {static_cast<lv_value_precise_t>(base.x - uy * wing),
         static_cast<lv_value_precise_t>(base.y + ux * wing)},
        {static_cast<lv_value_precise_t>(base.x + uy * wing),
         static_cast<lv_value_precise_t>(base.y - ux * wing)},
    };
    // One three-point polyline (wing -> tip -> wing) lets the renderer round
    // the chevron's vertex the way the phone's StrokeStyle(lineJoin: .round)
    // does; two independent segments left a visible notch that read as a
    // deformed head.
    const lv_point_precise_t head_points[3] = {
        {static_cast<lv_value_precise_t>(area.x1 + wings[0].x),
         static_cast<lv_value_precise_t>(area.y1 + wings[0].y)},
        {static_cast<lv_value_precise_t>(area.x1 + tip.x),
         static_cast<lv_value_precise_t>(area.y1 + tip.y)},
        {static_cast<lv_value_precise_t>(area.x1 + wings[1].x),
         static_cast<lv_value_precise_t>(area.y1 + wings[1].y)},
    };
    draw_round_polyline(layer, color, opa, width, head_points, 3);
}

// Paints the maneuver glyph once. `grow` widens every stroke and expands the
// filled shapes so the same geometry can also be drawn as a soft shadow, and
// `opa` fades the whole glyph.

// LVGL only rounds the two ends of a multi-point line, so interior corners
// show miter notches. Stroking each segment with round caps reproduces the
// phone's lineJoin: .round and keeps the arrow solid at every bend.
void draw_round_polyline(lv_layer_t *layer, lv_color_t color, lv_opa_t opa,
                         int width, const lv_point_precise_t *points,
                         int count) {
    for(int i = 0; i + 1 < count; ++i) {
        lv_draw_line_dsc_t line;
        lv_draw_line_dsc_init(&line);
        line.color = color;
        line.opa = opa;
        line.width = width;
        line.round_start = 1;
        line.round_end = 1;
        line.p1 = points[i];
        line.p2 = points[i + 1];
        lv_draw_line(layer, &line);
    }
}

void draw_maneuver_glyph(lv_layer_t *layer, const lv_area_t& area,
                         lv_color_t color, int grow,
                         lv_opa_t opa = LV_OPA_COVER) {
    const int stroke = grow * 2;
    lv_point_precise_t points[8]{};
    int count = 0;
    switch(ui.nav_maneuver_type) {
        // Quarter-circle elbow: the bend is drawn as an arc instead of two
        // segments meeting at a corner, matching the reference's large,
        // softly rounded turn.
        case MOTO_MANEUVER_RIGHT:
        case MOTO_MANEUVER_LEFT: {
            const bool right = ui.nav_maneuver_type == MOTO_MANEUVER_RIGHT;
            const int width = mg(8.4) + stroke;
            constexpr double r = 15.0;
            const double stem_x = right ? 34.0 : 82.0;
            // Horizontal reach trimmed by one third versus the previous art.
            const double tip_x = right ? 81.3 : 34.7;
            const double center_x = right ? stem_x + r : stem_x - r;
            const double center_y = 42.0 + r;

            // Stem, quarter-circle elbow and arm are one polyline. Drawing the
            // elbow as a separate lv_draw_arc left a visible seam where the
            // arc ends met the straight strokes. Sampling the same quarter
            // circle into the shaft guarantees the corner is continuous.
            constexpr int kElbowSteps = 10;
            lv_point_precise_t path[kElbowSteps + 4]{};
            int path_count = 0;
            path[path_count++] = {
                static_cast<lv_value_precise_t>(area.x1 + mg(stem_x)),
                static_cast<lv_value_precise_t>(area.y1 + mg(80))};
            path[path_count++] = {
                static_cast<lv_value_precise_t>(area.x1 + mg(stem_x)),
                static_cast<lv_value_precise_t>(area.y1 + mg(center_y))};
            for(int step = 1; step <= kElbowSteps; ++step) {
                const double t = static_cast<double>(step) / kElbowSteps;
                const double angle_deg =
                    right ? 180.0 + 90.0 * t : 360.0 - 90.0 * t;
                const double radians = angle_deg * kPi / 180.0;
                path[path_count++] = {
                    static_cast<lv_value_precise_t>(
                        area.x1 + mg(center_x + std::cos(radians) * r)),
                    static_cast<lv_value_precise_t>(
                        area.y1 + mg(center_y + std::sin(radians) * r))};
            }
            // Run the shaft all the way into the tip so no gap is visible
            // between the horizontal bar and the chevron head.
            path[path_count++] = {
                static_cast<lv_value_precise_t>(area.x1 + mg(tip_x)),
                static_cast<lv_value_precise_t>(area.y1 + mg(42))};

            const lv_point_precise_t previous = {
                static_cast<lv_value_precise_t>(mg(center_x)),
                static_cast<lv_value_precise_t>(mg(42))};
            const lv_point_precise_t tip = {
                static_cast<lv_value_precise_t>(mg(tip_x)),
                static_cast<lv_value_precise_t>(mg(42))};
            draw_arrowhead(layer, area, previous, tip, width, color, opa);
            draw_round_polyline(layer, color, opa, width, path, path_count);
            return;
        }
        case MOTO_MANEUVER_SLIGHT_RIGHT:
            points[0] = {mg(36), mg(90)};
            points[1] = {mg(36), mg(72)};
            points[2] = {mg(96), mg(12)};
            count = 3;
            break;
        case MOTO_MANEUVER_SLIGHT_LEFT:
            points[0] = {mg(80), mg(90)};
            points[1] = {mg(80), mg(72)};
            points[2] = {mg(20), mg(12)};
            count = 3;
            break;
        case MOTO_MANEUVER_UTURN:
            points[0] = {mg(88), mg(102)};
            points[1] = {mg(88), mg(50)};
            points[2] = {mg(82), mg(33)};
            points[3] = {mg(69), mg(23)};
            points[4] = {mg(51), mg(20)};
            points[5] = {mg(34), mg(27)};
            points[6] = {mg(25), mg(43)};
            points[7] = {mg(25), mg(84)};
            count = 8;
            break;
        case MOTO_MANEUVER_ROUNDABOUT: {
            lv_draw_line_dsc_t stem;
            lv_draw_line_dsc_init(&stem);
            stem.color = color;
            stem.opa = opa;
            stem.width = mg(11) + stroke;
            stem.round_start = 1;
            stem.round_end = 1;
            stem.p1 = {static_cast<lv_value_precise_t>(area.x1 + mg(58)),
                       static_cast<lv_value_precise_t>(area.y1 + mg(101))};
            stem.p2 = {static_cast<lv_value_precise_t>(area.x1 + mg(58)),
                       static_cast<lv_value_precise_t>(area.y1 + mg(79))};
            lv_draw_line(layer, &stem);

            lv_draw_arc_dsc_t circle;
            lv_draw_arc_dsc_init(&circle);
            circle.color = color;
            circle.opa = opa;
            circle.width = mg(11) + stroke;
            circle.rounded = 1;
            circle.center = {
                static_cast<int32_t>(area.x1 + mg(58)),
                static_cast<int32_t>(area.y1 + mg(53)),
            };
            circle.radius = mg(27);
            circle.start_angle = 86;
            circle.end_angle = 326;
            lv_draw_arc(layer, &circle);

            const lv_point_precise_t previous = {mg(69), mg(24)};
            const lv_point_precise_t tip = {mg(86), mg(36)};
            draw_arrowhead(layer, area, previous, tip, mg(11) + stroke,
                           color, opa);
            return;
        }
        case MOTO_MANEUVER_ARRIVE: {
            lv_draw_line_dsc_t pole;
            lv_draw_line_dsc_init(&pole);
            pole.color = color;
            pole.opa = opa;
            pole.width = mg(8.0) + stroke;
            pole.round_start = 1;
            pole.round_end = 1;
            pole.p1 = {static_cast<lv_value_precise_t>(area.x1 + mg(58)),
                       static_cast<lv_value_precise_t>(area.y1 + mg(70))};
            pole.p2 = {static_cast<lv_value_precise_t>(area.x1 + mg(58)),
                       static_cast<lv_value_precise_t>(area.y1 + mg(41))};
            lv_draw_line(layer, &pole);

            // Checkered finish flag: a 4×3 grid with alternating squares,
            // which reads clearly at navigation size and no longer looks like
            // a plain pennant.
            lv_draw_rect_dsc_t square;
            lv_draw_rect_dsc_init(&square);
            square.bg_color = color;
            square.bg_opa = opa;
            square.radius = 0;
            square.border_opa = LV_OPA_TRANSP;
            for(int row = 0; row < 3; ++row) {
                for(int col = 0; col < 4; ++col) {
                    if(((row + col) & 1) != 0) continue;
                    const lv_area_t cell{
                        static_cast<int32_t>(area.x1 + mg(60 + col * 7)),
                        static_cast<int32_t>(area.y1 + mg(41 + row * 7)),
                        static_cast<int32_t>(area.x1 + mg(66 + col * 7)),
                        static_cast<int32_t>(area.y1 + mg(47 + row * 7)),
                    };
                    lv_draw_rect(layer, &square, &cell);
                }
            }
            return;
        }
        case MOTO_MANEUVER_STRAIGHT:
        default:
            points[0] = {mg(58), mg(58)};
            points[1] = {mg(58), mg(5)};
            count = 2;
            break;
    }

    lv_point_precise_t absolute[8]{};
    for(int i = 0; i < count; ++i) {
        // Keep the shaft running to the tip; the chevron only adds the wings,
        // so the head is filled instead of showing a gap.
        absolute[i] = {
            static_cast<lv_value_precise_t>(area.x1 + points[i].x),
            static_cast<lv_value_precise_t>(area.y1 + points[i].y),
        };
    }
    // The chevron head is painted first so the shaft's round cap covers the
    // join and the stroke never shows an anti-aliased seam inside its tip.
    draw_arrowhead(layer, area, points[count - 2], points[count - 1],
                   mg(8.4) + stroke, color, opa);
    draw_round_polyline(layer, color, opa, mg(8.4) + stroke, absolute, count);
}

void draw_design_lane(lv_layer_t *layer, int center_x, int base_y, int height,
                      moto_lane_turn_t turn, lv_color_t color, int width);

void draw_maneuver_icon(lv_event_t *event) {
    PROF_T0();
    lv_layer_t *layer = lv_event_get_layer(event);
    const NavLayoutSpec spec = navigation_layout();

    if(ui.nav_maneuver_type == MOTO_MANEUVER_STRAIGHT) {
        const lv_point_precise_t head[3] = {
            {np(spec.arrow_tip_x - spec.arrow_wing_x),
             np(spec.arrow_tip_y + spec.arrow_wing_y)},
            {np(spec.arrow_tip_x), np(spec.arrow_tip_y)},
            {np(spec.arrow_tip_x + spec.arrow_wing_x),
             np(spec.arrow_tip_y + spec.arrow_wing_y)},
        };
        const lv_point_precise_t shaft[2] = {
            {np(spec.arrow_tip_x), np(spec.arrow_tip_y)},
            {np(spec.arrow_tip_x), np(spec.arrow_shaft_y)},
        };
        draw_round_polyline(layer, nav_palette.route, LV_OPA_COVER, 10, head, 3);
        draw_round_polyline(layer, nav_palette.route, LV_OPA_COVER, 10, shaft, 2);
    } else {
        moto_lane_turn_t turn = MOTO_UI_LANE_UNKNOWN;
        switch(ui.nav_maneuver_type) {
            case MOTO_MANEUVER_LEFT: turn = MOTO_UI_LANE_LEFT; break;
            case MOTO_MANEUVER_RIGHT: turn = MOTO_UI_LANE_RIGHT; break;
            case MOTO_MANEUVER_SLIGHT_LEFT: turn = MOTO_UI_LANE_SLIGHT_LEFT; break;
            case MOTO_MANEUVER_SLIGHT_RIGHT: turn = MOTO_UI_LANE_SLIGHT_RIGHT; break;
            case MOTO_MANEUVER_UTURN: turn = MOTO_UI_LANE_UTURN; break;
            default: break;
        }
        if(turn != MOTO_UI_LANE_UNKNOWN) {
            draw_design_lane(layer,spec.arrow_tip_x,spec.arrow_shaft_y,
                             spec.arrow_shaft_y - spec.arrow_tip_y,turn,
                             nav_palette.route,10);
        } else {
            const lv_area_t glyph_area{
                nd(spec.arrow_tip_x - mg(58)), nd(spec.arrow_tip_y - mg(5)),
                nd(spec.arrow_tip_x + mg(58)), nd(spec.arrow_tip_y + mg(105))};
            draw_maneuver_glyph(layer, glyph_area, nav_palette.route, 0);
        }
    }
    PROF_ADD(1);
}

void update_maneuver(moto_maneuver_t maneuver) {
    if(ui.nav_maneuver_type == maneuver) return;
    ui.nav_maneuver_type = maneuver;
    lv_obj_invalidate(ui.nav_maneuver);
}

void draw_segment(lv_layer_t *layer, lv_color_t color, int width,
                  lv_opa_t opacity, const lv_point_precise_t *points,
                  int count) {
    lv_draw_line_dsc_t line;
    lv_draw_line_dsc_init(&line);
    line.color = color;
    line.width = width;
    line.opa = opacity;
    line.round_start = 1;
    line.round_end = 1;
    // LVGL's descriptor predates const-correct polyline inputs; the draw task
    // only reads the points for the duration of this call.
    line.points = const_cast<lv_point_precise_t *>(points);
    line.point_cnt = count;
    lv_draw_line(layer, &line);
}

void draw_disc(lv_layer_t *layer, int x, int y, int diameter,
               lv_color_t color, lv_opa_t opacity) {
    lv_draw_rect_dsc_t disc;
    lv_draw_rect_dsc_init(&disc);
    disc.radius = LV_RADIUS_CIRCLE;
    disc.bg_color = color;
    disc.bg_opa = opacity;
    disc.border_opa = LV_OPA_TRANSP;
    const lv_area_t area = {
        x - diameter / 2,
        y - diameter / 2,
        x + diameter / 2,
        y + diameter / 2,
    };
    lv_draw_rect(layer, &disc, &area);
}

void design_panel(lv_layer_t *layer, int x, int y, int width, int height,
                  int radius, lv_color_t fill, lv_opa_t fill_opa,
                  lv_color_t border, lv_opa_t border_opa, int border_width = 1) {
    lv_draw_rect_dsc_t panel;
    lv_draw_rect_dsc_init(&panel);
    panel.radius = nd(radius);
    panel.bg_color = fill;
    panel.bg_opa = fill_opa;
    panel.border_color = border;
    panel.border_opa = border_opa;
    panel.border_width = nd(border_width);
    const lv_area_t area{nd(x), nd(y), nd(x + width - 1), nd(y + height - 1)};
    lv_draw_rect(layer, &panel, &area);
}

void design_rule(lv_layer_t *layer, int x0, int y0, int x1, int y1,
                 lv_color_t color, lv_opa_t opa, int width = 1) {
    const lv_point_precise_t points[2] = {{np(x0), np(y0)}, {np(x1), np(y1)}};
    draw_segment(layer, color, nd(width), opa, points, 2);
}

void draw_navigation_chrome(lv_event_t *event) {
    lv_layer_t *layer = lv_event_get_layer(event);
    const NavLayoutSpec spec = navigation_layout();
    const int theme = nav_style_effective >> 2;
    const int layout = nav_style_effective & 3;
    const bool light = theme == 1;
    const bool neon = theme == 3;
    const lv_color_t panel = light ? lv_color_white()
                                   : neon ? nav_palette.route : lv_color_white();
    const lv_color_t border = light ? lv_color_make(0xE3, 0xE9, 0xF1)
                                    : neon ? nav_palette.route : lv_color_white();
    const lv_opa_t soft = light ? 242 : neon ? 23 : 13;
    const lv_opa_t strong = light ? 245 : neon ? 56 : 15;
    const lv_opa_t soft_border = light ? 255 : neon ? 56 : 18;
    const lv_opa_t strong_border = light ? 255 : neon ? 61 : 20;
    const auto capsule = [&](int x, int y, int w, int h, int r, bool prominent = false) {
        design_panel(layer, x, y, w, h, r, panel, prominent ? strong : soft,
                     border, prominent ? strong_border : soft_border);
    };
    // The chrome-drawn chip under the traffic light must vanish together with
    // the light: it used to stay behind after the signal ring was hidden.
    const bool has_signal = ui.nav_signal != MOTO_UI_SIGNAL_UNKNOWN;

    // Every compass uses the reference's 26 px circle. The N glyph is a label
    // above this static layer and is recoloured with the theme.
    capsule(spec.compass_x - 13, spec.compass_y - 13, 26, 26, 13);

    switch(layout) {
        case 0: {
            capsule(148,74,170,56,20);
            capsule(172,146,122,32,16,true);
            if(has_signal) capsule(148,196,118,40,20,true);
            const lv_color_t clock = neon ? lv_color_make(0xFF, 0xD2, 0x3F)
                : light ? lv_color_make(0x6E, 0x7A, 0x8B)
                        : lv_color_make(0x8B, 0x97, 0xA6);
            lv_draw_arc_dsc_t ring;
            lv_draw_arc_dsc_init(&ring);
            ring.color = clock;
            ring.opa = LV_OPA_COVER;
            ring.width = 2;
            ring.center = {191,162};
            ring.radius = 7;
            ring.start_angle = 0;
            ring.end_angle = 360;
            lv_draw_arc(layer, &ring);
            design_rule(layer,191,157,191,162,clock,LV_OPA_COVER,2);
            design_rule(layer,191,162,194,164,clock,LV_OPA_COVER,2);
            break;
        }
        case 1: {
            capsule(140,50,186,68,24,true);
            if(has_signal) capsule(64,180,120,44,22,true);
            const lv_color_t bottom = light ? lv_color_white()
                : neon ? lv_color_make(0x14, 0x07, 0x1E)
                       : lv_color_make(0x0A, 0x10, 0x16);
            design_panel(layer,86,264,294,128,28,bottom,235,border,
                         light ? 255 : neon ? 61 : 20);
            const lv_opa_t rule_opa = light ? 255 : neon ? 31 : 18;
            const lv_color_t rule = light ? lv_color_make(0xE8, 0xED, 0xF3) : border;
            design_rule(layer,108,316,358,316,rule,rule_opa);
            design_rule(layer,187,326,187,382,rule,rule_opa);
            design_rule(layer,288,326,288,382,rule,rule_opa);
            break;
        }
        case 2: {
            const lv_color_t tick = light ? lv_color_make(0xC7, 0xD2, 0xDE)
                : neon ? lv_color_make(0x33, 0x20, 0x4A)
                       : lv_color_make(0x1C, 0x2A, 0x38);
            for(int i = 0; i < 24; ++i) {
                const double angle = i * 15.0 * kPi / 180.0;
                const int x0 = std::lround(233 + std::sin(angle) * 217);
                const int y0 = std::lround(233 - std::cos(angle) * 217);
                const int x1 = std::lround(233 + std::sin(angle) * 220);
                const int y1 = std::lround(233 - std::cos(angle) * 220);
                design_rule(layer,x0,y0,x1,y1,tick,LV_OPA_COVER,3);
            }
            lv_draw_arc_dsc_t arc;
            lv_draw_arc_dsc_init(&arc);
            arc.color = nav_palette.route;
            arc.opa = light ? 179 : 140;
            arc.width = 3;
            arc.rounded = 1;
            arc.center = {233,233};
            arc.radius = 220;
            arc.start_angle = 231;
            arc.end_angle = 309;
            lv_draw_arc(layer, &arc);
            capsule(308,140,90,52,16,true);
            if(has_signal) capsule(52,292,118,40,20,true);
            break;
        }
        case 3: {
            capsule(128,62,210,48,24);
            if(has_signal) capsule(340,168,110,40,20);
            design_panel(layer,137,130,192,192,96,nav_palette.map_background,
                         LV_OPA_TRANSP,border,light ? 255 : neon ? 61 : 20,2);
            const lv_color_t rule = light ? lv_color_make(0xE6, 0xEB, 0xF2) : border;
            const lv_opa_t rule_opa = light ? 255 : neon ? 31 : 18;
            design_rule(layer,180,330,180,392,rule,rule_opa);
            design_rule(layer,286,330,286,392,rule,rule_opa);
            break;
        }
    }
}

void draw_signal_panel(lv_event_t *event) {
    lv_layer_t *layer = lv_event_get_layer(event);
    const NavLayoutSpec spec = navigation_layout();
    const int layout = nav_style_effective & 3;
    const bool light = (nav_style_effective >> 2) == 1;
    const int first = layout == 1 ? 24 : layout == 2 ? 22 : 20;
    const int step = layout == 1 ? 16 : 15;
    const int radius = layout == 1 ? 6 : 5;
    const int cy = spec.signal_y + spec.signal_h / 2;
    for(int lamp = 0; lamp < 3; ++lamp) {
        const bool active = (lamp == 0 && ui.nav_signal == MOTO_UI_SIGNAL_RED) ||
            (lamp == 1 && ui.nav_signal == MOTO_UI_SIGNAL_YELLOW) ||
            (lamp == 2 && ui.nav_signal == MOTO_UI_SIGNAL_GREEN);
        lv_color_t color;
        if(light && !active) {
            color = LV_COLOR_MAKE(0xD5, 0xDC, 0xE5);
        } else if(lamp == 0) {
            color = active ? (light ? lv_color_make(0xE0, 0x31, 0x31)
                                    : lv_color_make(0xFF, 0x45, 0x3A))
                           : lv_color_make(0x4A, 0x26, 0x27);
        } else if(lamp == 1) {
            color = active ? lv_color_make(0xFF, 0xD2, 0x3F)
                           : lv_color_make(0x5C, 0x4A, 0x21);
        } else {
            color = active ? lv_color_make(0x2F, 0xE3, 0xA0)
                           : lv_color_make(0x1E, 0x3A, 0x2E);
        }
        draw_disc(layer, spec.signal_x + first + lamp * step, cy,
                  radius * 2, color, LV_OPA_COVER);
    }
}

struct LaneArrowPoint {
    float x;
    float y;
};

void draw_pixel_grid(lv_event_t *event) {
    lv_obj_t *object = lv_event_get_target_obj(event);
    lv_area_t area;
    lv_obj_get_coords(object, &area);
    lv_layer_t *layer = lv_event_get_layer(event);
    const int block = px(24);
    lv_draw_rect_dsc_t dsc;
    lv_draw_rect_dsc_init(&dsc);
    dsc.bg_color = kWhite;
    dsc.bg_opa = LV_OPA_20;
    dsc.radius = 0;
    dsc.border_width = 0;
    int row = 0;
    for(int y = area.y1; y <= area.y2; y += block, ++row) {
        int column = 0;
        for(int x = area.x1; x <= area.x2; x += block, ++column) {
            if(((row + column) & 1) != 0) continue;
            const lv_area_t cell{
                x, y, std::min(x + block - 1, static_cast<int>(area.x2)),
                std::min(y + block - 1, static_cast<int>(area.y2))};
            lv_draw_rect(layer, &dsc, &cell);
        }
    }
}

// Lane cells use the same 110-unit glyph family as the hero maneuver, shrunk
// so the arrow keeps a comfortable inset inside the rounded chip.
constexpr double kLaneGlyphScale = 0.215;
constexpr double kLaneChipSize = 36.0;
constexpr double kLaneChipGap = 16.0;
constexpr double kLaneTop = 136.0;
// Non-recommended lanes use semi-transparent white so the map still shows
// through while the arrows stay clearly legible.
constexpr lv_color_t kLaneInk = kWhite;

int lane_glyph_shape(moto_lane_turn_t turn, LaneArrowPoint *points) {
    switch(turn) {
        // Right-angle elbows; LVGL's round caps render the corner as an arc.
        case MOTO_UI_LANE_LEFT:
            points[0] = {82.0F, 108.0F};
            points[1] = {82.0F, 42.0F};
            points[2] = {28.0F, 42.0F};
            return 3;
        case MOTO_UI_LANE_SLIGHT_LEFT:
            points[0] = {80.0F, 108.0F};
            points[1] = {80.0F, 72.0F};
            points[2] = {20.0F, 12.0F};
            return 3;
        case MOTO_UI_LANE_SLIGHT_RIGHT:
            points[0] = {36.0F, 108.0F};
            points[1] = {36.0F, 72.0F};
            points[2] = {96.0F, 12.0F};
            return 3;
        case MOTO_UI_LANE_RIGHT:
            points[0] = {34.0F, 108.0F};
            points[1] = {34.0F, 42.0F};
            points[2] = {88.0F, 42.0F};
            return 3;
        case MOTO_UI_LANE_UTURN:
            points[0] = {88.0F, 102.0F};
            points[1] = {88.0F, 50.0F};
            points[2] = {82.0F, 33.0F};
            points[3] = {69.0F, 23.0F};
            points[4] = {51.0F, 20.0F};
            points[5] = {34.0F, 27.0F};
            points[6] = {25.0F, 43.0F};
            points[7] = {25.0F, 84.0F};
            return 8;
        case MOTO_UI_LANE_STRAIGHT:
        case MOTO_UI_LANE_UNKNOWN:
        default:
            points[0] = {58.0F, 110.0F};
            points[1] = {58.0F, 5.0F};
            return 2;
    }
}

void lane_line(lv_layer_t *layer, lv_point_precise_t p1,
               lv_point_precise_t p2, int width, lv_color_t colour,
               lv_opa_t opa) {
    lv_draw_line_dsc_t line;
    lv_draw_line_dsc_init(&line);
    line.color = colour;
    line.opa = opa;
    line.width = width;
    line.round_start = 1;
    line.round_end = 1;
    line.p1 = p1;
    line.p2 = p2;
    lv_draw_line(layer, &line);
}

void draw_lane_glyph(lv_layer_t *layer, const LaneArrowPoint *shape, int count,
                     double origin_x, double origin_y, moto_lane_turn_t turn,
                     lv_color_t colour, lv_opa_t opa = LV_OPA_COVER) {
    const double s = kLaneGlyphScale;
    const int width = std::max(1, static_cast<int>(px(14.0 * s)));
    const auto x_of = [&](double gx) {
        return static_cast<lv_value_precise_t>(px(origin_x + gx * s));
    };
    const auto y_of = [&](double gy) {
        return static_cast<lv_value_precise_t>(px(origin_y + gy * s));
    };
    const double head = 24.0;
    const double wing = 18.0;

    // 90° turns get a quarter-circle elbow plus an open chevron head, matching
    // the hero arrow's rounded silhouette at lane size.
    if(turn == MOTO_UI_LANE_LEFT || turn == MOTO_UI_LANE_RIGHT) {
        const bool right = turn == MOTO_UI_LANE_RIGHT;
        const double r = 16.0;
        const double stem_x = right ? 34.0 : 82.0;
        // Lane icons keep a slightly longer horizontal bar than the hero art.
        const double tip_x = right ? 88.0 : 28.0;
        const double center_x = right ? stem_x + r : stem_x - r;
        const double center_y = 42.0 + r;

        lane_line(layer, {x_of(stem_x), y_of(108)},
                  {x_of(stem_x), y_of(42 + r)}, width, colour, opa);

        lv_draw_arc_dsc_t corner;
        lv_draw_arc_dsc_init(&corner);
        corner.color = colour;
        corner.opa = opa;
        corner.width = width;
        corner.rounded = 1;
        corner.center = {
            static_cast<int32_t>(px(origin_x + center_x * s)),
            static_cast<int32_t>(px(origin_y + center_y * s)),
        };
        corner.radius = std::max(1, static_cast<int>(px(r * s)));
        corner.start_angle = right ? 180 : 270;
        corner.end_angle = right ? 270 : 359;
        lv_draw_arc(layer, &corner);

        const double base_x = right ? tip_x - head : tip_x + head;
        // Shaft reaches the tip so the bar and chevron join without a gap.
        lane_line(layer, {x_of(center_x), y_of(42)},
                  {x_of(tip_x), y_of(42)}, width, colour, opa);

        const lv_point_precise_t tip = {x_of(tip_x), y_of(42)};
        lane_line(layer, {x_of(base_x), y_of(42 - wing)}, tip,
                  width, colour, opa);
        lane_line(layer, {x_of(base_x), y_of(42 + wing)}, tip,
                  width, colour, opa);
        return;
    }

    lv_point_precise_t points[8]{};
    for(int point = 0; point < count; ++point) {
        points[point] = {x_of(shape[point].x), y_of(shape[point].y)};
    }
    const lv_point_precise_t tip = points[count - 1];
    const double dx = static_cast<double>(tip.x - points[count - 2].x);
    const double dy = static_cast<double>(tip.y - points[count - 2].y);
    const double length = std::max(1.0, std::hypot(dx, dy));
    const double ux = dx / length;
    const double uy = dy / length;
    const lv_point_precise_t base = {
        static_cast<lv_value_precise_t>(tip.x - ux * px(head * s)),
        static_cast<lv_value_precise_t>(tip.y - uy * px(head * s)),
    };
    const double wing_px = px(wing * s);
    lane_line(layer, {static_cast<lv_value_precise_t>(base.x - uy * wing_px),
                      static_cast<lv_value_precise_t>(base.y + ux * wing_px)},
              tip, width, colour, opa);
    lane_line(layer, {static_cast<lv_value_precise_t>(base.x + uy * wing_px),
                      static_cast<lv_value_precise_t>(base.y - ux * wing_px)},
              tip, width, colour, opa);

    lv_draw_line_dsc_t line;
    lv_draw_line_dsc_init(&line);
    line.color = colour;
    line.opa = opa;
    line.width = width;
    line.round_start = 1;
    line.round_end = 1;
    line.points = points;
    line.point_cnt = count;
    lv_draw_line(layer, &line);
}

void draw_design_lane(lv_layer_t *layer, int center_x, int base_y, int height,
                      moto_lane_turn_t turn, lv_color_t color, int width) {
    LaneArrowPoint shape[8]{};
    const int count = lane_glyph_shape(turn, shape);
    const double scale = static_cast<double>(height) / 110.0;
    const double origin_x = center_x - 58.0 * scale;
    const double origin_y = base_y - 110.0 * scale;
    lv_point_precise_t points[8]{};
    for(int i = 0; i < count; ++i) {
        points[i] = {np(origin_x + shape[i].x * scale),
                     np(origin_y + shape[i].y * scale)};
    }
    const lv_point_precise_t tip = points[count - 1];
    const lv_point_precise_t previous = points[count - 2];
    const double dx = tip.x - previous.x;
    const double dy = tip.y - previous.y;
    const double length = std::max(1.0, std::hypot(dx, dy));
    const double ux = dx / length;
    const double uy = dy / length;
    const double head = 42.0 * scale;
    const double wing = 32.0 * scale;
    const lv_point_precise_t base{np(tip.x - ux * head), np(tip.y - uy * head)};
    const lv_point_precise_t chevron[3] = {
        {np(base.x - uy * wing), np(base.y + ux * wing)}, tip,
        {np(base.x + uy * wing), np(base.y - ux * wing)}};
    draw_round_polyline(layer,color,LV_OPA_COVER,width,chevron,3);
    draw_round_polyline(layer,color,LV_OPA_COVER,width,points,count);
}

void draw_lane_panel(lv_event_t *event) {
    if(ui.nav_lane_count == 0) return;
    lv_layer_t *layer = lv_event_get_layer(event);
    const NavLayoutSpec spec = navigation_layout();
    const int layout = nav_style_effective & 3;
    const int theme = nav_style_effective >> 2;
    lv_color_t inactive = LV_COLOR_MAKE(0x46, 0x52, 0x5F);
    if(theme == 1) inactive = LV_COLOR_MAKE(0xA9, 0xB4, 0xC2);
    if(theme == 3) inactive = LV_COLOR_MAKE(0x6A, 0x56, 0x80);
    if(layout == 1 && theme != 1 && theme != 3) {
        inactive = LV_COLOR_MAKE(0x4B, 0x57, 0x64);
    }
    int gap = spec.lane_gap;
    if(ui.nav_lane_count > 3) gap = layout == 3 ? 36 : 30;
    for(int index = 0; index < ui.nav_lane_count; ++index) {
        const bool recommended =
            (ui.nav_lane_recommended_mask & (1U << index)) != 0U;
        const int center_x = nd(static_cast<int>(
            233.0 + (index - (ui.nav_lane_count - 1) * 0.5) * gap));
        const auto turn = static_cast<moto_lane_turn_t>(ui.nav_lane_turns[index]);
        draw_design_lane(layer,center_x,spec.lane_base_y,spec.lane_height,turn,
                         recommended ? nav_palette.route : inactive,
                         recommended && layout != 1 ? 5 : 4);
        if(layout == 2 && recommended) {
            design_panel(layer,center_x - 14,136,28,4,2,nav_palette.route,
                         LV_OPA_COVER,nav_palette.route,LV_OPA_TRANSP,0);
        }
    }
}

// Progress ring hugs the inside edge of the round screen. The reference arc
// runs from 12 o'clock counter-clockwise to about (71, 310) in design space,
// which maps to the 130..270 degree sweep used by lv_draw_arc.
void draw_nav_progress(lv_event_t *event) {
    PROF_T0();
    lv_obj_t *object = lv_event_get_target_obj(event);
    lv_area_t area;
    lv_obj_get_coords(object, &area);
    lv_layer_t *layer = lv_event_get_layer(event);
    const int center_x = area.x1 + px(180.0);
    const int center_y = area.y1 + px(180.0);
    // Thin ring whose outer edge sits on the physical bezel.
    const int ring_width = static_cast<int>(px(6.5));
    const int radius = MOTO_UI_CANVAS_WIDTH / 2 - ring_width / 2 - 1;

    // One continuous arc, not stitched segments: lv_draw_arc produces a
    // single anti-aliased band with true rounded ends, so there are no
    // joints or scallops anywhere along the sweep.
    const auto draw_arc = [&](lv_color_t color, float from_deg, float to_deg) {
        lv_draw_arc_dsc_t arc;
        lv_draw_arc_dsc_init(&arc);
        arc.color = color;
        arc.opa = LV_OPA_COVER;
        arc.width = ring_width;
        arc.rounded = 1;
        arc.center = {center_x, center_y};
        arc.radius = radius;
        arc.start_angle = from_deg;
        arc.end_angle = to_deg;
        lv_draw_arc(layer, &arc);
    };
    draw_arc(kRoadMinor, 130.0F, 270.0F);

    const int percent = std::min<int>(100, ui.nav_progress_percent);
    if(percent > 0) {
        draw_arc(ui.nav_progress_color,
                 270.0F - static_cast<float>(percent) * 1.4F, 270.0F);
    }

    lv_draw_rect_dsc_t dot;
    lv_draw_rect_dsc_init(&dot);
    dot.radius = LV_RADIUS_CIRCLE;
    dot.bg_color = kRed;
    dot.bg_opa = LV_OPA_COVER;
    dot.border_opa = LV_OPA_TRANSP;
    const int dot_radius = px(4.5);
    const lv_area_t dot_area{
        center_x - dot_radius, center_y - radius - dot_radius,
        center_x + dot_radius, center_y - radius + dot_radius};
    lv_draw_rect(layer, &dot, &dot_area);
    PROF_ADD(3);
}

void draw_pairing_devices(lv_layer_t *layer, const lv_area_t &area, bool connecting) {
    const auto at = [&area](int x, int y) -> lv_point_precise_t {
        return {static_cast<lv_value_precise_t>(area.x1 + px(x)),
                static_cast<lv_value_precise_t>(area.y1 + px(y))};
    };

    // The round instrument and the phone sit on the same optical axis.
    const auto dial = at(31, 74);
    draw_disc(layer, dial.x, dial.y, px(54), kSoft, LV_OPA_COVER);
    draw_disc(layer, dial.x, dial.y, px(50), kGraphite, LV_OPA_COVER);
    draw_disc(layer, dial.x, dial.y, px(43), kBlack, LV_OPA_COVER);
    const lv_point_precise_t pointer[] = {at(23, 82), at(31, 62), at(39, 82), at(31, 78), at(23, 82)};
    draw_segment(layer, kWhite, px(2), LV_OPA_COVER, pointer, 5);

    lv_draw_rect_dsc_t frame;
    lv_draw_rect_dsc_init(&frame);
    frame.radius = px(7);
    frame.bg_color = kBlack;
    frame.border_color = kWhite;
    frame.border_width = px(2);
    const lv_area_t phone = {area.x1 + px(102), area.y1 + px(40),
                             area.x1 + px(138), area.y1 + px(107)};
    lv_draw_rect(layer, &frame, &phone);
    const lv_point_precise_t receiver[] = {at(117, 46), at(123, 46)};
    const lv_point_precise_t home[] = {at(115, 101), at(125, 101)};
    draw_segment(layer, kSoft, px(2), LV_OPA_COVER, receiver, 2);
    draw_segment(layer, kSoft, px(2), LV_OPA_COVER, home, 2);

    for(int i = 0; i < 3; ++i) {
        // The central discovers the peripheral. Light moves from the phone
        // toward the dial only during the handshake; waiting stays still.
        const auto dot = at(68 + i * 11, 74);
        const double wave = std::cos((ui.lifecycle_phase_deg + 100 * i) * kPi / 180.0);
        const auto opacity = static_cast<lv_opa_t>(connecting ? 158 + 85 * wave : 200);
        draw_disc(layer, dot.x, dot.y, px(3), kIce, opacity);
    }
}

void draw_connection_symbol(lv_event_t *event) {
    lv_obj_t *object = lv_event_get_target_obj(event);
    lv_area_t area;
    lv_obj_get_coords(object, &area);
    lv_layer_t *layer = lv_event_get_layer(event);
    const int center_x = area.x1 + px(75);
    const int center_y = area.y1 + px(73);
    const double phase = ui.lifecycle_phase_deg * kPi / 180.0;

    if(ui.lifecycle_visual == LifecycleVisual::Connected) {
        const int pulse = static_cast<int>(px(67) +
            std::lround((std::sin(phase) + 1.0) * px(3.0)));
        lv_draw_arc_dsc_t halo;
        lv_draw_arc_dsc_init(&halo);
        halo.color = kGreen;
        halo.width = px(3);
        halo.opa = LV_OPA_50;
        halo.rounded = 1;
        halo.center = {center_x, center_y};
        halo.radius = pulse;
        halo.start_angle = 0;
        halo.end_angle = 360;
        lv_draw_arc(layer, &halo);
        draw_disc(layer, center_x, center_y, px(92), kGreen, LV_OPA_COVER);
        const lv_point_precise_t check[] = {
            {static_cast<lv_value_precise_t>(area.x1 + px(53)),
             static_cast<lv_value_precise_t>(area.y1 + px(74))},
            {static_cast<lv_value_precise_t>(area.x1 + px(69)),
             static_cast<lv_value_precise_t>(area.y1 + px(89))},
            {static_cast<lv_value_precise_t>(area.x1 + px(99)),
             static_cast<lv_value_precise_t>(area.y1 + px(55))},
        };
        draw_segment(layer, kBlack, px(9), LV_OPA_COVER, check, 3);
        return;
    }

    if(ui.lifecycle_visual == LifecycleVisual::Ready ||
       ui.lifecycle_visual == LifecycleVisual::Planning) {
        const lv_point_precise_t route[] = {
            {static_cast<lv_value_precise_t>(area.x1 + px(34)),
             static_cast<lv_value_precise_t>(area.y1 + px(113))},
            {static_cast<lv_value_precise_t>(area.x1 + px(50)),
             static_cast<lv_value_precise_t>(area.y1 + px(91))},
            {static_cast<lv_value_precise_t>(area.x1 + px(80)),
             static_cast<lv_value_precise_t>(area.y1 + px(98))},
            {static_cast<lv_value_precise_t>(area.x1 + px(111)),
             static_cast<lv_value_precise_t>(area.y1 + px(48))},
        };
        // 深底主题统一石墨外套 + 白芯：黑底上若用白外套会看成一条过粗的白折线。
        const lv_color_t path_casing = kGraphite;
        const lv_color_t path_ink = page_ink();
        draw_segment(layer, path_casing, px(12), LV_OPA_COVER, route, 4);
        draw_segment(layer, path_ink, px(5), LV_OPA_COVER, route, 4);
        draw_disc(layer, route[0].x, route[0].y, px(16), path_ink,
                  LV_OPA_COVER);

        lv_draw_arc_dsc_t pin;
        lv_draw_arc_dsc_init(&pin);
        pin.color = path_ink;
        pin.width = px(5);
        pin.opa = LV_OPA_COVER;
        pin.rounded = 1;
        pin.center = {static_cast<lv_coord_t>(route[3].x),
                      static_cast<lv_coord_t>(route[3].y)};
        pin.radius = px(13);
        pin.start_angle = 0;
        pin.end_angle = 360;
        lv_draw_arc(layer, &pin);
        draw_disc(layer, route[3].x, route[3].y, px(7), path_ink,
                  LV_OPA_COVER);

        if(ui.lifecycle_visual == LifecycleVisual::Planning) {
            // A single travelling bead communicates progress without a
            // processor-heavy full-screen animation.
            const double t =
                static_cast<double>(ui.lifecycle_phase_deg % 120U) / 120.0;
            const int segment = std::min(2, static_cast<int>(t * 3.0));
            const double local = t * 3.0 - segment;
            const int x = static_cast<int>(std::lround(
                route[segment].x +
                (route[segment + 1].x - route[segment].x) * local));
            const int y = static_cast<int>(std::lround(
                route[segment].y +
                (route[segment + 1].y - route[segment].y) * local));
            draw_disc(layer, x, y, px(12), path_ink, LV_OPA_COVER);
        } else {
            const lv_opa_t ready_opa = static_cast<lv_opa_t>(
                150 + std::lround((std::sin(phase) + 1.0) * 40.0));
            draw_disc(layer, route[0].x, route[0].y, px(25), path_ink,
                      ready_opa);
        }
        return;
    }

    draw_pairing_devices(layer, area, ui.lifecycle_visual == LifecycleVisual::PhoneConnecting);
}

void set_layer_opacity(void *object, int32_t opacity) {
    lv_obj_set_style_opa(static_cast<lv_obj_t *>(object), opacity, 0);
}

#if defined(ESP_PLATFORM)
// ---------------------------------------------------------------------------
// Navigation compositor.
//
// LVGL repaints every object that intersects an invalidated area, so a
// full-screen map that changes on every frame drags the whole overlay with it:
// labels, cards, the 42 compass ticks and the vector manoeuvre glyph were
// re-rasterised every frame, which is where ~225 ms per frame went.
//
// The navigation page therefore runs its own frame loop:
//   * a second, panel-less LVGL display renders the navigation widgets into a
//     full-screen ARGB8888 buffer, and only the areas LVGL invalidated are
//     redrawn - a text change costs its own small rectangle, nothing else;
//   * the compositor rasterises the map straight into a full-screen RGB565
//     framebuffer, blends the overlay buffer over it and pushes the frame
//     itself;
//   * LVGL's main display refresh is paused while that runs.
// ---------------------------------------------------------------------------
extern "C" void board_port_set_main_refresh(bool enabled);
extern "C" esp_err_t board_port_push_frame(const void *pixels, bool wait_te);
extern "C" esp_err_t board_port_push_rect(int x1, int y1, int x2, int y2,
                                          const void *pixels, bool wait_te);

// Measured: 4x4 blocks cut the empty-pixel reads of the thin glyph strokes but
// lost 1 ms per frame to the extra block bookkeeping, so stay at 8.
constexpr int kCoverageBlock = 8;
constexpr int kCoverageCols =
    (MOTO_UI_CANVAS_WIDTH + kCoverageBlock - 1) / kCoverageBlock;
constexpr int kCoverageRows =
    (MOTO_UI_CANVAS_HEIGHT + kCoverageBlock - 1) / kCoverageBlock;

// The frame is composed band by band inside internal SRAM. A pixel written to
// PSRAM costs ~250 ns as a random 16-bit store; the same store in SRAM costs a
// couple of nanoseconds, and the QSPI DMA can only be fed from SRAM at 80 MHz
// anyway. Two bands alternate because the panel IO keeps the previous transfer
// in flight until the next push issues its command.
//
// Eight rows keep the pair at 14.9 KB so both bands fit next to the BLE
// controller's ~34 KB of internal SRAM; more rows double the panel-window
// submissions but there simply is no contiguous room for them. The two
// buffers still overlap CPU rasterisation with the previous QSPI transfer.
// 面板 SPI 事务队列深度是 2（board_port 里 trans_queue_depth = 2）。条带缓冲
// 若也只有 2 个，第 3 个条带就会改写 0 号缓冲，而 0 号缓冲的 DMA 可能还没发完，
// 上机表现就是「每隔几秒画面错位/乱跳一下、下一帧又恢复正常」。留 3 个缓冲后，
// 复用某个缓冲时它必定已不在队列中。
constexpr int kBandBuffers = 3;

struct NavCompositor {
    lv_display_t *overlay_display = nullptr;
    lv_obj_t *overlay_root = nullptr;
    std::uint32_t *overlay_pixels = nullptr;
    std::uint16_t *bands[kBandBuffers]{};
    std::uint8_t *coverage = nullptr;
    lv_timer_t *timer = nullptr;
    // NAVIGATION renders the map + classic HUD, SPEED renders the 车速页.
    moto_ui_page_t page = MOTO_UI_PAGE_NAVIGATION;
    bool ready = false;
    bool running = false;
    std::uint64_t frames = 0;
    std::uint64_t us_widgets = 0;
    std::uint64_t us_fill = 0;
    std::uint64_t us_geometry = 0;
    std::uint64_t us_overlay = 0;
    std::uint64_t us_push = 0;
    std::uint64_t us_total = 0;
    std::uint64_t us_total_max = 0;
    std::int64_t last_log_us = 0;
    // 3D 主题的静态地图层（PSRAM 整屏 RGB565）：天空/地面/建筑/道路/路线只在
    // 地图或视角变化时重画一次，其余帧按 8 行带 memcpy，避免每帧上百毫秒的
    // 三角形与胶囊光栅化。
    std::uint16_t *map_static = nullptr;
    std::uint32_t map_static_key = 0;
    bool map_static_valid = false;
    // 上一帧的视角/几何签名。转弯时每帧签名都变，把整屏 434KB 抄进 PSRAM 的
    // 那一帧必然用不上（下一帧画面又不一样），纯亏带宽；所以只有「这一帧和上
    // 一帧签名完全相同」= 画面已经稳住，才值得缓存。代价是停住后多光栅化一帧。
    std::uint32_t map_static_prev_key = 0;
    bool map_static_prev_valid = false;
};

NavCompositor compositor;

// 手机车道级实时画面：解码缓冲按帧尺寸复用，画布固定 466x466 面板字节序。
struct MirrorFrameState {
    std::uint16_t *source = nullptr;
    std::size_t source_bytes = 0;
    std::uint16_t *canvas = nullptr;
    lv_timer_t *timer = nullptr;
    std::uint32_t last_frame_tick = 0;
    bool active = false;
};
MirrorFrameState mirror_state;

bool mirror_is_active() {
    return mirror_state.active;
}

void overlay_flush_noop(lv_display_t *display, const lv_area_t *area,
                        uint8_t *pixels) {
    LV_UNUSED(area);
    LV_UNUSED(pixels);
    lv_display_flush_ready(display);
}

// Per 8x8 block flag: does the overlay carry any alpha there? The blend skips
// every empty block, so a mostly empty overlay costs almost nothing.
void refresh_coverage(const std::uint32_t *source, std::size_t stride,
                      const lv_area_t &area) {
    const int bx0 = std::max<int>(area.x1, 0) / kCoverageBlock;
    const int bx1 =
        std::min<int>(area.x2, MOTO_UI_CANVAS_WIDTH - 1) / kCoverageBlock;
    const int by0 = std::max<int>(area.y1, 0) / kCoverageBlock;
    const int by1 =
        std::min<int>(area.y2, MOTO_UI_CANVAS_HEIGHT - 1) / kCoverageBlock;
    for(int by = by0; by <= by1; ++by) {
        for(int bx = bx0; bx <= bx1; ++bx) {
            bool any = false;
            const int y_end = std::min((by + 1) * kCoverageBlock,
                                       MOTO_UI_CANVAS_HEIGHT);
            const int x_end = std::min((bx + 1) * kCoverageBlock,
                                       MOTO_UI_CANVAS_WIDTH);
            for(int y = by * kCoverageBlock; y < y_end && !any; ++y) {
                const std::uint32_t *row = source +
                    static_cast<std::size_t>(y) * stride +
                    bx * kCoverageBlock;
                for(int x = bx * kCoverageBlock; x < x_end; ++x) {
                    if((row[x - bx * kCoverageBlock] >> 24) != 0) {
                        any = true;
                        break;
                    }
                }
            }
            compositor.coverage[by * kCoverageCols + bx] = any ? 1U : 0U;
        }
    }
}

// RGB565 blend with two multiplies instead of three per-channel divisions.
// `alpha` is 0..256 so the shift is exact enough for a pulsing overlay.
inline std::uint16_t blend565(std::uint16_t dst, std::uint16_t src,
                              unsigned alpha) {
    const unsigned inverse = 256U - alpha;
    // Red and blue blended separately — see canvas_mix for why the joint
    // 0xF81F mask spills red's low product bits into the blue field.
    const unsigned red =
        ((((src >> 11) & 0x1FU) * alpha +
          ((dst >> 11) & 0x1FU) * inverse) >> 8) & 0x1FU;
    const unsigned green =
        ((((src >> 5) & 0x3FU) * alpha +
          ((dst >> 5) & 0x3FU) * inverse) >> 8) & 0x3FU;
    const unsigned blue =
        (((src & 0x1FU) * alpha + (dst & 0x1FU) * inverse) >> 8) & 0x1FU;
    return static_cast<std::uint16_t>((red << 11) | (green << 5) | blue);
}

void compositor_blend_overlay(std::uint16_t *target, int band_y, int band_rows) {
    const std::uint32_t *source = compositor.overlay_pixels;
    static_assert(kBandRows % kCoverageBlock == 0,
                  "a band must not straddle a coverage row");
    // Row-major over contiguous covered runs: the overlay lives in PSRAM, and
    // walking a run in x keeps the reads sequential instead of hopping between
    // blocks.
    for(int y = band_y; y < band_y + band_rows; ++y) {
        const std::uint8_t *cov =
            compositor.coverage + (y / kCoverageBlock) * kCoverageCols;
        const std::uint32_t *const src_row = source + y * MOTO_UI_CANVAS_WIDTH;
        std::uint16_t *const dst_row =
            target + (y - band_y) * MOTO_UI_CANVAS_WIDTH;
        int bx = 0;
        while(bx < kCoverageCols) {
            if(cov[bx] == 0) {
                ++bx;
                continue;
            }
            int run_end = bx + 1;
            while(run_end < kCoverageCols && cov[run_end] != 0) ++run_end;
            const int x_end =
                std::min(run_end * kCoverageBlock, MOTO_UI_CANVAS_WIDTH);
            for(int x = bx * kCoverageBlock; x < x_end; ++x) {
                const std::uint32_t pixel = src_row[x];
                const unsigned alpha = pixel >> 24;
                if(alpha == 0) continue;
                const std::uint16_t source565 = static_cast<std::uint16_t>(
                    (((pixel >> 16) & 0xFFU) >> 3) << 11 |
                    (((pixel >> 8) & 0xFFU) >> 2) << 5 |
                    ((pixel & 0xFFU) >> 3));
                const std::uint16_t native = alpha >= 255U
                    ? source565
                    : blend565(canvas_swapped(dst_row[x]), source565, alpha + 1U);
                dst_row[x] = canvas_swapped(
                    moto_color::fix565_at(native, x, y));
            }
            bx = run_end;
        }
    }
}

// ---------------------------------------------------------------------------
// 车速页（ui设计/车速-墨黑）。背景按主题烘焙成整屏 RGB565，每帧按 kBandRows
// RGB565，每帧按 kBandRows 行带 memcpy；6°/30° 刻度环随帧旋转、逐帧绘制。
// ---------------------------------------------------------------------------
struct SpeedFace {
    std::uint16_t *bake = nullptr;
    int bake_theme = -1;
    lv_obj_t *root = nullptr;
    lv_obj_t *value = nullptr;
    lv_obj_t *unit = nullptr;
    // Idle wall clock, drawn with the same condensed digits as the speed
    // value. The font carries no ':' glyph, so the colon is two round dots.
    lv_obj_t *clock_hour = nullptr;
    lv_obj_t *clock_minute = nullptr;
    lv_obj_t *clock_dot_a = nullptr;
    lv_obj_t *clock_dot_b = nullptr;
    lv_timer_t *clock_timer = nullptr;
    std::int64_t epoch_us = 0;
    bool ready = false;
};

SpeedFace speed_face;

bool speed_full_refresh_pending = true;

// 一帧内所有分带共用同一旋转角：逐带取时刻会让相邻带角度不同，
// 圆环在带边界处错位，看起来断断续续。
float speed_frame_rot_t = 0.0F;

// 手机可配置的车速页风格：显示车速的门槛、变色门槛与颜色（RGB565，0=主题色）。
std::uint8_t speed_show_kph = 15;
std::uint8_t speed_color_kph = 60;
std::uint16_t speed_color_rgb565 = 0;

// 上一次写入车速数字的颜色，避免 40Hz 下重复 set_style 触发整块重绘。
static std::uint32_t speed_value_color_hex = 0;
static bool speed_value_color_valid = false;
// 车速页刻度圈读作时钟：当前小时那一格加长转橙，一帧内所有分带共用同一小时。
int speed_frame_hour = -1;

void speed_segment(float x0, float y0, float x1, float y1, float half,
                   std::uint16_t color, unsigned alpha) {
    const float dx = x1 - x0, dy = y1 - y0;
    const float length2 = dx * dx + dy * dy;
    const int bx0 = static_cast<int>(std::floor(std::fmin(x0, x1) - half - 1));
    const int bx1 = static_cast<int>(std::ceil(std::fmax(x0, x1) + half + 1));
    const int by0 = std::max(
        static_cast<int>(std::floor(std::fmin(y0, y1) - half - 1)),
        canvas_min_y());
    const int by1 = std::min(
        static_cast<int>(std::ceil(std::fmax(y0, y1) + half + 1)),
        canvas_max_y());
    for(int y = by0; y <= by1; ++y) {
        for(int x = bx0; x <= bx1; ++x) {
            const float px = static_cast<float>(x) + 0.5F;
            const float py = static_cast<float>(y) + 0.5F;
            float t = length2 > 0.0F
                          ? ((px - x0) * dx + (py - y0) * dy) / length2
                          : 0.0F;
            t = std::clamp(t, 0.0F, 1.0F);
            const float ex = x0 + dx * t - px;
            const float ey = y0 + dy * t - py;
            const float v = half + 0.5F - std::sqrt(ex * ex + ey * ey);
            if(v <= 0.0F) continue;
            const float cov = v >= 1.0F ? 1.0F : v;
            canvas_put(x, y, color,
                       static_cast<unsigned>(cov * static_cast<float>(alpha)));
        }
    }
}

bool speed_build_bake() {
    const lv_color_t bg_color =
        lv_obj_get_style_bg_color(ui.screen, LV_PART_MAIN);
    const ThemeBackgroundOverride &custom_bg = active_theme_background();
    const bool bg_photo =
        custom_bg.mode == 2 && custom_bg.pixels != nullptr;
    const std::uint32_t key =
        (static_cast<std::uint32_t>(lv_color_to_u16(bg_color)) << 2U) |
        (bg_photo ? 2U : 0U) |
        (static_cast<std::uint32_t>(theme_bg_revision) << 8U);
    if(speed_face.bake == nullptr) {
        speed_face.bake = static_cast<std::uint16_t *>(heap_caps_malloc(
            static_cast<std::size_t>(MOTO_UI_CANVAS_WIDTH) *
                MOTO_UI_CANVAS_HEIGHT * 2U,
            MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT));
        if(speed_face.bake == nullptr) return false;
    }
    if(speed_face.bake_theme == static_cast<int>(key)) return true;

    // 车速页背景：12-17 用户要求除导航页外一律纯黑，主题底色（含手机自定义纯色）
    // 不再参与；只有手机推的自定义照片底仍然铺照片。
    // 烘焙期间借用 canvas_target，必须先存后还：speed_fill_band 是在分带循环
    // 里调它的，不还的话同一帧随后的 speed_draw 会把光迹画进底图而不是画带，
    // 那条弧就被烘进静态底、每帧 memcpy 出来，圆屏上留下一段永远不动的残迹。
    const CanvasTarget previous_target = canvas_target;
    canvas_target.pixels = speed_face.bake;
    canvas_target.origin_y = 0;
    canvas_target.rows = MOTO_UI_CANVAS_HEIGHT;
    canvas_target.mask = nullptr;
    if(bg_photo) {
        for(int y = 0; y < MOTO_UI_CANVAS_HEIGHT; ++y) {
            std::memcpy(
                speed_face.bake +
                    static_cast<std::size_t>(y) * MOTO_UI_CANVAS_WIDTH,
                custom_bg.pixels +
                    static_cast<std::size_t>(y) * MOTO_UI_CANVAS_WIDTH,
                sizeof(std::uint16_t) * MOTO_UI_CANVAS_WIDTH);
        }
    } else {
        canvas_fill(canvas_pixel(lv_color_black()));
    }
    // 静态底只剩背景本身：设计稿里那两条「光迹细轨」是整圈常亮的细环，上机
    // 看成一条不会动的轨迹，按用户反馈删掉；6°/30° 刻度环改成逐帧旋转，也不
    // 再烘在这里。
    // 不再绘制独立的 1px 最外缘细线，圆角面板遮罩自己收尾。
    canvas_target = previous_target;
    speed_face.bake_theme = static_cast<int>(key);
    std::printf("speed bake: key %u ok\n", static_cast<unsigned>(key));
    return true;
}

void speed_fill_band(int band_y, int band_rows, std::uint16_t *band) {
    if(!speed_build_bake()) {
        canvas_fill(canvas_pixel(lv_color_hex(0x000000)));
        return;
    }
    for(int r = 0; r < band_rows; ++r) {
        std::memcpy(band + static_cast<std::size_t>(r) * MOTO_UI_CANVAS_WIDTH,
                    speed_face.bake + static_cast<std::size_t>(band_y + r) *
                                          MOTO_UI_CANVAS_WIDTH,
                    MOTO_UI_CANVAS_WIDTH * 2U);
    }
}

void speed_draw(bool show_dial) {
    (void)show_dial;
    // 旋转彗星光迹（外圈主光弧 + 内圈回声弧 + 光头柔光）按用户反馈整块删除，
    // 车速页只保留纸面底纹、随帧旋转的刻度环和 LVGL 数字层。
    const float rot_t = speed_frame_rot_t;

    // 6°/30° 刻度环随帧旋转（20s 一圈）。每带都会调一次 speed_draw，因此按带
    // 的 y 范围先剔除，避免整环重算。
    const std::uint16_t tick_ink = canvas_pixel(lv_color_hex(0xFFFFFF));
    const std::uint16_t tick_hot = canvas_pixel(lv_color_hex(0xFFFFFF));
    const int band_top = canvas_min_y();
    const int band_bottom = canvas_max_y();
    for(int deg = 0; deg < 360; deg += 6) {
        const bool major = deg % 30 == 0;
        // 设计稿把刻度圈读作时钟：((a+90)/30)%12 命中当前小时的那一格从 r202
        // 起、加粗、转橙。手机没同步时间时 speed_frame_hour 是 -1，不高亮。
        const bool hour_cell =
            major && speed_frame_hour >= 0 &&
            ((deg + 90) / 30) % 12 == speed_frame_hour;
        // 逐刻度不重复的长短指纹：等距刻度旋转时每个刻度都落在邻居位置，位置
        // 上看不出在动（周期 6°/30°）。用黄金角给每个刻度一个随环走的伪随机
        // 长度，转角就从「位置」变成「图案」可见地转起来。
        const float jitter =
            std::sin(static_cast<float>(deg / 6) * 2.39996323F);
        const float foot =
            (hour_cell ? 202.0F : major ? 208.0F : 213.0F) +
            (hour_cell ? 0.0F : 4.0F * jitter);
        const float rad =
            (static_cast<float>(deg) + rot_t) * 0.017453292519943295F;
        const float sin_r = std::sin(rad);
        const float y0 = 233.0F + foot * sin_r;
        const float y1 = 233.0F + 220.0F * sin_r;
        if(std::max(y0, y1) < static_cast<float>(band_top) ||
           std::min(y0, y1) > static_cast<float>(band_bottom)) {
            continue;
        }
        const float wave = 0.5F + 0.5F * std::cos(rad);
        // 按用户反馈把刻度整体提亮、加粗（原 major 87 / minor 46|41、0.8/0.5px
        // 在圆屏上几乎看不清）。高光带也抬到 65%→100%，只保留最暗那侧的起伏。
        const unsigned base = major ? 165U : 100U;
        const float half = hour_cell ? 1.4F : major ? 1.05F : 0.72F;
        const unsigned alpha = hour_cell
            ? 255U
            : static_cast<unsigned>(
                  static_cast<float>(base) * (165.0F + 90.0F * wave * wave) /
                  255.0F + 0.5F);
        const float cos_r = std::cos(rad);
        speed_segment(233.0F + foot * cos_r, y0,
                      233.0F + 220.0F * cos_r, y1, half,
                      hour_cell ? tick_hot : tick_ink, alpha);
    }
}

void speed_push_rect(int x0, int x1, int band_y, int band_rows,
                     std::uint16_t *band) {
    x0 = std::clamp(x0, 0, MOTO_UI_CANVAS_WIDTH - 1);
    x1 = std::clamp(x1, x0 + 1, MOTO_UI_CANVAS_WIDTH);
    const int width = x1 - x0;
    // QSPI 驱动要求矩形像素连续；将每行目标区段压到 band 开头。
    for(int row = 0; row < band_rows; ++row) {
        std::memmove(band + static_cast<std::size_t>(row) * width,
                     band + static_cast<std::size_t>(row) *
                                MOTO_UI_CANVAS_WIDTH + x0,
                     static_cast<std::size_t>(width) * 2U);
    }
    board_port_push_rect(x0, band_y, x1, band_y + band_rows, band, false);
}

void compositor_frame() {
    // 镜像帧直接写面板；镜像期间合成器让路，避免覆盖实时画面。
    if(mirror_state.active) return;
    const std::int64_t frame_start = esp_timer_get_time();

    // LVGL clears the redraw area itself because the overlay format carries
    // alpha, so the cache needs no separate wipe before the redraw.
    lv_display_t *const overlay = compositor.overlay_display;
    lv_area_t dirty[LV_INV_BUF_SIZE];
    std::uint32_t dirty_count = 0;
    for(std::uint32_t i = 0;
        i < overlay->inv_p && i < LV_INV_BUF_SIZE; ++i) {
        dirty[dirty_count] = overlay->inv_areas[i];
        ++dirty_count;
    }
    // A batched refresh would redraw the union of the pending areas, which
    // costs more than it saves, so every dirty frame is drawn immediately.
    if(dirty_count != 0) {
        lv_refr_now(overlay);
        for(std::uint32_t i = 0; i < dirty_count; ++i) {
            refresh_coverage(compositor.overlay_pixels, MOTO_UI_CANVAS_WIDTH,
                             dirty[i]);
        }
    }
    const std::int64_t after_widgets = esp_timer_get_time();

    const std::uint16_t background = canvas_pixel(
        lv_obj_get_style_bg_color(ui.screen, LV_PART_MAIN));
    std::int64_t fill_us = 0;
    std::int64_t geometry_us = 0;
    std::int64_t overlay_us = 0;
    std::int64_t push_us = 0;
    const bool speed_mode = compositor.page == MOTO_UI_PAGE_SPEED;
    if(speed_mode) {
        const float t = static_cast<float>(esp_timer_get_time() -
                                           speed_face.epoch_us) /
                        1'000'000.0F;
        // 刻度环约 13.8s 一圈（原设计稿 26s 上机被看成静止）。彗星光迹删除后
        // 这是车速页唯一的逐帧旋转元素。
        speed_frame_rot_t = std::fmod(t * 26.0F, 360.0F);
    }
    const ThemeBackgroundOverride &theme_bg = active_theme_background();
    const std::uint16_t *bg_photo =
        (!speed_mode && theme_bg.mode == 2) ? theme_bg.pixels : nullptr;
    // 3D 主题：变化帧直接在 SRAM 条带做一次真实投影，同时顺序复制到 PSRAM
    // 静态层；后续相同画面只按 8 行带 memcpy。相比旧逻辑省去了稳定后第二次
    // 完整光栅化，也不会在位图近似与真实投影之间跳变。
    bool static_3d = !speed_mode && nav_tile_3d &&
                     compositor.map_static != nullptr &&
                     bg_photo == nullptr && theme_bg.mode == 0U;
    bool capture_3d = false;
    std::uint32_t capture_key = 0;
    if(static_3d) {
        const std::uint32_t key = map3d_static_key();
        // 画面是否已经稳住：本帧签名与上一帧完全一致。
        const bool settled = compositor.map_static_prev_valid &&
                             key == compositor.map_static_prev_key;
        compositor.map_static_prev_key = key;
        compositor.map_static_prev_valid = true;
        if(compositor.map_static_valid && key == compositor.map_static_key) {
            // 静态层与当前画面一致：直接逐带 memcpy。
        } else {
            static_3d = false;
            // 只在画面稳住的那一帧缓存：连续变化说明正在转弯/缩放，抄进 PSRAM
            // 的 434KB 下一帧就作废，纯属白烧带宽。
            capture_3d = settled;
            capture_key = key;
        }
    }
    if(!static_3d && !speed_mode) {
        geo_collect();
    }
    // 进度弧：深色主题都画（含 3D 夜）；3D 的弧不进静态层，逐带在 memcpy 之后
    // 压上去，进度变化无需重建地图。
    const bool arc_visible = classic_root != nullptr && classic_guidance_had;
    int band_index = 0;
    for(int band_y = 0; band_y < MOTO_UI_CANVAS_HEIGHT;
        band_y += kBandRows) {
        const int band_rows = std::min(kBandRows,
                                       MOTO_UI_CANVAS_HEIGHT - band_y);
        std::uint16_t *const band = compositor.bands[band_index];
        band_index = (band_index + 1) % kBandBuffers;
        canvas_target.pixels = band;
        canvas_target.origin_y = band_y;
        canvas_target.rows = band_rows;

        const std::int64_t t0 = esp_timer_get_time();
        if(speed_mode) {
            // 车速页：整屏静态底从烘焙缓冲 memcpy，旋转刻度环随后绘制。
            speed_fill_band(band_y, band_rows, band);
        } else if(static_3d) {
            // 3D 静态层已整屏渲染；所有输出帧都来自同一真实 3D 投影。
            std::memcpy(band,
                        compositor.map_static +
                            static_cast<std::size_t>(band_y) *
                                MOTO_UI_CANVAS_WIDTH,
                        sizeof(std::uint16_t) *
                            static_cast<std::size_t>(MOTO_UI_CANVAS_WIDTH) *
                            static_cast<std::size_t>(band_rows));
            if(arc_visible) canvas_progress_arc();
        } else {
            // 墨黑：整屏铺平底色，靠面板圆形遮罩收边（用户反馈删掉外圈黑边）。
            // 3D 夜：天空/地面两段底色本身就铺满整屏，不需要先 canvas_fill。
            if(bg_photo != nullptr) {
                std::memcpy(band,
                            bg_photo +
                                static_cast<std::size_t>(band_y) *
                                    MOTO_UI_CANVAS_WIDTH,
                            sizeof(std::uint16_t) *
                                static_cast<std::size_t>(MOTO_UI_CANVAS_WIDTH) *
                                static_cast<std::size_t>(band_rows));
            } else if(nav_tile_3d && theme_bg.mode == 0U) {
                canvas_3d_backdrop();
            } else {
                canvas_fill(background);
            }
        }
        const std::int64_t t1 = esp_timer_get_time();
        if(speed_mode) {
            speed_draw(true);
        } else if(static_3d) {
            // 静态层已含道路/建筑/路线，无需再画。
        } else {
            map_render_geometry(true);
            if(capture_3d) {
                // 只缓存地图，不缓存进度弧与 HUD；顺序写 PSRAM 比整屏随机光栅化
                // 更快，下一帧命中后即可省掉全部几何绘制。
                std::memcpy(compositor.map_static +
                                static_cast<std::size_t>(band_y) *
                                    MOTO_UI_CANVAS_WIDTH,
                            band,
                            sizeof(std::uint16_t) *
                                static_cast<std::size_t>(MOTO_UI_CANVAS_WIDTH) *
                                static_cast<std::size_t>(band_rows));
            }
            if(arc_visible) {
                // 进度弧只在导航引导存在时绘制；等待页只留主题背景。
                canvas_progress_arc();
            }
        }
        const std::int64_t t2 = esp_timer_get_time();
        compositor_blend_overlay(band, band_y, band_rows);
        const std::int64_t t4 = esp_timer_get_time();
        // The panel is only 60 Hz while a frame already spans several refresh
        // periods, so waiting for the tear-effect edge no longer keeps the
        // write ahead of the scan: it only stalls the pipeline for 7-15 ms.
        // 子矩形推送在本屏产生横向花纹，恢复稳定的整屏分带推送。
        board_port_push_rect(0, band_y, MOTO_UI_CANVAS_WIDTH,
                             band_y + band_rows, band, false);
        const std::int64_t t5 = esp_timer_get_time();
        fill_us += t1 - t0;
        geometry_us += t2 - t1;
        overlay_us += t4 - t2;
        push_us += t5 - t4;
    }
    const std::int64_t frame_end = esp_timer_get_time();
    if(capture_3d) {
        compositor.map_static_key = capture_key;
        compositor.map_static_valid = true;
    }
    if(speed_mode) speed_full_refresh_pending = false;

    ++compositor.frames;
    compositor.us_widgets +=
        static_cast<std::uint64_t>(after_widgets - frame_start);
    compositor.us_fill += static_cast<std::uint64_t>(fill_us);
    compositor.us_geometry += static_cast<std::uint64_t>(geometry_us);
    compositor.us_overlay += static_cast<std::uint64_t>(overlay_us);
    compositor.us_push += static_cast<std::uint64_t>(push_us);
    const std::uint64_t total =
        static_cast<std::uint64_t>(frame_end - frame_start);
    compositor.us_total += total;
    compositor.us_total_max = std::max(compositor.us_total_max, total);

    if(frame_end - compositor.last_log_us > 5'000'000) {
        const double frames = static_cast<double>(std::max<std::uint64_t>(
            compositor.frames, 1));
        const double window_us =
            static_cast<double>(frame_end - compositor.last_log_us);
        std::printf("nav comp: %.1f fps, frame %.1f/%.1f ms avg/max, "
                    "widgets %.1f fill %.1f geo %.1f overlay %.1f "
                    "push %.1f\n",
                    frames * 1'000'000.0 / window_us,
                    static_cast<double>(compositor.us_total) / frames / 1000.0,
                    static_cast<double>(compositor.us_total_max) / 1000.0,
                    static_cast<double>(compositor.us_widgets) / frames / 1000.0,
                    static_cast<double>(compositor.us_fill) / frames / 1000.0,
                    static_cast<double>(compositor.us_geometry) / frames / 1000.0,
                    static_cast<double>(compositor.us_overlay) / frames / 1000.0,
                    static_cast<double>(compositor.us_push) / frames / 1000.0);
        compositor.frames = 0;
        compositor.us_widgets = 0;
        compositor.us_fill = 0;
        compositor.us_geometry = 0;
        compositor.us_overlay = 0;
        compositor.us_push = 0;
        compositor.us_total = 0;
        compositor.us_total_max = 0;
        compositor.last_log_us = frame_end;
    }
}

// 这里不能按「覆盖层没有失效区就跳帧」省电：地图与触摸层
// （ui.nav_map）挂在面板所绑的主显示上，只有 HUD/等待页控件在
// compositor.overlay_root 上，合成器自己画进画布的那部分变化更不会记进
// overlay->inv_p。跳帧判据因此看不见平移/缩放和背景切换，实测上机是滑动双击
// 更涩、结束导航后等待页画一半。要保持每帧都合成。
void compositor_tick(lv_timer_t *timer) {
    LV_UNUSED(timer);
    if(!compositor.running) return;
    if(mirror_state.active) return;  // 投屏期间面板归镜像
    compositor_frame();
}

bool compositor_running() { return compositor.running; }

bool compositor_init() {
    if(compositor.ready) return true;
    const std::uint32_t overlay_bytes =
        static_cast<std::uint32_t>(MOTO_UI_CANVAS_WIDTH) *
        static_cast<std::uint32_t>(MOTO_UI_CANVAS_HEIGHT) * 4U;
    auto *overlay = static_cast<std::uint32_t *>(
        heap_caps_malloc(overlay_bytes, MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT));
    if(overlay == nullptr) {
        ESP_LOGE("nav_compositor", "overlay PSRAM alloc failed (%lu bytes)",
                 static_cast<unsigned long>(overlay_bytes));
        return false;
    }
    std::memset(overlay, 0, overlay_bytes);

    const std::size_t band_bytes =
        static_cast<std::size_t>(MOTO_UI_CANVAS_WIDTH) * kBandRows * 2U;
    for(auto &band : compositor.bands) {
        // band 必须在内部 RAM：board_port_push_rect() 只对内部 RAM 缓冲直接
        // 下 esp_lcd_panel_draw_bitmap(DMA)，落在 PSRAM 就要走 push_rows_bounced
        // 逐行 CPU 搬运。实测 push 从 7-10ms 涨到 26-30ms、整帧
        // 104-116ms(max 170ms)、fps 从 22-26 掉到 8-9。
        band = static_cast<std::uint16_t *>(
            heap_caps_malloc(band_bytes, MALLOC_CAP_INTERNAL | MALLOC_CAP_8BIT));
        if(band == nullptr) {
            // 保底：内部 RAM 拿不到就走 PSRAM。push 会退化为逐行 bounce
            // （fps 从 22-26 掉到 8-9），但车速页至少能显示而不是整页黑。
            band = static_cast<std::uint16_t *>(
                heap_caps_malloc(band_bytes, MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT));
            if(band == nullptr) {
                ESP_LOGE("nav_compositor",
                         "band alloc failed even in PSRAM (%u bytes)",
                         static_cast<unsigned>(band_bytes));
                return false;
            }
            ESP_LOGW("nav_compositor",
                     "band %zu degraded to PSRAM (%u bytes, internal largest=%u); "
                     "expect lower fps",
                     static_cast<size_t>(&band - compositor.bands),
                     static_cast<unsigned>(band_bytes),
                     static_cast<unsigned>(
                         heap_caps_get_largest_free_block(MALLOC_CAP_INTERNAL)));
        }
        std::memset(band, 0, band_bytes);
    }

    const std::size_t coverage_bytes =
        static_cast<std::size_t>(kCoverageCols) * kCoverageRows;
    compositor.coverage = static_cast<std::uint8_t *>(
        heap_caps_malloc(coverage_bytes, MALLOC_CAP_INTERNAL | MALLOC_CAP_8BIT));
    if(compositor.coverage == nullptr) {
        ESP_LOGE("nav_compositor", "coverage alloc failed (%u bytes)",
                 static_cast<unsigned>(coverage_bytes));
        return false;
    }
    std::memset(compositor.coverage, 0, coverage_bytes);

    // 3D 静态地图层：整屏 RGB565。分配失败只影响 3D 主题的帧率（回退逐帧
    // 光栅），其它主题不受影响。
    const std::size_t map_static_bytes =
        static_cast<std::size_t>(MOTO_UI_CANVAS_WIDTH) *
        static_cast<std::size_t>(MOTO_UI_CANVAS_HEIGHT) * 2U;
    compositor.map_static = static_cast<std::uint16_t *>(
        heap_caps_malloc(map_static_bytes, MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT));
    if(compositor.map_static == nullptr) {
        ESP_LOGW("nav_compositor",
                 "3D map cache alloc failed (%u bytes); 3D stays per-frame",
                 static_cast<unsigned>(map_static_bytes));
    } else {
        std::memset(compositor.map_static, 0, map_static_bytes);
    }

    lv_display_t *const main_display = lv_display_get_default();
    lv_display_t *const display =
        lv_display_create(MOTO_UI_CANVAS_WIDTH, MOTO_UI_CANVAS_HEIGHT);
    if(display == nullptr) {
        ESP_LOGE("nav_compositor", "lv_display_create failed");
        return false;
    }
    lv_display_set_color_format(display, LV_COLOR_FORMAT_ARGB8888);
    // Partial rendering was measured and lost: slicing a 206x176 dirty area
    // into 12-row strips re-runs LVGL's whole draw pipeline per strip, which
    // costs more than rasterising straight into the cache.
    lv_display_set_buffers(display, overlay, nullptr, overlay_bytes,
                           LV_DISPLAY_RENDER_MODE_DIRECT);
    lv_display_set_flush_cb(display, overlay_flush_noop);
    lv_timer_pause(lv_display_get_refr_timer(display));
    // Creating a display makes it the default one; the boot and page screens
    // must keep resolving to the panel-attached display.
    if(main_display != nullptr) lv_display_set_default(main_display);

    lv_obj_t *const screen = lv_display_get_screen_active(display);
    lv_obj_set_style_bg_opa(screen, LV_OPA_TRANSP, 0);
    lv_obj_remove_flag(screen, LV_OBJ_FLAG_SCROLLABLE);

    compositor.overlay_display = display;
    compositor.overlay_pixels = overlay;
    compositor.overlay_root = make_layer(screen);
    lv_obj_add_flag(compositor.overlay_root, LV_OBJ_FLAG_HIDDEN);
    compositor.timer = lv_timer_create(compositor_tick, 8, nullptr);
    lv_timer_pause(compositor.timer);
    build_ring_table();
    // Ring annuli are no longer composited (see compositor_frame); skip baking
    // the block-averaged alpha plane so the PSRAM it would occupy stays free.
    // ring_alpha_q_ready stays false.
    compositor.ready = true;
    return true;
}

void refresh_lifecycle();

// 面板归属：合成器（导航/车速页）与投屏镜像都直接写屏，LVGL 主显示刷新
// 只能在两者都不占屏时打开。此前投屏结束会无条件把主刷新重新打开，而
// 合成器仍在跑时没人把它关回去——两个写入者互相覆盖，导航页就在合成器
// 画面与 LVGL 画面之间来回闪，未重绘区域还留着投屏画面的网格碎点，重启
// 才恢复。所有占屏状态变化都走这里重申归属。
void sync_panel_owner() {
    board_port_set_main_refresh(!compositor.running && !mirror_state.active);
}

void compositor_start(moto_ui_page_t page) {
    if(!compositor.ready) return;
    // show_page() runs on every snapshot; only a real page switch restarts.
    if(compositor.running && compositor.page == page) {
        // 页面没变也要重申归属：投屏结束会把主刷新重新打开，必须由这里
        // 关回去，否则 LVGL 会一直和合成器抢屏。
        sync_panel_owner();
        return;
    }
    if(!compositor.running) {
        compositor.running = true;
        compositor.last_log_us = esp_timer_get_time();
        if(ui.nav_map_surface != nullptr) {
            lv_obj_add_flag(ui.nav_map_surface, LV_OBJ_FLAG_HIDDEN);
        }
        lv_obj_remove_flag(compositor.overlay_root, LV_OBJ_FLAG_HIDDEN);
        lv_timer_resume(compositor.timer);
    }
    compositor.page = page;
    // 进入导航页 / 切页时静态地图层必须作废：上一次会话可能只写了一半就退出，
    // 若本次画面签名恰好相同，第一帧就会把那份残缺缓冲整屏搬上屏，表现为
    // 「进入导航页是横条花，退出再进又正常」。
    compositor.map_static_valid = false;
    // 上一帧签名也要作废，否则跨会话残留的签名会让切页后第一帧被误判成「已稳住」
    // 而缓存一份只画了一半的画面。
    compositor.map_static_prev_valid = false;
    const bool speed = page == MOTO_UI_PAGE_SPEED;
    if(speed) {
        if(classic_root != nullptr) {
            lv_obj_add_flag(classic_root, LV_OBJ_FLAG_HIDDEN);
        }
        if(ui.nav_lifecycle != nullptr) {
            lv_obj_add_flag(ui.nav_lifecycle, LV_OBJ_FLAG_HIDDEN);
        }
        for(auto *label : ui.nav_road_name_labels) {
            if(label != nullptr) lv_obj_add_flag(label, LV_OBJ_FLAG_HIDDEN);
        }
        if(speed_face.root != nullptr) {
            lv_obj_remove_flag(speed_face.root, LV_OBJ_FLAG_HIDDEN);
        }
        speed_face.epoch_us = esp_timer_get_time();
        speed_full_refresh_pending = true;
    } else {
        if(classic_root != nullptr && classic_guidance_had) {
            lv_obj_set_style_opa(classic_root, LV_OPA_COVER, 0);
            lv_obj_remove_flag(classic_root, LV_OBJ_FLAG_HIDDEN);
        }
        if(speed_face.root != nullptr) {
            lv_obj_add_flag(speed_face.root, LV_OBJ_FLAG_HIDDEN);
        }
        // 车速页曾隐藏等待导航覆盖层；回到导航页必须按当前状态恢复，
        // 否则等待页只剩背景。
        refresh_lifecycle();
    }
    lv_obj_invalidate(compositor.overlay_root);
    sync_panel_owner();
}

void compositor_stop() {
    if(!compositor.running) return;
    compositor.running = false;
    lv_timer_pause(compositor.timer);
    lv_obj_add_flag(compositor.overlay_root, LV_OBJ_FLAG_HIDDEN);
    if(ui.nav_map_surface != nullptr) {
        lv_obj_remove_flag(ui.nav_map_surface, LV_OBJ_FLAG_HIDDEN);
    }
    sync_panel_owner();
}

// 3 秒无新帧说明手机侧已停止导航/断链，交还普通导航渲染。
// 高德退到后台后 iOS 暂停渲染、不再有新帧，但用户要求画面一直在
// （后台导航仍在继续），所以这里不做空闲超时恢复：镜像只在用户
// 手动切页或 BLE 断开时由外部显式恢复。
constexpr std::uint32_t kMirrorIdleTimeoutMs = 0x7FFFFFFFu;

namespace {
// BLE 断开（高德退出或手机断链）时由传输层置位，交给 LVGL 定时器
// 线程安全地恢复默认界面，避免在 NimBLE 任务里直接操作 LVGL。
std::atomic<bool> g_mirror_stop_request{false};
}  // namespace

extern "C" void moto_nav_ui_request_stop_mirror(void) {
    g_mirror_stop_request.store(true);
}

void mirror_timeout_tick(lv_timer_t *timer) {
    LV_UNUSED(timer);
    if(g_mirror_stop_request.exchange(false)) {
        mirror_restore_locked();
        return;
    }
    if(mirror_state.active &&
       lv_tick_elaps(mirror_state.last_frame_tick) > kMirrorIdleTimeoutMs) {
        mirror_restore_locked();
    }
}

void mirror_restore_locked() {
    if(!mirror_state.active) return;
    mirror_state.active = false;
    if(mirror_state.timer != nullptr) lv_timer_pause(mirror_state.timer);
    // 车速页的合成器只推圆环所在横带，投屏期间直接写屏的像素落在圆环
    // 以外区域不会被覆盖，会留下网状碎点。退出镜像先把整屏刷黑一次。
    if(compositor.bands[0] != nullptr) {
        std::memset(compositor.bands[0], 0,
                    static_cast<std::size_t>(MOTO_UI_CANVAS_WIDTH) *
                        static_cast<std::size_t>(kBandRows) * 2U);
        for(int y = 0; y < MOTO_UI_CANVAS_HEIGHT; y += kBandRows) {
            const int rows = std::min(static_cast<int>(kBandRows),
                                      static_cast<int>(MOTO_UI_CANVAS_HEIGHT) - y);
            board_port_push_rect(0, y, MOTO_UI_CANVAS_WIDTH, y + rows,
                                 compositor.bands[0], false);
        }
    }
    // 合成器在跑就先让它整屏重绘：它每帧全屏分带推送，能把投屏残留的
    // 网格碎点全部抹掉；面板归属交给 sync_panel_owner()，合成器不占屏时
    // 才把主刷新还给 LVGL。
    if(compositor.running) {
        lv_timer_resume(compositor.timer);
        lv_obj_invalidate(compositor.overlay_root);
    }
    sync_panel_owner();
    // mirror 是直接写屏、不在 LVGL 的脏区记录里，必须整屏失效重绘。
    lv_obj_invalidate(lv_screen_active());
    std::printf("nav mirror: stopped\n");
}

void mirror_begin_locked() {
    if(mirror_state.active) return;
    g_mirror_stop_request.store(false);
    mirror_state.active = true;
    // 镜像启动时刻的内部堆水位：与连接时刻对比，判断 62KB 是被
    // BLE 连接吃掉还是被镜像/解码路径吃掉。
    std::printf("mirror begin heap: internal=%u largest=%u\n",
                static_cast<unsigned>(
                    heap_caps_get_free_size(MALLOC_CAP_INTERNAL)),
                static_cast<unsigned>(
                    heap_caps_get_largest_free_block(MALLOC_CAP_INTERNAL)));
    sync_panel_owner();
    if(compositor.timer != nullptr) lv_timer_pause(compositor.timer);
    if(mirror_state.timer == nullptr) {
        mirror_state.timer = lv_timer_create(mirror_timeout_tick, 250, nullptr);
    } else {
        lv_timer_resume(mirror_state.timer);
    }
    std::printf("nav mirror: started\n");
}

// 镜像放大专用：手机受 BLE 带宽限制只发 256x256，圆屏是 466x466，
// 之前用最近邻放大（非整数倍 1.82x）会直接留下块边和锯齿。
// 这里做可分离双线性：先按源行横向插值到目标宽度（3 行环形缓存，
// 每个源行只算一次），再沿垂直方向插值成图。
// JPEG_PIXEL_FORMAT_RGB565_BE 是按屏端字节序存的，解包/回写都要换序。
inline std::uint16_t mirror_lerp565(std::uint16_t a, std::uint16_t b, int w) {
    const std::int32_t x = __builtin_bswap16(a);
    const std::int32_t y = __builtin_bswap16(b);
    const std::int32_t ar = (x >> 11) & 31, ag = (x >> 5) & 63, ab = x & 31;
    const std::int32_t br = (y >> 11) & 31, bg = (y >> 5) & 63, bb = y & 31;
    const std::int32_t r = ar + (((br - ar) * w + 127) >> 8);
    const std::int32_t g = ag + (((bg - ag) * w + 127) >> 8);
    const std::int32_t c = ab + (((bb - ab) * w + 127) >> 8);
    return __builtin_bswap16(
        static_cast<std::uint16_t>((r << 11) | (g << 5) | c));
}

// 像素中心对齐：src = (dst + 0.5) * scale - 0.5，用 1/256 定点表示。
inline void mirror_map_axis(int dst, int src_side, int dst_side, int *base,
                            int *frac) {
    std::int32_t pos =
        (static_cast<std::int32_t>(dst) * 2 + 1) * src_side * 128 / dst_side - 128;
    if(pos < 0) pos = 0;
    if(pos > (src_side - 1) * 256) pos = (src_side - 1) * 256;
    *base = static_cast<int>(pos >> 8);
    *frac = static_cast<int>(pos & 0xFF);
}

void mirror_hinterp_row(const std::uint16_t *src_row, int source_w,
                        std::uint16_t *out) {
    for(int x = 0; x < MOTO_UI_CANVAS_WIDTH; ++x) {
        int x0 = 0, fx = 0;
        mirror_map_axis(x, source_w, MOTO_UI_CANVAS_WIDTH, &x0, &fx);
        const int x1 = (x0 + 1 < source_w) ? x0 + 1 : x0;
        out[x] = mirror_lerp565(src_row[x0], src_row[x1], fx);
    }
}

void mirror_upscale_bilinear(const std::uint16_t *src, int source_w,
                             int source_h, std::uint16_t *dst) {
    static std::uint16_t ring[3][MOTO_UI_CANVAS_WIDTH];
    static int ring_y[3] = {-1, -1, -1};
    for(int y = 0; y < MOTO_UI_CANVAS_HEIGHT; ++y) {
        int y0 = 0, fy = 0;
        mirror_map_axis(y, source_h, MOTO_UI_CANVAS_HEIGHT, &y0, &fy);
        const int y1 = (y0 + 1 < source_h) ? y0 + 1 : y0;
        const int s0 = y0 % 3;
        const int s1 = y1 % 3;
        if(ring_y[s0] != y0) {
            mirror_hinterp_row(src + static_cast<std::size_t>(y0) * source_w,
                               source_w, ring[s0]);
            ring_y[s0] = y0;
        }
        const std::uint16_t *row0 = ring[s0];
        const std::uint16_t *row1 = row0;
        if(y1 != y0) {
            // y1 = y0 + 1，所以 s1 != s0 恒成立，缓存槽不会互相踩。
            if(ring_y[s1] != y1) {
                mirror_hinterp_row(
                    src + static_cast<std::size_t>(y1) * source_w,
                    source_w, ring[s1]);
                ring_y[s1] = y1;
            }
            row1 = ring[s1];
        }
        std::uint16_t *out = dst + static_cast<std::size_t>(y) * MOTO_UI_CANVAS_WIDTH;
        if(fy == 0 || row1 == row0) {
            std::memcpy(out, row0, MOTO_UI_CANVAS_WIDTH * sizeof(std::uint16_t));
        } else {
            for(int x = 0; x < MOTO_UI_CANVAS_WIDTH; ++x) {
                out[x] = mirror_lerp565(row0[x], row1[x], fy);
            }
        }
    }
}

// 镜像帧放大：先按源尺寸建好像素映射表，横向插值结果按源行号做 2 槽环形
// 缓存，纵向再插一次，输出直接落在合成器的内部 RAM 行带里。
static std::uint16_t s_mc_base[MOTO_UI_CANVAS_WIDTH];
static std::uint8_t s_mc_frac[MOTO_UI_CANVAS_WIDTH];
static std::uint16_t s_mr_base[MOTO_UI_CANVAS_HEIGHT];
static std::uint8_t s_mr_frac[MOTO_UI_CANVAS_HEIGHT];
static int s_map_sw = 0;
static int s_map_sh = 0;

static void mirror_build_map(int src_side, int dst_side, std::uint16_t *base,
                             std::uint8_t *frac) {
    for(int i = 0; i < dst_side; ++i) {
        std::int32_t pos =
            (static_cast<std::int32_t>(i) * 2 + 1) * src_side * 128 / dst_side - 128;
        if(pos < 0) pos = 0;
        if(pos > (src_side - 1) * 256) pos = (src_side - 1) * 256;
        base[i] = static_cast<std::uint16_t>(pos >> 8);
        frac[i] = static_cast<std::uint8_t>(pos & 0xFF);
    }
}

// 与 mirror_upscale_bilinear 同算法，但映射表预计算 + 省掉字节序转换，
// 并且横向插值结果保留每通道 16 位（2 行 × 3 通道环形缓存）。
// 关键：横向结果不能先塞回 RGB565 再纵向插值。5 bit 通道在半程值上舍入
// 两次，会在文字边缘产生黄/蓝描边——实测 320x320 的站名整片"发花"，
// 离线按同样定点复现确认；宽精度一次量化后描边消失，观感接近 bicubic。
// 缓存行放内部 RAM：纵插每个像素要读 6 个 int16，PSRAM 版实测整帧放大
// 62-72ms，内部 RAM 版把中间行读写换成片上 RAM，是帧率的主要来源。
// 环形缓存固定放 .bss：内部 RAM 紧张时 heap_caps_malloc 会失败退回 PSRAM，
// 纵插每像素读 6 个 int16 变成 6 次外部总线访问，整帧放大直接从 ~40ms 掉到 118ms。
static std::int16_t s_wide_rows[2 * 3 * MOTO_UI_CANVAS_WIDTH];
static int s_wide_ring_y[2] = {-1, -1};

static void mirror_hinterp_wide(const std::uint16_t *src_row, int source_w,
                                int slot) {
    std::int16_t *r = s_wide_rows + (slot * 3 + 0) * MOTO_UI_CANVAS_WIDTH;
    std::int16_t *g = s_wide_rows + (slot * 3 + 1) * MOTO_UI_CANVAS_WIDTH;
    std::int16_t *b = s_wide_rows + (slot * 3 + 2) * MOTO_UI_CANVAS_WIDTH;
    for(int x = 0; x < MOTO_UI_CANVAS_WIDTH; ++x) {
        const int x0 = s_mc_base[x];
        const int fx = s_mc_frac[x];
        const int x1 = (x0 + 1 < source_w) ? x0 + 1 : x0;
        // 解码输出是 RGB565_BE：必须先换序再拆通道。直接按小端 u16
        // 拆出来的是跨通道混合位域（R/G/B 位互相穿插），插值会把
        // 通道混在一起，边缘出现满屏彩色噪点（实测「发花」）。
        const std::int32_t a = __builtin_bswap16(src_row[x0]);
        const std::int32_t c = __builtin_bswap16(src_row[x1]);
        const std::int32_t ar = (a >> 11) & 31, ag = (a >> 5) & 63, ab = a & 31;
        const std::int32_t cr = (c >> 11) & 31, cg = (c >> 5) & 63, cb = c & 31;
        r[x] = static_cast<std::int16_t>(ar + (((cr - ar) * fx + 127) >> 8));
        g[x] = static_cast<std::int16_t>(ag + (((cg - ag) * fx + 127) >> 8));
        b[x] = static_cast<std::int16_t>(ab + (((cb - ab) * fx + 127) >> 8));
    }
}

static void mirror_prepare_maps(int source_w, int source_h) {
    if(source_w == s_map_sw && source_h == s_map_sh) return;
    mirror_build_map(source_w, MOTO_UI_CANVAS_WIDTH, s_mc_base, s_mc_frac);
    mirror_build_map(source_h, MOTO_UI_CANVAS_HEIGHT, s_mr_base, s_mr_frac);
    s_map_sw = source_w;
    s_map_sh = source_h;
    s_wide_ring_y[0] = s_wide_ring_y[1] = -1;
}

// 只放大输出行区间 [y_begin, y_end)，写进 dst（行宽 dst_stride）。分带渲染
// 靠它把结果直接落在内部 RAM 行带里，不必先写满 434KB 的 PSRAM 画布。
// 行顺序必须递增：横向环形缓存按源行号命中，顺序扫描才能每个源行只算一次。
static void mirror_upscale_rows(const std::uint16_t *src, int source_w,
                                int source_h, int y_begin, int y_end,
                                std::uint16_t *dst, int dst_stride) {
    // Wi-Fi 通道直接发 466 原图，源尺寸与画布相同：映射表是恒等映射，
    // 再做一遍横向/纵向双线性等于白跑 21 万像素的插值（实测 ~40ms/帧）。
    // 这种情况逐行 memcpy 即可，输出与原图逐字节一致，不损失任何清晰度。
    if(source_w == MOTO_UI_CANVAS_WIDTH && source_h == MOTO_UI_CANVAS_HEIGHT) {
        for(int y = y_begin; y < y_end; ++y) {
            std::memcpy(dst + static_cast<std::size_t>(y - y_begin) *
                                  static_cast<std::size_t>(dst_stride),
                        src + static_cast<std::size_t>(y) * source_w,
                        MOTO_UI_CANVAS_WIDTH * sizeof(std::uint16_t));
        }
        return;
    }
    mirror_prepare_maps(source_w, source_h);
    for(int y = y_begin; y < y_end; ++y) {
        const int y0 = s_mr_base[y];
        const int fy = s_mr_frac[y];
        const int y1 = (y0 + 1 < source_h) ? y0 + 1 : y0;
        // 2 槽奇偶环形缓存：同一输出行最多引用 y0/y1 两个源行，
        // 相邻源行奇偶不同必然落在不同槽，槽内按 y 值判缓存命中。
        const int s0 = y0 & 1;
        const int s1 = y1 & 1;
        if(s_wide_ring_y[s0] != y0) {
            mirror_hinterp_wide(src + static_cast<std::size_t>(y0) * source_w,
                                source_w, s0);
            s_wide_ring_y[s0] = y0;
        }
        if(y1 != y0 && s_wide_ring_y[s1] != y1) {
            mirror_hinterp_wide(src + static_cast<std::size_t>(y1) * source_w,
                                source_w, s1);
            s_wide_ring_y[s1] = y1;
        }
        const std::int16_t *r0 = s_wide_rows + (s0 * 3 + 0) * MOTO_UI_CANVAS_WIDTH;
        const std::int16_t *g0 = s_wide_rows + (s0 * 3 + 1) * MOTO_UI_CANVAS_WIDTH;
        const std::int16_t *b0 = s_wide_rows + (s0 * 3 + 2) * MOTO_UI_CANVAS_WIDTH;
        const std::int16_t *r1 = s_wide_rows + (s1 * 3 + 0) * MOTO_UI_CANVAS_WIDTH;
        const std::int16_t *g1 = s_wide_rows + (s1 * 3 + 1) * MOTO_UI_CANVAS_WIDTH;
        const std::int16_t *b1 = s_wide_rows + (s1 * 3 + 2) * MOTO_UI_CANVAS_WIDTH;
        std::uint16_t *out = dst + static_cast<std::size_t>(y - y_begin) *
                                       static_cast<std::size_t>(dst_stride);
        if(y1 == y0 || fy == 0) {
            // 整数行：跳过纵向插值，只做通道打包。
            for(int x = 0; x < MOTO_UI_CANVAS_WIDTH; ++x) {
                out[x] = static_cast<std::uint16_t>(__builtin_bswap16(
                    static_cast<std::uint16_t>((r0[x] << 11) | (g0[x] << 5) |
                                               b0[x])));
            }
            continue;
        }
        for(int x = 0; x < MOTO_UI_CANVAS_WIDTH; ++x) {
            const int r = r0[x] + (((r1[x] - r0[x]) * fy + 127) >> 8);
            const int g = g0[x] + (((g1[x] - g0[x]) * fy + 127) >> 8);
            const int b = b0[x] + (((b1[x] - b0[x]) * fy + 127) >> 8);
            out[x] = static_cast<std::uint16_t>(__builtin_bswap16(
                static_cast<std::uint16_t>((r << 11) | (g << 5) | b)));
        }
    }
}

// 整幅放大：仅作为带缓冲不可用时的兜底路径。
static void mirror_upscale_bilinear_fast(const std::uint16_t *src, int source_w,
                                         int source_h, std::uint16_t *dst) {
    mirror_upscale_rows(src, source_w, source_h, 0, MOTO_UI_CANVAS_HEIGHT, dst,
                        MOTO_UI_CANVAS_WIDTH);
}

// 长按 3 秒跳车速页，不再画任何进度动画；nav_hold_active/nav_hold_tick
// 只用于判定按住时长。

extern "C" bool moto_nav_ui_set_mirror_jpeg(const std::uint8_t *data,
                                            std::size_t size,
                                            std::uint16_t width,
                                            std::uint16_t height) {
    if(data == nullptr || size == 0 || width == 0 || height == 0 ||
       width > 512 || height > 512) {
        return false;
    }
    // 用户手动滑到其它页面（车速/音乐等）时不能继续用镜像覆盖屏幕，
    // 否则刚滑走就被下一帧拉回导航画面。回到导航页后下一帧自动恢复。
    if(ui.page != MOTO_UI_PAGE_NAVIGATION) {
        mirror_restore_locked();
        return false;
    }
    // 复用解码器：每帧 open/close 会在内部堆反复分配/释放，长时间运行
    // 造成内存碎片甚至分配失败，进而触发 BLE 断链/重启。尺寸不变就复用。
    static jpeg_dec_handle_t s_decoder = nullptr;
    static std::uint16_t s_decoder_w = 0;
    static std::uint16_t s_decoder_h = 0;
    if(s_decoder == nullptr || s_decoder_w != width || s_decoder_h != height) {
        if(s_decoder != nullptr) {
            jpeg_dec_close(s_decoder);
            s_decoder = nullptr;
        }
        jpeg_dec_config_t config{};
        config.output_type = JPEG_PIXEL_FORMAT_RGB565_BE;
        config.scale = {0, 0};
        config.clipper = {0, 0};
        config.rotate = JPEG_ROTATE_0D;
        config.block_enable = false;
        if(jpeg_dec_open(&config, &s_decoder) != JPEG_ERR_OK ||
           s_decoder == nullptr) {
            s_decoder = nullptr;
            return false;
        }
        s_decoder_w = width;
        s_decoder_h = height;
    }
    jpeg_dec_handle_t decoder = s_decoder;
    jpeg_dec_io_t io{};
    io.inbuf = const_cast<std::uint8_t *>(data);
    io.inbuf_len = static_cast<int>(size);
    jpeg_dec_header_info_t header{};
    bool ok = jpeg_dec_parse_header(decoder, &io, &header) == JPEG_ERR_OK &&
              header.width == width && header.height == height;
    int out_len = 0;
    if(ok) {
        ok = jpeg_dec_get_outbuf_len(decoder, &out_len) == JPEG_ERR_OK &&
             out_len > 0;
    }
    if(ok) {
        const std::size_t needed = static_cast<std::size_t>(out_len);
        if(mirror_state.source == nullptr ||
           mirror_state.source_bytes < needed) {
            if(mirror_state.source != nullptr) {
                heap_caps_free(mirror_state.source);
            }
            mirror_state.source = static_cast<std::uint16_t *>(
                heap_caps_aligned_alloc(16, needed,
                                        MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT));
            mirror_state.source_bytes =
                mirror_state.source != nullptr ? needed : 0;
            ok = mirror_state.source != nullptr;
        }
    }
    if(ok) {
        io.outbuf = reinterpret_cast<std::uint8_t *>(mirror_state.source);
        io.out_size = out_len;
        ok = jpeg_dec_process(decoder, &io) == JPEG_ERR_OK;
    }
    if(!ok) {
        // 解码失败时丢掉句柄，下一帧重建，避免坏状态持续。
        if(s_decoder != nullptr) {
            jpeg_dec_close(s_decoder);
            s_decoder = nullptr;
            s_decoder_w = 0;
            s_decoder_h = 0;
        }
        return false;
    }

    const int source_w = header.width;
    const int source_h = header.height;
    mirror_begin_locked();
    mirror_state.last_frame_tick = lv_tick_get();
    bool pushed = true;
    // 分带渲染：复用合成器的两条 8 行内部 RAM 带（镜像期间合成器定时器处于
    // 暂停状态，缓冲区空闲）。放大结果直接写进内部 RAM 再走 DMA，省掉往
    // 434KB PSRAM 画布写一遍、push 时再从 PSRAM 逐行搬回内部 RAM 两遍外部
    // 总线流量——实测这两段是 up=70ms / push=48ms 的主因。双缓冲让下一条带
    // 的计算与上一条带的 QSPI 传输重叠。
    if(compositor.bands[0] != nullptr && compositor.bands[1] != nullptr) {
        int band_index = 0;
        for(int band_y = 0; band_y < MOTO_UI_CANVAS_HEIGHT;
            band_y += kBandRows) {
            const int band_rows =
                std::min(kBandRows, MOTO_UI_CANVAS_HEIGHT - band_y);
            std::uint16_t *const band = compositor.bands[band_index];
            band_index = (band_index + 1) % kBandBuffers;
            if(source_w == MOTO_UI_CANVAS_WIDTH &&
               source_h == MOTO_UI_CANVAS_HEIGHT) {
                // 手机已经按面板原尺寸发图时无需再跑双线性插值。源与行带都是
                // RGB565_BE，直接拷贝可省掉每帧约 68ms 的无效放大计算。
                std::memcpy(band,
                            mirror_state.source +
                                static_cast<std::size_t>(band_y) *
                                    MOTO_UI_CANVAS_WIDTH,
                            static_cast<std::size_t>(band_rows) *
                                MOTO_UI_CANVAS_WIDTH * sizeof(std::uint16_t));
            } else {
                mirror_upscale_rows(mirror_state.source, source_w, source_h,
                                    band_y, band_y + band_rows, band,
                                    MOTO_UI_CANVAS_WIDTH);
            }
            // 内部 RAM 指针：push_rect 直接下 esp_lcd_panel_draw_bitmap，
            // 不再经过 push_rows_bounced 的逐行 CPU 搬运。
            if(board_port_push_rect(0, band_y, MOTO_UI_CANVAS_WIDTH,
                                    band_y + band_rows, band, false) != ESP_OK) {
                pushed = false;
                break;
            }
        }
    } else {
        // 只有行带缓冲不可用时才需要整幅 466x466 画布，改成按需分配：
        // 常态走行带路径，不再常驻这 434KB PSRAM。
        std::uint16_t *target = mirror_state.source;
        if(source_w != MOTO_UI_CANVAS_WIDTH ||
           source_h != MOTO_UI_CANVAS_HEIGHT) {
            if(mirror_state.canvas == nullptr) {
                constexpr std::size_t kCanvasBytes =
                    static_cast<std::size_t>(MOTO_UI_CANVAS_WIDTH) *
                    MOTO_UI_CANVAS_HEIGHT * sizeof(std::uint16_t);
                mirror_state.canvas = static_cast<std::uint16_t *>(
                    heap_caps_aligned_alloc(16, kCanvasBytes,
                                            MALLOC_CAP_SPIRAM |
                                                MALLOC_CAP_8BIT));
            }
            if(mirror_state.canvas == nullptr) {
                mirror_restore_locked();
                return false;
            }
            target = mirror_state.canvas;
            mirror_upscale_bilinear_fast(mirror_state.source, source_w, source_h,
                                         target);
        }
        pushed = board_port_push_frame(target, true) == ESP_OK;
    }
    if(!pushed) {
        mirror_restore_locked();
        return false;
    }
    return true;
}

extern "C" bool moto_nav_ui_set_mirror_regions(
    const std::uint8_t *data, std::size_t size, std::uint16_t width,
    std::uint16_t height) {
    if(data == nullptr || size < 10 || width != MOTO_UI_CANVAS_WIDTH ||
       height != MOTO_UI_CANVAS_HEIGHT || std::memcmp(data, "MTR1", 4) != 0) {
        return false;
    }
    if(ui.page != MOTO_UI_PAGE_NAVIGATION) {
        mirror_restore_locked();
        return false;
    }
    const std::uint16_t tile_count = static_cast<std::uint16_t>(
        (static_cast<std::uint16_t>(data[8]) << 8U) | data[9]);
    std::size_t offset = 10;
    mirror_begin_locked();
    mirror_state.last_frame_tick = lv_tick_get();

    static jpeg_dec_handle_t decoder = nullptr;
    static std::uint16_t *tile_pixels = nullptr;
    static std::size_t tile_bytes = 0;
    if(tile_count > 0 && decoder == nullptr) {
        jpeg_dec_config_t config{};
        config.output_type = JPEG_PIXEL_FORMAT_RGB565_BE;
        config.scale = {0, 0};
        config.clipper = {0, 0};
        config.rotate = JPEG_ROTATE_0D;
        config.block_enable = false;
        if(jpeg_dec_open(&config, &decoder) != JPEG_ERR_OK ||
           decoder == nullptr) {
            decoder = nullptr;
            return false;
        }
    }

    bool ok = true;
    int band_index = 0;
    for(std::uint16_t tile = 0; tile < tile_count; ++tile) {
        if(offset > size || size - offset < 12) {
            ok = false;
            break;
        }
        const std::uint16_t x = static_cast<std::uint16_t>(
            (static_cast<std::uint16_t>(data[offset]) << 8U) |
            data[offset + 1]);
        const std::uint16_t y = static_cast<std::uint16_t>(
            (static_cast<std::uint16_t>(data[offset + 2]) << 8U) |
            data[offset + 3]);
        const std::uint16_t w = static_cast<std::uint16_t>(
            (static_cast<std::uint16_t>(data[offset + 4]) << 8U) |
            data[offset + 5]);
        const std::uint16_t h = static_cast<std::uint16_t>(
            (static_cast<std::uint16_t>(data[offset + 6]) << 8U) |
            data[offset + 7]);
        const std::uint32_t jpeg_len =
            (static_cast<std::uint32_t>(data[offset + 8]) << 24U) |
            (static_cast<std::uint32_t>(data[offset + 9]) << 16U) |
            (static_cast<std::uint32_t>(data[offset + 10]) << 8U) |
            static_cast<std::uint32_t>(data[offset + 11]);
        offset += 12;
        if(w == 0 || h == 0 || x >= width || y >= height ||
           x + w > width || y + h > height || jpeg_len == 0 ||
           offset > size || jpeg_len > size - offset) {
            ok = false;
            break;
        }

        jpeg_dec_io_t io{};
        io.inbuf = const_cast<std::uint8_t *>(data + offset);
        io.inbuf_len = static_cast<int>(jpeg_len);
        jpeg_dec_header_info_t header{};
        ok = jpeg_dec_parse_header(decoder, &io, &header) == JPEG_ERR_OK &&
             header.width == w && header.height == h;
        int out_len = 0;
        if(ok) {
            ok = jpeg_dec_get_outbuf_len(decoder, &out_len) == JPEG_ERR_OK &&
                 out_len == static_cast<int>(w) * static_cast<int>(h) * 2;
        }
        if(ok && static_cast<std::size_t>(out_len) > tile_bytes) {
            if(tile_pixels != nullptr) heap_caps_free(tile_pixels);
            tile_pixels = static_cast<std::uint16_t *>(
                heap_caps_aligned_alloc(16, static_cast<std::size_t>(out_len),
                                        MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT));
            tile_bytes = tile_pixels != nullptr
                             ? static_cast<std::size_t>(out_len)
                             : 0;
            ok = tile_pixels != nullptr;
        }
        if(ok) {
            io.outbuf = reinterpret_cast<std::uint8_t *>(tile_pixels);
            io.out_size = out_len;
            ok = jpeg_dec_process(decoder, &io) == JPEG_ERR_OK;
        }
        if(!ok) break;

        for(int row = 0; row < h; row += kBandRows) {
            const int rows = std::min(static_cast<int>(kBandRows),
                                      static_cast<int>(h) - row);
            const std::uint16_t *source = tile_pixels + row * w;
            if(compositor.bands[0] != nullptr && compositor.bands[1] != nullptr) {
                std::uint16_t *band = compositor.bands[band_index];
                band_index = (band_index + 1) % kBandBuffers;
                std::memcpy(band, source,
                            static_cast<std::size_t>(w) * rows * 2U);
                ok = board_port_push_rect(x, y + row, x + w, y + row + rows,
                                          band, false) == ESP_OK;
            } else {
                // 内部 RAM 行带不可用时仍可局部上屏，只是 PSRAM 会走 bounce copy。
                ok = board_port_push_rect(x, y + row, x + w, y + row + rows,
                                          source, false) == ESP_OK;
            }
            if(!ok) break;
        }
        offset += jpeg_len;
        if(!ok) break;
    }
    if(ok && offset != size) ok = false;
    if(!ok) {
        if(decoder != nullptr) {
            jpeg_dec_close(decoder);
            decoder = nullptr;
        }
        return false;
    }

    return true;
}

extern "C" void moto_nav_ui_stop_mirror(void) {
    mirror_restore_locked();
}
#else
bool compositor_init() { return false; }
void compositor_start(moto_ui_page_t) {}
void compositor_stop() {}
bool compositor_running() { return false; }
bool mirror_is_active() { return false; }
bool moto_nav_ui_set_mirror_jpeg(const std::uint8_t *, std::size_t,
                                 std::uint16_t, std::uint16_t) {
    return false;
}
bool moto_nav_ui_set_mirror_regions(const std::uint8_t *, std::size_t,
                                    std::uint16_t, std::uint16_t) {
    return false;
}
void moto_nav_ui_stop_mirror() {}
#endif

void apply_lifecycle_content(LifecycleVisual visual) {
    ui.lifecycle_visual = visual;
    const char *title = "";
    const char *subtitle = "";
    bool green_title = false;
    switch(visual) {
        case LifecycleVisual::PhoneOffline:
            title = "Waiting for phone";
            subtitle = "请打开手机应用";
            break;
        case LifecycleVisual::PhoneConnecting:
            title = "Connecting";
            subtitle = "正在建立连接";
            break;
        case LifecycleVisual::Connected:
            title = "Connected";
            subtitle = "连接成功";
            green_title = true;
            break;
        case LifecycleVisual::Ready:
            title = "Ready to ride";
            subtitle = "请在手机选择目的地";
            break;
        case LifecycleVisual::Planning:
            title = "Building route";
            subtitle = "正在规划路线";
            break;
        case LifecycleVisual::Hidden:
            break;
    }
    lv_label_set_text(ui.nav_lifecycle_title, title);
    lv_label_set_text(ui.nav_lifecycle_subtitle, subtitle);
    // 等待页标题跟页面前景色同色；连接成功保持绿色。
    lv_obj_set_style_text_color(ui.nav_lifecycle_title,
                                green_title ? kGreen : page_ink(), 0);
    lv_obj_set_style_text_color(ui.nav_lifecycle_subtitle,
                                visual == LifecycleVisual::Connected
                                    ? kGreen : page_ink_dim(),
                                0);
    lv_obj_invalidate(ui.nav_lifecycle_symbol);
}

void lifecycle_fade_in();

void lifecycle_fade_out_complete(lv_anim_t *) {
    if(ui.nav_lifecycle == nullptr) return;
    if(ui.lifecycle_target == LifecycleVisual::Hidden) {
        ui.lifecycle_visual = LifecycleVisual::Hidden;
        lv_obj_add_flag(ui.nav_lifecycle, LV_OBJ_FLAG_HIDDEN);
        lv_obj_set_style_opa(ui.nav_lifecycle, LV_OPA_COVER, 0);
        return;
    }
    apply_lifecycle_content(ui.lifecycle_target);
    lifecycle_fade_in();
}

// 退出导航过渡：HUD 淡出完成后隐藏并恢复不透明，等待下一次导航直接可用。
void classic_fade_out_complete(lv_anim_t *) {
    if(classic_root == nullptr) return;
    lv_obj_add_flag(classic_root, LV_OBJ_FLAG_HIDDEN);
    lv_obj_set_style_opa(classic_root, LV_OPA_COVER, 0);
}

void lifecycle_fade_in() {
    lv_obj_remove_flag(ui.nav_lifecycle, LV_OBJ_FLAG_HIDDEN);
    lv_obj_set_style_opa(ui.nav_lifecycle, LV_OPA_TRANSP, 0);
    lv_anim_t fade;
    lv_anim_init(&fade);
    lv_anim_set_var(&fade, ui.nav_lifecycle);
    lv_anim_set_exec_cb(&fade, set_layer_opacity);
    lv_anim_set_values(&fade, LV_OPA_TRANSP, LV_OPA_COVER);
    lv_anim_set_duration(&fade, 220);
    lv_anim_set_path_cb(&fade, lv_anim_path_ease_out);
    lv_anim_start(&fade);
}

void transition_lifecycle(LifecycleVisual next) {
    if(ui.nav_lifecycle == nullptr) return;
    // 只有"目标相同且当前可见"才算完成；目标相同但被车速页强制隐藏时
    // 仍然要继续恢复到页面（否则等待页回到导航后只剩黑屏）。
    if(next == ui.lifecycle_target && next == ui.lifecycle_visual &&
       !lv_obj_has_flag(ui.nav_lifecycle, LV_OBJ_FLAG_HIDDEN)) {
        return;
    }
    ui.lifecycle_target = next;
    lv_anim_delete(ui.nav_lifecycle, set_layer_opacity);
    if(ui.reduce_motion) {
        if(next == LifecycleVisual::Hidden) {
            ui.lifecycle_visual = LifecycleVisual::Hidden;
            lv_obj_add_flag(ui.nav_lifecycle, LV_OBJ_FLAG_HIDDEN);
        } else {
            apply_lifecycle_content(next);
            lv_obj_remove_flag(ui.nav_lifecycle, LV_OBJ_FLAG_HIDDEN);
            lv_obj_set_style_opa(ui.nav_lifecycle, LV_OPA_COVER, 0);
        }
        return;
    }
    if(ui.lifecycle_visual == LifecycleVisual::Hidden ||
       lv_obj_has_flag(ui.nav_lifecycle, LV_OBJ_FLAG_HIDDEN)) {
        if(next == LifecycleVisual::Hidden) return;
        // 从车速页切回：直接整层覆盖，淡入在半透明帧上会看到残留影。
        apply_lifecycle_content(next);
        lv_obj_remove_flag(ui.nav_lifecycle, LV_OBJ_FLAG_HIDDEN);
        lv_obj_set_style_opa(ui.nav_lifecycle, LV_OPA_COVER, 0);
        return;
    }

    // Two opaque overlays (offline -> connecting -> connected -> ready). The
    // old fade-out exposed the navigation page for a few frames, which read as
    // a flicker during boot. Swap the content while the black layer stays
    // fully covering the page instead.
    if(next != LifecycleVisual::Hidden) {
        lv_anim_delete(ui.nav_lifecycle, set_layer_opacity);
        apply_lifecycle_content(next);
        lv_obj_set_style_opa(ui.nav_lifecycle, LV_OPA_COVER, 0);
        return;
    }

    lv_anim_t fade;
    lv_anim_init(&fade);
    lv_anim_set_var(&fade, ui.nav_lifecycle);
    lv_anim_set_exec_cb(&fade, set_layer_opacity);
    lv_anim_set_values(&fade,
                       lv_obj_get_style_opa(ui.nav_lifecycle, LV_PART_MAIN),
                       LV_OPA_TRANSP);
    lv_anim_set_duration(&fade, 140);
    lv_anim_set_path_cb(&fade, lv_anim_path_ease_in);
    lv_anim_set_completed_cb(&fade, lifecycle_fade_out_complete);
    lv_anim_start(&fade);
}

LifecycleVisual desired_lifecycle_visual() {
    if(ui.demo_active) {
        return LifecycleVisual::Hidden;
    }
    if(ui.phone_connection == MOTO_UI_PHONE_OFFLINE) {
        return LifecycleVisual::PhoneOffline;
    }
    if(ui.phone_connection == MOTO_UI_PHONE_CONNECTING) {
        return LifecycleVisual::PhoneConnecting;
    }
    if(ui.navigation_has_guidance) {
        return LifecycleVisual::Hidden;
    }
    if(ui.lifecycle_success_active) {
        return LifecycleVisual::Connected;
    }
    if(ui.navigation_route_request_in_flight) {
        return LifecycleVisual::Planning;
    }
    return LifecycleVisual::Ready;
}

void refresh_lifecycle() {
    if(ui.nav_lifecycle != nullptr && ui.page != MOTO_UI_PAGE_NAVIGATION) {
        lv_anim_delete(ui.nav_lifecycle, set_layer_opacity);
        lv_obj_set_style_opa(ui.nav_lifecycle, LV_OPA_COVER, 0);
        lv_obj_add_flag(ui.nav_lifecycle, LV_OBJ_FLAG_HIDDEN);
        return;
    }
    transition_lifecycle(desired_lifecycle_visual());
}

void lifecycle_tick(lv_timer_t *) {
    if(ui.reduce_motion || ui.nav_lifecycle_symbol == nullptr ||
       ui.lifecycle_visual == LifecycleVisual::Hidden ||
       ui.lifecycle_visual == LifecycleVisual::PhoneOffline || ui.page != MOTO_UI_PAGE_NAVIGATION) {
        return;
    }
    const std::uint16_t step =
        ui.lifecycle_visual == LifecycleVisual::PhoneConnecting ? 9U : 5U;
    ui.lifecycle_phase_deg =
        static_cast<std::uint16_t>((ui.lifecycle_phase_deg + step) % 360U);
    lv_obj_invalidate(ui.nav_lifecycle_symbol);
}

void connection_success_timeout(lv_timer_t *timer) {
    lv_timer_pause(timer);
    ui.lifecycle_success_active = false;
    refresh_lifecycle();
}

void set_navigation_guidance_visible(bool visible) {
    // The classic HUD owns the navigation page; the legacy widgets stay hidden
    // even when a theme refresh asks to bring the guidance back.
    if(classic_root) visible = false;
    lv_obj_t *objects[] = {
        ui.nav_chrome,
        ui.nav_maneuver,
        ui.nav_distance,
        ui.nav_distance_shadow,
        ui.nav_unit,
        ui.nav_unit_shadow,
        ui.nav_speed_gauge,
        ui.nav_speed,
        ui.nav_speed_unit,
        ui.nav_remaining_panel,
        ui.nav_remaining,
    };
    for(lv_obj_t *object : objects) {
        if(visible) {
            lv_obj_remove_flag(object, LV_OBJ_FLAG_HIDDEN);
        } else {
            lv_obj_add_flag(object, LV_OBJ_FLAG_HIDDEN);
        }
    }
    if(!visible) lv_obj_add_flag(ui.nav_limit, LV_OBJ_FLAG_HIDDEN);
}

/// The map is heading-up, so the compass needle points north at -heading.
void update_nav_compass(std::uint16_t heading_deg) {
    if(ui.nav_compass_ring == nullptr) return;
    if(ui.nav_compass_heading_deg == static_cast<int>(heading_deg)) return;
    ui.nav_compass_heading_deg = heading_deg;
    ui.nav_compass_heading_rad =
        static_cast<float>(heading_deg * kPi / 180.0);
    lv_obj_invalidate(ui.nav_compass_ring);
}

void update_guidance(const moto_ui_state_t *state) {
    uint8_t lane_count = state->lane_count;
    if(lane_count > MOTO_UI_LANE_CAPACITY) lane_count = MOTO_UI_LANE_CAPACITY;
    const uint8_t recommended_mask =
        lane_count == 0
            ? 0
            : static_cast<uint8_t>(state->lane_recommended_mask &
                                   ((1U << lane_count) - 1U));
    if(lane_count != ui.nav_lane_count ||
       recommended_mask != ui.nav_lane_recommended_mask) {
        ui.nav_lane_count = lane_count;
        ui.nav_lane_recommended_mask = recommended_mask;
        // Cells keep one fixed 24x24 size; the strip only recentres itself.
        lv_obj_invalidate(ui.nav_lane_panel);
    }
    const moto_signal_t previous_signal = ui.nav_signal;
    ui.nav_signal = state->signal;
    for(int index = 0; index < MOTO_UI_LANE_CAPACITY; ++index) {
        const uint8_t turn = index < lane_count
                                 ? state->lane_turns[index]
                                 : static_cast<uint8_t>(MOTO_UI_LANE_UNKNOWN);
        if(ui.nav_lane_turns[index] != turn) {
            ui.nav_lane_turns[index] = turn;
            if(index < lane_count) lv_obj_invalidate(ui.nav_lane_panel);
        }
    }

    const bool has_signal = ui.nav_signal != MOTO_UI_SIGNAL_UNKNOWN;
    char countdown[8] = "";
    if(has_signal && state->signal_countdown_s > 0) {
        std::snprintf(countdown, sizeof(countdown), "%us",
                      static_cast<unsigned>(state->signal_countdown_s));
    }
    // Every local style write forces a full style refresh (LVGL does not
    // short-circuit identical values), so only touch text/colour on change.
    if(std::strcmp(lv_label_get_text(ui.nav_signal_value), countdown) != 0) {
        lv_label_set_text(ui.nav_signal_value, countdown);
    }
    if(previous_signal != ui.nav_signal) {
        lv_color_t signal_colour = kGreen;
        if(ui.nav_signal == MOTO_UI_SIGNAL_RED) {
            signal_colour = kRed;
        } else if(ui.nav_signal == MOTO_UI_SIGNAL_YELLOW) {
            signal_colour = kAmber;
        }
        lv_obj_set_style_border_color(ui.nav_signal_ring, signal_colour, 0);
        lv_obj_invalidate(ui.nav_signal_ring);
    }
    if(has_signal) {
        lv_obj_remove_flag(ui.nav_signal_ring, LV_OBJ_FLAG_HIDDEN);
    } else {
        lv_obj_add_flag(ui.nav_signal_ring, LV_OBJ_FLAG_HIDDEN);
    }

    if(lane_count > 0) {
        lv_obj_remove_flag(ui.nav_lane_panel, LV_OBJ_FLAG_HIDDEN);
    } else {
        lv_obj_add_flag(ui.nav_lane_panel, LV_OBJ_FLAG_HIDDEN);
    }
}

void update_nav_status(const moto_ui_state_t *state) {
    const char *text = "";
    lv_color_t color = kQuiet;
    bool apply_color = true;
    if(ui.demo_active) {
        text = "DEMO RIDE";
        color = kWhite;
    } else if(state->mode != MOTO_UI_ARRIVED && state->route_point_count < 2) {
        // Empty navigation states are rendered by the full lifecycle surface,
        // never by a tiny diagnostic caption floating in a black screen.
        apply_color = false;
    } else {
        switch(state->mode) {
            case MOTO_UI_ACQUIRING_FIX: text = "ACQUIRING GPS"; color = kAmber; break;
            case MOTO_UI_REROUTING: text = "REROUTING"; color = kAmber; break;
            case MOTO_UI_OFFLINE: text = "ROUTE CACHED"; color = kQuiet; break;
            case MOTO_UI_ARRIVED: text = "ARRIVED"; color = kGreen; break;
            case MOTO_UI_NAVIGATING:
                if(state->online == 0) text = "NO HOTSPOT";
                break;
        }
    }
    // Runs on every navigation tick; identical writes still cost a full label
    // rebuild and style refresh, and the status text is usually constant.
    if(std::strcmp(lv_label_get_text(ui.nav_status), text) != 0) {
        lv_label_set_text(ui.nav_status, text);
    }
    if(apply_color &&
       !lv_color_eq(lv_obj_get_style_text_color(ui.nav_status, LV_PART_MAIN),
                    color)) {
        lv_obj_set_style_text_color(ui.nav_status, color, 0);
    }
}

moto_nav_style_t effective_navigation_style(moto_nav_style_t style) {
    // 只剩两个经典主题：墨黑（0/其余旧索引）与 3D 夜（17）。
    if(style == MOTO_NAV_STYLE_TILE_3D) {
        return style;
    }
    return MOTO_NAV_STYLE_NIGHT_MINIMAL;
}

void align_nav_label(lv_obj_t *label, int x, int y, int scale) {
    lv_obj_set_style_transform_scale(label, scale, 0);
    lv_obj_update_layout(label);
    lv_obj_set_style_transform_pivot_x(label, lv_obj_get_width(label) / 2, 0);
    lv_obj_set_style_transform_pivot_y(label, lv_obj_get_height(label) / 2, 0);
    lv_obj_align(label, LV_ALIGN_CENTER, nd(x - 233), nd(y - 233));
}

void layout_navigation_widgets() {
    const NavLayoutSpec spec = navigation_layout();
    const int layout = nav_style_effective & 3;

    lv_obj_set_pos(ui.nav_maneuver, 0, 0);
    lv_obj_set_size(ui.nav_maneuver, MOTO_UI_CANVAS_WIDTH, MOTO_UI_CANVAS_HEIGHT);
    lv_obj_set_style_text_font(ui.nav_distance, spec.distance_font, 0);
    lv_obj_set_style_text_letter_space(ui.nav_distance, 1, 0);
    lv_obj_set_style_text_align(ui.nav_distance, spec.distance_align, 0);
    lv_obj_set_style_transform_scale(ui.nav_distance, 256, 0);
    lv_obj_set_size(ui.nav_distance, spec.distance_w, 30);
    lv_obj_set_pos(ui.nav_distance, spec.distance_x, spec.distance_y);

    // Both readouts use transparent full-canvas containers. Their children are
    // aligned in native design coordinates and only their own glyphs repaint.
    for(lv_obj_t *container : {ui.nav_speed_gauge, ui.nav_remaining_panel}) {
        lv_obj_set_pos(container, 0, 0);
        lv_obj_set_size(container, MOTO_UI_CANVAS_WIDTH, MOTO_UI_CANVAS_HEIGHT);
        lv_obj_set_style_bg_opa(container, LV_OPA_TRANSP, 0);
        lv_obj_set_style_border_width(container, 0, 0);
        lv_obj_set_style_radius(container, 0, 0);
    }
    lv_obj_set_style_text_font(ui.nav_speed, &lv_font_montserrat_48, 0);
    align_nav_label(ui.nav_speed, spec.speed_x, spec.speed_y, spec.speed_scale);
    lv_obj_set_style_text_font(ui.nav_speed_unit, &lv_font_montserrat_16, 0);
    align_nav_label(ui.nav_speed_unit, spec.speed_x, spec.unit_y, spec.unit_scale);
    lv_obj_set_style_text_font(ui.nav_remaining, ensure_nav_cjk_font(), 0);
    align_nav_label(ui.nav_remaining, spec.remaining_x, spec.remaining_y,
                    spec.remaining_scale);
    lv_obj_set_style_text_font(ui.nav_remaining_caption, ensure_nav_cjk_font(), 0);
    lv_label_set_text(ui.nav_remaining_caption, "剩余");
    align_nav_label(ui.nav_remaining_caption, spec.remaining_x,
                    spec.caption_y != 0 ? spec.caption_y : spec.remaining_y, 160);

    const int limit_diameter = spec.limit_radius * 2 + 1;
    lv_obj_set_size(ui.nav_limit, limit_diameter, limit_diameter);
    lv_obj_set_pos(ui.nav_limit, spec.limit_x - spec.limit_radius,
                   spec.limit_y - spec.limit_radius);
    lv_obj_set_style_border_width(ui.nav_limit, spec.limit_border, 0);
    lv_obj_set_style_text_font(ui.nav_limit_value, spec.limit_font, 0);
    lv_obj_set_style_transform_scale(ui.nav_limit_value, spec.limit_scale, 0);
    lv_obj_update_layout(ui.nav_limit_value);
    lv_obj_set_style_transform_pivot_x(
        ui.nav_limit_value, lv_obj_get_width(ui.nav_limit_value) / 2, 0);
    lv_obj_set_style_transform_pivot_y(
        ui.nav_limit_value, lv_obj_get_height(ui.nav_limit_value) / 2, 0);
    lv_obj_center(ui.nav_limit_value);

    lv_obj_set_pos(ui.nav_signal_ring, 0, 0);
    lv_obj_set_size(ui.nav_signal_ring, MOTO_UI_CANVAS_WIDTH, MOTO_UI_CANVAS_HEIGHT);
    lv_obj_set_style_bg_opa(ui.nav_signal_ring, LV_OPA_TRANSP, 0);
    lv_obj_set_style_border_width(ui.nav_signal_ring, 0, 0);
    lv_obj_set_style_text_font(ui.nav_signal_value, &lv_font_montserrat_16, 0);
    lv_obj_set_style_transform_scale(ui.nav_signal_value, 256, 0);
    lv_obj_set_size(ui.nav_signal_value, 52, 22);
    lv_obj_set_style_text_align(ui.nav_signal_value, LV_TEXT_ALIGN_LEFT, 0);
    lv_obj_set_pos(ui.nav_signal_value,
                   spec.signal_x + (layout == 1 ? 68 : 62),
                   spec.signal_y + (spec.signal_h - 22) / 2);

    align_nav_label(ui.nav_compass_label, spec.compass_x, spec.compass_y, 176);
    align_nav_label(ui.nav_limit_caption, 121, 331, 160);
    align_nav_label(ui.nav_speed_caption, 233, 331, 160);
    lv_label_set_text(ui.nav_limit_caption, "限速");
    lv_label_set_text(ui.nav_speed_caption, "车速");

    lv_obj_set_style_text_font(ui.nav_street, ensure_nav_cjk_font(), 0);
    lv_obj_set_style_transform_scale(ui.nav_street, spec.street_scale, 0);
    lv_obj_set_style_transform_pivot_x(ui.nav_street, 0, 0);
    lv_obj_set_style_transform_pivot_y(ui.nav_street, 0, 0);
    lv_obj_set_style_text_align(ui.nav_street, LV_TEXT_ALIGN_LEFT, 0);
    lv_obj_set_style_text_outline_stroke_width(ui.nav_street, 0, 0);
    lv_obj_set_size(ui.nav_street, layout == 0 ? 100 : 130, 24);
    lv_obj_set_pos(ui.nav_street, spec.street_x, spec.street_y);

    lv_obj_set_size(ui.nav_marker, 30, 30);
    apply_map_view();
    lv_obj_invalidate(ui.nav_chrome);
    lv_obj_invalidate(ui.nav_lane_panel);
    lv_obj_invalidate(ui.nav_signal_ring);
    lv_obj_invalidate(ui.nav_maneuver);
}

static void hide_legacy_hud() {
    lv_obj_t *hidden[] = {
        ui.nav_lane_panel, ui.nav_maneuver, ui.nav_distance,
        ui.nav_distance_shadow, ui.nav_unit, ui.nav_unit_shadow,
        ui.nav_speed_gauge, ui.nav_speed, ui.nav_speed_unit, ui.nav_limit,
        ui.nav_signal_ring, ui.nav_compass_ring, ui.nav_remaining_panel,
        ui.nav_street, ui.nav_status,
        /* Created on the same overlay page but missing from the first list:
           nav_chrome draws the old theme's translucent panels (the leftover
           "背景框"), nav_marker is the old vehicle arrow (the second arrow),
           and the rest are stray captions/rings of the legacy HUD. */
        ui.nav_chrome, ui.nav_marker, ui.nav_progress, ui.nav_pixel_grid,
        ui.nav_compass_label, ui.nav_signal_value,
        ui.nav_limit_caption, ui.nav_speed_caption,
    };
    for(lv_obj_t *object : hidden)
        if(object) lv_obj_add_flag(object, LV_OBJ_FLAG_HIDDEN);
}

// 经典 HUD: created directly on the compositor overlay display. Widgets must
// be born on their final display: LVGL labels register layout-completion
// callbacks per display, and moving them across displays afterwards leaves
// dangling callbacks that livelock lv_obj_update_layout().
static void classic_create() {
    if(classic_root) return;
#if defined(ESP_PLATFORM)
    lv_obj_t *host = compositor.ready ? compositor.overlay_root : nullptr;
#else
    lv_obj_t *host = nullptr;
#endif
    if(host == nullptr) host = ui.pages[MOTO_UI_PAGE_NAVIGATION];
    if(host == nullptr) return;
    classic_root = classic_screen_create(host);
    // 经典 HUD 默认隐藏：只在存在导航引导时由 update_navigation 显示。
    // 否则开机/重连后的等待页（透明底）会透出创建时默认可见的
    // 箭头/米数/车速/电子眼等组件，要左右切页才消失。
    lv_obj_add_flag(classic_root, LV_OBJ_FLAG_HIDDEN);
    lv_obj_move_foreground(classic_root);
}

void apply_navigation_theme(moto_nav_style_t style, bool night) {
    style = effective_navigation_style(style);
    static int applied_style = -1;
    static int applied_night = -1;
    static std::uint32_t applied_style_revision = 0xFFFFFFFFU;
    const int style_value = static_cast<int>(style);
    nav_style_effective = style_value;
    if(style_value != applied_style || static_cast<int>(night) != applied_night ||
       theme_style_revision != applied_style_revision) {
        applied_style = style_value;
        applied_night = night;
        applied_style_revision = theme_style_revision;
        nav_palette = navigation_palette(style, night);
        nav_ink = nav_palette.ink;
        nav_ink_dim = nav_palette.ink_dim;
        nav_ink_accent = nav_palette.route;
        nav_map_road = nav_palette.road;
        nav_map_land = nav_palette.land;
        nav_route_ink = nav_palette.route;
        nav_route_shadow_ink = nav_palette.route_shadow;
        nav_tile_3d = style_value == static_cast<int>(MOTO_NAV_STYLE_TILE_3D);
        nav_buildings_visible = true;
        nav_road_minor_px = 4.0F;
        if(nav_tile_3d) {
            // 3D 夜：主干道比次干道亮一档，楼体顶面/侧墙各取一档深灰。
            nav_map_sky = nav_palette.map_background;
            nav_map_ground = nav_palette.land;
            nav_map_road_major = lv_color_hex(0x3C4959);
            nav_map_building_roof = lv_color_hex(0x242E39);
            nav_map_building_wall = lv_color_hex(0x141C24);
            nav_map_road = nav_palette.road;
            nav_road_major_px = 11.0F;
            nav_road_minor_px = 5.5F;
            nav_route_alpha = 204;
            nav_route_width = 9;
            nav_route_shadow_width = 15;
            nav_route_shadow_offset_y = 0.0F;
        } else {
            // 墨黑：12px 纯白路线加 20% 透明（alpha 204），无描边；主干道 9px、次干 4px。
            nav_map_road_major = LV_COLOR_MAKE(0x31, 0x36, 0x3D);
            nav_map_road = LV_COLOR_MAKE(0x27, 0x2B, 0x31);
            nav_road_major_px = 9.0F;
            nav_route_alpha = 204;
            nav_route_width = 12;
            nav_route_shadow_width = 12;
            nav_route_shadow_offset_y = 0.0F;
        }
        if(classic_root != nullptr) {
            // 3D 夜按设计稿用卡片 HUD（深底白字，索引 2）；墨黑用经典布局（0）。
            classic_screen_set_theme3(classic_root, nav_tile_3d ? 2 : 0);
        }
#if defined(ESP_PLATFORM)
        if(speed_face.root != nullptr) {
            // 车速页底恒定纯黑（12-17 用户要求），主文字一律用亮灰。
            const lv_color_t speed_ink = lv_color_hex(0xF2F5F8);
            lv_obj_set_style_text_color(speed_face.value, speed_ink, 0);
            lv_obj_set_style_text_color(speed_face.unit, speed_ink, 0);
            speed_value_color_hex = 0xF2F5F8;
            speed_value_color_valid = true;
            if(speed_face.clock_hour != nullptr) {
                lv_obj_set_style_text_color(speed_face.clock_hour, speed_ink, 0);
                lv_obj_set_style_text_color(speed_face.clock_minute, speed_ink, 0);
                lv_obj_set_style_bg_color(speed_face.clock_dot_a, speed_ink, 0);
                lv_obj_set_style_bg_color(speed_face.clock_dot_b, speed_ink, 0);
            }
            // 深色主题车速页没有欧规限速牌那一层，单位直接贴到数字下面（基线 362）。
            lv_obj_set_pos(speed_face.unit, 0, 362 - (15 - 3));
            // 主题切换后重建车速页静态底。
            speed_face.bake_theme = -1;
            speed_full_refresh_pending = true;
            lv_obj_invalidate(compositor.overlay_root);
        }
#endif
        const ThemeBackgroundOverride &custom_bg = active_theme_background();
        lv_color_t effective_bg = nav_palette.background;
        if(custom_bg.mode == 1) {
            const std::uint32_t c = custom_bg.color;
            effective_bg = lv_color_hex(((c >> 11U) & 0x1FU) << 3U |
                                        ((c >> 5U) & 0x3FU) << 2U |
                                        (c & 0x1FU) << 3U);
        }
        lv_obj_set_style_bg_color(ui.screen, effective_bg, 0);
        lv_obj_set_style_bg_grad_dir(ui.screen, LV_GRAD_DIR_NONE, 0);
        // 等待手机连接 / 等待导航页面是 LVGL 全屏层，底色必须与当前主题一致；
        if(ui.nav_lifecycle != nullptr) {
            lv_obj_set_style_bg_color(ui.nav_lifecycle, effective_bg, 0);
            if(ui.nav_lifecycle_brand != nullptr) {
                lv_obj_set_style_text_color(ui.nav_lifecycle_brand, nav_ink_dim, 0);
            }
            apply_lifecycle_content(ui.lifecycle_visual);
        }
        music_page_apply_theme();
        apply_face_theme();
        settings_page_refresh();
        for(lv_obj_t *label : {ui.nav_distance, ui.nav_speed, ui.nav_remaining,
                               ui.nav_signal_value}) {
            lv_obj_set_style_text_color(label, nav_palette.ink, 0);
            lv_obj_set_style_text_outline_stroke_width(label, 0, 0);
        }
        // 3D 夜景路名按用户要求纯白、不透明；墨黑跟路径同色半透明白。
        for(lv_obj_t *label : ui.nav_road_name_labels) {
            if(label == nullptr) continue;
            if(nav_tile_3d) {
                lv_obj_set_style_text_color(
                    label, lv_color_hex(0xFFFFFF), 0);
                lv_obj_set_style_text_opa(label, LV_OPA_COVER, 0);
            } else {
                lv_obj_set_style_text_color(label, nav_palette.route, 0);
                lv_obj_set_style_text_opa(label, LV_OPA_60, 0);
            }
        }
        for(lv_obj_t *label : {ui.nav_speed_unit, ui.nav_remaining_caption,
                               ui.nav_limit_caption, ui.nav_speed_caption,
                               ui.nav_street}) {
            lv_obj_set_style_text_color(label, nav_palette.ink_dim, 0);
        }
        lv_obj_set_style_text_color(ui.nav_compass_label,
            (style_value >> 2) == 3 ? lv_color_make(0x2B, 0xE4, 0xFF)
                                    : nav_palette.route, 0);
        // 手机端「主题设置」调色盘：优先于主题默认色，并同步到经典 HUD。
        const moto_theme_style_t &ts = active_theme_style();
        if(ts.route != 0U) {
            nav_route_ink = lv_color_hex(ts.route);
        }
        if(ts.road_net != 0U) {
            nav_map_road = lv_color_hex(ts.road_net);
            nav_map_road_major = nav_map_road;
        }
        if(ts.road_name != 0U) {
            for(lv_obj_t *label : ui.nav_road_name_labels) {
                if(label == nullptr) continue;
                lv_obj_set_style_text_color(label, lv_color_hex(ts.road_name), 0);
            }
            lv_obj_set_style_text_color(ui.nav_street,
                                        lv_color_hex(ts.road_name), 0);
        }
        if(ts.speed != 0U) {
            lv_obj_set_style_text_color(ui.nav_speed,
                                        lv_color_hex(ts.speed), 0);
        }
        if(classic_root != nullptr) {
            classic_style_t cs{};
            cs.speed_border_enabled = ts.speed_border_enabled;
            cs.position_border_px = ts.position_border_px;
            cs.speed_border_px = ts.speed_border_px;
            cs.maneuver = ts.maneuver;
            cs.remain_distance = ts.remain_distance;
            cs.position_marker = ts.position_marker;
            cs.position_border = ts.position_border;
            cs.speed = ts.speed;
            cs.speed_border = ts.speed_border;
            cs.road_name = ts.road_name;
            classic_screen_set_style(classic_root, &cs);
        }
        layout_navigation_widgets();
        lv_obj_invalidate(ui.nav_map_surface);
        lv_obj_invalidate(ui.screen);
    }

    if(!nav_map_visible) {
        nav_map_visible = true;
        lv_obj_invalidate(ui.nav_map_surface);
    }
    // 路网名称由 position_road_labels() 按经典 HUD 可见性决定显隐。
    lv_obj_add_flag(ui.nav_unit, LV_OBJ_FLAG_HIDDEN);
    lv_obj_add_flag(ui.nav_unit_shadow, LV_OBJ_FLAG_HIDDEN);
    lv_obj_add_flag(ui.nav_distance_shadow, LV_OBJ_FLAG_HIDDEN);
    lv_obj_add_flag(ui.nav_pixel_grid, LV_OBJ_FLAG_HIDDEN);
    lv_obj_add_flag(ui.nav_progress, LV_OBJ_FLAG_HIDDEN);
    lv_obj_add_flag(ui.nav_compass_ring, LV_OBJ_FLAG_HIDDEN);
    lv_obj_add_flag(ui.nav_status, LV_OBJ_FLAG_HIDDEN);
    const int layout = style_value & 3;
    const bool content = ui.navigation_has_guidance;
    lv_obj_set_flag(ui.nav_street, LV_OBJ_FLAG_HIDDEN, !content || layout == 3);
    lv_obj_set_flag(ui.nav_remaining_caption, LV_OBJ_FLAG_HIDDEN,
                    !content || layout == 0);
    lv_obj_set_flag(ui.nav_limit_caption, LV_OBJ_FLAG_HIDDEN,
                    !content || layout != 3);
    lv_obj_set_flag(ui.nav_speed_caption, LV_OBJ_FLAG_HIDDEN,
                    !content || layout != 3);
    // 右上角 N 指北标按需求移除，罗盘指针保留。
    lv_obj_add_flag(ui.nav_compass_label, LV_OBJ_FLAG_HIDDEN);
}

// Horizontal start and arrow-centred midpoint (design units) for the distance
// readout. The midpoint keeps the digits on the same horizontal line as the
// glyph even when the arrow is tall, short or angled.
struct DistanceAnchor {
    int x;
    double center_y;
};

DistanceAnchor distance_anchor(moto_maneuver_t maneuver) {
    switch(maneuver) {
        case MOTO_MANEUVER_LEFT: return {176, 83.0};
        case MOTO_MANEUVER_RIGHT: return {176, 83.0};
        case MOTO_MANEUVER_SLIGHT_LEFT: return {174, 74.0};
        case MOTO_MANEUVER_SLIGHT_RIGHT: return {186, 74.0};
        case MOTO_MANEUVER_ARRIVE: return {174, 88.0};
        case MOTO_MANEUVER_UTURN: return {176, 94.0};
        case MOTO_MANEUVER_ROUNDABOUT: return {176, 100.0};
        case MOTO_MANEUVER_STRAIGHT: return {152, 57.4};
        default: return {176, 83.0};
    }
}

// montserrat_48 is the largest bundled face. The vertical scale sets the digit
// cap height to the glyph's drawn height; the horizontal scale keeps the
// readout narrow enough to sit beside the arrow.
constexpr int kDistanceFontScale = 580;
constexpr int kDistanceFontScaleX = 384;
// Half the digit cap height in design units, used to place the "m" baseline.
constexpr double kDistanceHalfHeight = 32.3;
constexpr int kUnitFontScale = 389;
constexpr double kUnitBaselineOffset = 21.1;

extern "C" void moto_nav_ui_set_theme_style(uint8_t theme,
                                            const moto_theme_style_t *style) {
    if(theme >= 3U || style == nullptr) return;
    theme_styles[theme] = *style;
    ++theme_style_revision;
    // 开机恢复时 UI 可能还没创建：先存下来，首帧 apply_navigation_theme 生效。
    if(ui.screen == nullptr) return;
    if(static_cast<int>(theme) == nav_theme_index()) {
        // 强制重跑主题块：颜色覆盖在 apply_navigation_theme 内部下发。
        apply_navigation_theme(static_cast<moto_nav_style_t>(nav_style_effective),
                               false);
        map_history.valid = false;
        lv_obj_invalidate(ui.nav_map_surface);
        lv_obj_invalidate(ui.screen);
    }
}

extern "C" void moto_nav_ui_set_theme_background(uint8_t theme, uint8_t mode,
                                                 uint16_t color,
                                                 const uint8_t *rgb565) {
    if(ui.screen == nullptr || theme >= 3U) return;
    ThemeBackgroundOverride &bg = theme_backgrounds[theme];
    if(mode == 2U) {
        if(rgb565 == nullptr) return;
        constexpr std::size_t kPixels =
            static_cast<std::size_t>(MOTO_UI_CANVAS_WIDTH) *
            MOTO_UI_CANVAS_HEIGHT;
        if(bg.pixels == nullptr) {
#ifdef ESP_PLATFORM
            bg.pixels = static_cast<std::uint16_t *>(heap_caps_malloc(
                kPixels * sizeof(std::uint16_t),
                MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT));
#else
            bg.pixels = static_cast<std::uint16_t *>(
                std::malloc(kPixels * sizeof(std::uint16_t)));
#endif
            if(bg.pixels == nullptr) return;
        }
        // 手机发来小端 RGB565，画布需要面板字节序，接收时转换一次。
        const auto *source = reinterpret_cast<const std::uint16_t *>(rgb565);
        for(std::size_t i = 0; i < kPixels; ++i) {
            bg.pixels[i] = canvas_swapped(source[i]);
        }
    } else if(bg.pixels != nullptr) {
#ifdef ESP_PLATFORM
        heap_caps_free(bg.pixels);
#else
        std::free(bg.pixels);
#endif
        bg.pixels = nullptr;
    }
    bg.mode = mode;
    bg.color = color;
    ++theme_bg_revision;
    // 属于当前主题时立刻换背景；其余主题在切换过去时自动生效。
    if(static_cast<int>(theme) == nav_theme_index()) {
        apply_navigation_theme(static_cast<moto_nav_style_t>(nav_style_effective),
                               false);
        speed_face.bake_theme = -1;
        map_history.valid = false;
        lv_obj_invalidate(ui.screen);
    }
}

// The progress arm is a full-canvas object, so lv_obj_invalidate() would mark
// every layer beneath it dirty and turn a one-degree change into a full-screen
// repaint. Touch only the annulus sector that actually changed.
void invalidate_progress_sweep(int from_percent, int to_percent) {
    if(ui.nav_progress == nullptr) return;
    if(to_percent <= from_percent || to_percent - from_percent > 40) {
        lv_obj_invalidate(ui.nav_progress);
        return;
    }
    const int center_x = px(180.0);
    const int center_y = px(180.0);
    const int radius = MOTO_UI_CANVAS_WIDTH / 2 - 10;
    const int pad = static_cast<int>(px(7.0)) + px(4.0);
    const auto angle_of = [](int percent) {
        return 270.0F - static_cast<float>(percent) * 1.4F;
    };
    const float begin_deg = angle_of(to_percent);
    const float end_deg = angle_of(from_percent);
    constexpr float step_deg = 4.0F;
    for(float angle = begin_deg; angle < end_deg + 0.01F; angle += step_deg) {
        const float radians = angle * static_cast<float>(kPi) / 180.0F;
        const int x = static_cast<int>(
            center_x + std::cos(radians) * radius);
        const int y = static_cast<int>(
            center_y + std::sin(radians) * radius);
        lv_area_t rect{x - pad, y - pad, x + pad, y + pad};
        lv_obj_invalidate_area(ui.nav_progress, &rect);
    }
}

// 统一回落：无导航引导时立即清空导航叠层。经典 HUD 立刻隐藏、地图历史
// 失效、整屏失效重绘，避免等待页（透明底）透出上一帧的箭头/米数/车速/
// 电子眼或旧路线。供开机等待、退出导航、手机断线三条路径共用。
void clear_navigation_overlay() {
    classic_guidance_had = false;
    if(classic_root != nullptr) {
        lv_anim_delete(classic_root, set_layer_opacity);
        lv_obj_set_style_opa(classic_root, LV_OPA_COVER, 0);
        lv_obj_add_flag(classic_root, LV_OBJ_FLAG_HIDDEN);
    }
    // 合成器每帧从这些数组重放几何，而退出导航走的是 update_navigation 的
    // 提前 return，update_*_geometry() 之后再也不会把计数归零；不清就直接
    // 透画出上一帧的路网/路线/楼块，要等手机推来空场景（实测约 1 s）才消失。
    ui.nav_route_point_count = 0;
    ui.nav_route_target_count = 0;
    ui.nav_road_point_count = 0;
    ui.nav_road_polyline_count = 0;
    // 路名是真实 LVGL 控件，只把 nav_road_label_count 归零不会让它消失；
    // rebuild_road_labels() 在计数为 0 时会顺手藏掉三枚标签对象。
    rebuild_road_labels();
    ui.nav_building_point_count = 0;
    ui.nav_building_footprint_count = 0;
    geo_segment_count = 0;
    classic_arc_progress = 0.0F;
    map_history.valid = false;
    if(ui.nav_marker != nullptr)
        lv_obj_add_flag(ui.nav_marker, LV_OBJ_FLAG_HIDDEN);
    if(ui.nav_map_surface != nullptr) lv_obj_invalidate(ui.nav_map_surface);
    if(ui.screen != nullptr) lv_obj_invalidate(ui.screen);
}

void update_navigation(const moto_ui_state_t *state) {
    // 无引导时立即清空导航叠层（clear_navigation_overlay）：等待层是透明
    // 底，盖不住淡出中的经典 HUD，所以退出导航不能再走延时淡出，否则会
    // 看到箭头/米数/车速/电子眼残留约 0.8 秒；开机/重连也靠它把默认可见
    // 的 HUD 子对象藏起来，让等待页干净。
    if(classic_root) {
        const bool has_guidance_now = ui.demo_active ||
            state->mode == MOTO_UI_ARRIVED || state->route_point_count >= 2;
        // 车速页期间合成器会把 LVGL 叠加层混入画布；此时若再次显示经典
        // HUD，罗盘 N 和指针就会漂浮在车速页上。
        const bool on_nav_page = ui.page == MOTO_UI_PAGE_NAVIGATION;
        if(has_guidance_now) {
            classic_guidance_had = true;
            if(on_nav_page) {
                lv_anim_delete(classic_root, set_layer_opacity);
                lv_obj_remove_flag(classic_root, LV_OBJ_FLAG_HIDDEN);
                lv_obj_set_style_opa(classic_root, LV_OPA_COVER, 0);
            }
        } else {
            const bool was_guidance = classic_guidance_had;
            clear_navigation_overlay();  // 立即隐藏 HUD + 清地图历史
            if(was_guidance) {
                // 真正的退出导航：Ready 悬层接管，冻结最后一帧不再更新几何。
                ui.navigation_has_guidance = false;
                refresh_lifecycle();
                return;
            }
            // 开机/重连后还没有过引导：继续走正常刷新流程初始化状态。
            (void)on_nav_page;
        }
    }
    ui.follow_target = moto::ui::follow_view(*state);
    // The classic HUD paints the rider arrow at a fixed spot, so the follow
    // camera's vertical "ahead" drift would detach the route from the arrow.
    if(classic_root != nullptr) ui.follow_target.ahead = 0.0F;
    ui.moving_fix = state->moving_fix;
    update_building_geometry(state);
    update_road_geometry(state);
    update_route_geometry(state);
    update_maneuver(state->maneuver);
    update_nav_status(state);
    update_guidance(state);
    update_nav_compass(state->heading_deg);

    // Never suggest "go straight for 0 m" while there is no route. Waiting is
    // a connection state, not actionable navigation guidance.
    const bool has_guidance = ui.demo_active ||
                              state->mode == MOTO_UI_ARRIVED ||
                              state->route_point_count >= 2;
    ui.navigation_has_guidance = has_guidance;
    // No route guidance => nothing to report: hide the traffic-light countdown
    // ring and lane panel so their backgrounds don't linger with no data.
    if(!has_guidance) {
        lv_obj_add_flag(ui.nav_signal_ring, LV_OBJ_FLAG_HIDDEN);
        lv_obj_add_flag(ui.nav_lane_panel, LV_OBJ_FLAG_HIDDEN);
    }
    ui.navigation_route_request_in_flight =
        state->route_request_in_flight != 0;
    set_navigation_guidance_visible(has_guidance);
    // A phone-side style change wins over the touch double-tap override, but
    // the override stays active between phone changes.
    {
        static int last_state_style = -1;
        const int state_style = static_cast<int>(state->nav_style);
        if(state_style != last_state_style) {
            last_state_style = state_style;
            nav_style_override = -1;
        }
    }
    const moto_nav_style_t style = effective_navigation_style(
        nav_style_override >= 0
            ? static_cast<moto_nav_style_t>(nav_style_override)
            : state->nav_style);
    apply_navigation_theme(style, state->night_mode);
    refresh_lifecycle();
    if(classic_root) {
        static uint32_t last_classic_ms = 0;
        const uint32_t now_ms = lv_tick_get();
        if(now_ms - last_classic_ms >= 100) {
            last_classic_ms = now_ms;
            classic_data_t cd{};
            cd.lane_count = state->lane_count > 5 ? 5 : state->lane_count;
            for(std::uint8_t i = 0; i < cd.lane_count; ++i) {
                switch(state->lane_turns[i]) {
                    case MOTO_UI_LANE_LEFT:
                    case MOTO_UI_LANE_SLIGHT_LEFT:
                    case MOTO_UI_LANE_UTURN: cd.lane_turns[i] = 1; break;
                    case MOTO_UI_LANE_RIGHT:
                    case MOTO_UI_LANE_SLIGHT_RIGHT: cd.lane_turns[i] = 2; break;
                    case MOTO_UI_LANE_STRAIGHT: cd.lane_turns[i] = 0; break;
                    /* 12-18 用户要求 HUD 只能显示导航下发的数据：未知车道原先
                       落进 default 被画成直行箭头，等于替司机编了一个转向。现在
                       用 3 表示「没有这个信息」，classic 层收到 3 就不画箭头。 */
                    default: cd.lane_turns[i] = 3; break;
                }
                if(state->lane_recommended_mask & (1u << i))
                    cd.lane_avail_mask =
                        static_cast<uint8_t>(cd.lane_avail_mask | (1u << i));
            }
            switch(state->maneuver) {
                case MOTO_MANEUVER_LEFT:
                case MOTO_MANEUVER_SLIGHT_LEFT:
                case MOTO_MANEUVER_UTURN: cd.maneuver = 1; break;
                case MOTO_MANEUVER_RIGHT:
                case MOTO_MANEUVER_SLIGHT_RIGHT: cd.maneuver = 2; break;
                default: cd.maneuver = 0; break;
            }
            cd.remain_m = static_cast<uint16_t>(
                state->distance_to_maneuver_m > 65535 ? 65535
                                                      : state->distance_to_maneuver_m);
            cd.speed_kph = state->speed_kph;
            cd.limit_kph = static_cast<uint8_t>(
                state->speed_limit_kph > 255 ? 255 : state->speed_limit_kph);
            cd.overspeed = cd.limit_kph > 0 && cd.speed_kph > cd.limit_kph;
            cd.signal = state->signal == MOTO_UI_SIGNAL_RED ? 1
                      : state->signal == MOTO_UI_SIGNAL_YELLOW ? 2
                      : state->signal == MOTO_UI_SIGNAL_GREEN ? 3 : 0;
            cd.signal_countdown = state->signal_countdown_s;
            cd.progress = state->route_progress_percent;
            /* 1% 一跳的进度用插值平滑：换路线/大跳变直接对齐，其余每次
               10Hz 更新向目标靠近，避免弧端“一格一格”地跳。 */
            const float arc_target =
                cd.progress > 100 ? 100.0F : static_cast<float>(cd.progress);
            if(std::fabs(arc_target - classic_arc_progress) > 15.0F) {
                classic_arc_progress = arc_target;
            } else {
                classic_arc_progress +=
                    (arc_target - classic_arc_progress) * 0.25F;
            }
            cd.in_zone = (classic_zone.flags & 0x01U) != 0U;
            cd.zone_avg_kph = classic_zone.avg_kph;
            cd.zone_limit_kph = classic_zone.limit_kph;
            cd.zone_progress = classic_zone.progress;
            cd.road_name = state->road_name;
            classic_screen_update(classic_root, &cd);
        }
    }
    if(!has_guidance) return;

    char value[24];
    if(state->distance_to_maneuver_m >= 1000) {
        std::snprintf(value, sizeof(value), "%.1f km",
                      state->distance_to_maneuver_m / 1000.0);
    } else {
        std::snprintf(value, sizeof(value), "%u m",
                      static_cast<unsigned>(state->distance_to_maneuver_m));
    }
    if(state->mode == MOTO_UI_ARRIVED) std::snprintf(value, sizeof(value), "0 m");
    if(std::strcmp(lv_label_get_text(ui.nav_distance), value) != 0) {
        lv_label_set_text(ui.nav_distance, value);
    }

    // The progress object spans the whole canvas, so invalidating it repaints
    // every layer beneath. Only do that when the arc actually changed;
    // unconditional invalidation here pinned the renderer to ~10 fps.
    const std::uint8_t progress_percent = static_cast<std::uint8_t>(
        std::min<int>(100, state->route_progress_percent));
    const lv_color_t progress_color = traffic_color(state->traffic);
    const bool progress_color_changed =
        !lv_color_eq(progress_color, ui.nav_progress_color);
    if(progress_percent != ui.nav_progress_percent || progress_color_changed) {
        const int previous_percent = ui.nav_progress_percent;
        ui.nav_progress_percent = progress_percent;
        ui.nav_progress_color = progress_color;
        if(progress_color_changed) {
            lv_obj_invalidate(ui.nav_progress);
        } else {
            invalidate_progress_sweep(previous_percent, progress_percent);
        }
    }

#if defined(ESP_PLATFORM) && defined(MOTO_UI_PROFILE)
    ++prof_frames;
    const std::int64_t now_prof = prof_now();
    if(prof_last_log == 0) prof_last_log = now_prof;
    if(now_prof - prof_last_log > 5'000'000) {
        std::printf("ui prof: page %d map %llu ms, man %llu, prog %llu, compass %llu, set %llu, raster %llu ms/%lu, frames %u\n",
                    static_cast<int>(ui.page),
                    static_cast<unsigned long long>(prof_us[0] / 1000),
                    static_cast<unsigned long long>(prof_us[1] / 1000),
                    static_cast<unsigned long long>(prof_us[3] / 1000),
                    static_cast<unsigned long long>(prof_us[5] / 1000),
                    static_cast<unsigned long long>(prof_us[6] / 1000),
                    static_cast<unsigned long long>(prof_us[4] / 1000),
                    static_cast<unsigned long>(prof_map_renders),
                    static_cast<unsigned>(prof_frames));
        std::memset(prof_us, 0, sizeof(prof_us));
        prof_frames = 0;
        prof_map_renders = 0;
        prof_last_log = now_prof;
    }
#endif

    if(state->speed_limit_kph > 0) {
        char limit[8];
        std::snprintf(limit, sizeof(limit), "%u",
                      static_cast<unsigned>(state->speed_limit_kph));
        if(std::strcmp(lv_label_get_text(ui.nav_limit_value), limit) != 0) {
            lv_label_set_text(ui.nav_limit_value, limit);
            lv_obj_update_layout(ui.nav_limit_value);
            lv_obj_set_style_transform_pivot_x(
                ui.nav_limit_value, lv_obj_get_width(ui.nav_limit_value) / 2, 0);
            lv_obj_set_style_transform_pivot_y(
                ui.nav_limit_value, lv_obj_get_height(ui.nav_limit_value) / 2, 0);
            lv_obj_center(ui.nav_limit_value);
        }
        lv_obj_remove_flag(ui.nav_limit, LV_OBJ_FLAG_HIDDEN);
    } else {
        lv_obj_add_flag(ui.nav_limit, LV_OBJ_FLAG_HIDDEN);
    }

    char speed[8];
    std::snprintf(speed, sizeof(speed), "%u",
                  static_cast<unsigned>(state->speed_kph));
    if(std::strcmp(lv_label_get_text(ui.nav_speed), speed) != 0) {
        lv_label_set_text(ui.nav_speed, speed);
        const NavLayoutSpec spec = navigation_layout();
        align_nav_label(ui.nav_speed, spec.speed_x, spec.speed_y, spec.speed_scale);
    }

    // Overspeed warning: paint the speed readout red above the posted limit.
    // apply_navigation_theme() only resets the colour on a style change, so
    // re-evaluating here every frame keeps it correct; the equality guard keeps
    // redundant style refreshes off the hot path.
    const bool overspeed = state->speed_limit_kph > 0 &&
                           state->speed_kph > state->speed_limit_kph;
    const std::uint32_t themed_speed = active_theme_style().speed;
    const lv_color_t speed_ink = themed_speed != 0U
        ? lv_color_hex(themed_speed)
        : (overspeed ? lv_color_make(0xE0, 0x31, 0x31) : nav_palette.ink);
    if(!lv_color_eq(lv_obj_get_style_text_color(ui.nav_speed, LV_PART_MAIN),
                    speed_ink)) {
        lv_obj_set_style_text_color(ui.nav_speed, speed_ink, 0);
    }

    const char *road =
        state->road_name != nullptr && state->road_name[0] != '\0'
            ? state->road_name
            : (state->next_road_name != nullptr ? state->next_road_name : "");
    char street[96];
    std::snprintf(street, sizeof(street), "%s", road);
    if((nav_style_effective & 3) == 1 && road[0] != '\0') {
        const char *action = "直行";
        switch(state->maneuver) {
            case MOTO_MANEUVER_LEFT: action = "左转"; break;
            case MOTO_MANEUVER_RIGHT: action = "右转"; break;
            case MOTO_MANEUVER_SLIGHT_LEFT: action = "左偏"; break;
            case MOTO_MANEUVER_SLIGHT_RIGHT: action = "右偏"; break;
            case MOTO_MANEUVER_UTURN: action = "掉头"; break;
            case MOTO_MANEUVER_ROUNDABOUT: action = "环岛"; break;
            case MOTO_MANEUVER_ARRIVE: action = "到达"; break;
            default: break;
        }
        std::snprintf(street, sizeof(street), "%s · %s", road, action);
    }
    if(std::strcmp(lv_label_get_text(ui.nav_street), street) != 0) {
        lv_label_set_text(ui.nav_street, street);
    }

    char time_text[16] = "--";
    if(state->remaining_time_s > 0) {
        // Same rounding as the phone: nearest minute, at least one minute.
        const std::uint32_t minutes = std::max<std::uint32_t>(
            1U, (state->remaining_time_s + 30U) / 60U);
        if(minutes >= 60U) {
            std::snprintf(time_text, sizeof(time_text), "%u时%02u分",
                          static_cast<unsigned>(minutes / 60U),
                          static_cast<unsigned>(minutes % 60U));
        } else {
            std::snprintf(time_text, sizeof(time_text), "%u 分钟",
                          static_cast<unsigned>(minutes));
        }
    }
    if(std::strcmp(lv_label_get_text(ui.nav_remaining), time_text) != 0) {
        lv_label_set_text(ui.nav_remaining, time_text);
        const NavLayoutSpec spec = navigation_layout();
        align_nav_label(ui.nav_remaining, spec.remaining_x, spec.remaining_y,
                        spec.remaining_scale);
    }
}

// ---- idle wall clock -------------------------------------------------------
// 数字字体没有 ':' 字形，冒号用两颗圆点代替。整组 "HH:MM" 以圆屏中心
// (233,233) 为基准水平、垂直居中：数字基线 303，字形高度约 141。
static void speed_clock_refresh_text() {
    if(speed_face.clock_hour == nullptr) return;
    char hh[4] = "--";
    char mm[4] = "--";
    const std::time_t now = std::time(nullptr);
    if(now >= 1600000000) {  // 手机同步时间之前一律显示占位符
        // 只在 LVGL 定时器任务里调用，std::localtime 的静态缓冲无竞争。
        if(const std::tm *local = std::localtime(&now)) {
            std::snprintf(hh, sizeof(hh), "%02d", local->tm_hour);
            std::snprintf(mm, sizeof(mm), "%02d", local->tm_min);
        }
    }
    if(std::strcmp(lv_label_get_text(speed_face.clock_hour), hh) != 0)
        lv_label_set_text(speed_face.clock_hour, hh);
    if(std::strcmp(lv_label_get_text(speed_face.clock_minute), mm) != 0)
        lv_label_set_text(speed_face.clock_minute, mm);
}

// 冒号每秒闪烁一次：500ms 翻转，亮半秒灭半秒，像文本删除光标。
static void speed_clock_apply_blink() {
    if(speed_face.clock_dot_a == nullptr) return;
    const bool clock_shown =
        !lv_obj_has_flag(speed_face.clock_hour, LV_OBJ_FLAG_HIDDEN);
    const bool on = clock_shown && ((lv_tick_get() / 500U) % 2U) == 0U;
    lv_obj_t *dots[] = {speed_face.clock_dot_a, speed_face.clock_dot_b};
    for(lv_obj_t *dot : dots) {
        if(dot == nullptr) continue;
        if(on) lv_obj_remove_flag(dot, LV_OBJ_FLAG_HIDDEN);
        else lv_obj_add_flag(dot, LV_OBJ_FLAG_HIDDEN);
    }
}

static void speed_refresh_frame_hour();

static void speed_clock_tick(lv_timer_t *) {
    speed_clock_refresh_text();
    speed_clock_apply_blink();
    speed_refresh_frame_hour();
}

static void speed_clock_set_visible(bool visible) {
    lv_obj_t *objects[] = {speed_face.clock_hour, speed_face.clock_minute,
                           speed_face.clock_dot_a, speed_face.clock_dot_b};
    for(lv_obj_t *object : objects) {
        if(object == nullptr) continue;
        if(visible) lv_obj_remove_flag(object, LV_OBJ_FLAG_HIDDEN);
        else lv_obj_add_flag(object, LV_OBJ_FLAG_HIDDEN);
    }
    if(visible) speed_clock_apply_blink();
}

static void speed_value_set_visible(bool visible) {
    lv_obj_t *objects[] = {speed_face.value, speed_face.unit};
    for(lv_obj_t *object : objects) {
        if(object == nullptr) continue;
        if(visible) lv_obj_remove_flag(object, LV_OBJ_FLAG_HIDDEN);
        else lv_obj_add_flag(object, LV_OBJ_FLAG_HIDDEN);
    }
}


// 与空闲大时钟同一个 500ms 定时器刷新：只用本地时间点亮刻度环上的当前小时格。
static void speed_refresh_frame_hour() {
    speed_frame_hour = -1;  // 手机同步时间之前不点亮任何一格
    const std::time_t now = std::time(nullptr);
    if(now < 1600000000) return;  // 手机同步时间之前一律不亮
    if(const std::tm *local = std::localtime(&now)) {
        speed_frame_hour = local->tm_hour % 12;
    }
}

static std::uint32_t rgb565_to_hex(std::uint16_t color) {
    const std::uint32_t r = (color >> 11) & 0x1FU;
    const std::uint32_t g = (color >> 5) & 0x3FU;
    const std::uint32_t b = color & 0x1FU;
    return ((r * 255U / 31U) << 16U) | ((g * 255U / 63U) << 8U) |
           (b * 255U / 31U);
}



void update_speedometer(const moto_ui_state_t *state) {    // 主题在导航页刷新时生效；停在车速页时也要跟随主题切换。
    apply_navigation_theme(state->nav_style, state->night_mode);
    // 12-18 用户要求「车速必须来自导航数据」：原先与圆屏 IMU 自算速度取大者，
    // 晃动圆屏数字就会涨（|a|-1G 积分，与车辆真实速度无关）。现在只用手机下发的
    // 速度——真实投屏链路里那是高德 naviInfo 的车速，内置演示里那是演示快照的值。
    const float speed_kph = static_cast<float>(state->speed_kph);
    // 低于手机设定的门槛（默认 15 km/h）只显示居中的当前时间。
    const bool idle = speed_kph < static_cast<float>(speed_show_kph);
    const int shown_kph =
        idle ? 0 : std::min(199, static_cast<int>(std::lround(speed_kph)));
    char value[12];
    std::snprintf(value, sizeof(value), "%d", shown_kph);
#if defined(ESP_PLATFORM)
    if(speed_face.value != nullptr) {
        speed_clock_set_visible(idle);
        speed_value_set_visible(!idle);
        if(idle) {
            speed_clock_refresh_text();
            return;
        }
        // Runs at 40 Hz: re-setting identical text still dirties the label.
        if(std::strcmp(lv_label_get_text(speed_face.value), value) != 0) {
            lv_label_set_text(speed_face.value, value);
        }
        // 超过手机设定的变色门槛就用手机选定的颜色，否则一律近白。
        const std::uint32_t wanted =
            (speed_color_rgb565 != 0 &&
             shown_kph >= static_cast<int>(speed_color_kph))
                ? rgb565_to_hex(speed_color_rgb565)
                : 0xF2F5F8U;
        if(!speed_value_color_valid || wanted != speed_value_color_hex) {
            speed_value_color_hex = wanted;
            speed_value_color_valid = true;
            lv_obj_set_style_text_color(speed_face.value,
                                        lv_color_hex(wanted), 0);
        }
        return;
    }
#endif
    (void)value;
}

// 播放器页几何（ui设计/播放器-{墨黑,街景}/gen.js 1:1 坐标，圆心 233,233）：
// 边缘进度弧中线 r214、发丝轨 r203、三行歌词基线 y=192/238/283。
// lv_arc 的弧带画在 [半径-线宽, 半径]，所以取 434px（半径 217）让 6/7px 带宽
// 正好压在 211..217，中线≈214；对象居中后圆心落在 (233,233)。
constexpr int kMusicCenter = 233;
constexpr float kMusicRimRadius = 214.0F;
constexpr int kMusicArcSize = 434;
constexpr int kMusicHairSize = 407;   // 1px 边框贴在对象外缘 → 环心 r203
constexpr int kMusicRimInkSize = 464; // 墨黑 1px 白细环 @r231.5
constexpr int kMusicLineWidth = 400;  // 圆内视觉可用宽度
// LVGL 256 = 1 倍。上一版 512（2 倍）偏大，按用户要求缩 30% → 1.4 倍。
constexpr int kMusicTextZoom = 358;
constexpr int kMusicLabelWidth = kMusicLineWidth * 256 / kMusicTextZoom;
// 标签基线 = 对象顶 + line_height - base_line，由设计稿基线等比缩小后反推。
// 三行等距，整块仍以圆心为基准居中。
constexpr int kMusicLyricTop[3] = {180, 216, 252};
constexpr int kMusicHintTop = 250;      // 提示行基线 268
constexpr std::uint8_t kMusicTrackOpa = 31;   // rgba(…,0.12)
constexpr std::uint8_t kMusicArcPausedOpa = 107;  // 暂停态弧不透明度 0.42
constexpr int kMusicBoldOffset = 1;   // 当前行假粗层向右下各偏 1px
// 进度按 1% 量化：428px 的环上 1% 只有约 4px 弧长，看不出档位，却能把进度弧的
// 重画频率从手机推送频率（约 1 次/秒）压到 2 秒一次以下。
constexpr int kMusicProgressStep = 10;  // 弧量程 0..1000

// 音乐页四层字色：只剩深色主题，一律取亮色系；层级差靠透明度折成实色的
// 老办法保留。
lv_color_t music_text_color() {  // 进度弧/游标/当前行（播放态）
    return lv_color_hex(0xFFFFFF);
}
lv_color_t music_accent_color() {  // 强调色
    return lv_color_hex(0xF2F5F8);
}
lv_color_t music_dim_color() {  // 上下行/暂停当前行/NO SOURCE
    return lv_color_hex(0xB9C3CC);
}
// 设计稿上下行是 dim 再乘 0.80 透明度、未连接提示行是 dim 0.60 透明度，圆屏
// 底色固定（纯黑），这里直接把透明度折成实色，省掉 LVGL 的文本透明处理。
lv_color_t music_side_color() {
    return lv_color_hex(0x93A0AA);
}
lv_color_t music_faint_color() {
    return lv_color_hex(0x767F88);
}
// 当前歌词高亮：纯黑底用亮绿。
lv_color_t music_lyric_highlight_color() {
    return lv_color_hex(0x3DDC6A);
}
lv_color_t music_surface_color() {  // 游标转空心时露出的页面底色
    return lv_color_hex(0x000000);
}

// 设计稿当前行 25px/700、上下行 17px/600，固件里最接近的两档是烘焙好的
// moto_font_cjk_24 / moto_font_cjk_20。字库只有 Source Han Sans Normal 一个字重，
// 而且 app 分区只剩 0.6MB，再烧一档 30px 全字库放不下，所以「加粗」用同文字右下
// 1px 的假粗层叠出来（和车速读数同一招）。ghost 传 nullptr 即不叠。
// 按最长行自适应：大字号放得下就用大字号，超宽降一档，小字仍放不下就让这一行
// 循环滚动 —— 一句歌词常有二十来字，截成省略号等于没有歌词。
// 绝不换行——换行会把以圆心为基准的三行居中块顶歪。
// 文本没变就别下发：lv_label_set_text 每次都会让整块标签失效重画。
void set_music_label(lv_obj_t *label, const char *text) {
    if(label != nullptr && std::strcmp(lv_label_get_text(label), text) != 0) {
        lv_label_set_text(label, text);
    }
}

// 当前行是否处于滚动态。lv_label_set_long_mode 会把已有滚动动画重头挂一遍，
// 所以只在状态真的翻转时下发一次。
bool music_line_scrolling = false;

void music_set_line(lv_obj_t *label, lv_obj_t *ghost, const char *text,
                    const lv_font_t *large, const lv_font_t *small,
                    int letter_space) {
    lv_point_t size{};
    lv_text_get_size(&size, text, large, letter_space, 0, LV_COORD_MAX,
                     LV_TEXT_FLAG_NONE);
    const bool fits_large = size.x <= kMusicLabelWidth;
    const lv_font_t *picked = fits_large ? large : small;
    lv_point_t narrow{};
    if(!fits_large) {
        lv_text_get_size(&narrow, text, small, letter_space, 0, LV_COORD_MAX,
                         LV_TEXT_FLAG_NONE);
    }
    const bool scrolling = !fits_large && narrow.x > kMusicLabelWidth;
    if(lv_obj_get_style_text_font(label, LV_PART_MAIN) != picked) {
        lv_obj_set_style_text_font(label, picked, 0);
    }
    // 滚动动画是在 set_text 那一刻挂上去的，主体和假粗层各挂一条会错开半个
    // 刷新周期，看着就是重影；所以滚动行只留主体，同时把叠层收掉。
    if(scrolling != music_line_scrolling) {
        music_line_scrolling = scrolling;
        lv_label_set_long_mode(label, scrolling ? LV_LABEL_LONG_SCROLL_CIRCULAR
                                                : LV_LABEL_LONG_DOT);
    }
    set_music_label(label, text);
    if(ghost == nullptr) return;
    lv_obj_set_flag(ghost, LV_OBJ_FLAG_HIDDEN, scrolling);
    if(scrolling) return;
    // 假粗层必须和主体同字体同文本，否则降级那一档就错开成重影。
    if(lv_obj_get_style_text_font(ghost, LV_PART_MAIN) != picked) {
        lv_obj_set_style_text_font(ghost, picked, 0);
    }
    set_music_label(ghost, text);
}

void update_music_view() {
    if(ui.music_arc == nullptr || ui.music_head == nullptr) return;
    const bool connected = ui.music.connected != 0;
    const bool playing = ui.music.playing != 0;
    int progress = 0;
    if(connected && ui.music.duration_s != 0U) {
        const std::uint16_t position =
            std::min(ui.music.position_s, ui.music.duration_s);
        progress = static_cast<int>(
            static_cast<std::uint32_t>(position) * 1000U / ui.music.duration_s);
    }
    progress = progress / kMusicProgressStep * kMusicProgressStep;
    const bool live = connected && progress > 0;
    const int head_size = 17;
    // 当前行有歌词时显示上一行 / 当前行 / 下一行；否则保留真实元数据。
    const bool has_lyrics = connected && ui.music.current_lyric != nullptr &&
                            ui.music.current_lyric[0] != '\0';
    // 主题/连接/播放/游标尺寸/有无歌词任一变化都要重写样式，其余只动进度。
    const int key = (connected ? 2 : 0) | (playing ? 4 : 0) |
                    (live ? 8 : 0) | (head_size << 4) | (has_lyrics ? 512 : 0);
    const bool state_changed = key != ui.music_applied_key;
    const bool progress_changed = progress != ui.music_applied_progress;
    if(progress_changed) lv_arc_set_value(ui.music_arc, progress);
    // 状态只靠弧的明暗、游标实心/空心与歌词配色表达：全页没有任何时间读数。
    if(state_changed) {
        lv_obj_set_style_arc_opa(ui.music_arc,
                                 playing ? static_cast<lv_opa_t>(LV_OPA_COVER)
                                         : kMusicArcPausedOpa,
                                 LV_PART_INDICATOR);
        lv_obj_set_size(ui.music_head, head_size, head_size);
    }
    lv_obj_set_flag(ui.music_head, LV_OBJ_FLAG_HIDDEN, !live);
    if(live && (progress_changed || state_changed)) {
        // 弧从 12 点起顺时针，LVGL 角度 0° 在 3 点，故角度 = 270° + 360°×进度。
        const float rad = (270.0F + 360.0F * static_cast<float>(progress) / 1000.0F) *
                          0.0174532925199F;
        const int cx = kMusicCenter +
            static_cast<int>(kMusicRimRadius * std::cos(rad) + 0.5F);
        const int cy = kMusicCenter +
            static_cast<int>(kMusicRimRadius * std::sin(rad) + 0.5F);
        lv_obj_set_pos(ui.music_head, cx - head_size / 2, cy - head_size / 2);
    }
    if(state_changed) {
        lv_obj_set_style_bg_color(ui.music_head,
                                  playing ? music_accent_color()
                                          : music_surface_color(), 0);
        // 播放态描边与填充同色（看上去是实心盘）；暂停态一律
        // 转成「空心 + 弧同色描边」，即设计说明 §5 状态 02。
        lv_obj_set_style_border_color(ui.music_head,
                                      playing
                                          ? lv_color_hex(0xF2F5F8)
                                          : music_accent_color(), 0);
    }
    const char *previous = connected
        ? (has_lyrics ? ui.music.previous_lyric : ui.music_artist_text)
        : "";
    const char *next = connected
        ? (has_lyrics ? ui.music.next_lyric : ui.music_source_text)
        : "";
    const char *current = has_lyrics
        ? ui.music.current_lyric
        : (connected
               ? (ui.music_title_text[0] ? ui.music_title_text : "未知曲目")
               : "NO SOURCE");
    const int title_space = connected ? 0 : 2;
    music_set_line(ui.music_lyrics[1], ui.music_title_bold, current,
                   &moto_font_cjk_24, &moto_font_cjk_20, title_space);
    if(state_changed) {
        const lv_color_t title_color =
            has_lyrics ? music_lyric_highlight_color()
                       : (connected && playing ? music_text_color()
                                               : music_dim_color());
        lv_obj_set_style_text_letter_space(ui.music_lyrics[1], title_space, 0);
        lv_obj_set_style_text_letter_space(ui.music_title_bold, title_space, 0);
        lv_obj_set_style_text_color(ui.music_lyrics[1], title_color, 0);
        lv_obj_set_style_text_color(ui.music_title_bold, title_color, 0);
        lv_obj_set_style_text_color(ui.music_lyrics[0], music_side_color(), 0);
        lv_obj_set_style_text_color(ui.music_lyrics[2], music_side_color(), 0);
    }
    set_music_label(ui.music_lyrics[0], previous);
    set_music_label(ui.music_lyrics[2], next);
    lv_obj_set_flag(ui.music_lyrics[0], LV_OBJ_FLAG_HIDDEN,
                    !connected || previous[0] == '\0');
    lv_obj_set_flag(ui.music_lyrics[2], LV_OBJ_FLAG_HIDDEN,
                    !connected || next[0] == '\0');
    // 未连接态：只剩底轨、没有游标，歌词位换成 NO SOURCE + 一行提示。
    set_music_label(ui.music_hint, connected ? "" : "等待音源推送歌词");
    lv_obj_set_flag(ui.music_hint, LV_OBJ_FLAG_HIDDEN, connected);
    for(lv_obj_t *zone : ui.music_zones) {
        if(zone != nullptr) {
            lv_obj_set_flag(zone, LV_OBJ_FLAG_HIDDEN, !connected);
        }
    }
    ui.music_applied_key = key;
    ui.music_applied_progress = progress;
}

void music_button_event(lv_event_t *event) {
    if(ui.page_swiped || !ui.music.connected) return;
    const auto command = static_cast<moto_music_command_t>(
        reinterpret_cast<std::intptr_t>(lv_event_get_user_data(event)));
    if(command == MOTO_MUSIC_TOGGLE_PLAYBACK) {
        ui.music.playing = ui.music.playing == 0;
    } else if(command == MOTO_MUSIC_LIKE && ui.music.like_available) {
        ui.music.liked = 1;
    }
    update_music_view();
    if(ui.music_callback != nullptr) ui.music_callback(command, ui.music_callback_context);
}

void set_camera_label(lv_obj_t *label, const char *text) {
    if(std::strcmp(lv_label_get_text(label), text) != 0) lv_label_set_text(label, text);
}

void update_camera_view(bool expired = false) {
    const auto phase = expired ? MOTO_CAMERA_DISCONNECTED : ui.camera.phase;
    const char *status = "DISCONNECTED";
    auto color = kSoft;
    bool start = false;
    bool stop = false;
    switch(phase) {
        case MOTO_CAMERA_DISCONNECTED: break;
        case MOTO_CAMERA_CONNECTING: status = "CONNECTING"; break;
        case MOTO_CAMERA_UNAVAILABLE: status = "UNAVAILABLE"; color = kAmber; break;
        case MOTO_CAMERA_IDLE: status = "READY"; start = true; break;
        case MOTO_CAMERA_RECORDING: status = "RECORDING"; color = kRed; stop = true; break;
        case MOTO_CAMERA_STARTING: status = "STARTING"; break;
        case MOTO_CAMERA_STOPPING: status = "STOPPING"; break;
        case MOTO_CAMERA_START_FAILED: status = "START FAILED"; color = kAmber; start = true; break;
        case MOTO_CAMERA_STOP_FAILED: status = "STOP FAILED"; color = kRed; stop = true; break;
        case MOTO_CAMERA_STATUS_UNKNOWN: status = "STATUS UNKNOWN"; color = kAmber; start = stop = true; break;
        case MOTO_CAMERA_IDLE_FROM_COMMAND: status = "LAST: STOPPED"; color = kAmber; start = stop = true; break;
        case MOTO_CAMERA_RECORDING_FROM_COMMAND: status = "LAST: STARTED"; color = kAmber; start = stop = true; break;
        case MOTO_CAMERA_PRE_RECORDING: status = "PRE-REC"; color = kAmber; start = true; break;
    }
    // A pending stop preserves the last confirmed indicator until camera telemetry changes.
    if(phase != MOTO_CAMERA_STOPPING) {
        const bool recording = phase == MOTO_CAMERA_RECORDING || phase == MOTO_CAMERA_STOP_FAILED;
        lv_obj_set_flag(ui.recording_dot, LV_OBJ_FLAG_HIDDEN, !recording);
    }
    set_camera_label(ui.camera_name, ui.camera_name_text[0] ? ui.camera_name_text : "Camera");
    if(std::strcmp(lv_label_get_text(ui.camera_status), status) != 0) {
        lv_label_set_text(ui.camera_status, status);
        lv_obj_set_style_text_color(ui.camera_status, color, 0);
    }

    char time[24] = "--:--";
    const auto seconds = ui.camera.elapsed_seconds;
    if(!expired && seconds != UINT32_MAX) {
        const auto hours = static_cast<unsigned>(seconds / 3600U);
        const auto minutes = static_cast<unsigned>((seconds / 60U) % 60U);
        const auto remainder = static_cast<unsigned>(seconds % 60U);
        if(hours != 0U) std::snprintf(time, sizeof(time), "%u:%02u:%02u", hours, minutes, remainder);
        else std::snprintf(time, sizeof(time), "%02u:%02u", minutes, remainder);
    }
    set_camera_label(ui.camera_time, time);

    char battery[24] = "CAMERA  --%";
    if(!expired && ui.camera.battery_percent >= 0) {
        std::snprintf(battery, sizeof(battery), "CAMERA  %d%%", ui.camera.battery_percent);
    }
    set_camera_label(ui.camera_battery, battery);
    for(int i = 0; i < 2; ++i) {
        lv_obj_t *button = ui.camera_buttons[i];
        if(i == 0 ? start : stop) {
            const bool two_buttons = start && stop;
            lv_obj_set_width(button, px(two_buttons ? 96 : 180));
            lv_obj_align(button, LV_ALIGN_TOP_MID, px(two_buttons ? (i == 0 ? -53 : 53) : 0), px(246));
            lv_obj_remove_flag(button, LV_OBJ_FLAG_HIDDEN);
        } else {
            lv_obj_add_flag(button, LV_OBJ_FLAG_HIDDEN);
        }
    }
}

void expire_camera_status(lv_timer_t *timer) {
    lv_timer_pause(timer);
    update_camera_view(true);
}

void camera_button_event(lv_event_t *event) {
    if(ui.page_swiped || !ui.camera_page_enabled || ui.page != MOTO_UI_PAGE_CAMERA || !ui.camera_callback ||
       lv_tick_elaps(ui.camera_received_ms) >= kCameraStatusLifetimeMs) return;
    const bool start = lv_event_get_target_obj(event) == ui.camera_buttons[0];
    if(ui.camera_callback(start, ui.camera.token, ui.camera_callback_context)) {
        ui.camera.phase = start ? MOTO_CAMERA_STARTING : MOTO_CAMERA_STOPPING;
        update_camera_view();
    }
}

void create_page_dots() {
    for(int i = 0; i < MOTO_UI_PAGE_COUNT; ++i) {
        ui.page_dots[i] = lv_obj_create(ui.screen);
        lv_obj_add_flag(ui.page_dots[i], LV_OBJ_FLAG_HIDDEN);
        lv_obj_remove_style_all(ui.page_dots[i]);
        lv_obj_set_size(ui.page_dots[i], px(5), px(5));
        lv_obj_set_y(ui.page_dots[i], px(337));
        lv_obj_set_style_bg_opa(ui.page_dots[i], LV_OPA_COVER, 0);
        lv_obj_set_style_radius(ui.page_dots[i], px(3), 0);
        lv_obj_clear_flag(ui.page_dots[i], LV_OBJ_FLAG_CLICKABLE);
    }
    ui.page_dots_timer = lv_timer_create(hide_page_dots,
                                         kPageDotsVisibleMs, nullptr);
    update_page_dots();
    reveal_page_dots();
}

void create_navigation_page() {
    lv_obj_t *const main_page = ui.pages[MOTO_UI_PAGE_NAVIGATION];
    // Every visible widget is parented to the compositor's overlay display.
    // Only the transparent touch layer stays on the panel-attached page, so
    // swipes, the style double-tap and pinch zoom keep working.
    lv_obj_t *const page =
        compositor_init() ? compositor.overlay_root : main_page;
    ui.nav_map = make_layer(main_page);
    lv_obj_add_flag(ui.nav_map, LV_OBJ_FLAG_GESTURE_BUBBLE);
    install_map_touch(ui.nav_map);

    // One surface renders footprints, streets and the route. Keeping them in a
    // single object avoids per-polyline layout/style overhead on every frame.
    ui.nav_map_surface = lv_obj_create(ui.nav_map);
    lv_obj_remove_style_all(ui.nav_map_surface);
    lv_obj_set_size(ui.nav_map_surface, MOTO_UI_CANVAS_WIDTH,
                    MOTO_UI_CANVAS_HEIGHT);
    lv_obj_set_pos(ui.nav_map_surface, 0, 0);
    lv_obj_clear_flag(ui.nav_map_surface, LV_OBJ_FLAG_CLICKABLE);
    lv_obj_clear_flag(ui.nav_map_surface, LV_OBJ_FLAG_SCROLLABLE);
    lv_obj_add_event_cb(ui.nav_map_surface, draw_map_surface,
                        LV_EVENT_DRAW_MAIN, nullptr);
    if(page != main_page) {
        // The compositor rasterises the map itself.
        lv_obj_add_flag(ui.nav_map_surface, LV_OBJ_FLAG_HIDDEN);
    }
    ui.nav_route_motion_timer = lv_timer_create(route_motion_tick,
                                                 kRouteMotionFrameMs,
                                                 nullptr);

    // Street-name labels sit above the roads but below the route marker.
    for(std::uint8_t i = 0; i < 3; ++i) {
        ui.nav_road_name_labels[i] =
            make_label(page, ensure_nav_road_label_font(), kWhite, "");
        // 创建时即按当前主题取色：路名沿用路径色（半透明白）。
        lv_obj_set_style_text_color(ui.nav_road_name_labels[i],
                                    nav_palette.route, 0);
        lv_obj_set_style_text_opa(ui.nav_road_name_labels[i], LV_OPA_60, 0);
        lv_obj_add_flag(ui.nav_road_name_labels[i], LV_OBJ_FLAG_HIDDEN);
        lv_obj_clear_flag(ui.nav_road_name_labels[i], LV_OBJ_FLAG_CLICKABLE);
    }

    ui.nav_marker = lv_obj_create(page);
    lv_obj_remove_style_all(ui.nav_marker);
    lv_obj_set_size(ui.nav_marker, px(26), px(29));
    lv_obj_set_style_transform_pivot_x(ui.nav_marker, px(13), 0);
    lv_obj_set_style_transform_pivot_y(
        ui.nav_marker, static_cast<int>(px(14.5)), 0);
    // Top-left so the marker centre sits on the classic rider anchor.
    lv_obj_set_pos(ui.nav_marker, kClassicRiderX - px(13),
                   kClassicRiderY - static_cast<int>(px(14.5)));
    lv_obj_clear_flag(ui.nav_marker, LV_OBJ_FLAG_CLICKABLE);
    lv_obj_add_event_cb(ui.nav_marker, draw_vehicle_marker,
                        LV_EVENT_DRAW_MAIN_END, nullptr);

    ui.nav_pixel_grid = lv_obj_create(page);
    lv_obj_remove_style_all(ui.nav_pixel_grid);
    lv_obj_set_size(ui.nav_pixel_grid, MOTO_UI_CANVAS_WIDTH,
                    MOTO_UI_CANVAS_HEIGHT);
    lv_obj_set_pos(ui.nav_pixel_grid, 0, 0);
    lv_obj_clear_flag(ui.nav_pixel_grid, LV_OBJ_FLAG_CLICKABLE);
    lv_obj_clear_flag(ui.nav_pixel_grid, LV_OBJ_FLAG_SCROLLABLE);
    lv_obj_add_event_cb(ui.nav_pixel_grid, draw_pixel_grid,
                        LV_EVENT_DRAW_MAIN_END, nullptr);
    lv_obj_add_flag(ui.nav_pixel_grid, LV_OBJ_FLAG_HIDDEN);

    // Static capsules, separators, the HUD rim and the circular-map border.
    // This layer changes only when the style changes, never with map motion.
    ui.nav_chrome = lv_obj_create(page);
    lv_obj_remove_style_all(ui.nav_chrome);
    lv_obj_set_size(ui.nav_chrome, MOTO_UI_CANVAS_WIDTH, MOTO_UI_CANVAS_HEIGHT);
    lv_obj_set_pos(ui.nav_chrome, 0, 0);
    lv_obj_clear_flag(ui.nav_chrome, LV_OBJ_FLAG_CLICKABLE);
    lv_obj_clear_flag(ui.nav_chrome, LV_OBJ_FLAG_SCROLLABLE);
    lv_obj_add_event_cb(ui.nav_chrome, draw_navigation_chrome,
                        LV_EVENT_DRAW_MAIN_END, nullptr);

    ui.nav_status = make_label(page, &lv_font_montserrat_16, kAmber, "");
    lv_obj_set_width(ui.nav_status, px(220));
    lv_obj_set_style_text_align(ui.nav_status, LV_TEXT_ALIGN_CENTER, 0);
    lv_obj_align(ui.nav_status, LV_ALIGN_TOP_MID, 0, px(16));

    // Navigation instructions sit directly over the edge-to-edge map. Only
    // the icon, glyphs and progress stroke cover underlying map pixels.
    ui.nav_maneuver = lv_obj_create(page);
    lv_obj_remove_style_all(ui.nav_maneuver);
    lv_obj_set_size(ui.nav_maneuver, px(140), px(134));
    lv_obj_set_pos(ui.nav_maneuver, px(59), px(18));
    lv_obj_clear_flag(ui.nav_maneuver, LV_OBJ_FLAG_CLICKABLE);
    lv_obj_add_event_cb(ui.nav_maneuver, draw_maneuver_icon,
                        LV_EVENT_DRAW_MAIN_END, nullptr);

    // Soft offset copy behind the hero digits. Text is kept in sync with the
    // main label, unlike the old unconditional "300" placeholder.
    ui.nav_distance_shadow =
        make_label(page, &moto_font_distance_102, kBlack, "300");
    lv_obj_set_style_text_letter_space(ui.nav_distance_shadow, -10, 0);
    lv_obj_set_style_text_opa(ui.nav_distance_shadow,
                              static_cast<lv_opa_t>(105), 0);
    ui.nav_unit_shadow = make_label(page, &moto_font_unit_30, kBlack, "m");
    lv_obj_set_style_text_opa(ui.nav_unit_shadow,
                              static_cast<lv_opa_t>(105), 0);

    ui.nav_distance = make_label(page, &moto_font_distance_102, kWhite, "300");
    lv_obj_set_style_text_letter_space(ui.nav_distance, -10, 0);
    lv_obj_set_style_text_outline_stroke_color(ui.nav_distance, kBlack, 0);
    lv_obj_set_style_text_outline_stroke_width(ui.nav_distance, 0, 0);
    lv_obj_set_style_text_outline_stroke_opa(ui.nav_distance, LV_OPA_COVER, 0);
    ui.nav_unit = make_label(page, &moto_font_unit_30, kWhite, "m");

    lv_obj_set_style_text_outline_stroke_color(ui.nav_unit, kBlack, 0);
    lv_obj_set_style_text_outline_stroke_width(ui.nav_unit, 0, 0);
    lv_obj_set_style_text_outline_stroke_opa(ui.nav_unit, LV_OPA_COVER, 0);

    // Circular speed gauge on the lower left, mirroring the phone's speed.
    ui.nav_speed_gauge = lv_obj_create(page);
    lv_obj_remove_style_all(ui.nav_speed_gauge);
    lv_obj_set_size(ui.nav_speed_gauge, px(47), px(47));
    lv_obj_set_pos(ui.nav_speed_gauge, px(43.5), px(196.5));
    lv_obj_set_style_radius(ui.nav_speed_gauge, LV_RADIUS_CIRCLE, 0);
    lv_obj_set_style_bg_color(ui.nav_speed_gauge, kBlack, 0);
    lv_obj_set_style_bg_opa(ui.nav_speed_gauge, LV_OPA_50, 0);
    lv_obj_set_style_border_color(ui.nav_speed_gauge, kWhite, 0);
    lv_obj_set_style_border_opa(ui.nav_speed_gauge, LV_OPA_80, 0);
    lv_obj_set_style_border_width(ui.nav_speed_gauge, px(2), 0);
    lv_obj_set_style_pad_all(ui.nav_speed_gauge, 0, 0);
    lv_obj_clear_flag(ui.nav_speed_gauge, LV_OBJ_FLAG_CLICKABLE);
    ui.nav_speed = make_label(ui.nav_speed_gauge, &lv_font_montserrat_28,
                              kWhite, "0");
    lv_obj_align(ui.nav_speed, LV_ALIGN_CENTER, 0, px(-6));
    ui.nav_speed_unit = make_label(ui.nav_speed_gauge, &lv_font_montserrat_16,
                                   kWhite, "km/h");
    lv_obj_align(ui.nav_speed_unit, LV_ALIGN_CENTER, 0, px(10));
    lv_obj_set_style_transform_scale(ui.nav_speed_unit, 128, 0);
    lv_obj_set_style_transform_pivot_x(ui.nav_speed_unit, 14, 0);
    lv_obj_set_style_transform_pivot_y(ui.nav_speed_unit, 9, 0);
    ui.nav_speed_caption = make_label(page, ensure_nav_cjk_font(), kQuiet, "车速");
    lv_obj_add_flag(ui.nav_speed_caption, LV_OBJ_FLAG_HIDDEN);

    // Street name above the remaining-time capsule.
    ui.nav_street = make_label(page, &moto_font_road_24, kWhite, "");
    lv_obj_align(ui.nav_street, LV_ALIGN_TOP_MID, 0, px(272));
    lv_obj_set_style_text_opa(ui.nav_street, LV_OPA_COVER, 0);
    lv_obj_update_layout(ui.nav_street);
    lv_obj_set_style_transform_pivot_x(
        ui.nav_street, lv_obj_get_width(ui.nav_street) / 2, 0);
    lv_obj_set_style_transform_pivot_y(ui.nav_street, 0, 0);
    lv_obj_set_style_transform_scale(ui.nav_street, 300, 0);

    // Remaining time + distance capsule.
    ui.nav_remaining_panel = lv_obj_create(page);
    lv_obj_remove_style_all(ui.nav_remaining_panel);
    lv_obj_set_size(ui.nav_remaining_panel, px(178), px(32));
    lv_obj_set_pos(ui.nav_remaining_panel, px(91), px(304));
    lv_obj_set_style_radius(ui.nav_remaining_panel, px(16), 0);
    lv_obj_set_style_bg_color(ui.nav_remaining_panel, lv_color_white(), 0);
    lv_obj_set_style_bg_opa(ui.nav_remaining_panel, LV_OPA_20, 0);
    lv_obj_set_style_border_width(ui.nav_remaining_panel, px(1), 0);
    lv_obj_set_style_border_color(ui.nav_remaining_panel, lv_color_white(), 0);
    lv_obj_set_style_border_opa(ui.nav_remaining_panel, LV_OPA_30, 0);
    lv_obj_set_style_pad_all(ui.nav_remaining_panel, 0, 0);
    lv_obj_clear_flag(ui.nav_remaining_panel, LV_OBJ_FLAG_CLICKABLE);
    lv_obj_add_flag(ui.nav_remaining_panel, LV_OBJ_FLAG_OVERFLOW_VISIBLE);
    ui.nav_remaining = make_label(ui.nav_remaining_panel, &moto_font_road_24,
                                  kWhite, "--");
    lv_obj_center(ui.nav_remaining);
    lv_obj_update_layout(ui.nav_remaining);
    lv_obj_set_style_transform_pivot_x(
        ui.nav_remaining, lv_obj_get_width(ui.nav_remaining) / 2, 0);
    lv_obj_set_style_transform_pivot_y(
        ui.nav_remaining, lv_obj_get_height(ui.nav_remaining) / 2, 0);
    // 24 px is the largest CJK bitmap shipped; scale it up a little instead of
    // bundling another multi-megabyte font.
    lv_obj_set_style_transform_scale(ui.nav_remaining, 300, 0);
    ui.nav_remaining_caption =
        make_label(page, ensure_nav_cjk_font(), kQuiet, "剩余");
    lv_obj_add_flag(ui.nav_remaining_caption, LV_OBJ_FLAG_HIDDEN);

    ui.nav_limit = lv_obj_create(page);
    lv_obj_set_size(ui.nav_limit, px(47), px(47));
    // Same outer size and centre as the phone's limit sign (design 293,220).
    lv_obj_set_pos(ui.nav_limit, px(269.5), px(196.5));
    lv_obj_set_style_radius(ui.nav_limit, LV_RADIUS_CIRCLE, 0);
    lv_obj_set_style_bg_color(ui.nav_limit, kWhite, 0);
    lv_obj_set_style_bg_opa(ui.nav_limit, LV_OPA_COVER, 0);
    lv_obj_set_style_border_color(
        ui.nav_limit, LV_COLOR_MAKE(0xE8, 0x33, 0x2B), 0);
    lv_obj_set_style_border_width(ui.nav_limit, px(5), 0);
    lv_obj_set_style_pad_all(ui.nav_limit, 0, 0);
    lv_obj_clear_flag(ui.nav_limit, LV_OBJ_FLAG_CLICKABLE);
    ui.nav_limit_value = make_label(ui.nav_limit, &lv_font_montserrat_20,
                                    kBlack, "70");
    lv_obj_center(ui.nav_limit_value);
    ui.nav_limit_caption = make_label(page, ensure_nav_cjk_font(), kQuiet, "限速");
    lv_obj_add_flag(ui.nav_limit_caption, LV_OBJ_FLAG_HIDDEN);

    // Edge-hugging progress ring, drawn by hand so the arc can run from the
    // 12 o'clock start down the left side of the display.
    ui.nav_progress = lv_obj_create(page);
    lv_obj_remove_style_all(ui.nav_progress);
    lv_obj_set_size(ui.nav_progress, MOTO_UI_CANVAS_WIDTH,
                    MOTO_UI_CANVAS_HEIGHT);
    lv_obj_set_pos(ui.nav_progress, 0, 0);
    lv_obj_clear_flag(ui.nav_progress, LV_OBJ_FLAG_CLICKABLE);
    lv_obj_clear_flag(ui.nav_progress, LV_OBJ_FLAG_SCROLLABLE);
    lv_obj_add_event_cb(ui.nav_progress, draw_nav_progress,
                        LV_EVENT_DRAW_MAIN_END, nullptr);
    ui.nav_progress_percent = 0;
    ui.nav_progress_color = kIce;
    lv_obj_add_flag(ui.nav_progress, LV_OBJ_FLAG_HIDDEN);

    // Junction guidance strip: up to five fixed 24x24 cells, centred on the
    // same horizontal line as the traffic-light countdown.
    ui.nav_lane_panel = lv_obj_create(page);
    lv_obj_remove_style_all(ui.nav_lane_panel);
    lv_obj_set_size(ui.nav_lane_panel, MOTO_UI_CANVAS_WIDTH,
                    MOTO_UI_CANVAS_HEIGHT);
    lv_obj_set_pos(ui.nav_lane_panel, 0, 0);
    // Lane guidance floats directly on the map; no dark strip behind it.
    lv_obj_set_style_bg_opa(ui.nav_lane_panel, LV_OPA_TRANSP, 0);
    lv_obj_set_style_pad_all(ui.nav_lane_panel, 0, 0);
    lv_obj_clear_flag(ui.nav_lane_panel, LV_OBJ_FLAG_CLICKABLE);
    lv_obj_clear_flag(ui.nav_lane_panel, LV_OBJ_FLAG_SCROLLABLE);
    lv_obj_add_event_cb(ui.nav_lane_panel, draw_lane_panel,
                        LV_EVENT_DRAW_MAIN_END, nullptr);
    lv_obj_add_flag(ui.nav_lane_panel, LV_OBJ_FLAG_HIDDEN);

    // Circular traffic-light countdown, level with the lane strip and above
    // the speed-limit sign.
    ui.nav_signal_ring = lv_obj_create(page);
    lv_obj_remove_style_all(ui.nav_signal_ring);
    lv_obj_set_size(ui.nav_signal_ring, px(47), px(47));
    lv_obj_set_pos(ui.nav_signal_ring, px(306.5), px(130.5));
    lv_obj_set_style_radius(ui.nav_signal_ring, LV_RADIUS_CIRCLE, 0);
    lv_obj_set_style_bg_color(ui.nav_signal_ring, kBlack, 0);
    lv_obj_set_style_bg_opa(ui.nav_signal_ring, LV_OPA_50, 0);
    lv_obj_set_style_border_width(ui.nav_signal_ring, px(3.5), 0);
    lv_obj_set_style_border_color(ui.nav_signal_ring, kRed, 0);
    lv_obj_set_style_pad_all(ui.nav_signal_ring, 0, 0);
    lv_obj_clear_flag(ui.nav_signal_ring, LV_OBJ_FLAG_CLICKABLE);
    lv_obj_add_event_cb(ui.nav_signal_ring, draw_signal_panel,
                        LV_EVENT_DRAW_MAIN_END, nullptr);
    lv_obj_add_flag(ui.nav_signal_ring, LV_OBJ_FLAG_HIDDEN);

    ui.nav_signal_value =
        make_label(ui.nav_signal_ring, &lv_font_montserrat_28, kWhite, "");
    lv_obj_center(ui.nav_signal_value);

    // Slim two-tone compass needle in the mirror position on the left, level
    // with the traffic-light countdown. It floats directly on the map.
    ui.nav_compass_ring = lv_obj_create(page);
    lv_obj_remove_style_all(ui.nav_compass_ring);
    lv_obj_set_size(ui.nav_compass_ring, px(44), px(70));
    lv_obj_set_pos(ui.nav_compass_ring, px(8), px(119));
    lv_obj_set_style_pad_all(ui.nav_compass_ring, 0, 0);
    lv_obj_clear_flag(ui.nav_compass_ring, LV_OBJ_FLAG_CLICKABLE);
    lv_obj_clear_flag(ui.nav_compass_ring, LV_OBJ_FLAG_SCROLLABLE);
    lv_obj_add_event_cb(ui.nav_compass_ring, draw_nav_compass_needle,
                        LV_EVENT_DRAW_MAIN, nullptr);

    lv_obj_t *compass_dot = lv_obj_create(ui.nav_compass_ring);
    lv_obj_remove_style_all(compass_dot);
    lv_obj_set_size(compass_dot, px(5), px(5));
    lv_obj_set_style_radius(compass_dot, LV_RADIUS_CIRCLE, 0);
    lv_obj_set_style_bg_color(compass_dot, LV_COLOR_MAKE(0xD8, 0xD8, 0xD8), 0);
    lv_obj_set_style_bg_opa(compass_dot, LV_OPA_COVER, 0);
    lv_obj_clear_flag(compass_dot, LV_OBJ_FLAG_CLICKABLE);
    lv_obj_center(compass_dot);
    update_nav_compass(0);

    hide_legacy_hud();
    classic_create();
    ui.nav_compass_label = make_label(page, &lv_font_montserrat_16, kIce, "N");

    // Connection lifecycle overlay. The composition follows the same circular
    // safe area as the navigation instrument and intentionally uses one hero
    // symbol instead of a dashboard of technical status labels.
    ui.nav_lifecycle = make_layer(page);
    // 透明底：等待页直接露出合成器按主题绘制的背景与双旋转圆环，避免
    // 旧的不透明黑底盖住它们，也让背景始终跟随当前主题。
    lv_obj_set_style_bg_opa(ui.nav_lifecycle, LV_OPA_TRANSP, 0);
    lv_obj_add_flag(ui.nav_lifecycle, LV_OBJ_FLAG_EVENT_BUBBLE);
    lv_obj_add_flag(ui.nav_lifecycle, LV_OBJ_FLAG_GESTURE_BUBBLE);

    ui.nav_lifecycle_brand =
        make_label(ui.nav_lifecycle, &lv_font_montserrat_20, kSoft, "roundDisplay");
    lv_obj_align(ui.nav_lifecycle_brand, LV_ALIGN_TOP_MID, 0, px(42));

    ui.nav_lifecycle_symbol = lv_obj_create(ui.nav_lifecycle);
    lv_obj_remove_style_all(ui.nav_lifecycle_symbol);
    lv_obj_set_size(ui.nav_lifecycle_symbol, px(150), px(150));
    lv_obj_align(ui.nav_lifecycle_symbol, LV_ALIGN_TOP_MID, 0, px(75));
    lv_obj_clear_flag(ui.nav_lifecycle_symbol, LV_OBJ_FLAG_CLICKABLE);
    lv_obj_add_event_cb(ui.nav_lifecycle_symbol, draw_connection_symbol,
                        LV_EVENT_DRAW_MAIN_END, nullptr);

    ui.nav_lifecycle_title = make_label(
        ui.nav_lifecycle, &lv_font_montserrat_28, kWhite, "");
    lv_obj_set_width(ui.nav_lifecycle_title, px(310));
    lv_obj_set_style_text_align(ui.nav_lifecycle_title, LV_TEXT_ALIGN_CENTER, 0);
    lv_obj_align(ui.nav_lifecycle_title, LV_ALIGN_TOP_MID, 0, px(216));

    ui.nav_lifecycle_subtitle = make_label(
        ui.nav_lifecycle, &moto_font_nav_16, kSoft, "");
    lv_obj_set_width(ui.nav_lifecycle_subtitle, px(280));
    lv_obj_set_style_text_align(ui.nav_lifecycle_subtitle, LV_TEXT_ALIGN_CENTER, 0);
    lv_obj_align(ui.nav_lifecycle_subtitle, LV_ALIGN_TOP_MID, 0, px(255));

    ui.nav_lifecycle_timer = lv_timer_create(lifecycle_tick, 40, nullptr);
    ui.nav_success_timer = lv_timer_create(connection_success_timeout,
                                            kConnectionSuccessHoldMs,
                                            nullptr);
    lv_timer_pause(ui.nav_success_timer);
    apply_lifecycle_content(LifecycleVisual::PhoneOffline);
    ui.lifecycle_target = LifecycleVisual::PhoneOffline;
}

void create_speed_page() {
#if defined(ESP_PLATFORM)
    // 车速页由合成器整屏绘制（双层旋转彩环），LVGL 只叠加车速数字和灯语。
    ESP_LOGI("nav_compositor", "speed page: compositor ready=%d",
             compositor.ready ? 1 : 0);
    if(compositor.ready && compositor.overlay_root != nullptr) {
        speed_face.root = make_layer(compositor.overlay_root);
        lv_obj_add_flag(speed_face.root, LV_OBJ_FLAG_HIDDEN);
        lv_obj_move_foreground(speed_face.root);

        // 车速数字与空闲时间同点居中：基线 303（字形中心落在 233,233）。
        speed_face.value = make_label(
            speed_face.root, &moto_font_speed_196,
            lv_color_hex(0xF2F5F8), "0");
        lv_obj_set_width(speed_face.value, MOTO_UI_CANVAS_WIDTH);
        lv_obj_set_style_text_align(speed_face.value, LV_TEXT_ALIGN_CENTER, 0);
        lv_obj_set_pos(speed_face.value, 0, 303 - (143 - 2));

        speed_face.unit = make_label(
            speed_face.root, &moto_font_kmh_17,
            lv_color_hex(0xF2F5F8), "KM/H");
        lv_obj_set_width(speed_face.unit, MOTO_UI_CANVAS_WIDTH);
        lv_obj_set_style_text_align(speed_face.unit, LV_TEXT_ALIGN_CENTER, 0);
        lv_obj_set_style_text_letter_space(speed_face.unit, 5, 0);
        lv_obj_set_pos(speed_face.unit, 0, 362 - (15 - 3));

        // 空闲时钟：基线 303、字高 141，垂直中心 233；两段各占冒号一侧，
        // 右/左对齐把 "HH:MM" 整体压在水平中心 233。
        if(speed_face.clock_timer != nullptr) {
            lv_timer_delete(speed_face.clock_timer);
            speed_face.clock_timer = nullptr;
        }
        speed_face.clock_hour = make_label(
            speed_face.root, &moto_font_speed_196,
            lv_color_hex(0xF2F5F8), "--");
        lv_obj_set_width(speed_face.clock_hour, 219);
        lv_obj_set_style_text_align(speed_face.clock_hour, LV_TEXT_ALIGN_RIGHT, 0);
        lv_obj_set_pos(speed_face.clock_hour, 0, 303 - (143 - 2));
        lv_obj_add_flag(speed_face.clock_hour, LV_OBJ_FLAG_HIDDEN);

        speed_face.clock_minute = make_label(
            speed_face.root, &moto_font_speed_196,
            lv_color_hex(0xF2F5F8), "--");
        lv_obj_set_width(speed_face.clock_minute, 219);
        lv_obj_set_style_text_align(speed_face.clock_minute, LV_TEXT_ALIGN_LEFT, 0);
        lv_obj_set_pos(speed_face.clock_minute, 247, 303 - (143 - 2));
        lv_obj_add_flag(speed_face.clock_minute, LV_OBJ_FLAG_HIDDEN);

        const auto make_clock_dot = [](int y) {
            lv_obj_t *dot = lv_obj_create(speed_face.root);
            lv_obj_remove_style_all(dot);
            lv_obj_set_size(dot, 12, 12);
            lv_obj_set_pos(dot, 227, y);
            lv_obj_set_style_radius(dot, LV_RADIUS_CIRCLE, 0);
            lv_obj_set_style_bg_color(dot, lv_color_hex(0xF2F5F8), 0);
            lv_obj_set_style_bg_opa(dot, LV_OPA_COVER, 0);
            lv_obj_add_flag(dot, LV_OBJ_FLAG_HIDDEN);
            return dot;
        };
        speed_face.clock_dot_a = make_clock_dot(213);
        speed_face.clock_dot_b = make_clock_dot(245);
        speed_face.clock_timer = lv_timer_create(speed_clock_tick, 500, nullptr);

        return;
    }
#endif
}

// 播放器页（ui设计/播放器-墨黑 §3/§5）：屏幕上只有边缘进度弧 r214、
// 发丝轨 r203、游标和三行居中歌词。封面、曲名/歌手标题行、时分秒读数与可见播控键
// 按设计稿全部删掉，播控只留底部三块隐形热区。
// 浅色主题时代烘的那张 466×466 街区底纹贴图已随主题一起删除（连 434KB 缓冲），
// 播放器页从此只有纯黑底，不再有全屏 PSRAM 搬运。
void music_page_apply_theme() {
    lv_obj_t *page = ui.pages[MOTO_UI_PAGE_MUSIC];
    if(page == nullptr || ui.music_arc == nullptr) return;
    lv_obj_set_style_bg_color(page, lv_color_hex(0x000000), 0);
    lv_obj_set_style_bg_opa(page, LV_OPA_COVER, 0);

    // 屏缘环：1px 白细环（0.06）。
    lv_obj_set_size(ui.music_rim, kMusicRimInkSize, kMusicRimInkSize);
    lv_obj_align(ui.music_rim, LV_ALIGN_CENTER, 0, 0);
    lv_obj_set_style_border_width(ui.music_rim, 1, 0);
    lv_obj_set_style_border_color(ui.music_rim, lv_color_hex(0xFFFFFF), 0);
    lv_obj_set_style_border_opa(ui.music_rim, 15, 0);

    // 底轨整圈 rgba(…,0.12) 6px（拖动 9px 这一态做不了：协议没有 seek）。
    lv_obj_set_style_arc_width(ui.music_arc, 6, LV_PART_MAIN);
    lv_obj_set_style_arc_width(ui.music_arc, 6, LV_PART_INDICATOR);
    lv_obj_set_style_arc_color(ui.music_arc,
                               lv_color_hex(0xFFFFFF), LV_PART_MAIN);
    lv_obj_set_style_arc_opa(ui.music_arc, kMusicTrackOpa, LV_PART_MAIN);
    lv_obj_set_style_arc_color(ui.music_arc, music_accent_color(), LV_PART_INDICATOR);
    lv_obj_set_size(ui.music_hair, kMusicHairSize, kMusicHairSize);
    lv_obj_align(ui.music_hair, LV_ALIGN_CENTER, 0, 0);
    lv_obj_set_style_border_color(ui.music_hair, lv_color_hex(0xFFFFFF), 0);
    lv_obj_set_style_border_opa(ui.music_hair, 13, 0);

    lv_obj_set_size(ui.music_head, 17, 17);
    lv_obj_set_style_border_width(ui.music_head, 3, 0);

    // 三行歌词基线固定 192/238/283：上下行提到 20px（cjk_20）、当前行仍是最大档
    // cjk_24 外加一层右下 1px 的假粗，切行只换文本与配色，位置一律不动。
    for(int i = 0; i < 3; ++i) {
        lv_obj_set_style_text_font(ui.music_lyrics[i],
                                   i == 1 ? &moto_font_cjk_24 : &moto_font_cjk_20, 0);
        lv_obj_align(ui.music_lyrics[i], LV_ALIGN_TOP_MID, 0, kMusicLyricTop[i]);
        lv_obj_set_style_text_color(ui.music_lyrics[i], music_side_color(), 0);
    }
    lv_obj_set_style_text_font(ui.music_title_bold, &moto_font_cjk_24, 0);
    lv_obj_align(ui.music_title_bold, LV_ALIGN_TOP_MID, kMusicBoldOffset,
                 kMusicLyricTop[1] + kMusicBoldOffset);
    lv_obj_set_style_text_color(ui.music_lyrics[1], music_dim_color(), 0);
    lv_obj_set_style_text_color(ui.music_title_bold, music_dim_color(), 0);
    lv_obj_align(ui.music_hint, LV_ALIGN_TOP_MID, 0, kMusicHintTop);
    lv_obj_set_style_text_color(ui.music_hint, music_faint_color(), 0);
    update_music_view();
}

void create_music_page() {
    lv_obj_t *page = ui.pages[MOTO_UI_PAGE_MUSIC];
    // 新建的对象树是空样式，缓存必须作废，否则第一次 update_music_view 会跳过下发。
    ui.music_applied_key = -1;
    ui.music_applied_progress = -1;

    // 屏缘环、发丝轨、进度弧三层同心，圆心都在 (233,233)。
    ui.music_rim = lv_obj_create(page);
    lv_obj_remove_style_all(ui.music_rim);
    lv_obj_set_style_radius(ui.music_rim, LV_RADIUS_CIRCLE, 0);
    lv_obj_remove_flag(ui.music_rim, LV_OBJ_FLAG_CLICKABLE);

    ui.music_hair = lv_obj_create(page);
    lv_obj_remove_style_all(ui.music_hair);
    lv_obj_set_style_radius(ui.music_hair, LV_RADIUS_CIRCLE, 0);
    lv_obj_set_style_border_width(ui.music_hair, 1, 0);
    lv_obj_remove_flag(ui.music_hair, LV_OBJ_FLAG_CLICKABLE);

    ui.music_arc = lv_arc_create(page);
    lv_obj_set_size(ui.music_arc, kMusicArcSize, kMusicArcSize);
    lv_obj_align(ui.music_arc, LV_ALIGN_CENTER, 0, 0);
    lv_obj_remove_flag(ui.music_arc, LV_OBJ_FLAG_CLICKABLE);
    // lv_arc 的半径 = (尺寸 - 内边距)/2，圆心也按这个半径推，pad 必须留 0，
    // 否则游标算出来的位置就和弧对不上。
    lv_obj_set_style_pad_all(ui.music_arc, 0, LV_PART_MAIN);
    lv_obj_set_style_pad_all(ui.music_arc, 0, LV_PART_INDICATOR);
    lv_obj_set_style_arc_rounded(ui.music_arc, true, LV_PART_MAIN);
    lv_obj_set_style_arc_rounded(ui.music_arc, true, LV_PART_INDICATOR);
    lv_obj_set_style_bg_opa(ui.music_arc, LV_OPA_TRANSP, LV_PART_KNOB);
    lv_obj_set_style_border_width(ui.music_arc, 0, LV_PART_KNOB);
    lv_obj_set_style_pad_all(ui.music_arc, 0, LV_PART_KNOB);
    lv_arc_set_rotation(ui.music_arc, 270);  // LVGL 0° 在 3 点，270 即 12 点
    lv_arc_set_bg_angles(ui.music_arc, 0, 360);
    lv_arc_set_range(ui.music_arc, 0, 1000);
    lv_arc_set_value(ui.music_arc, 0);

    ui.music_head = lv_obj_create(page);
    lv_obj_remove_style_all(ui.music_head);
    lv_obj_set_style_radius(ui.music_head, LV_RADIUS_CIRCLE, 0);
    lv_obj_set_style_bg_opa(ui.music_head, LV_OPA_COVER, 0);
    lv_obj_remove_flag(ui.music_head, LV_OBJ_FLAG_CLICKABLE);
    lv_obj_add_flag(ui.music_head, LV_OBJ_FLAG_HIDDEN);

    for(int i = 0; i < 3; ++i) {
        ui.music_lyrics[i] =
            make_label(page, &moto_font_cjk_20, music_side_color(), "");
        lv_obj_set_width(ui.music_lyrics[i], kMusicLabelWidth);
        lv_obj_set_style_transform_pivot_x(ui.music_lyrics[i], kMusicLabelWidth / 2, 0);
        lv_obj_set_style_transform_pivot_y(ui.music_lyrics[i], 0, 0);
        lv_obj_set_style_transform_zoom(ui.music_lyrics[i], kMusicTextZoom, 0);
        lv_obj_set_style_text_align(ui.music_lyrics[i], LV_TEXT_ALIGN_CENTER, 0);
        lv_label_set_long_mode(ui.music_lyrics[i], LV_LABEL_LONG_DOT);
        lv_obj_remove_flag(ui.music_lyrics[i], LV_OBJ_FLAG_CLICKABLE);
    }
    // 重建标签后滚动态要跟着归零，否则下一行长文时「翻转」判定不成立就不滚了。
    music_line_scrolling = false;
    // 当前行的假粗层：与 music_lyrics[1] 同文本同字体、向右下各偏 1px，叠在主体
    // 上沿，把位图字库唯一的那个字重压粗一档。
    ui.music_title_bold = make_label(page, &moto_font_cjk_24, music_dim_color(), "");
    lv_obj_set_width(ui.music_title_bold, kMusicLabelWidth);
    lv_obj_set_style_transform_pivot_x(ui.music_title_bold, kMusicLabelWidth / 2, 0);
    lv_obj_set_style_transform_pivot_y(ui.music_title_bold, 0, 0);
    lv_obj_set_style_transform_zoom(ui.music_title_bold, kMusicTextZoom, 0);
    lv_obj_set_style_text_align(ui.music_title_bold, LV_TEXT_ALIGN_CENTER, 0);
    lv_label_set_long_mode(ui.music_title_bold, LV_LABEL_LONG_DOT);
    lv_obj_remove_flag(ui.music_title_bold, LV_OBJ_FLAG_CLICKABLE);
    ui.music_hint = make_label(page, &moto_font_cjk_20, music_faint_color(), "");
    lv_obj_set_width(ui.music_hint, kMusicLabelWidth);
    lv_obj_set_style_transform_pivot_x(ui.music_hint, kMusicLabelWidth / 2, 0);
    lv_obj_set_style_transform_pivot_y(ui.music_hint, 0, 0);
    lv_obj_set_style_transform_zoom(ui.music_hint, kMusicTextZoom, 0);
    lv_obj_set_style_text_align(ui.music_hint, LV_TEXT_ALIGN_CENTER, 0);
    lv_obj_set_style_text_letter_space(ui.music_hint, 1, 0);
    lv_label_set_long_mode(ui.music_hint, LV_LABEL_LONG_DOT);
    lv_obj_add_flag(ui.music_hint, LV_OBJ_FLAG_HIDDEN);

    // 设计稿整页无按钮，播控只能盲点：热区沿用旧播控行的三块位置
    // （上一首 / 播放暂停 / 下一首），底部左右两块落在圆屏可视区内。
    static const int kZones[3][4] = {
        {123, 382, 54, 54}, {202, 378, 62, 62}, {289, 382, 54, 54}};
    for(int i = 0; i < 3; ++i) {
        lv_obj_t *zone = lv_obj_create(page);
        lv_obj_remove_style_all(zone);
        lv_obj_set_pos(zone, kZones[i][0], kZones[i][1]);
        lv_obj_set_size(zone, kZones[i][2], kZones[i][3]);
        lv_obj_set_style_bg_opa(zone, LV_OPA_TRANSP, 0);
        lv_obj_set_style_bg_opa(zone, LV_OPA_TRANSP, LV_STATE_PRESSED);
        lv_obj_add_flag(zone, LV_OBJ_FLAG_GESTURE_BUBBLE);
        lv_obj_add_event_cb(
            zone, music_button_event, LV_EVENT_CLICKED,
            reinterpret_cast<void *>(static_cast<std::intptr_t>(i)));
        ui.music_zones[i] = zone;
    }
    music_page_apply_theme();
}

void create_camera_page() {
    auto *page = ui.pages[MOTO_UI_PAGE_CAMERA];
    ui.camera.battery_percent = -1;
    ui.camera.elapsed_seconds = UINT32_MAX;
    ui.camera_name = make_label(page, &lv_font_montserrat_20, kWhite, "CAMERA");
    lv_obj_set_width(ui.camera_name, px(260));
    lv_obj_set_style_text_align(ui.camera_name, LV_TEXT_ALIGN_CENTER, 0);
    lv_label_set_long_mode(ui.camera_name, LV_LABEL_LONG_DOT);
    lv_obj_align(ui.camera_name, LV_ALIGN_TOP_MID, 0, px(47));
    ui.camera_status = make_label(page, &lv_font_montserrat_20, kSoft, "DISCONNECTED");
    lv_obj_align(ui.camera_status, LV_ALIGN_TOP_MID, 0, px(93));
    ui.camera_time = make_label(page, &lv_font_montserrat_48, kWhite, "--:--");
    lv_obj_align(ui.camera_time, LV_ALIGN_TOP_MID, 0, px(129));
    ui.camera_battery = make_label(page, &lv_font_montserrat_16, kSoft, "CAMERA  --%");
    lv_obj_align(ui.camera_battery, LV_ALIGN_TOP_MID, 0, px(201));

    for(int i = 0; i < 2; ++i) {
        auto *button = lv_button_create(page);
        ui.camera_buttons[i] = button;
        lv_obj_remove_style_all(button);
        lv_obj_set_height(button, px(58));
        lv_obj_remove_flag(button, LV_OBJ_FLAG_SCROLL_ON_FOCUS);
        lv_obj_remove_flag(button, LV_OBJ_FLAG_SCROLLABLE);
        lv_obj_add_flag(button, LV_OBJ_FLAG_PRESS_LOCK);
        lv_obj_set_style_radius(button, px(24), 0);
        lv_obj_set_style_bg_opa(button, LV_OPA_COVER, 0);
        lv_obj_set_style_bg_color(button, i == 0 ? kWhite : kRed, 0);
        lv_obj_set_style_bg_opa(button, LV_OPA_70, LV_STATE_PRESSED);
        lv_obj_add_flag(button, LV_OBJ_FLAG_HIDDEN);
        lv_obj_add_event_cb(button, camera_button_event, LV_EVENT_SHORT_CLICKED, nullptr);
        auto *label = make_label(button, &lv_font_montserrat_20, kBlack,
                                 i == 0 ? "RECORD" : "STOP");
        lv_obj_center(label);
    }
    ui.camera_timer = lv_timer_create(expire_camera_status, kCameraStatusLifetimeMs, nullptr);
    lv_timer_pause(ui.camera_timer);
}

void set_boot_content_opacity(void *object, int32_t opacity) {
    lv_obj_set_style_opa(static_cast<lv_obj_t *>(object), opacity, 0);
}

}  // namespace

// ---- 手机通知卡片 ---------------------------------------------------------
// 导航/车速页由合成器覆盖层显示，其余页面由主显示绘制，所以卡片按需在两个
// 显示面上各建一份，同一时刻只显示其中一份。只做纯文字播报，不依赖手机通知
// 的系统 UI。
namespace {

constexpr std::uint32_t kNoticeMessageHoldMs = 5000;
constexpr std::uint32_t kNoticeCallEndedHoldMs = 5000;
constexpr std::uint32_t kNoticeTickMs = 250;
constexpr std::size_t kNoticeQueueDepth = 4;
// 弹窗中心相对屏幕中心的上移量（面板实际像素）：图标还要再悬在卡片上方
// 56px，40px 既让出下半屏的操作区，又不会把图标顶出圆屏安全区。
constexpr int kNoticeOffsetY = -40;
constexpr std::uint32_t kNoticeHoldMinMs = 1000;
constexpr std::uint32_t kNoticeHoldMaxMs = 30000;
// 手机可通过 DisplaySettings 的可选字段改写停留时长，未下发时用默认值。
std::uint32_t notice_hold_ms = kNoticeMessageHoldMs;
constexpr std::size_t kNoticeAppCapacity = 48;    // 协议上限 47 字节
constexpr std::size_t kNoticeTitleCapacity = 96;  // 协议上限 95 字节
constexpr std::size_t kNoticeBodyCapacity = 240;  // 协议上限 239 字节

enum NoticeKind : int {
    NoticeMessage = 0,
    NoticeCallRinging = 1,
    NoticeCallAnswered = 2,
    NoticeCallEnded = 3,
    NoticeClear = 4,
};

struct PendingNotice {
    int kind = 0;
    std::uint32_t event_unix_s = 0;
    std::uint32_t icon_token = 0;
    char app[kNoticeAppCapacity]{};
    char title[kNoticeTitleCapacity]{};
    char body[kNoticeBodyCapacity]{};
};

struct NoticeCard {
    lv_obj_t *root = nullptr;
    lv_obj_t *icon = nullptr;  // root 的兄弟节点，浮在卡片上沿之外
};

struct NoticeState {
    bool active = false;
    bool dirty = false;
    int kind = 0;
    std::uint32_t expires_ms = 0;
    PendingNotice current{};
    PendingNotice queue[kNoticeQueueDepth]{};
    std::size_t queue_head = 0;
    std::size_t queue_count = 0;
    NoticeCard main_card{};
    NoticeCard overlay_card{};
    lv_timer_t *timer = nullptr;
};

NoticeState notice_state;

// ---- 通知横幅应用图标 -------------------------------------------------------
// 48x48 RGB565A8（先小端 RGB565 平面再 alpha 平面），手机在通知本体之前推送。
constexpr std::size_t kNoticeIconSide = 48;
constexpr std::size_t kNoticeIconBytes = kNoticeIconSide * kNoticeIconSide * 3;
// 图标缓冲放 PSRAM 懒分配：静态数组会长期占用内部 RAM，挤压合成器的
// 分带缓冲，导致车速页回退成旧刻度表盘。
std::uint8_t *notice_icon_pixels = nullptr;
lv_image_dsc_t notice_icon_desc{};
bool notice_icon_desc_ready = false;
std::uint32_t notice_icon_token = 0;

std::size_t notice_utf8_next(const char *text, std::uint32_t *codepoint) {
    const auto lead = static_cast<unsigned char>(text[0]);
    if(lead < 0x80U) {
        *codepoint = lead;
        return 1;
    }
    std::size_t length = 1;
    std::uint32_t value = 0;
    if((lead & 0xE0U) == 0xC0U) {
        length = 2;
        value = lead & 0x1FU;
    } else if((lead & 0xF0U) == 0xE0U) {
        length = 3;
        value = lead & 0x0FU;
    } else if((lead & 0xF8U) == 0xF0U) {
        length = 4;
        value = lead & 0x07U;
    } else {
        *codepoint = '?';
        return 1;
    }
    for(std::size_t i = 1; i < length; ++i) {
        const auto next = static_cast<unsigned char>(text[i]);
        if((next & 0xC0U) != 0x80U) {
            *codepoint = '?';
            return 1;
        }
        value = (value << 6U) | (next & 0x3FU);
    }
    *codepoint = value;
    return length;
}

// 16px 字体下一列约为半个角宽：CJK 与全角标点按两列估算。
int notice_glyph_columns(std::uint32_t codepoint) {
    if(codepoint >= 0x1100U &&
       (codepoint <= 0x115FU || (codepoint >= 0x2E80U && codepoint <= 0xA4CFU) ||
        (codepoint >= 0xAC00U && codepoint <= 0xD7A3U) ||
        (codepoint >= 0xF900U && codepoint <= 0xFAFFU) ||
        (codepoint >= 0xFE30U && codepoint <= 0xFE4FU) ||
        (codepoint >= 0xFF00U && codepoint <= 0xFF60U) ||
        (codepoint >= 0xFFE0U && codepoint <= 0xFFE6U))) {
        return 2;
    }
    return 1;
}

void notice_append_ellipsis(char *destination, std::size_t *used,
                            std::size_t capacity) {
    static const char kEllipsis[] = "\xE2\x80\xA6";
    const std::size_t bytes = sizeof(kEllipsis) - 1;
    if(*used + bytes < capacity) {
        std::memcpy(destination + *used, kEllipsis, bytes);
        *used += bytes;
    }
}

// 单行字段（应用名/标题）：超宽时截断并补省略号。
void notice_single_line(const char *source, char *destination,
                        std::size_t capacity, int columns) {
    if(capacity == 0) return;
    destination[0] = '\0';
    if(source == nullptr) return;
    std::size_t used = 0;
    int column = 0;
    const char *cursor = source;
    while(*cursor != '\0') {
        std::uint32_t codepoint = 0;
        const std::size_t length = notice_utf8_next(cursor, &codepoint);
        if(codepoint == '\n' || codepoint == '\r') break;
        const int width = notice_glyph_columns(codepoint);
        if(column + width > columns) {
            notice_append_ellipsis(destination, &used, capacity);
            break;
        }
        if(used + length >= capacity) break;
        std::memcpy(destination + used, cursor, length);
        used += length;
        column += width;
        cursor += length;
    }
    destination[used] = '\0';
}

// 正文：按列宽折行，最多 max_lines 行，多余内容以省略号收尾。
void notice_multiline(const char *source, char *destination,
                      std::size_t capacity, int columns, int max_lines) {
    if(capacity == 0) return;
    destination[0] = '\0';
    if(source == nullptr) return;
    std::size_t used = 0;
    int column = 0;
    int line = 0;
    const char *cursor = source;
    while(*cursor != '\0') {
        std::uint32_t codepoint = 0;
        const std::size_t length = notice_utf8_next(cursor, &codepoint);
        if(codepoint == '\r') {
            cursor += length;
            continue;
        }
        if(codepoint == '\n') {
            cursor += length;
            if(line + 1 >= max_lines) {
                notice_append_ellipsis(destination, &used, capacity);
                break;
            }
            if(used + 1 < capacity) destination[used++] = '\n';
            ++line;
            column = 0;
            continue;
        }
        const int width = notice_glyph_columns(codepoint);
        if(column + width > columns) {
            if(line + 1 >= max_lines) {
                notice_append_ellipsis(destination, &used, capacity);
                break;
            }
            if(used + 1 < capacity) destination[used++] = '\n';
            ++line;
            column = 0;
            continue;
        }
        if(used + length >= capacity) break;
        std::memcpy(destination + used, cursor, length);
        used += length;
        column += width;
        cursor += length;
    }
    destination[used] = '\0';
}

// 横幅手势回调，实现在 notice_begin 附近（依赖 notice_sync/notice_begin）。
void notice_card_gesture(lv_event_t *event);
// 点击横幅同样立即删除，实现在 notice_card_gesture 旁边。
void notice_card_clicked(lv_event_t *event);

NoticeCard *notice_card_for(bool overlay_surface) {
    NoticeState &state = notice_state;
    NoticeCard &card = overlay_surface ? state.overlay_card : state.main_card;
    if(card.root != nullptr) return &card;
    lv_obj_t *parent = nullptr;
    if(overlay_surface) {
        parent = compositor.ready ? compositor.overlay_root : nullptr;
    } else {
        parent = ui.screen;
    }
    if(parent == nullptr) return nullptr;

    // 单标签卡片：背景和文字同属一个对象，避免合成层中子标签被裁剪。
    // 使用屏幕实际像素而非 px() 设计缩放，300px 不会超出圆屏安全宽度。
    lv_obj_t *root = lv_label_create(parent);
    lv_obj_remove_style_all(root);
    // 宽度固定 300，高度随内容收缩：文字天然填满卡片，无多余空白。
    lv_obj_set_size(root, 300, LV_SIZE_CONTENT);
    lv_obj_align(root, LV_ALIGN_CENTER, 0, kNoticeOffsetY);
    lv_obj_remove_flag(root, LV_OBJ_FLAG_SCROLLABLE);
    lv_obj_add_flag(root, LV_OBJ_FLAG_CLICKABLE);
    lv_obj_add_flag(root, LV_OBJ_FLAG_GESTURE_BUBBLE);
    lv_obj_add_event_cb(root, notice_card_gesture, LV_EVENT_GESTURE, nullptr);
    lv_obj_add_event_cb(root, notice_card_clicked, LV_EVENT_CLICKED, nullptr);
    lv_obj_set_style_bg_opa(root, LV_OPA_80, 0);
    lv_obj_set_style_radius(root, 20, 0);
    lv_obj_set_style_border_width(root, 1, 0);
    lv_obj_set_style_pad_left(root, 16, 0);
    lv_obj_set_style_pad_right(root, 16, 0);
    lv_obj_set_style_pad_top(root, 12, 0);
    lv_obj_set_style_pad_bottom(root, 10, 0);
    lv_obj_set_style_text_font(root, &moto_font_cjk_24, 0);
    lv_obj_set_style_text_opa(root, LV_OPA_COVER, 0);
    lv_obj_set_style_text_line_space(root, 2, 0);
    lv_label_set_long_mode(root, LV_LABEL_LONG_WRAP);
    card.root = root;
    // 图标做成 root 的兄弟节点：此前的子对象方案会被合成层裁掉超出卡片
    // 边界的部分，而图标悬在卡片上沿之外。
    lv_obj_t *icon = lv_image_create(parent);
    lv_obj_add_flag(icon, LV_OBJ_FLAG_HIDDEN);
    card.icon = icon;
    return &card;
}

void notice_apply_card(NoticeCard *card) {
    if(card == nullptr || card->root == nullptr) return;
    const PendingNotice &notice = notice_state.current;
    // 只剩深色主题：半透明白底 + 黑字卡片。
    const lv_color_t primary = lv_color_hex(0x000000);
    lv_obj_set_style_bg_color(card->root, lv_color_hex(0xFFFFFF), 0);
    lv_obj_set_style_bg_opa(card->root, LV_OPA_80, 0);
    lv_obj_set_style_border_color(card->root, primary, 0);
    lv_obj_set_style_border_opa(card->root, LV_OPA_30, 0);
    lv_obj_set_style_text_color(card->root, primary, 0);
    lv_obj_set_style_text_opa(card->root, LV_OPA_COVER, 0);

    char app[kNoticeAppCapacity + 8]{};
    char title[kNoticeTitleCapacity + 8]{};
    char body[kNoticeBodyCapacity + 8]{};
    notice_single_line(notice.app, app, sizeof(app), 22);
    const bool title_empty = notice.title[0] == '\0';
    notice_single_line(title_empty ? notice.body : notice.title,
                       title, sizeof(title), 22);
    notice_multiline(notice.body, body, sizeof(body), 22, 2);
    char text[kNoticeAppCapacity + kNoticeTitleCapacity +
              kNoticeBodyCapacity + 16]{};
    if(!title_empty && notice.body[0] != '\0') {
        std::snprintf(text, sizeof(text), "%s\n%s\n%s", app, title, body);
    } else {
        std::snprintf(text, sizeof(text), "%s\n%s", app, title);
    }
    lv_label_set_text(card->root, text);
    ESP_LOGI("notify_ui", "card text='%s'", text);

    // 图标悬在卡片正上方居中；只有与当前通知 token 匹配时才显示。
    if(card->icon != nullptr) {
        if(notice_icon_desc_ready && notice_icon_token != 0 &&
           notice_icon_token == notice.icon_token) {
            lv_image_set_src(card->icon, &notice_icon_desc);
            lv_obj_remove_flag(card->icon, LV_OBJ_FLAG_HIDDEN);
            lv_obj_update_layout(card->root);
            lv_obj_align_to(card->icon, card->root,
                            LV_ALIGN_OUT_TOP_MID, 0, -8);
            lv_obj_update_layout(card->icon);
            ESP_LOGI("notify_ui", "icon token=%lu shown at (%d,%d)",
                     static_cast<unsigned long>(notice_icon_token),
                     static_cast<int>(lv_obj_get_x(card->icon)),
                     static_cast<int>(lv_obj_get_y(card->icon)));
        } else {
            ESP_LOGI("notify_ui",
                     "icon hidden ready=%d have=%lu want=%lu",
                     notice_icon_desc_ready ? 1 : 0,
                     static_cast<unsigned long>(notice_icon_token),
                     static_cast<unsigned long>(notice.icon_token));
            lv_obj_add_flag(card->icon, LV_OBJ_FLAG_HIDDEN);
        }
    }
}

bool notice_same(const PendingNotice &left, const PendingNotice &right) {
    return left.kind == right.kind &&
           left.event_unix_s == right.event_unix_s &&
           left.icon_token == right.icon_token &&
           std::strcmp(left.app, right.app) == 0 &&
           std::strcmp(left.title, right.title) == 0 &&
           std::strcmp(left.body, right.body) == 0;
}

bool notice_is_duplicate(const PendingNotice &incoming) {
    const NoticeState &state = notice_state;
    if(state.active && notice_same(state.current, incoming)) return true;
    for(std::size_t i = 0; i < state.queue_count; ++i) {
        const std::size_t index = (state.queue_head + i) % kNoticeQueueDepth;
        if(notice_same(state.queue[index], incoming)) return true;
    }
    return false;
}

void notice_hide_all() {
    if(notice_state.main_card.root != nullptr) {
        lv_obj_add_flag(notice_state.main_card.root, LV_OBJ_FLAG_HIDDEN);
    }
    if(notice_state.overlay_card.root != nullptr) {
        lv_obj_add_flag(notice_state.overlay_card.root, LV_OBJ_FLAG_HIDDEN);
    }
    if(notice_state.main_card.icon != nullptr) {
        lv_obj_add_flag(notice_state.main_card.icon, LV_OBJ_FLAG_HIDDEN);
    }
    if(notice_state.overlay_card.icon != nullptr) {
        lv_obj_add_flag(notice_state.overlay_card.icon, LV_OBJ_FLAG_HIDDEN);
    }
}

// ---- 通知页：最近 5 条消息列表 --------------------------------------------
// 设计稿 通知-墨黑：卡片 330x84 r18，头部计数，底部「一键清除」胶囊，
// 清除后显示空态。列表区可上下滚动，页面本身仍可左右滑动切页。

const lv_color_t kNotifyInk = LV_COLOR_MAKE(0xF5, 0xF7, 0xFA);
const lv_color_t kNotifyDim = LV_COLOR_MAKE(0x8A, 0x91, 0x99);
const lv_color_t kNotifyAccent = LV_COLOR_MAKE(0xB3, 0x27, 0x1F);
const lv_color_t kNotifyAccentText = LV_COLOR_MAKE(0xC0, 0x55, 0x4C);
const lv_color_t kNotifyCard = LV_COLOR_MAKE(0x0C, 0x0F, 0x12);
const lv_color_t kNotifyCardUnread = LV_COLOR_MAKE(0x12, 0x16, 0x1B);
const lv_color_t kNotifyTitleRead = LV_COLOR_MAKE(0xC6, 0xCC, 0xD2);
const lv_color_t kNotifyPreview = LV_COLOR_MAKE(0x9A, 0xA1, 0xA9);
const lv_color_t kNotifyPreviewRead = LV_COLOR_MAKE(0x7E, 0x85, 0x8D);
const lv_color_t kNotifyTime = LV_COLOR_MAKE(0x98, 0xA0, 0xA8);
const lv_color_t kNotifyIconUnread = LV_COLOR_MAKE(0xC8, 0x6A, 0x61);

struct NoticeEntry {
    char app[kNoticeAppCapacity]{};
    char title[kNoticeTitleCapacity]{};
    char body[kNoticeBodyCapacity]{};
    std::uint32_t event_unix_s = 0;
    bool unread = false;
};

NoticeEntry notice_history[kNotifyHistory];
std::size_t notice_history_count = 0;

void notice_history_push(const PendingNotice &notice, bool unread) {
    const std::size_t keep = std::min(notice_history_count, kNotifyHistory - 1);
    for(std::size_t i = keep; i > 0; --i) notice_history[i] = notice_history[i - 1];
    NoticeEntry &entry = notice_history[0];
    std::snprintf(entry.app, sizeof(entry.app), "%s", notice.app);
    std::snprintf(entry.title, sizeof(entry.title), "%s", notice.title);
    std::snprintf(entry.body, sizeof(entry.body), "%s", notice.body);
    entry.event_unix_s = notice.event_unix_s;
    entry.unread = unread;
    notice_history_count = std::min(notice_history_count + 1, kNotifyHistory);
}

void notice_history_clear() {
    notice_history_count = 0;
    for(auto &entry : notice_history) entry = NoticeEntry{};
}

void notice_time_text(std::uint32_t unix_s, char *out, std::size_t capacity) {
    if(capacity == 0) return;
    out[0] = '\0';
    if(unix_s == 0) return;
    auto stamp = static_cast<std::time_t>(unix_s);
    const std::time_t now = std::time(nullptr);
    // 只在 LVGL 定时器任务里调用，与导航时间的 localtime 用法一致。
    const std::tm *local = std::localtime(&stamp);
    const std::tm *today = std::localtime(&now);
    if(local == nullptr || today == nullptr) return;
    if(local->tm_year == today->tm_year && local->tm_yday == today->tm_yday) {
        std::snprintf(out, capacity, "%02d:%02d", local->tm_hour, local->tm_min);
    } else if(local->tm_year == today->tm_year &&
              local->tm_yday + 1 == today->tm_yday) {
        std::snprintf(out, capacity, "昨天");
    } else {
        std::snprintf(out, capacity, "%02d-%02d", local->tm_mon + 1,
                      local->tm_mday);
    }
}

void notice_clear_clicked(lv_event_t *) {
    NoticeState &state = notice_state;
    state.active = false;
    state.dirty = false;
    state.queue_head = 0;
    state.queue_count = 0;
    notice_hide_all();
    notice_history_clear();
    if(ui.notify_list != nullptr) {
        lv_obj_update_layout(ui.notify_list);
        lv_obj_scroll_to_y(ui.notify_list, 0, LV_ANIM_OFF);
    }
}

void notice_page_refresh() {
    if(ui.notify_list == nullptr) return;
    std::size_t unread = 0;
    for(std::size_t i = 0; i < notice_history_count; ++i) {
        if(notice_history[i].unread) ++unread;
    }
    char text[64];
    if(notice_history_count == 0) {
        std::snprintf(text, sizeof(text), "共 0 条");
    } else if(unread != 0) {
        std::snprintf(text, sizeof(text), "%u 条未读 · 共 %u 条",
                      static_cast<unsigned>(unread),
                      static_cast<unsigned>(notice_history_count));
    } else {
        std::snprintf(text, sizeof(text), "全部已读 · 共 %u 条",
                      static_cast<unsigned>(notice_history_count));
    }
    lv_label_set_text(ui.notify_count, text);
    lv_obj_set_style_text_color(ui.notify_count,
                                unread != 0 ? kNotifyAccentText : kNotifyDim, 0);

    for(std::size_t i = 0; i < kNotifyHistory; ++i) {
        NotifySlot &slot = ui.notify_slots[i];
        if(slot.card == nullptr) continue;
        if(i >= notice_history_count) {
            lv_obj_add_flag(slot.card, LV_OBJ_FLAG_HIDDEN);
            continue;
        }
        const NoticeEntry &entry = notice_history[i];
        lv_obj_remove_flag(slot.card, LV_OBJ_FLAG_HIDDEN);
        lv_label_set_text(slot.title, entry.title[0] != '\0' ? entry.title
                                                             : entry.app);
        lv_label_set_text(slot.body, entry.body);
        char time_text[16];
        notice_time_text(entry.event_unix_s, time_text, sizeof(time_text));
        lv_label_set_text(slot.time, time_text);
        lv_obj_set_style_bg_color(slot.card,
                                  entry.unread ? kNotifyCardUnread
                                               : kNotifyCard, 0);
        lv_obj_set_style_border_opa(slot.card,
                                    entry.unread ? LV_OPA_20 : LV_OPA_10, 0);
        lv_obj_set_style_text_color(slot.title,
                                    entry.unread ? kNotifyInk
                                                 : kNotifyTitleRead, 0);
        lv_obj_set_style_text_color(slot.body,
                                    entry.unread ? kNotifyPreview
                                                 : kNotifyPreviewRead, 0);
        lv_obj_set_style_text_color(slot.time, kNotifyTime, 0);
        lv_obj_set_style_bg_color(slot.icon,
                                  entry.unread ? lv_color_hex(0x2A1414)
                                               : lv_color_hex(0x15181C), 0);
        lv_obj_set_style_text_color(
            slot.app, entry.unread ? kNotifyIconUnread : kNotifyDim, 0);
        if(entry.unread) {
            lv_obj_remove_flag(slot.bar, LV_OBJ_FLAG_HIDDEN);
            lv_obj_remove_flag(slot.badge, LV_OBJ_FLAG_HIDDEN);
        } else {
            lv_obj_add_flag(slot.bar, LV_OBJ_FLAG_HIDDEN);
            lv_obj_add_flag(slot.badge, LV_OBJ_FLAG_HIDDEN);
        }
    }

    const bool empty = notice_history_count == 0;
    if(empty) {
        lv_obj_remove_flag(ui.notify_empty, LV_OBJ_FLAG_HIDDEN);
        lv_obj_add_flag(ui.notify_list, LV_OBJ_FLAG_HIDDEN);
    } else {
        lv_obj_add_flag(ui.notify_empty, LV_OBJ_FLAG_HIDDEN);
        lv_obj_remove_flag(ui.notify_list, LV_OBJ_FLAG_HIDDEN);
    }
    if(empty) {
        lv_obj_add_flag(ui.notify_clear, LV_OBJ_FLAG_HIDDEN);
    } else {
        lv_obj_remove_flag(ui.notify_clear, LV_OBJ_FLAG_HIDDEN);
    }
    if(!empty) {
        const int height = static_cast<int>(notice_history_count) * 92 - 8;
        lv_obj_set_height(ui.notify_content, std::max(px(268), px(height)));
        lv_obj_set_height(ui.notify_list, px(268));
        lv_obj_update_layout(ui.notify_content);
    }
}

void notice_page_shown() {
    bool changed = false;
    for(std::size_t i = 0; i < notice_history_count; ++i) {
        if(notice_history[i].unread) {
            notice_history[i].unread = false;
            changed = true;
        }
    }
    if(changed) notice_page_refresh();
}

void create_notification_page() {
    lv_obj_t *page = ui.pages[MOTO_UI_PAGE_NOTIFICATION];
    if(page == nullptr) return;

    lv_obj_t *title = make_label(page, &moto_font_cjk_16,
                                 kNotifyInk, "通知");
    lv_obj_align(title, LV_ALIGN_TOP_MID, 0, px(46));
    ui.notify_count = make_label(page, &moto_font_cjk_16,
                                 kNotifyDim, "共 0 条");
    lv_obj_align(ui.notify_count, LV_ALIGN_TOP_MID, 0, px(74));

    lv_obj_t *list = lv_obj_create(page);
    lv_obj_remove_style_all(list);
    lv_obj_set_size(list, px(330), px(268));
    lv_obj_set_pos(list, px(68), px(98));
    lv_obj_set_style_bg_opa(list, LV_OPA_TRANSP, 0);
    lv_obj_set_style_pad_all(list, 0, 0);
    lv_obj_set_scroll_dir(list, LV_DIR_VER);
    lv_obj_set_scrollbar_mode(list, LV_SCROLLBAR_MODE_OFF);
    lv_obj_remove_flag(list, LV_OBJ_FLAG_SCROLL_ELASTIC);
    ui.notify_list = list;

    lv_obj_t *content = lv_obj_create(list);
    lv_obj_remove_style_all(content);
    lv_obj_set_size(content, px(330), px(268));
    lv_obj_set_pos(content, 0, 0);
    lv_obj_remove_flag(content, LV_OBJ_FLAG_SCROLLABLE);
    ui.notify_content = content;

    for(std::size_t i = 0; i < kNotifyHistory; ++i) {
        NotifySlot &slot = ui.notify_slots[i];
        lv_obj_t *card = lv_obj_create(content);
        lv_obj_remove_style_all(card);
        lv_obj_set_size(card, px(330), px(84));
        lv_obj_set_pos(card, 0, px(static_cast<int>(i) * 92));
        lv_obj_remove_flag(card, LV_OBJ_FLAG_SCROLLABLE);
        lv_obj_set_style_bg_color(card, kNotifyCard, 0);
        lv_obj_set_style_bg_opa(card, LV_OPA_COVER, 0);
        lv_obj_set_style_radius(card, px(18), 0);
        lv_obj_set_style_border_width(card, 1, 0);
        lv_obj_set_style_border_color(card, kWhite, 0);
        lv_obj_set_style_border_opa(card, LV_OPA_10, 0);
        slot.card = card;

        slot.bar = lv_obj_create(card);
        lv_obj_remove_style_all(slot.bar);
        lv_obj_set_size(slot.bar, px(3), px(40));
        lv_obj_set_pos(slot.bar, px(8), px(22));
        lv_obj_set_style_radius(slot.bar, px(2), 0);
        lv_obj_set_style_bg_color(slot.bar, kNotifyAccent, 0);
        lv_obj_set_style_bg_opa(slot.bar, LV_OPA_COVER, 0);
        lv_obj_add_flag(slot.bar, LV_OBJ_FLAG_HIDDEN);

        slot.icon = lv_obj_create(card);
        lv_obj_remove_style_all(slot.icon);
        lv_obj_set_size(slot.icon, px(42), px(42));
        lv_obj_set_pos(slot.icon, px(15), px(21));
        lv_obj_set_style_radius(slot.icon, LV_RADIUS_CIRCLE, 0);
        lv_obj_set_style_bg_color(slot.icon, LV_COLOR_MAKE(0x15, 0x18, 0x1C), 0);
        lv_obj_set_style_bg_opa(slot.icon, LV_OPA_COVER, 0);
        lv_obj_remove_flag(slot.icon, LV_OBJ_FLAG_SCROLLABLE);
        slot.app = make_label(slot.icon, &lv_font_montserrat_16, kNotifyDim,
                              LV_SYMBOL_BELL);
        lv_obj_center(slot.app);

        slot.badge = lv_obj_create(card);
        lv_obj_remove_style_all(slot.badge);
        lv_obj_set_size(slot.badge, px(9), px(9));
        lv_obj_set_pos(slot.badge, px(47), px(6));
        lv_obj_set_style_radius(slot.badge, LV_RADIUS_CIRCLE, 0);
        lv_obj_set_style_bg_color(slot.badge, kNotifyAccent, 0);
        lv_obj_set_style_bg_opa(slot.badge, LV_OPA_COVER, 0);
        lv_obj_set_style_border_width(slot.badge, 2, 0);
        lv_obj_set_style_border_color(slot.badge, kBlack, 0);
        lv_obj_set_style_border_opa(slot.badge, LV_OPA_COVER, 0);
        lv_obj_add_flag(slot.badge, LV_OBJ_FLAG_HIDDEN);

        slot.title = make_label(card, &moto_font_cjk_16,
                                kNotifyInk, "");
        lv_obj_set_pos(slot.title, px(71), px(19));
        lv_obj_set_size(slot.title, px(198), px(22));
        lv_label_set_long_mode(slot.title, LV_LABEL_LONG_DOT);

        slot.body = make_label(card, &moto_font_cjk_16,
                               kNotifyPreview, "");
        lv_obj_set_pos(slot.body, px(71), px(44));
        lv_obj_set_size(slot.body, px(243), px(22));
        lv_label_set_long_mode(slot.body, LV_LABEL_LONG_DOT);

        slot.time = make_label(card, &lv_font_montserrat_16, kNotifyTime, "");
        lv_obj_align(slot.time, LV_ALIGN_TOP_RIGHT, px(-16), px(19));
    }

    lv_obj_t *empty = lv_obj_create(page);
    lv_obj_remove_style_all(empty);
    lv_obj_set_size(empty, 466, 466);
    lv_obj_set_pos(empty, 0, 0);
    lv_obj_remove_flag(empty, LV_OBJ_FLAG_SCROLLABLE);
    lv_obj_remove_flag(empty, LV_OBJ_FLAG_CLICKABLE);
    ui.notify_empty = empty;

    lv_obj_t *bell_bg = lv_obj_create(empty);
    lv_obj_remove_style_all(bell_bg);
    lv_obj_set_size(bell_bg, px(68), px(68));
    lv_obj_set_pos(bell_bg, px(199), px(174));
    lv_obj_set_style_radius(bell_bg, LV_RADIUS_CIRCLE, 0);
    lv_obj_set_style_bg_color(bell_bg, LV_COLOR_MAKE(0x15, 0x18, 0x1C), 0);
    lv_obj_set_style_bg_opa(bell_bg, LV_OPA_COVER, 0);
    lv_obj_remove_flag(bell_bg, LV_OBJ_FLAG_SCROLLABLE);
    lv_obj_t *bell = make_label(bell_bg, &lv_font_montserrat_28, kNotifyDim,
                                LV_SYMBOL_BELL);
    lv_obj_center(bell);
    lv_obj_t *empty_title =
        make_label(empty, &moto_font_cjk_16, kNotifyInk,
                   "暂无通知");
    lv_obj_align(empty_title, LV_ALIGN_CENTER, 0, px(36));
    lv_obj_t *empty_hint = make_label(
        empty, &moto_font_cjk_16, kNotifyDim,
        "新消息会出现在这里");
    lv_obj_align(empty_hint, LV_ALIGN_CENTER, 0, px(62));

    lv_obj_t *clear = lv_obj_create(page);
    lv_obj_remove_style_all(clear);
    lv_obj_set_size(clear, px(132), px(36));
    lv_obj_set_pos(clear, px(167), px(374));
    lv_obj_remove_flag(clear, LV_OBJ_FLAG_SCROLLABLE);
    lv_obj_set_style_bg_color(clear, kWhite, 0);
    lv_obj_set_style_bg_opa(clear, 13, 0);
    lv_obj_set_style_radius(clear, px(18), 0);
    lv_obj_set_style_border_width(clear, 1, 0);
    lv_obj_set_style_border_color(clear, kWhite, 0);
    lv_obj_set_style_border_opa(clear, LV_OPA_20, 0);
    lv_obj_add_flag(clear, LV_OBJ_FLAG_CLICKABLE);
    lv_obj_add_event_cb(clear, notice_clear_clicked, LV_EVENT_CLICKED, nullptr);
    ui.notify_clear = clear;
    lv_obj_t *clear_label = make_label(
        clear, &moto_font_cjk_16, LV_COLOR_MAKE(0xD5, 0xDB, 0xE1),
        "一键清除");
    lv_obj_center(clear_label);

    notice_page_refresh();
}

void notice_sync() {
    NoticeState &state = notice_state;
    // 通知页本身就是消息列表，不再叠加弹窗。
    if(!state.active || ui.page == MOTO_UI_PAGE_NOTIFICATION) {
        notice_hide_all();
        return;
    }
    const bool overlay_surface =
        compositor.running && compositor.overlay_root != nullptr;
    NoticeCard *card = notice_card_for(overlay_surface);
    if(card == nullptr) return;
    if(state.dirty) {
        notice_apply_card(card);
        NoticeCard *peer = overlay_surface ? &state.main_card
                                           : &state.overlay_card;
        if(peer->root != nullptr) notice_apply_card(peer);
        state.dirty = false;
    }
    NoticeCard *other = overlay_surface ? &state.main_card
                                        : &state.overlay_card;
    if(other->root != nullptr) {
        lv_obj_add_flag(other->root, LV_OBJ_FLAG_HIDDEN);
    }
    lv_obj_remove_flag(card->root, LV_OBJ_FLAG_HIDDEN);
    lv_obj_move_foreground(card->root);
    if(card->icon != nullptr) lv_obj_move_foreground(card->icon);
}

// 横幅滑动删除：关闭横幅、从通知页历史里移除同一条，并立即弹出队列里的
// 下一条。上滑 / 左右滑均可触发。
void notice_begin(const PendingNotice &notice);

void notice_dismiss_current() {
    NoticeState &state = notice_state;
    if(!state.active) return;
    const PendingNotice dismissed = state.current;
    for(std::size_t i = 0; i < notice_history_count;) {
        NoticeEntry &entry = notice_history[i];
        if(entry.event_unix_s == dismissed.event_unix_s &&
           std::strcmp(entry.app, dismissed.app) == 0 &&
           std::strcmp(entry.title, dismissed.title) == 0 &&
           std::strcmp(entry.body, dismissed.body) == 0) {
            for(std::size_t j = i + 1; j < notice_history_count; ++j) {
                notice_history[j - 1] = notice_history[j];
            }
            --notice_history_count;
            notice_history[notice_history_count] = NoticeEntry{};
        } else {
            ++i;
        }
    }
    state.active = false;
    state.dirty = false;
    notice_hide_all();
    notice_page_refresh();
    if(state.queue_count != 0) {
        const PendingNotice next = state.queue[state.queue_head];
        state.queue_head = (state.queue_head + 1) % kNoticeQueueDepth;
        --state.queue_count;
        notice_begin(next);
    }
    notice_sync();
}

bool notice_banner_active() { return notice_state.active; }

void notice_banner_dismiss() { notice_dismiss_current(); }

void notice_card_gesture(lv_event_t *event) {
    if(lv_event_get_code(event) != LV_EVENT_GESTURE) return;
    lv_indev_t *indev = lv_indev_active();
    if(indev == nullptr) return;
    switch(lv_indev_get_gesture_dir(indev)) {
        case LV_DIR_TOP:      // 上滑删除
        case LV_DIR_LEFT:
        case LV_DIR_RIGHT:
            notice_dismiss_current();
            break;
        default:
            break;
    }
}

// 轻点横幅即删除：滑动翻页的手势由 LVGL 判定为滚动，不会回落到这里。
void notice_card_clicked(lv_event_t *) {
    notice_dismiss_current();
}

void notice_begin(const PendingNotice &notice) {
    NoticeState &state = notice_state;
    state.current = notice;
    state.kind = notice.kind;
    state.active = true;
    state.dirty = true;
    const std::uint32_t now = lv_tick_get();
    if(notice.kind == NoticeMessage) {
        state.expires_ms = now + notice_hold_ms;
    } else if(notice.kind == NoticeCallEnded) {
        state.expires_ms = now + kNoticeCallEndedHoldMs;
    } else {
        // 来电/通话中保持显示，等下一状态或 Clear 来替换。
        state.expires_ms = 0;
    }
}

void notice_tick(lv_timer_t *) {
    NoticeState &state = notice_state;
    if(state.active && state.expires_ms != 0 &&
       lv_tick_get() >= state.expires_ms) {
        state.active = false;
        if(state.queue_count != 0) {
            const PendingNotice next = state.queue[state.queue_head];
            state.queue_head = (state.queue_head + 1) % kNoticeQueueDepth;
            --state.queue_count;
            notice_begin(next);
        }
    }
    notice_sync();
}

// ---- 照片/视频轮播页 --------------------------------------------------------
// 手机把视频预渲染成固定间隔的 200x200 RGB565 帧后整段推送，固件按帧率
// 播放并在素材之间套用手机选定的转场动画（无/淡入/滑动/缩放）。帧缓冲由
// bridge 在 PSRAM 分配，所有权随 set_carousel_asset 移交给本模块。

constexpr std::size_t kCarouselSlots = 5;
constexpr std::uint32_t kCarouselFrameSide = 200;
constexpr std::uint32_t kCarouselFrameBytes =
    kCarouselFrameSide * kCarouselFrameSide * 2U;
constexpr std::uint32_t kCarouselPhotoHoldMs = 4'000;

struct CarouselSlot {
    std::uint8_t *frames = nullptr;  // PSRAM；frame_count * kCarouselFrameBytes
    std::uint8_t kind = 0;           // 0 photo, 1 video
    std::uint8_t transition = 0;     // 0 none, 1 fade, 2 slide, 3 zoom
    std::uint8_t frame_count = 0;
    std::uint16_t frame_ms = 0;
};

struct CarouselState {
    CarouselSlot slots[kCarouselSlots]{};
    lv_obj_t *image = nullptr;
    lv_timer_t *timer = nullptr;
    int slot_index = -1;
    int frame_index = 0;
    std::uint32_t frame_deadline = 0;
};

CarouselState carousel_state;
lv_image_dsc_t carousel_frame_desc{};
bool carousel_frame_desc_ready = false;

bool carousel_any() {
    for(const CarouselSlot &slot : carousel_state.slots) {
        if(slot.frames != nullptr) return true;
    }
    return false;
}

void carousel_apply_frame() {
    CarouselState &state = carousel_state;
    if(state.image == nullptr || state.slot_index < 0) return;
    const CarouselSlot &slot = state.slots[state.slot_index];
    if(slot.frames == nullptr || state.frame_index >= slot.frame_count) return;
    if(!carousel_frame_desc_ready) {
        std::memset(&carousel_frame_desc, 0, sizeof(carousel_frame_desc));
        carousel_frame_desc.header.magic = LV_IMAGE_HEADER_MAGIC;
        carousel_frame_desc.header.cf = LV_COLOR_FORMAT_RGB565;
        carousel_frame_desc.header.w = kCarouselFrameSide;
        carousel_frame_desc.header.h = kCarouselFrameSide;
        carousel_frame_desc.header.stride = kCarouselFrameSide * 2U;
        carousel_frame_desc.data_size = kCarouselFrameBytes;
        carousel_frame_desc_ready = true;
    }
    carousel_frame_desc.data = slot.frames +
        static_cast<std::size_t>(state.frame_index) * kCarouselFrameBytes;
    lv_image_cache_drop(&carousel_frame_desc);
    lv_image_set_src(state.image, &carousel_frame_desc);
    lv_obj_remove_flag(state.image, LV_OBJ_FLAG_HIDDEN);
}

void carousel_set_opa(void *object, int32_t value) {
    lv_obj_set_style_opa(static_cast<lv_obj_t *>(object),
                         static_cast<lv_opa_t>(value), 0);
}

void carousel_set_x(void *object, int32_t value) {
    lv_obj_set_x(static_cast<lv_obj_t *>(object),
                 static_cast<lv_coord_t>(value));
}

void carousel_set_scale(void *object, int32_t value) {
    lv_image_set_scale(static_cast<lv_obj_t *>(object), value);
}

// 转场动画统一 350ms：淡入改透明度，滑动从右侧滑入，缩放从 70% 放大。
void carousel_play_transition(std::uint8_t transition, int slide_dir) {
    lv_obj_t *image = carousel_state.image;
    if(image == nullptr) return;
    lv_anim_delete(image, nullptr);
    lv_obj_set_style_opa(image, LV_OPA_COVER, 0);
    lv_obj_set_x(image, 0);
    lv_image_set_scale(image, LV_SCALE_NONE);
    if(transition == 0) return;
    lv_anim_t anim;
    lv_anim_init(&anim);
    lv_anim_set_var(&anim, image);
    lv_anim_set_duration(&anim, 350);
    lv_anim_set_path_cb(&anim, lv_anim_path_ease_out);
    switch(transition) {
        case 1:
            lv_anim_set_exec_cb(&anim, carousel_set_opa);
            lv_anim_set_values(&anim, LV_OPA_TRANSP, LV_OPA_COVER);
            break;
        case 2:
            lv_anim_set_exec_cb(&anim, carousel_set_x);
            lv_anim_set_values(&anim, slide_dir > 0 ? px(90) : -px(90), 0);
            break;
        case 3:
            lv_anim_set_exec_cb(&anim, carousel_set_scale);
            lv_anim_set_values(&anim,
                               static_cast<int32_t>(LV_SCALE_NONE * 7 / 10),
                               LV_SCALE_NONE);
            break;
        default:
            return;
    }
    lv_anim_start(&anim);
}

// 从当前槽位的下一个开始找最近的有素材槽位；全部为空则收起图片。
void carousel_advance(int slide_dir) {
    CarouselState &state = carousel_state;
    const int start = state.slot_index < 0 ? 0 : state.slot_index + 1;
    for(int step = 0; step < static_cast<int>(kCarouselSlots); ++step) {
        const int index = (start + step) % static_cast<int>(kCarouselSlots);
        CarouselSlot &slot = state.slots[index];
        if(slot.frames == nullptr) continue;
        const bool changed = index != state.slot_index;
        state.slot_index = index;
        state.frame_index = 0;
        carousel_apply_frame();
        carousel_play_transition(changed ? slot.transition : 0, slide_dir);
        const std::uint32_t hold =
            slot.kind == 1 && slot.frame_ms != 0
                ? slot.frame_ms
                : kCarouselPhotoHoldMs;
        state.frame_deadline = lv_tick_get() + hold;
        return;
    }
    state.slot_index = -1;
    if(state.image != nullptr) lv_obj_add_flag(state.image, LV_OBJ_FLAG_HIDDEN);
}

void carousel_tick(lv_timer_t *) {
    CarouselState &state = carousel_state;
    if(ui.screen == nullptr || ui.page != MOTO_UI_PAGE_CAROUSEL) return;
    if(!carousel_any()) return;
    if(state.slot_index < 0 || state.slots[state.slot_index].frames == nullptr) {
        carousel_advance(1);
        return;
    }
    if(lv_tick_get() < state.frame_deadline) return;
    CarouselSlot &slot = state.slots[state.slot_index];
    if(slot.kind != 1) {
        carousel_advance(1);
        return;
    }
    if(state.frame_index + 1 < slot.frame_count) {
        ++state.frame_index;
        carousel_apply_frame();
        state.frame_deadline = lv_tick_get() +
            (slot.frame_ms != 0 ? slot.frame_ms : 200);
    } else {
        carousel_advance(1);
    }
}

// 进页或素材变化后从头开始播放。
void carousel_restart() {
    CarouselState &state = carousel_state;
    state.slot_index = -1;
    state.frame_index = 0;
    if(state.image != nullptr) carousel_play_transition(0, 1);
    carousel_advance(1);
}

void create_carousel_page();
void create_carousel_page() {
    lv_obj_t *page = ui.pages[MOTO_UI_PAGE_CAROUSEL];
    if(page == nullptr) return;
    // 轮播页底用真纯黑，不是 kBlack 那档 0x050607（12-17 用户要求其余页面纯黑）。
    lv_obj_set_style_bg_color(page, lv_color_black(), 0);
    lv_obj_set_style_bg_opa(page, LV_OPA_COVER, 0);
    lv_obj_t *image = lv_image_create(page);
    lv_obj_center(image);
    lv_obj_add_flag(image, LV_OBJ_FLAG_HIDDEN);
    carousel_state.image = image;
    carousel_state.timer = lv_timer_create(carousel_tick, 33, nullptr);
}

// ---------------------------------------------------------------------------
// 设置页：7 项列表 + 二级选项页
// ---------------------------------------------------------------------------

// 画面通道由平台层注入：shared UI 库不直接依赖 esp32 的 transport_mode，
// 蓝牙版与 Wi-Fi 版各自注册自己的实现。
moto_nav_ui_channel_state_fn channel_state_handler = nullptr;
moto_nav_ui_channel_switch_fn channel_switch_handler = nullptr;

enum SettingsRow : int {
    kSettingsBrightness = 0,
    kSettingsNoticeHold,
    kSettingsAmapMirror,
    kSettingsBootLogo,
    kSettingsReboot,
    kSettingsTheme,
    kSettingsTravelMode,
    kSettingsChannel,
    kSettingsRowCount,
};

struct SettingsOption {
    int32_t value;
    const char *label;
};

const char *const kSettingsTitles[kSettingsRowCount] = {
    "亮度显示", "消息弹窗停留", "高德导航投屏", "开机画面",
    "重启", "主题选择", "导航方式", "画面通道",
};

const SettingsOption kBrightnessOptions[] = {
    {25, "25%"}, {50, "50%"}, {75, "75%"}, {100, "100%"},
};
const SettingsOption kNoticeOptions[] = {
    {3000, "3 秒"}, {5000, "5 秒"}, {8000, "8 秒"}, {10000, "10 秒"},
};
const SettingsOption kMirrorOptions[] = {
    {1, "已开启"}, {0, "已关闭"},
};
const SettingsOption kBootLogoOptions[] = {
    {0, "品牌"}, {1, "Citroen 字标"}, {2, "雪铁龙车标"},
    {4, "C5X 车模"}, {3, "自定义"}, {5, "镂空车模"},
};
const SettingsOption kRebootOptions[] = {
    {1, "确认重启"}, {0, "取消"},
};
const SettingsOption kThemeOptions[] = {
    {0, "经典夜"}, {17, "3D 夜"},
};
const SettingsOption kTravelOptions[] = {
    {0, "驾车"}, {1, "步行"}, {2, "骑行"},
};
const SettingsOption kChannelOptions[] = {
    {0, "蓝牙"}, {1, "Wi-Fi"},
};

struct SettingsOptionSet {
    const SettingsOption *items;
    int count;
};

SettingsOptionSet settings_options(int row) {
    switch(row) {
        case kSettingsBrightness: return {kBrightnessOptions, 4};
        case kSettingsNoticeHold: return {kNoticeOptions, 4};
        case kSettingsAmapMirror: return {kMirrorOptions, 2};
        case kSettingsBootLogo: return {kBootLogoOptions, 6};
        case kSettingsReboot: return {kRebootOptions, 2};
        case kSettingsTheme: return {kThemeOptions, 2};
        case kSettingsTravelMode: return {kTravelOptions, 3};
        case kSettingsChannel: return {kChannelOptions, 2};
        default: return {nullptr, 0};
    }
}

moto_ui_setting_t settings_setting_id(int row) {
    switch(row) {
        case kSettingsBrightness: return MOTO_UI_SETTING_BRIGHTNESS;
        case kSettingsNoticeHold: return MOTO_UI_SETTING_NOTICE_HOLD;
        case kSettingsAmapMirror: return MOTO_UI_SETTING_AMAP_MIRROR;
        case kSettingsBootLogo: return MOTO_UI_SETTING_BOOT_LOGO;
        case kSettingsReboot: return MOTO_UI_SETTING_REBOOT;
        case kSettingsTheme: return MOTO_UI_SETTING_THEME;
        case kSettingsChannel: return MOTO_UI_SETTING_CHANNEL;
        default: return MOTO_UI_SETTING_TRAVEL_MODE;
    }
}

int32_t settings_current_value(int row) {
    switch(row) {
        case kSettingsBrightness: return ui.settings_brightness;
        case kSettingsNoticeHold: return ui.settings_notice_ms;
        case kSettingsAmapMirror: return ui.amap_mirror_enabled ? 1 : 0;
        case kSettingsBootLogo: return ui.settings_boot_logo;
        case kSettingsReboot: return 0;
        case kSettingsTheme: return ui.settings_theme;
        case kSettingsChannel:
            return (channel_state_handler != nullptr && channel_state_handler())
                ? 1 : 0;
        default: return ui.settings_travel_mode;
    }
}

const char *settings_value_text(int row) {
    static char brightness_text[8];
    switch(row) {
        case kSettingsBrightness:
            std::snprintf(brightness_text, sizeof(brightness_text), "%d%%",
                          static_cast<int>(ui.settings_brightness));
            return brightness_text;
        case kSettingsNoticeHold: {
            // 手机端可能写入任意毫秒值，按实际值四舍五入显示，避免误显示成 10 秒。
            static char notice_text[16];
            std::snprintf(notice_text, sizeof(notice_text), "%d 秒",
                          static_cast<int>((ui.settings_notice_ms + 500) / 1000));
            return notice_text;
        }
        case kSettingsAmapMirror:
            return ui.amap_mirror_enabled ? "已开启" : "已关闭";
        case kSettingsChannel:
            return (channel_state_handler != nullptr && channel_state_handler())
                ? "Wi-Fi" : "蓝牙";
        case kSettingsBootLogo:
            switch(ui.settings_boot_logo) {
                case 1: return "Citroen 字标";
                case 2: return "雪铁龙车标";
                case 4: return "C5X 车模";
                case 3: return "自定义";
                case 5: return "镂空车模";
                default: return "品牌";
            }
        case kSettingsReboot: return "点击重启";
        case kSettingsTheme:
            switch(ui.settings_theme) {
                case MOTO_NAV_STYLE_TILE_3D: return "3D 夜";
                default: return "经典夜";
            }
        default:
            switch(ui.settings_travel_mode) {
                case 1: return "步行";
                case 2: return "骑行";
                default: return "驾车";
            }
    }
}

struct SettingsColors {
    uint32_t row_bg;
    uint32_t row_border;
    uint32_t text;
    uint32_t sub;
};

// 设置页底色恒定纯黑（12-17 用户要求：除导航页外其余页面全部纯黑背景）。手机自
// 定义纯色底只作用于导航页，不再渗到设置页；卡片仍然按浅灰压在黑底上，两种主题
// 下都是「亮卡 + 深字」，不会出现卡片比页面还暗。
lv_color_t settings_surface_color() { return lv_color_black(); }

// 设置页卡片：只剩深色主题，一律浅灰卡片压在纯黑页面上。
SettingsColors settings_colors() {
    return {0xEDF0F3, 0xD3D8DE, 0x14171A, 0x5A636B};
}

lv_color_t settings_accent() {
    if(nav_tile_3d) {
        return lv_color_hex(0x1F5BB0);
    }
    return lv_color_hex(0x2E7CB8);
}

lv_color_t settings_value_color(int row) {
    const SettingsColors colors = settings_colors();
    switch(row) {
        case kSettingsAmapMirror:
            return ui.amap_mirror_enabled ? lv_color_hex(0x2E9E5B)
                                          : lv_color_hex(colors.sub);
        case kSettingsTheme:
            if(ui.settings_theme == MOTO_NAV_STYLE_TILE_3D) {
                return lv_color_hex(0x1F5BB0);  // 3D 夜深蓝
            }
            return lv_color_hex(colors.text);
        case kSettingsReboot:
            return lv_color_hex(colors.sub);
        default:
            return settings_accent();
    }
}

void settings_style_row(lv_obj_t *row, bool selected) {
    if(row == nullptr) return;
    const SettingsColors colors = settings_colors();
    // 预先与页面底色混合，再按不透明卡片绘制：保持原来的 80% 视觉效果，
    // 滚动重绘时不再需要逐像素读取背景做 alpha 混合，也不增加内部 RAM。
    lv_obj_set_style_bg_color(
        row,
        lv_color_mix(lv_color_hex(colors.row_bg), settings_surface_color(),
                     LV_OPA_80),
        0);
    lv_obj_set_style_bg_opa(row, LV_OPA_COVER, 0);
    lv_obj_set_style_shadow_width(row, 0, 0);
    if(selected) {
        lv_obj_set_style_border_color(row, settings_accent(), 0);
        lv_obj_set_style_border_width(row, nd(2), 0);
    } else {
        // 未选中不描边，减少滚动时的描边重绘。
        lv_obj_set_style_border_width(row, 0, 0);
    }
}

bool settings_editable() {
    return ui.phone_connection == MOTO_UI_PHONE_ONLINE;
}

lv_timer_t *settings_toast_timer = nullptr;

void settings_toast_hide(lv_timer_t *timer) {
    if(ui.settings_toast != nullptr) {
        lv_obj_add_flag(ui.settings_toast, LV_OBJ_FLAG_HIDDEN);
    }
    lv_timer_delete(timer);
    settings_toast_timer = nullptr;
}

void settings_show_toast(const char *text) {
    if(ui.settings_toast == nullptr) return;
    lv_label_set_text(ui.settings_toast, text);
    lv_obj_remove_flag(ui.settings_toast, LV_OBJ_FLAG_HIDDEN);
    lv_obj_move_foreground(ui.settings_toast);
    if(settings_toast_timer != nullptr) {
        lv_timer_delete(settings_toast_timer);
        settings_toast_timer = nullptr;
    }
    settings_toast_timer = lv_timer_create(settings_toast_hide, 2000, nullptr);
    lv_timer_set_repeat_count(settings_toast_timer, 1);
}

void settings_page_refresh() {
    if(ui.settings_values[0] == nullptr) return;
    const SettingsColors colors = settings_colors();
    const lv_color_t surface = settings_surface_color();
    /* 主题可能在设置页开着的时候被切掉，所以底色每轮刷一遍，而不是只在建页时设。 */
    for(lv_obj_t *obj : {ui.pages[MOTO_UI_PAGE_SETTINGS], ui.settings_detail}) {
        if(obj == nullptr) continue;
        lv_obj_set_style_bg_color(obj, surface, 0);
        lv_obj_set_style_bg_opa(obj, LV_OPA_COVER, 0);
    }
    /* 标题直接画在纯黑页面底上，必须用亮灰；colors.text 是卡片里的深墨字色，
       用它会把「设置」两个字压成黑底黑字（12-17 之前就是这样看不见）。 */
    for(lv_obj_t *label : {ui.settings_title, ui.settings_detail_title}) {
        if(label == nullptr) continue;
        lv_obj_set_style_text_color(label, lv_color_hex(0xF2F5F8), 0);
    }
    for(int i = 0; i < kSettingsRowCount; ++i) {
        settings_style_row(ui.settings_rows[i], false);
        if(ui.settings_names[i] != nullptr) {
            lv_obj_set_style_text_color(ui.settings_names[i], lv_color_hex(colors.text), 0);
        }
        if(ui.settings_values[i] == nullptr) continue;
        lv_label_set_text(ui.settings_values[i], settings_value_text(i));
        lv_obj_set_style_text_color(ui.settings_values[i], settings_value_color(i), 0);
    }
}

void settings_page_apply_visibility();

void settings_apply_option(int row, int32_t value) {
    switch(row) {
        case kSettingsBrightness:
            ui.settings_brightness = static_cast<uint8_t>(value);
            break;
        case kSettingsNoticeHold:
            ui.settings_notice_ms = static_cast<uint16_t>(value);
            break;
        case kSettingsAmapMirror:
            ui.amap_mirror_enabled = value != 0;
            break;
        case kSettingsBootLogo:
            ui.settings_boot_logo = static_cast<uint8_t>(value);
            break;
        case kSettingsTheme:
            ui.settings_theme = value;
            apply_navigation_theme(static_cast<moto_nav_style_t>(value), false);
            break;
        case kSettingsTravelMode:
            ui.settings_travel_mode = static_cast<uint8_t>(value);
            break;
        case kSettingsChannel: {
            // 通道切换靠改写 otadata + 重启实现，属于平台层能力；这里只负责
            // 提示和触发。直接 return，避免把这条本地动作当设置项上报手机。
            const bool target_wifi = value != 0;
            const bool current_wifi =
                channel_state_handler != nullptr && channel_state_handler();
            if(target_wifi == current_wifi) return;
            if(channel_switch_handler == nullptr) return;
            settings_show_toast(target_wifi ? "正在切到 Wi-Fi 通道，设备将重启…"
                                            : "正在切回蓝牙通道，设备将重启…");
            channel_switch_handler();
            return;
        }
        default:
            break;
    }
    if(ui.setting_callback) {
        ui.setting_callback(settings_setting_id(row), value, ui.setting_callback_context);
    }
}

void settings_detail_close();

void settings_option_clicked(lv_event_t *event) {
    if(lv_event_get_code(event) != LV_EVENT_SHORT_CLICKED) return;
    const uintptr_t packed = reinterpret_cast<uintptr_t>(lv_event_get_user_data(event));
    const int row = static_cast<int>(packed >> 8);
    const int option_index = static_cast<int>(packed & 0xFF);
    const SettingsOptionSet set = settings_options(row);
    if(option_index < 0 || option_index >= set.count) return;
    const int32_t value = set.items[option_index].value;
    if(row == kSettingsReboot) {
        settings_detail_close();
        if(value == 1 && ui.setting_callback) {
            ui.setting_callback(MOTO_UI_SETTING_REBOOT, 1, ui.setting_callback_context);
        }
        return;
    }
    settings_apply_option(row, value);
    settings_page_refresh();
    settings_detail_close();
}

void settings_anim_x(void *obj, int32_t value) {
    lv_obj_set_x(static_cast<lv_obj_t *>(obj), value);
}

// 把滑杆原始值换算成实际设置值：亮度按 5% 取整，停留时间换算成毫秒。
int32_t settings_slider_value(int row, int32_t raw) {
    if(row == kSettingsBrightness) {
        int32_t percent = (raw / 5) * 5;
        if(percent < 5) percent = 5;
        if(percent > 100) percent = 100;
        return percent;
    }
    return raw * 1000;
}

const char *settings_slider_text(int row, int32_t value) {
    static char buffer[16];
    if(row == kSettingsBrightness) {
        std::snprintf(buffer, sizeof(buffer), "%d%%", static_cast<int>(value));
    } else {
        std::snprintf(buffer, sizeof(buffer), "%d 秒",
                      static_cast<int>((value + 500) / 1000));
    }
    return buffer;
}

// 拖动中只刷新数字，不广播，避免每一帧都占用 BLE。
void settings_slider_changed(lv_event_t *event) {
    if(lv_event_get_code(event) != LV_EVENT_VALUE_CHANGED) return;
    const int row = static_cast<int>(
        reinterpret_cast<uintptr_t>(lv_event_get_user_data(event)) >> 8);
    lv_obj_t *slider = static_cast<lv_obj_t *>(lv_event_get_target(event));
    const int32_t value = settings_slider_value(row, lv_slider_get_value(slider));
    if(ui.settings_detail_value != nullptr) {
        lv_label_set_text(ui.settings_detail_value,
                          settings_slider_text(row, value));
    }
}

// 松手才真正生效并同步手机，与手机端拖动结束的时机一致。
void settings_slider_released(lv_event_t *event) {
    if(lv_event_get_code(event) != LV_EVENT_RELEASED) return;
    const int row = static_cast<int>(
        reinterpret_cast<uintptr_t>(lv_event_get_user_data(event)) >> 8);
    lv_obj_t *slider = static_cast<lv_obj_t *>(lv_event_get_target(event));
    const int32_t value = settings_slider_value(row, lv_slider_get_value(slider));
    settings_apply_option(row, value);
    settings_page_refresh();
    if(ui.settings_detail_value != nullptr) {
        lv_label_set_text(ui.settings_detail_value,
                          settings_slider_text(row, value));
        lv_obj_set_style_text_color(ui.settings_detail_value,
                                    settings_value_color(row), 0);
    }
}

void settings_detail_close() {
    if(ui.settings_detail == nullptr) return;
    lv_obj_add_flag(ui.settings_detail, LV_OBJ_FLAG_HIDDEN);
    ui.settings_detail_row = -1;
    settings_page_refresh();
}

void settings_detail_align_content(int content_height) {
    // 内容不足一屏时垂直居中，超过一屏则从顶部开始滚动。
    lv_obj_set_flex_align(ui.settings_detail_list,
                          content_height < nd(310) ? LV_FLEX_ALIGN_CENTER
                                                   : LV_FLEX_ALIGN_START,
                          LV_FLEX_ALIGN_CENTER, LV_FLEX_ALIGN_START);
}

void settings_detail_open(int row) {
    if(ui.settings_detail == nullptr) return;
    const SettingsOptionSet set = settings_options(row);
    if(set.items == nullptr) return;
    ui.settings_detail_row = row;
    if(ui.settings_detail_title != nullptr) {
        lv_label_set_text(ui.settings_detail_title, kSettingsTitles[row]);
    }
    lv_obj_clean(ui.settings_detail_list);
    ui.settings_detail_value = nullptr;
    const SettingsColors colors = settings_colors();
    const int32_t current = settings_current_value(row);

    if(row == kSettingsBrightness || row == kSettingsNoticeHold) {
        // 与手机端一致的进度条拖拽：上方实时数值，下方滑杆。
        lv_obj_t *bar = lv_obj_create(ui.settings_detail_list);
        lv_obj_remove_style_all(bar);
        lv_obj_set_size(bar, nd(264), nd(110));
        lv_obj_set_style_radius(bar, nd(18), 0);
        settings_style_row(bar, false);
        lv_obj_clear_flag(bar, LV_OBJ_FLAG_SCROLLABLE);

        ui.settings_detail_value = make_label(bar, &moto_font_cjk_24,
                                              settings_value_color(row),
                                              settings_value_text(row));
        lv_obj_align(ui.settings_detail_value, LV_ALIGN_TOP_MID, 0, nd(16));

        lv_obj_t *slider = lv_slider_create(bar);
        lv_obj_set_size(slider, nd(200), nd(12));
        lv_obj_align(slider, LV_ALIGN_BOTTOM_MID, 0, nd(-26));
        const bool is_brightness = row == kSettingsBrightness;
        lv_slider_set_range(slider, is_brightness ? 5 : 1, is_brightness ? 100 : 30);
        lv_slider_set_value(slider,
                            is_brightness
                                ? ui.settings_brightness
                                : (ui.settings_notice_ms + 500) / 1000,
                            LV_ANIM_OFF);
        lv_obj_set_style_bg_color(slider, lv_color_hex(colors.row_border),
                                  LV_PART_MAIN);
        lv_obj_set_style_bg_opa(slider, LV_OPA_COVER, LV_PART_MAIN);
        lv_obj_set_style_radius(slider, LV_RADIUS_CIRCLE, LV_PART_MAIN);
        lv_obj_set_style_bg_color(slider, settings_accent(), LV_PART_INDICATOR);
        lv_obj_set_style_bg_opa(slider, LV_OPA_COVER, LV_PART_INDICATOR);
        lv_obj_set_style_radius(slider, LV_RADIUS_CIRCLE, LV_PART_INDICATOR);
        lv_obj_set_style_bg_color(slider, lv_color_hex(colors.text), LV_PART_KNOB);
        lv_obj_set_style_bg_opa(slider, LV_OPA_COVER, LV_PART_KNOB);
        // 旋钮加大并补内边距，保证 26px 指头能抓住。
        lv_obj_set_style_width(slider, nd(6), LV_PART_KNOB);
        lv_obj_set_style_height(slider, nd(26), LV_PART_KNOB);
        lv_obj_set_style_radius(slider, LV_RADIUS_CIRCLE, LV_PART_KNOB);
        lv_obj_set_style_pad_all(slider, nd(2), LV_PART_KNOB);
        lv_obj_add_event_cb(slider, settings_slider_changed,
                            LV_EVENT_VALUE_CHANGED,
                            reinterpret_cast<void *>(
                                static_cast<uintptr_t>(row << 8)));
        lv_obj_add_event_cb(slider, settings_slider_released,
                            LV_EVENT_RELEASED,
                            reinterpret_cast<void *>(
                                static_cast<uintptr_t>(row << 8)));
        settings_detail_align_content(nd(110));
        lv_obj_remove_flag(ui.settings_detail, LV_OBJ_FLAG_HIDDEN);
        lv_obj_move_foreground(ui.settings_detail);
        lv_obj_set_x(ui.settings_detail, nd(32));
        lv_anim_t bar_anim;
        lv_anim_init(&bar_anim);
        lv_anim_set_var(&bar_anim, ui.settings_detail);
        lv_anim_set_values(&bar_anim, nd(32), 0);
        lv_anim_set_duration(&bar_anim, 170);
        lv_anim_set_exec_cb(&bar_anim, settings_anim_x);
        lv_anim_start(&bar_anim);
        return;
    }

    for(int i = 0; i < set.count; ++i) {
        lv_obj_t *option = lv_obj_create(ui.settings_detail_list);
        lv_obj_remove_style_all(option);
        lv_obj_set_size(option, nd(264), nd(84));
        lv_obj_set_style_radius(option, nd(18), 0);
        lv_obj_set_style_pad_left(option, nd(20), 0);
        lv_obj_set_style_pad_right(option, nd(20), 0);
        lv_obj_clear_flag(option, LV_OBJ_FLAG_SCROLLABLE);
        lv_obj_add_flag(option, LV_OBJ_FLAG_CLICKABLE);
        const bool selected = row != kSettingsReboot && set.items[i].value == current;
        settings_style_row(option, selected);
        lv_obj_t *label = make_label(option, &moto_font_cjk_24,
                                     lv_color_hex(colors.text),
                                     set.items[i].label);
        lv_obj_align(label, LV_ALIGN_LEFT_MID, 0, 0);
        if(selected) {
            lv_obj_t *check = make_label(option, &lv_font_montserrat_24,
                                         settings_accent(), LV_SYMBOL_OK);
            lv_obj_align(check, LV_ALIGN_RIGHT_MID, 0, 0);
        }
        lv_obj_add_event_cb(option, settings_option_clicked, LV_EVENT_SHORT_CLICKED,
                            reinterpret_cast<void *>(
                                static_cast<uintptr_t>((row << 8) | i)));
        // 选项行是动态创建的，单独挂上翻页手势，保证在二级页也能左右滑动离开。
        for(auto code : {LV_EVENT_PRESSED, LV_EVENT_PRESSING,
                         LV_EVENT_RELEASED, LV_EVENT_PRESS_LOST})
            lv_obj_add_event_cb(option, page_touch_event, code, nullptr);
    }
    settings_detail_align_content(set.count * nd(84) + (set.count - 1) * nd(10));
    lv_obj_remove_flag(ui.settings_detail, LV_OBJ_FLAG_HIDDEN);
    lv_obj_move_foreground(ui.settings_detail);
    lv_obj_set_x(ui.settings_detail, nd(32));
    lv_anim_t anim;
    lv_anim_init(&anim);
    lv_anim_set_var(&anim, ui.settings_detail);
    lv_anim_set_values(&anim, nd(32), 0);
    lv_anim_set_duration(&anim, 170);
    lv_anim_set_exec_cb(&anim, settings_anim_x);
    lv_anim_start(&anim);
}

void settings_back_clicked(lv_event_t *event) {
    if(lv_event_get_code(event) != LV_EVENT_SHORT_CLICKED) return;
    settings_detail_close();
}

void settings_row_clicked(lv_event_t *event) {
    if(lv_event_get_code(event) != LV_EVENT_SHORT_CLICKED) return;
    const int row = static_cast<int>(
        reinterpret_cast<uintptr_t>(lv_event_get_user_data(event)));
    if(!settings_editable()) {
        settings_show_toast("请先连接手机");
        return;
    }
    settings_detail_open(row);
}

void create_settings_page() {
    lv_obj_t *const page = ui.pages[MOTO_UI_PAGE_SETTINGS];
    ensure_nav_time_font();
    // 标题与选项字号保持一致，底色和文字色统一由 settings_page_refresh 刷。
    ui.settings_title = make_label(page, &moto_font_cjk_24, kWhite, "设置");
    lv_obj_align(ui.settings_title, LV_ALIGN_TOP_MID, 0, nd(44));

    ui.settings_list = lv_obj_create(page);
    lv_obj_remove_style_all(ui.settings_list);
    lv_obj_set_pos(ui.settings_list, nd(74), nd(88));
    lv_obj_set_size(ui.settings_list, nd(317), nd(310));
    lv_obj_set_style_bg_opa(ui.settings_list, LV_OPA_TRANSP, 0);
    lv_obj_set_style_pad_all(ui.settings_list, 0, 0);
    lv_obj_set_style_pad_row(ui.settings_list, nd(10), 0);
    lv_obj_set_style_pad_column(ui.settings_list, 0, 0);
    // 必须显式使用纵向 flex，否则七行会叠在 (0,0)，只看到最后一行。
    lv_obj_set_layout(ui.settings_list, LV_LAYOUT_FLEX);
    lv_obj_set_flex_flow(ui.settings_list, LV_FLEX_FLOW_COLUMN);
    lv_obj_set_flex_align(ui.settings_list, LV_FLEX_ALIGN_START,
                          LV_FLEX_ALIGN_CENTER, LV_FLEX_ALIGN_START);
    lv_obj_set_scroll_dir(ui.settings_list, LV_DIR_VER);
    lv_obj_set_scrollbar_mode(ui.settings_list, LV_SCROLLBAR_MODE_OFF);
    lv_obj_set_scroll_snap_y(ui.settings_list, LV_SCROLL_SNAP_NONE);
    lv_obj_add_flag(ui.settings_list, LV_OBJ_FLAG_SCROLL_CHAIN_VER);
    lv_obj_clear_flag(ui.settings_list, LV_OBJ_FLAG_GESTURE_BUBBLE);

    const SettingsColors row_colors = settings_colors();
    for(int i = 0; i < kSettingsRowCount; ++i) {
        lv_obj_t *row = lv_obj_create(ui.settings_list);
        lv_obj_remove_style_all(row);
        lv_obj_set_size(row, nd(317), nd(84));
        lv_obj_set_style_radius(row, nd(18), 0);
        lv_obj_set_style_pad_left(row, nd(20), 0);
        lv_obj_set_style_pad_right(row, nd(20), 0);
        lv_obj_add_flag(row, LV_OBJ_FLAG_CLICKABLE);
        lv_obj_clear_flag(row, LV_OBJ_FLAG_SCROLLABLE);
        lv_obj_clear_flag(row, LV_OBJ_FLAG_GESTURE_BUBBLE);
        settings_style_row(row, false);
        ui.settings_rows[i] = row;
        ui.settings_names[i] = make_label(row, &moto_font_cjk_24,
                                          lv_color_hex(row_colors.text),
                                          kSettingsTitles[i]);
        lv_obj_align(ui.settings_names[i], LV_ALIGN_LEFT_MID, 0, 0);
        ui.settings_values[i] = make_label(row, &moto_font_cjk_24, kWhite, "");
        lv_obj_align(ui.settings_values[i], LV_ALIGN_RIGHT_MID, nd(-24), 0);
        lv_obj_t *chev = make_label(row, &lv_font_montserrat_24,
                                    lv_color_hex(row_colors.sub),
                                    LV_SYMBOL_RIGHT);
        lv_obj_align(chev, LV_ALIGN_RIGHT_MID, 0, 0);
        lv_obj_add_event_cb(row, settings_row_clicked, LV_EVENT_SHORT_CLICKED,
                            reinterpret_cast<void *>(static_cast<uintptr_t>(i)));
    }
    settings_page_refresh();

    // 未连接手机时的提示条，2 秒后自动隐藏。
    ui.settings_toast = make_label(page, &moto_font_cjk_20, kAmber,
                                   "请先连接手机");
    lv_obj_set_style_bg_color(ui.settings_toast, lv_color_hex(0x15191D), 0);
    lv_obj_set_style_bg_opa(ui.settings_toast, LV_OPA_COVER, 0);
    lv_obj_set_style_pad_all(ui.settings_toast, nd(10), 0);
    lv_obj_set_style_radius(ui.settings_toast, nd(12), 0);
    lv_obj_align(ui.settings_toast, LV_ALIGN_BOTTOM_MID, 0, nd(-66));
    lv_obj_add_flag(ui.settings_toast, LV_OBJ_FLAG_HIDDEN);

    // 二级选项覆盖层：内容都在圆形安全区内，不再做圆角裁切，避免逐像素蒙版导致掉帧。
    ui.settings_detail = lv_obj_create(page);
    lv_obj_remove_style_all(ui.settings_detail);
    lv_obj_set_size(ui.settings_detail, MOTO_UI_CANVAS_WIDTH, MOTO_UI_CANVAS_HEIGHT);
    lv_obj_set_pos(ui.settings_detail, 0, 0);
    lv_obj_set_style_radius(ui.settings_detail, 0, 0);
    lv_obj_clear_flag(ui.settings_detail, LV_OBJ_FLAG_SCROLLABLE);
    lv_obj_add_flag(ui.settings_detail, LV_OBJ_FLAG_HIDDEN);

    lv_obj_t *back = lv_obj_create(ui.settings_detail);
    lv_obj_remove_style_all(back);
    lv_obj_set_size(back, nd(44), nd(44));
    lv_obj_set_pos(back, nd(16), nd(211));
    lv_obj_set_style_bg_color(back, lv_color_hex(settings_colors().row_bg), 0);
    lv_obj_set_style_bg_opa(back, LV_OPA_80, 0);
    lv_obj_set_style_radius(back, LV_RADIUS_CIRCLE, 0);
    lv_obj_add_flag(back, LV_OBJ_FLAG_CLICKABLE);
    lv_obj_clear_flag(back, LV_OBJ_FLAG_SCROLLABLE);
    lv_obj_t *back_icon = make_label(back, &lv_font_montserrat_24,
                                     lv_color_hex(settings_colors().text),
                                     LV_SYMBOL_LEFT);
    lv_obj_set_style_opa(back_icon, LV_OPA_80, 0);
    lv_obj_center(back_icon);
    lv_obj_add_event_cb(back, settings_back_clicked, LV_EVENT_SHORT_CLICKED, nullptr);

    ui.settings_detail_title = make_label(ui.settings_detail, &moto_font_cjk_24,
                                          kWhite, "");
    lv_obj_align(ui.settings_detail_title, LV_ALIGN_TOP_MID, 0, nd(44));

    ui.settings_detail_list = lv_obj_create(ui.settings_detail);
    lv_obj_remove_style_all(ui.settings_detail_list);
    lv_obj_set_pos(ui.settings_detail_list, nd(101), nd(88));
    lv_obj_set_size(ui.settings_detail_list, nd(264), nd(310));
    lv_obj_set_style_bg_opa(ui.settings_detail_list, LV_OPA_TRANSP, 0);
    lv_obj_set_style_pad_all(ui.settings_detail_list, 0, 0);
    lv_obj_set_style_pad_row(ui.settings_detail_list, nd(10), 0);
    // 选项行同样需要纵向 flex，否则多个选项会重叠成一个。
    lv_obj_set_layout(ui.settings_detail_list, LV_LAYOUT_FLEX);
    lv_obj_set_flex_flow(ui.settings_detail_list, LV_FLEX_FLOW_COLUMN);
    lv_obj_set_flex_align(ui.settings_detail_list, LV_FLEX_ALIGN_START,
                          LV_FLEX_ALIGN_CENTER, LV_FLEX_ALIGN_START);
    lv_obj_set_scroll_dir(ui.settings_detail_list, LV_DIR_VER);
    lv_obj_set_scrollbar_mode(ui.settings_detail_list, LV_SCROLLBAR_MODE_OFF);
    lv_obj_clear_flag(ui.settings_detail_list, LV_OBJ_FLAG_GESTURE_BUBBLE);

    apply_navigation_theme(static_cast<moto_nav_style_t>(ui.settings_theme), false);
}

void settings_page_apply_visibility() {
    if(!ui.settings_page_enabled) settings_detail_close();
    if(!ui.settings_page_enabled && ui.page == MOTO_UI_PAGE_SETTINGS) {
        ui.page = MOTO_UI_PAGE_NAVIGATION;
        if(ui.page_callback) {
            ui.page_callback(MOTO_UI_PAGE_NAVIGATION, ui.page_callback_context);
        }
    }
    update_page_dots();
}

}  // namespace

extern "C" void moto_nav_ui_set_channel_handlers(
    moto_nav_ui_channel_state_fn state, moto_nav_ui_channel_switch_fn sw) {
    channel_state_handler = state;
    channel_switch_handler = sw;
}

extern "C" void moto_nav_ui_show_notification(int kind, const char *app,
                                             const char *title,
                                             const char *body,
                                             std::uint32_t event_unix_s,
                                             std::uint32_t icon_token) {
    if(ui.screen == nullptr) return;
    if(kind < NoticeMessage || kind > NoticeClear) return;
    ESP_LOGI("notify_ui", "show kind=%d app='%s' title='%s' body='%s'", kind,
             app != nullptr ? app : "(null)", title != nullptr ? title : "(null)",
             body != nullptr ? body : "(null)");
    NoticeState &state = notice_state;
    if(kind == NoticeClear) {
        state.active = false;
        state.dirty = false;
        state.queue_head = 0;
        state.queue_count = 0;
        notice_hide_all();
        notice_history_clear();
        notice_page_refresh();
        return;
    }

    PendingNotice incoming;
    incoming.kind = kind;
    incoming.event_unix_s = event_unix_s;
    incoming.icon_token = icon_token;
    copy_text(incoming.app, sizeof(incoming.app), app, "");
    copy_text(incoming.title, sizeof(incoming.title), title, "");
    copy_text(incoming.body, sizeof(incoming.body), body, "");
    if(notice_is_duplicate(incoming)) return;

    // 通知页保留最近 5 条消息，页面打开时到达的消息直接算已读。
    if(kind == NoticeMessage) {
        const bool on_page = ui.page == MOTO_UI_PAGE_NOTIFICATION;
        notice_history_push(incoming, !on_page);
        notice_page_refresh();
        if(on_page) return;
    }

    if(state.timer == nullptr) {
        state.timer = lv_timer_create(notice_tick, kNoticeTickMs, nullptr);
    }

    const bool call_state = kind == NoticeCallRinging ||
                            kind == NoticeCallAnswered ||
                            kind == NoticeCallEnded;
    const bool current_call = state.active &&
                              (state.kind == NoticeCallRinging ||
                               state.kind == NoticeCallAnswered);
    if(!state.active || call_state || current_call) {
        notice_begin(incoming);
    } else if(state.queue_count < kNoticeQueueDepth) {
        const std::size_t tail =
            (state.queue_head + state.queue_count) % kNoticeQueueDepth;
        state.queue[tail] = incoming;
        ++state.queue_count;
    }
    notice_sync();
}

extern "C" void moto_nav_ui_set_notice_hold_ms(uint32_t hold_ms) {
    if(hold_ms == 0) {
        notice_hold_ms = kNoticeMessageHoldMs;
        return;
    }
    notice_hold_ms = hold_ms < kNoticeHoldMinMs
                         ? kNoticeHoldMinMs
                         : (hold_ms > kNoticeHoldMaxMs ? kNoticeHoldMaxMs
                                                       : hold_ms);
    ESP_LOGI("notify_ui", "banner hold=%lu ms",
             static_cast<unsigned long>(notice_hold_ms));
}

extern "C" void moto_nav_ui_set_notice_icon(uint32_t token,
                                            const uint8_t *pixels) {
    if(pixels == nullptr) {
        notice_icon_token = 0;
        return;
    }
    if(notice_icon_pixels == nullptr) {
#ifdef ESP_PLATFORM
        notice_icon_pixels =
            static_cast<std::uint8_t *>(heap_caps_malloc(
                kNoticeIconBytes, MALLOC_CAP_SPIRAM));
#else
        notice_icon_pixels =
            static_cast<std::uint8_t *>(std::malloc(kNoticeIconBytes));
#endif
        if(notice_icon_pixels == nullptr) return;
    }
    std::memcpy(notice_icon_pixels, pixels, kNoticeIconBytes);
    if(!notice_icon_desc_ready) {
        std::memset(&notice_icon_desc, 0, sizeof(notice_icon_desc));
        notice_icon_desc.header.magic = LV_IMAGE_HEADER_MAGIC;
        notice_icon_desc.header.cf = LV_COLOR_FORMAT_RGB565A8;
        notice_icon_desc.header.w = kNoticeIconSide;
        notice_icon_desc.header.h = kNoticeIconSide;
        notice_icon_desc.header.stride = kNoticeIconSide * 2U;
        notice_icon_desc.data_size = kNoticeIconBytes;
        notice_icon_desc_ready = true;
    }
    // 数据指针逐次刷新（缓冲是懒分配的）。
    notice_icon_desc.data = notice_icon_pixels;
    notice_icon_token = token;
    // 图标分块可能比横幅晚一步落地：若正显示的就是这条通知，立刻重绘，
    // 否则图标要等到下一条通知才可能出现（表现为"没有应用图标"）。
    if(notice_state.active && notice_state.current.icon_token == token) {
        notice_state.dirty = true;
        notice_sync();
    }
}

extern "C" void moto_nav_ui_set_carousel_asset(uint8_t slot, uint8_t kind,
                                               uint8_t transition,
                                               uint8_t frame_count,
                                               uint16_t frame_ms,
                                               void *frames) {
    if(slot >= kCarouselSlots || frame_count == 0 || frames == nullptr) {
        std::free(frames);
        return;
    }
    CarouselState &state = carousel_state;
    CarouselSlot &target = state.slots[slot];
    std::free(target.frames);
    target.frames = static_cast<std::uint8_t *>(frames);
    target.kind = kind;
    target.transition = transition;
    target.frame_count = frame_count;
    target.frame_ms = frame_ms;
    ESP_LOGI("notify_ui", "carousel slot %u kind=%u frames=%u ms=%u",
             static_cast<unsigned>(slot), static_cast<unsigned>(kind),
             static_cast<unsigned>(frame_count),
             static_cast<unsigned>(frame_ms));
    if(ui.screen == nullptr) return;
    if(ui.page == MOTO_UI_PAGE_CAROUSEL) {
        carousel_restart();
    }
    update_page_dots();
}

extern "C" void moto_nav_ui_clear_carousel_slot(uint8_t slot) {
    if(slot >= kCarouselSlots) return;
    CarouselState &state = carousel_state;
    std::free(state.slots[slot].frames);
    state.slots[slot] = CarouselSlot{};
    if(state.slot_index == static_cast<int>(slot)) {
        state.slot_index = -1;
        if(ui.screen != nullptr && ui.page == MOTO_UI_PAGE_CAROUSEL) {
            if(carousel_any()) {
                carousel_restart();
            } else {
                show_page(MOTO_UI_PAGE_NAVIGATION, true);
            }
        }
    }
    if(ui.screen != nullptr) update_page_dots();
}

extern "C" const lv_image_dsc_t moto_citroen_logo;
extern "C" const lv_image_dsc_t moto_c5x_car_logo;
extern "C" const lv_image_dsc_t moto_car_outline_logo;

extern "C" void moto_nav_ui_set_boot_logo(int logo_style) {
    boot_logo_style = logo_style >= MOTO_BOOT_LOGO_BRAND &&
                              logo_style <= MOTO_BOOT_LOGO_CAR_OUTLINE
                          ? logo_style
                          : MOTO_BOOT_LOGO_BRAND;
}

extern "C" void moto_nav_ui_set_boot_image(const void *rgb565, int width, int height) {
    boot_image_descriptor_ready = false;
    if(rgb565 == nullptr || width <= 0 || height <= 0) return;
    boot_image_descriptor = {};
    boot_image_descriptor.header.magic = LV_IMAGE_HEADER_MAGIC;
    boot_image_descriptor.header.cf = LV_COLOR_FORMAT_RGB565;
    boot_image_descriptor.header.w = static_cast<std::uint32_t>(width);
    boot_image_descriptor.header.h = static_cast<std::uint32_t>(height);
    boot_image_descriptor.header.stride = static_cast<std::uint32_t>(width * 2);
    boot_image_descriptor.data_size =
        static_cast<std::uint32_t>(width * height * 2);
    boot_image_descriptor.data = static_cast<const uint8_t *>(rgb565);
    boot_image_descriptor_ready = true;
}

extern "C" void moto_nav_ui_show_boot_screen(void) {
    /* This entry point is also used while the full UI is live. Delete every
       timer that retains widget pointers before reset_ui_state() and
       lv_obj_clean() invalidate the tree. */
    if(ui.page_dots_timer != nullptr) {
        lv_timer_delete(ui.page_dots_timer);
        ui.page_dots_timer = nullptr;
    }
    if(ui.camera_timer != nullptr) {
        lv_timer_delete(ui.camera_timer);
        ui.camera_timer = nullptr;
    }
    if(ui.nav_route_motion_timer != nullptr) {
        lv_timer_delete(ui.nav_route_motion_timer);
        ui.nav_route_motion_timer = nullptr;
    }
    if(ui.nav_lifecycle_timer != nullptr) {
        lv_timer_delete(ui.nav_lifecycle_timer);
        ui.nav_lifecycle_timer = nullptr;
    }
    if(ui.nav_success_timer != nullptr) {
        lv_timer_delete(ui.nav_success_timer);
        ui.nav_success_timer = nullptr;
    }
    /* 换成静态开机图时把刷新节拍收回 25ms。 */
    restore_boot_tempo(nullptr);
    reset_ui_state();
    ui.screen = lv_screen_active();
    lv_obj_clean(ui.screen);
    lv_obj_remove_flag(ui.screen, LV_OBJ_FLAG_SCROLLABLE);
    const lv_color_t boot_black = LV_COLOR_MAKE(0x00, 0x00, 0x00);
    const lv_color_t boot_white = LV_COLOR_MAKE(0xFF, 0xFF, 0xFF);
    lv_obj_set_style_bg_color(ui.screen, boot_black, 0);
    lv_obj_set_style_bg_opa(ui.screen, LV_OPA_COVER, 0);

    // Keep the AMOLED background truly black and animate only the mark.
    // A single opacity animation with a delayed reverse is cheaper than
    // per-letter animation and fits inside the existing 1.25 s boot cadence.
    lv_obj_t *content = make_layer(ui.screen);
    lv_obj_set_style_opa(content, LV_OPA_TRANSP, 0);

    if(boot_logo_style == MOTO_BOOT_LOGO_CITROEN_TEXT) {
        /* Same 48 px wordmark size as the roundDisplay brand. */
        lv_obj_t *brand = make_label(content, &lv_font_montserrat_48,
                                     boot_white, "CITROEN");
        lv_obj_center(brand);
    } else if(boot_logo_style == MOTO_BOOT_LOGO_CITROEN_MARK) {
        lv_obj_t *mark = lv_image_create(content);
        lv_image_set_src(mark, &moto_citroen_logo);
        /* Shown at 60 % of the 220 px asset (scale 154/256). */
        lv_image_set_scale(mark, 154);
        lv_obj_center(mark);
    } else if(boot_logo_style == MOTO_BOOT_LOGO_C5X_CAR) {
        lv_obj_t *car = lv_image_create(content);
        lv_image_set_src(car, &moto_c5x_car_logo);
        lv_obj_center(car);
    } else if(boot_logo_style == MOTO_BOOT_LOGO_CUSTOM &&
              boot_image_descriptor_ready) {
        lv_obj_t *image = lv_image_create(content);
        lv_image_set_src(image, &boot_image_descriptor);
        lv_image_set_scale(image, 220);  /* 86 % so the mark never crops */
        lv_obj_center(image);
    } else if(boot_logo_style == MOTO_BOOT_LOGO_CAR_OUTLINE) {
        /* 镂空车模槽位显示用户提供的 C5X 车模线稿，
           随 content 层一起淡入淡出，就是新的开机动画。 */
        lv_obj_t *car = lv_image_create(content);
        lv_image_set_src(car, &moto_car_outline_logo);
        lv_obj_center(car);
    } else {
        lv_obj_t *brand = make_label(content, &lv_font_montserrat_48, boot_white, "roundDisplay");
        lv_obj_center(brand);
    }

    lv_anim_t fade;
    lv_anim_init(&fade);
    lv_anim_set_var(&fade, content);
    lv_anim_set_exec_cb(&fade, set_boot_content_opacity);
    lv_anim_set_values(&fade, LV_OPA_TRANSP, LV_OPA_COVER);
    lv_anim_set_delay(&fade, 30);
    lv_anim_set_duration(&fade, 230);
    // 开机画面共 5 s：淡入后一直亮着所选画面，仅在让位给主 UI 前淡出。
    lv_anim_set_reverse_delay(&fade, 4'500);
    lv_anim_set_reverse_duration(&fade, 300);
    lv_anim_set_path_cb(&fade, lv_anim_path_ease_in_out);
    lv_anim_start(&fade);
}

extern "C" void moto_nav_ui_show_power_off_screen(void) {
    if(ui.screen == nullptr) return;
    if(ui.page_dots_timer != nullptr) {
        lv_timer_delete(ui.page_dots_timer);
        ui.page_dots_timer = nullptr;
    }
    if(ui.nav_route_motion_timer != nullptr) {
        lv_timer_delete(ui.nav_route_motion_timer);
        ui.nav_route_motion_timer = nullptr;
    }
    if(ui.nav_lifecycle_timer != nullptr) {
        lv_timer_delete(ui.nav_lifecycle_timer);
        ui.nav_lifecycle_timer = nullptr;
    }
    if(ui.nav_success_timer != nullptr) {
        lv_timer_delete(ui.nav_success_timer);
        ui.nav_success_timer = nullptr;
    }

    // The renderer and BLE callbacks can still update their retained widgets
    // until the rails fall or the MCU restarts. Keep that tree alive.
    lv_obj_t *overlay = make_layer(ui.screen);
    lv_obj_set_style_bg_color(overlay, LV_COLOR_MAKE(0x00, 0x00, 0x00), 0);
    lv_obj_set_style_bg_opa(overlay, LV_OPA_COVER, 0);

    lv_obj_t *brand = make_label(overlay, &lv_font_montserrat_48,
                                 LV_COLOR_MAKE(0xFF, 0xFF, 0xFF), "roundDisplay");
    lv_obj_align(brand, LV_ALIGN_CENTER, 0, px(-18));

    lv_obj_t *status = make_label(overlay, &lv_font_montserrat_16,
                                  LV_COLOR_MAKE(0xFF, 0xFF, 0xFF),
                                  "POWER OFF");
    lv_obj_set_style_text_letter_space(status, px(4), 0);
    lv_obj_align(status, LV_ALIGN_CENTER, 0, px(35));
}

namespace {
const char *battery_symbol(int percent) {
    if(percent < 10) return LV_SYMBOL_BATTERY_EMPTY;
    if(percent < 35) return LV_SYMBOL_BATTERY_1;
    if(percent < 65) return LV_SYMBOL_BATTERY_2;
    if(percent < 90) return LV_SYMBOL_BATTERY_3;
    return LV_SYMBOL_BATTERY_FULL;
}
}

extern "C" void moto_nav_ui_set_battery(int percent, bool charging) {
    if(!ui.battery) return;
    char text[32];
    if(percent >= 0) std::snprintf(text, sizeof(text), "%s %d%%",
                                  charging ? LV_SYMBOL_CHARGE : battery_symbol(percent), percent);
    else std::snprintf(text, sizeof(text), "%s --", LV_SYMBOL_BATTERY_EMPTY);
    if(std::strcmp(lv_label_get_text(ui.battery), text))
        lv_label_set_text(ui.battery, text);
    lv_obj_set_style_text_color(ui.battery, charging ? kGreen :
                                percent >= 0 && percent <= 15 ? kAmber : kWhite, 0);
    // The product face has no bottom tab/battery pill. Keep the retained label
    // hidden; the charging screen draws its own battery readout.
    lv_obj_add_flag(ui.battery, LV_OBJ_FLAG_HIDDEN);
}

extern "C" void moto_nav_ui_show_charge_screen(void) {
    auto *screen = lv_screen_active();
    lv_obj_clean(screen);
    lv_obj_set_style_bg_color(screen, lv_color_black(), 0);
    lv_obj_set_style_bg_opa(screen, LV_OPA_COVER, 0);
    ui.charge_icon = make_label(screen, &lv_font_montserrat_48, kGreen,
                                LV_SYMBOL_BATTERY_EMPTY);
    lv_obj_align(ui.charge_icon, LV_ALIGN_CENTER, 0, px(-54));
    ui.charge_value = make_label(screen, &lv_font_montserrat_48, kWhite, "--");
    lv_obj_center(ui.charge_value);
    ui.charge_status = make_label(screen, &lv_font_montserrat_16, kSoft, "");
    lv_obj_align(ui.charge_status, LV_ALIGN_CENTER, 0, px(46));
}

extern "C" void moto_nav_ui_update_charge_screen(int percent, bool charging, bool usb_present) {
    if(!ui.charge_value) return;
    char value[12] = "--";
    if(percent >= 0) std::snprintf(value, sizeof(value), "%d%%", percent);
    const char *status = !usb_present ? "" : charging ? "CHARGING" :
                         percent == 100 ? "FULL" : "USB POWER";
    const char *icon = battery_symbol(percent);
    if(std::strcmp(value, lv_label_get_text(ui.charge_value))) lv_label_set_text(ui.charge_value, value);
    if(std::strcmp(status, lv_label_get_text(ui.charge_status))) lv_label_set_text(ui.charge_status, status);
    if(std::strcmp(icon, lv_label_get_text(ui.charge_icon))) lv_label_set_text(ui.charge_icon, icon);
}

// 表情页底色与线稿固定纯黑底 + 白线（浅色主题已整体删除）。
// 墨黑这里必须用真正的 #000000：全局 kBlack 是 0x050607，在 AMOLED 上会和
// 表情的纯黑设计底色对不上。必须留在匿名命名空间里：148 行的前向声明在
// `namespace {` 内，定义放到全局作用域会让两处调用变成重载二义性。
namespace {
void apply_face_theme() {
    lv_obj_t *const page = ui.pages[MOTO_UI_PAGE_FACE];
    if(page == nullptr) return;
    // 表情页不属于导航页：12-17 用户要求除导航页外一律纯黑底，描边取色也跟着
    // 固定在暗底那一档，否则浅主题下会把深色线条画在黑底上看不见。
    lv_obj_set_style_bg_color(page, lv_color_hex(0x000000), 0);
    lv_obj_set_style_bg_opa(page, LV_OPA_COVER, 0);
    nova_face_set_theme(false);
}
}  // namespace

// 表情页：NOMI 风格 9 种表情轮播（nova_face 自绘，无贴图）。
void create_face_page() {
    lv_obj_t *const page = ui.pages[MOTO_UI_PAGE_FACE];
    nova_face_create(page);
    nova_face_set_enabled_mask(ui.face_mask);
    apply_face_theme();
}

extern "C" void moto_nav_ui_create(void) {
    ui_created_us = esp_timer_get_time();
    /* 开机动画的快节拍到此为止：主 UI 的动画节拍按 LV_DEF_REFR_PERIOD 设计。 */
    restore_boot_tempo(nullptr);
    // 在创建任何页面对象之前先初始化合成器：BLE 控制器吃掉 ~34KB 内部 RAM
    // 后，堆会随着 UI 对象创建越来越碎，行带（需要连续块）必须趁堆还干净
    // 时分配。失败时 create_navigation_page 里还会重试，PSRAM 保底兜住。
    compositor_init();
    if(ui.camera_timer != nullptr) lv_timer_delete(ui.camera_timer);
    reset_ui_state();
    // 旧屏上的表情层必须先销毁，否则 lv_obj_clean 删掉对象后它的定时器
    // 仍持有悬空指针。
    nova_face_destroy();
    ensure_nav_time_font();
    ui.screen = lv_screen_active();
    lv_obj_clean(ui.screen);
    lv_obj_remove_flag(ui.screen, LV_OBJ_FLAG_SCROLLABLE);
    lv_obj_set_style_bg_color(ui.screen, kBlack, 0);
    lv_obj_set_style_bg_opa(ui.screen, LV_OPA_COVER, 0);
    // 除导航页外所有页面一律纯黑底（12-17 用户要求）：这层不透明黑垫在 ui.screen 的
    // 主题底色之上、所有页面层之下，show_page() 只在导航页把它藏起来。必须建在页面层
    // 之前，LVGL 的兄弟顺序才保证它永远压在下面。
    ui.page_veil = make_layer(ui.screen);
    lv_obj_set_style_bg_color(ui.page_veil, lv_color_black(), 0);
    lv_obj_set_style_bg_opa(ui.page_veil, LV_OPA_COVER, 0);
    lv_obj_add_flag(ui.page_veil, LV_OBJ_FLAG_GESTURE_BUBBLE);
    lv_obj_add_flag(ui.page_veil, LV_OBJ_FLAG_HIDDEN);
    for(int i = 0; i < MOTO_UI_PAGE_COUNT; ++i) {
        ui.pages[i] = make_layer(ui.screen);
        lv_obj_add_flag(ui.pages[i], LV_OBJ_FLAG_GESTURE_BUBBLE);
    }
    create_navigation_page();
    create_speed_page();
    create_music_page();
    create_camera_page();
    // 通知页已下线：保留通知横幅，不再创建消息列表页面。
    create_carousel_page();
    create_face_page();
    create_settings_page();
    // A child of navigation, above its lifecycle overlay, so REC survives
    // waiting, planning and guidance without appearing on unrelated pages.
    ui.recording_dot = lv_obj_create(ui.pages[MOTO_UI_PAGE_NAVIGATION]);
    lv_obj_remove_style_all(ui.recording_dot);
    lv_obj_set_size(ui.recording_dot, px(10), px(10));
    lv_obj_set_pos(ui.recording_dot, px(115), px(41));
    lv_obj_set_style_radius(ui.recording_dot, LV_RADIUS_CIRCLE, 0);
    lv_obj_set_style_bg_color(ui.recording_dot, kRed, 0);
    lv_obj_set_style_bg_opa(ui.recording_dot, LV_OPA_COVER, 0);
    lv_obj_remove_flag(ui.recording_dot, LV_OBJ_FLAG_CLICKABLE);
    lv_obj_remove_flag(ui.recording_dot, LV_OBJ_FLAG_SCROLLABLE);
    lv_obj_add_flag(ui.recording_dot, LV_OBJ_FLAG_HIDDEN);
    create_page_dots();
    ui.battery = make_label(ui.screen, &lv_font_montserrat_16, kWhite, "");
    // The product has no battery gauge on the home face; keep the object for
    // state compatibility but never show it.
    lv_obj_add_flag(ui.battery, LV_OBJ_FLAG_HIDDEN);
    lv_obj_set_style_bg_color(ui.battery, kBlack, 0);
    lv_obj_set_style_bg_opa(ui.battery, LV_OPA_90, 0);
    lv_obj_set_style_radius(ui.battery, px(8), 0);
    lv_obj_set_style_pad_hor(ui.battery, px(4), 0);
    lv_obj_align(ui.battery, LV_ALIGN_BOTTOM_MID, 0, px(-28));
    lv_obj_add_flag(ui.battery, LV_OBJ_FLAG_HIDDEN);
    // Press events are delivered to the topmost object under the finger, not
    // necessarily to its page. Register once across the finished tree so any
    // touch reliably wakes the dots, including the map and music controls.
    install_page_touch(ui.screen);

    moto_music_state_t initial_music{};
    moto_nav_ui_set_music_state(&initial_music);

    moto_ui_state_t initial{};
    initial.mode = MOTO_UI_ACQUIRING_FIX;
    initial.page = MOTO_UI_PAGE_NAVIGATION;
    initial.maneuver = MOTO_MANEUVER_STRAIGHT;
    initial.traffic = MOTO_TRAFFIC_UNKNOWN;
    moto_nav_ui_set_state(&initial);
    show_page(MOTO_UI_PAGE_NAVIGATION, true);
}

extern "C" void moto_nav_ui_set_state(const moto_ui_state_t *state) {
    if(state == nullptr || ui.screen == nullptr) return;
#if defined(ESP_PLATFORM) && defined(MOTO_UI_PROFILE)
    PROF_T0();
#endif
    show_page(state->page);
    // Hidden pages do not need to be invalidated. Page changes immediately
    // apply a fresh snapshot through PhoneNavBridge, so this keeps every page
    // correct while avoiding three full page redraws per navigation update.
    switch(ui.page) {
        case MOTO_UI_PAGE_NAVIGATION:
            update_navigation(state);
            // Legacy HUD widgets get un-hidden inside update_navigation; the
            // 经典 overlay replaces them, so re-hide after every refresh.
            if(classic_root) hide_legacy_hud();
            break;
        case MOTO_UI_PAGE_SPEED: update_speedometer(state); break;
        case MOTO_UI_PAGE_COMPASS:
        case MOTO_UI_PAGE_MUSIC:
        case MOTO_UI_PAGE_CAMERA:
        case MOTO_UI_PAGE_NOTIFICATION:
        case MOTO_UI_PAGE_CAROUSEL:
        case MOTO_UI_PAGE_FACE:
        case MOTO_UI_PAGE_SETTINGS:
        case MOTO_UI_PAGE_COUNT: break;
    }
#if defined(ESP_PLATFORM) && defined(MOTO_UI_PROFILE)
    PROF_ADD(6);
#endif
}

extern "C" void moto_nav_ui_set_motion_state(const moto_ui_state_t *state) {
    if(state == nullptr || ui.screen == nullptr) return;
    moto_ui_page_t page = state->page;
    if(!page_visible(page)) {
        moto_ui_page_t visible[MOTO_UI_PAGE_COUNT];
        const int visible_count = visible_pages(visible);
        page = visible_count > 0 ? visible[0] : MOTO_UI_PAGE_NAVIGATION;
    }
    if(page != ui.page) return;
    // QMI8658 samples arrive at high frequency. Only the route polyline or
    // compass rose actually changes with yaw; labels, arcs and hidden pages
    // remain untouched so LVGL submits a small, bounded dirty region.
    if(ui.page == MOTO_UI_PAGE_NAVIGATION) {
        update_building_geometry(state);
        update_road_geometry(state);
        update_route_geometry(state);
        update_nav_compass(state->heading_deg);
    } else if(ui.page == MOTO_UI_PAGE_SPEED) {
        // IMU 速度与晃动/驶停切换都通过这里到达车速页。
        update_speedometer(state);
    }
}

extern "C" void moto_nav_ui_set_speed_style(std::uint8_t show_kph,
                                           std::uint8_t color_kph,
                                           std::uint16_t color_rgb565) {
    speed_show_kph =
        static_cast<std::uint8_t>(std::clamp<int>(show_kph, 1, 199));
    speed_color_kph =
        static_cast<std::uint8_t>(std::clamp<int>(color_kph, 1, 199));
    speed_color_rgb565 = color_rgb565;
    speed_value_color_valid = false;  // 下一帧按新配置重涂
}

extern "C" void moto_nav_ui_set_phone_connection(
    moto_ui_phone_connection_t connection) {
    if(ui.screen == nullptr || connection < MOTO_UI_PHONE_OFFLINE ||
       connection > MOTO_UI_PHONE_ONLINE) {
        return;
    }
    if(ui.phone_connection == connection) return;
    const bool became_online =
        connection == MOTO_UI_PHONE_ONLINE &&
        ui.phone_connection != MOTO_UI_PHONE_ONLINE;
    ui.phone_connection = connection;
    if(connection == MOTO_UI_PHONE_OFFLINE) {
        ui.phone_browsing = false;
        // 手机断线：清掉经典 HUD 与地图历史，等待页不能透出上一次导航画面。
        ui.navigation_has_guidance = false;
        clear_navigation_overlay();
    }
    if(became_online) {
        const bool right_after_boot =
            ui_created_us >= 0 &&
            esp_timer_get_time() - ui_created_us < kBootSuccessSuppressUs;
        ui.lifecycle_success_active = !right_after_boot;
        if(!right_after_boot && ui.nav_success_timer != nullptr) {
            lv_timer_set_period(ui.nav_success_timer,
                                kConnectionSuccessHoldMs);
            lv_timer_reset(ui.nav_success_timer);
            lv_timer_resume(ui.nav_success_timer);
        }
    } else if(connection != MOTO_UI_PHONE_ONLINE) {
        ui.lifecycle_success_active = false;
        if(ui.nav_success_timer != nullptr) {
            lv_timer_pause(ui.nav_success_timer);
        }
    }
    refresh_lifecycle();
}

extern "C" void moto_nav_ui_set_reduce_motion(uint8_t reduce_motion) {
    ui.reduce_motion = reduce_motion != 0;
    if(ui.nav_lifecycle_timer != nullptr) {
        if(ui.reduce_motion) {
            lv_timer_pause(ui.nav_lifecycle_timer);
        } else {
            lv_timer_resume(ui.nav_lifecycle_timer);
        }
    }
    refresh_lifecycle();
}

extern "C" void moto_nav_ui_set_page(moto_ui_page_t page) {
    if(ui.screen != nullptr) show_page(page, true);
}

extern "C" moto_ui_page_t moto_nav_ui_get_page(void) {
    return ui.page;
}

extern "C" void moto_nav_ui_set_page_change_callback(
    moto_page_change_callback_t callback, void *context) {
    ui.page_callback = callback;
    ui.page_callback_context = context;
}

extern "C" void moto_nav_ui_set_device_settings(uint8_t amap_mirror_enabled,
                                                uint8_t theme,
                                                uint8_t page_swipe_mode) {
    moto_nav_ui_set_device_settings_ex(amap_mirror_enabled, theme, page_swipe_mode,
                                       ui.settings_brightness,
                                       ui.settings_notice_ms,
                                       ui.settings_travel_mode,
                                       ui.settings_page_enabled ? 1U : 0U);
}

extern "C" void moto_nav_ui_set_device_settings_ex(
    uint8_t amap_mirror_enabled, uint8_t theme, uint8_t page_swipe_mode,
    uint8_t brightness_percent, uint16_t notice_hold_ms, uint8_t travel_mode,
    uint8_t settings_page_enabled) {
    ui.amap_mirror_enabled = amap_mirror_enabled != 0;
    ui.settings_theme = theme == MOTO_NAV_STYLE_TILE_3D
                            ? theme
                            : MOTO_NAV_STYLE_NIGHT_MINIMAL;
    ui.page_swipe_mode = page_swipe_mode <= 1 ? page_swipe_mode : 0;
    ui.settings_brightness = brightness_percent < 5 ? 5
        : (brightness_percent > 100 ? 100 : brightness_percent);
    ui.settings_notice_ms = notice_hold_ms < 1000U ? 1000U
        : (notice_hold_ms > 30000U ? 30000U : notice_hold_ms);
    ui.settings_travel_mode = travel_mode <= 2 ? travel_mode : 0;
    const bool page_enabled = settings_page_enabled != 0;
    const bool page_changed = ui.settings_page_enabled != page_enabled;
    ui.settings_page_enabled = page_enabled;
    if(ui.screen != nullptr) {
        apply_navigation_theme(static_cast<moto_nav_style_t>(ui.settings_theme), false);
        if(page_changed) settings_page_apply_visibility();
        // 设置页隐藏时也要刷新文案，避免下次打开显示旧值。
        settings_page_refresh();
    }
}

extern "C" void moto_nav_ui_set_settings_page_enabled(uint8_t enabled) {
    const bool page_enabled = enabled != 0;
    if(ui.settings_page_enabled == page_enabled) return;
    ui.settings_page_enabled = page_enabled;
    if(ui.screen != nullptr) settings_page_apply_visibility();
}

extern "C" void moto_nav_ui_set_setting_change_callback(
    moto_setting_change_callback_t callback, void *context) {
    ui.setting_callback = callback;
    ui.setting_callback_context = context;
}

extern "C" void moto_nav_ui_set_music_state(const moto_music_state_t *state) {
    if(state == nullptr || ui.screen == nullptr) return;
    ui.music = *state;
    copy_text(ui.music_source_text, sizeof(ui.music_source_text),
              state->source_name, "MUSIC");
    copy_text(ui.music_title_text, sizeof(ui.music_title_text),
              state->track_title, "");
    copy_text(ui.music_artist_text, sizeof(ui.music_artist_text),
              state->artist_name, "");
    copy_text(ui.music_previous_lyric_text, sizeof(ui.music_previous_lyric_text),
              state->previous_lyric, "");
    copy_text(ui.music_current_lyric_text, sizeof(ui.music_current_lyric_text),
              state->current_lyric, "");
    copy_text(ui.music_next_lyric_text, sizeof(ui.music_next_lyric_text),
              state->next_lyric, "");
    ui.music.source_name = ui.music_source_text;
    ui.music.track_title = ui.music_title_text;
    ui.music.artist_name = ui.music_artist_text;
    ui.music.previous_lyric = ui.music_previous_lyric_text;
    ui.music.current_lyric = ui.music_current_lyric_text;
    ui.music.next_lyric = ui.music_next_lyric_text;
    update_music_view();
}

extern "C" void moto_nav_ui_set_camera_state(const moto_camera_state_t *state) {
    if(!ui.camera_name) return;
    if(!state) {
        if(!ui.camera_page_enabled) return;
        ui.camera_page_enabled = false;
        ui.camera = {};
        lv_timer_pause(ui.camera_timer);
        ui.camera_name_text[0] = 0;
        ui.camera.battery_percent = -1;
        ui.camera.elapsed_seconds = UINT32_MAX;
        update_camera_view(true);
        if(!ui.explicit_page_order && ui.page == MOTO_UI_PAGE_CAMERA) {
            show_page(MOTO_UI_PAGE_NAVIGATION, true);
            if(ui.page_callback) ui.page_callback(MOTO_UI_PAGE_NAVIGATION, ui.page_callback_context);
        }
        update_page_dots();
        return;
    }
    const bool was_enabled = ui.camera_page_enabled;
    ui.camera_page_enabled = true;
    if(state->token != ui.camera.token || lv_tick_elaps(ui.camera_received_ms) >= kCameraStatusLifetimeMs) {
        lv_obj_add_flag(ui.recording_dot, LV_OBJ_FLAG_HIDDEN);
    }
    ui.camera = *state;
    copy_text(ui.camera_name_text, sizeof(ui.camera_name_text), state->name, "CAMERA");
    ui.camera.name = ui.camera_name_text;
    ui.camera_received_ms = lv_tick_get();
    lv_timer_reset(ui.camera_timer);
    lv_timer_resume(ui.camera_timer);
    update_camera_view();
    if(!was_enabled) reveal_page_dots();
}

extern "C" void moto_nav_ui_set_camera_command_callback(moto_camera_command_callback_t callback,
                                                          void *context) {
    ui.camera_callback = callback;
    ui.camera_callback_context = context;
}

extern "C" void moto_nav_ui_set_display_order(uint16_t order) {
    if(!ui.screen || (ui.explicit_page_order && ui.page_order == order)) return;
    ui.explicit_page_order = true;
    ui.page_order = order;
    if(!page_visible(ui.page)) show_page(MOTO_UI_PAGE_NAVIGATION, true);
    reveal_page_dots();
}

// 设计稿播放器页没有封面层（ui设计/播放器-墨黑 §3：屏幕只有边缘弧与三行
// 歌词），所以封面帧直接丢弃。导出保留：phone_nav_bridge 每帧渲染都会调它。
extern "C" void moto_nav_ui_set_artwork(const uint8_t *rgb565_le) {
    (void)rgb565_le;
}

extern "C" void moto_nav_ui_set_page_order(uint8_t packed_order) {
    if(ui.screen == nullptr) return;
    // 旧协议 2 位一格转换为统一 3 位打包。
    std::uint16_t order = 0;
    for(unsigned i = 0; i < 3U; ++i) {
        const unsigned page = (packed_order >> (2U * i)) & 3U;
        if(page == 0U) break;
        order |= page << (kPageOrderBits * i);
    }
    if(!ui.explicit_page_order && ui.page_order == order) return;
    ui.explicit_page_order = false;
    ui.page_order = order;
    if(!page_visible(ui.page)) show_page(MOTO_UI_PAGE_NAVIGATION, true);
    reveal_page_dots();
}

extern "C" void moto_nav_ui_set_music_page_enabled(uint8_t enabled) {
    if(ui.screen == nullptr) return;
    ui.music_page_enabled = enabled != 0;
    if(!ui.explicit_page_order && !ui.music_page_enabled && ui.page == MOTO_UI_PAGE_MUSIC) {
        show_page(MOTO_UI_PAGE_NAVIGATION, true);
    }
    update_page_dots();
}

extern "C" void moto_nav_ui_set_face_mask(uint16_t mask) {
    const uint16_t normalized = (mask & 0x1FFU) != 0U ? mask & 0x1FFU : 0x1FFU;
    ui.face_mask = normalized;
    if(ui.screen == nullptr) return;
    // 勾选变化只影响轮播列表，不改变当前所在页面。
    nova_face_set_enabled_mask(normalized);
}

extern "C" void moto_nav_ui_set_music_command_callback(
    moto_music_command_callback_t callback, void *context) {
    ui.music_callback = callback;
    ui.music_callback_context = context;
}

extern "C" void moto_nav_ui_set_demo_active(uint8_t enabled) {
    ui.demo_active = enabled != 0;
    refresh_lifecycle();
}

extern "C" void moto_nav_ui_set_zone_state(const moto_ui_zone_state_t *state) {
    if(state == nullptr) {
        classic_zone = {};
    } else {
        classic_zone = *state;
    }
}

extern "C" void moto_nav_ui_set_map_focus_callback(moto_map_focus_callback_t callback, void *context) {
    ui.focus_callback = callback;
    ui.focus_context = context;
}

extern "C" void moto_nav_ui_set_demo_change_callback(
    moto_demo_change_callback_t callback, void *context) {
    ui.demo_callback = callback;
    ui.demo_callback_context = context;
}
