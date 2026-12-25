#include "moto/ble_protocol/ble_protocol.hpp"

#include <cstdint>
#include <iostream>
#include <utility>
#include <vector>

namespace {

using moto::ble::ByteView;
using moto::ble::Bytes;
using moto::ble::DeviceCommand;
using moto::ble::DeviceCommandKind;
using moto::ble::DisplayPage;
using moto::ble::DisplaySettings;
using moto::ble::Error;
using moto::ble::Message;
using moto::ble::MessageType;

int failures = 0;

void expect(bool condition, const char* message) {
  if (!condition) {
    std::cerr << "FAIL: " << message << '\n';
    ++failures;
  }
}

DeviceCommand setting_command(std::uint8_t setting_id, std::int32_t value) {
  DeviceCommand command;
  command.kind = DeviceCommandKind::SettingChanged;
  command.command_id = 42;
  command.page = DisplayPage::Settings;
  command.event_time_ms = 123456;
  command.setting_id = setting_id;
  command.value = value;
  return command;
}

DisplaySettings full_settings() {
  DisplaySettings settings;
  settings.brightness_percent = 75;
  // 设置页固定追加在已有导航、音乐页之后。
  settings.page_order = 1U | (3U << 3U) | (7U << 6U);
  settings.nav_style = 17;
  settings.has_nav_style = true;
  settings.boot_logo = 1;
  settings.has_boot_logo = true;
  settings.rotation_tenths_deg = -10;
  settings.offset_x = 2;
  settings.offset_y = -3;
  settings.has_calibration = true;
  settings.has_reboot = true;
  settings.clock_unix = 1'700'000'000;
  settings.has_clock = true;
  settings.speed_show_kph = 15;
  settings.speed_color_kph = 60;
  settings.speed_color_rgb565 = 0xFFE0;
  settings.has_speed_style = true;
  settings.notice_hold_ms = 2500;
  settings.has_notice_hold = true;
  settings.amap_mirror_enabled = false;
  settings.page_swipe_mode = 1;
  settings.has_device_settings = true;
  settings.settings_page_enabled = false;
  settings.travel_mode = 2;
  settings.has_settings_page = true;
  return settings;
}

void test_setting_changed_round_trip() {
  const std::pair<std::uint8_t, std::int32_t> cases[] = {
      {0, 0}, {0, 1}, {1, 0}, {1, 16}, {2, 0}, {2, 1},
  };
  for (const auto& test : cases) {
    const auto command = setting_command(test.first, test.second);
    const auto encoded = moto::ble::encode_message(Message{command});
    expect(encoded.ok(), "合法 SettingChanged 应编码成功");
    if (!encoded.ok()) continue;
    expect(encoded.value.size() == 18, "SettingChanged 仅追加 setting_id u8 和 value s32");
    expect(encoded.value[13] == test.first, "SettingChanged setting_id 线序");
    expect(encoded.value[14] == static_cast<std::uint8_t>(test.second) &&
               encoded.value[15] == 0 && encoded.value[16] == 0 &&
               encoded.value[17] == 0,
           "SettingChanged value 使用小端 s32");

    const auto decoded = moto::ble::decode_message(
        MessageType::DeviceCommand, ByteView(encoded.value));
    expect(decoded.ok(), "SettingChanged 应解码成功");
    if (!decoded.ok()) continue;
    const auto* actual = std::get_if<DeviceCommand>(&decoded.value);
    expect(actual != nullptr, "解码结果应为 DeviceCommand");
    if (actual != nullptr) {
      expect(*actual == command, "SettingChanged 往返必须保留所有字段");
      expect(actual->setting_id == test.first && actual->value == test.second,
             "SettingChanged 设置字段往返");
    }
  }
}

void test_command_validation_and_legacy_payload() {
  const std::pair<std::uint8_t, std::int32_t> invalid_cases[] = {
      {0, -1}, {0, 2}, {1, -1}, {1, 1}, {1, 15}, {1, 19},
      {2, -1}, {2, 2}, {3, 0}, {255, 1},
  };
  for (const auto& test : invalid_cases) {
    const auto encoded = moto::ble::encode_message(
        Message{setting_command(test.first, test.second)});
    expect(!encoded.ok() && encoded.error == Error::OutOfRange,
           "非法 setting_id/value 必须拒绝");
  }

  auto invalid_wire = moto::ble::encode_message(Message{setting_command(0, 0)});
  expect(invalid_wire.ok(), "构造非法线序测试用例");
  if (invalid_wire.ok()) {
    invalid_wire.value[14] = 2;
    const auto decoded = moto::ble::decode_message(
        MessageType::DeviceCommand, ByteView(invalid_wire.value));
    expect(!decoded.ok() && decoded.error == Error::OutOfRange,
           "解码也必须拒绝非法设置值");
    invalid_wire.value[13] = 3;
    invalid_wire.value[14] = 0;
    const auto unknown_id = moto::ble::decode_message(
        MessageType::DeviceCommand, ByteView(invalid_wire.value));
    expect(!unknown_id.ok() && unknown_id.error == Error::OutOfRange,
           "解码必须拒绝未知设置 ID");

    auto truncated = invalid_wire.value;
    truncated[13] = 0;
    truncated.pop_back();
    const auto short_result = moto::ble::decode_message(
        MessageType::DeviceCommand, ByteView(truncated));
    expect(!short_result.ok() && short_result.error == Error::TruncatedPayload,
           "SettingChanged 缺少 value 字节时必须失败");
  }

  DeviceCommand legacy;
  legacy.kind = DeviceCommandKind::PageSelected;
  legacy.command_id = 7;
  legacy.page = DisplayPage::Settings;
  const auto legacy_encoded = moto::ble::encode_message(Message{legacy});
  expect(legacy_encoded.ok(), "PageSelected Settings 应通过校验");
  if (legacy_encoded.ok()) {
    expect(legacy_encoded.value.size() == 13,
           "非 SettingChanged 命令保持旧 payload 长度");
    const auto decoded = moto::ble::decode_message(
        MessageType::DeviceCommand, ByteView(legacy_encoded.value));
    expect(decoded.ok(), "旧 PageSelected 短包仍可解码");
    if (decoded.ok()) {
      const auto* actual = std::get_if<DeviceCommand>(&decoded.value);
      expect(actual != nullptr && *actual == legacy,
             "Settings 页选择命令往返");
      expect(actual != nullptr && actual->setting_id == 0 && actual->value == 0,
             "旧命令新字段保持默认值");
    }
  }

  legacy.setting_id = 1;
  const auto invalid_legacy = moto::ble::encode_message(Message{legacy});
  expect(!invalid_legacy.ok() && invalid_legacy.error == Error::OutOfRange,
         "非 SettingChanged 不得携带设置字段");
  legacy.setting_id = 0;
  legacy.page = static_cast<DisplayPage>(5);
  const auto undefined_page = moto::ble::encode_message(Message{legacy});
  expect(!undefined_page.ok() && undefined_page.error == Error::InvalidEnum,
         "Settings=7 不得放开未定义页号");
}

void test_display_settings_round_trip_and_equality() {
  const auto settings = full_settings();
  const auto encoded = moto::ble::encode_message(Message{settings});
  expect(encoded.ok(), "完整 DisplaySettings 应编码成功");
  if (!encoded.ok()) return;
  expect(encoded.value.size() == 25,
         "设备设置块（2 字节）与设置页同步块（2 字节）依次追加");
  expect(encoded.value[encoded.value.size() - 4] == 0 &&
             encoded.value[encoded.value.size() - 3] == 1,
         "设备设置块线序为 enabled u8 + page_swipe_mode u8");
  expect(encoded.value[encoded.value.size() - 2] == 0 &&
             encoded.value.back() == 2,
         "设置页同步块线序为 settings_page_enabled u8 + travel_mode u8");

  const auto decoded = moto::ble::decode_message(
      MessageType::DisplaySettings, ByteView(encoded.value));
  expect(decoded.ok(), "完整 DisplaySettings 应解码成功");
  if (decoded.ok()) {
    const auto* actual = std::get_if<DisplaySettings>(&decoded.value);
    expect(actual != nullptr && *actual == settings,
           "DisplaySettings 新字段必须完整往返");
    expect(actual != nullptr && actual->has_device_settings &&
               !actual->amap_mirror_enabled && actual->page_swipe_mode == 1,
           "DisplaySettings 设备设置字段解码");
  }

  auto changed = settings;
  changed.amap_mirror_enabled = true;
  expect(!(changed == settings), "operator== 必须比较 amap_mirror_enabled");
  changed = settings;
  changed.page_swipe_mode = 0;
  expect(!(changed == settings), "operator== 必须比较 page_swipe_mode");
  changed = settings;
  changed.has_device_settings = false;
  expect(!(changed == settings), "operator== 必须比较 has_device_settings");
}

void test_display_settings_legacy_and_validation() {
  DisplaySettings minimal;
  const auto minimal_encoded = moto::ble::encode_message(Message{minimal});
  expect(minimal_encoded.ok() && minimal_encoded.value.size() == 4,
         "旧版最小 DisplaySettings payload 保持不变");
  if (minimal_encoded.ok()) {
    const auto decoded = moto::ble::decode_message(
        MessageType::DisplaySettings, ByteView(minimal_encoded.value));
    expect(decoded.ok(), "旧版最小 DisplaySettings 仍可解码");
    if (decoded.ok()) {
      const auto* actual = std::get_if<DisplaySettings>(&decoded.value);
      expect(actual != nullptr && *actual == minimal,
             "旧短包解码后使用新字段默认值");
      expect(actual != nullptr && actual->amap_mirror_enabled &&
                 actual->page_swipe_mode == 0 && !actual->has_device_settings,
             "旧短包不得误判为包含设备设置");
    }
  }

  auto legacy_notice_hold = full_settings();
  legacy_notice_hold.amap_mirror_enabled = true;
  legacy_notice_hold.page_swipe_mode = 0;
  legacy_notice_hold.has_device_settings = false;
  legacy_notice_hold.has_settings_page = false;
  // 旧短包未携带设置页块，解码端会保留这两个字段的默认构造值。
  legacy_notice_hold.settings_page_enabled = true;
  legacy_notice_hold.travel_mode = 0;
  const auto old_encoded = moto::ble::encode_message(Message{legacy_notice_hold});
  expect(old_encoded.ok() && old_encoded.value.size() == 21,
         "includeDeviceSettings=false 时不追加设置块");
  if (old_encoded.ok()) {
    const auto decoded = moto::ble::decode_message(
        MessageType::DisplaySettings, ByteView(old_encoded.value));
    expect(decoded.ok(), "notice_hold 结尾的旧短包仍可解码");
    if (decoded.ok()) {
      const auto* actual = std::get_if<DisplaySettings>(&decoded.value);
      expect(actual != nullptr && *actual == legacy_notice_hold &&
                 !actual->has_device_settings,
             "旧 notice_hold 短包保持兼容");
    }
  }

  auto invalid = full_settings();
  invalid.page_swipe_mode = 2;
  const auto invalid_encoded = moto::ble::encode_message(Message{invalid});
  expect(!invalid_encoded.ok() && invalid_encoded.error == Error::OutOfRange,
         "page_swipe_mode 必须限制为 0/1");

  auto invalid_wire = moto::ble::encode_message(Message{full_settings()});
  if (invalid_wire.ok()) {
    // page_swipe_mode 位于包尾第 3 字节（末尾两字节属于设置页同步块）。
    invalid_wire.value[invalid_wire.value.size() - 3] = 2;
    const auto decoded = moto::ble::decode_message(
        MessageType::DisplaySettings, ByteView(invalid_wire.value));
    expect(!decoded.ok() && decoded.error == Error::OutOfRange,
           "解码必须拒绝非法 page_swipe_mode");
  } else {
    expect(false, "构造非法 DisplaySettings 线序测试用例");
  }

  invalid = full_settings();
  invalid.has_notice_hold = false;
  const auto missing_notice = moto::ble::encode_message(Message{invalid});
  expect(!missing_notice.ok() && missing_notice.error == Error::InvalidArgument,
         "设备设置块不能脱离前置 notice_hold 块");
}

// 设置页同步块：追加 settings_page_enabled + travel_mode 两字节。
void test_settings_page_block() {
  const auto encoded = moto::ble::encode_message(Message{full_settings()});
  expect(encoded.ok(), "带设置页同步块的 DisplaySettings 应编码成功");
  if (!encoded.ok()) return;
  expect(encoded.value.size() >= 2 && encoded.value.back() == 2,
         "travel_mode 位于包尾");

  const auto decoded = moto::ble::decode_message(
      MessageType::DisplaySettings, ByteView(encoded.value));
  expect(decoded.ok(), "带设置页同步块应解码成功");
  if (decoded.ok()) {
    const auto* actual = std::get_if<DisplaySettings>(&decoded.value);
    expect(actual != nullptr, "解码结果应为 DisplaySettings");
    if (actual != nullptr) {
      expect(*actual == full_settings(), "设置页同步块往返必须保留所有字段");
      expect(actual->has_settings_page && !actual->settings_page_enabled &&
                 actual->travel_mode == 2,
             "设置页开关与导航方式往返");
    }
  }

  // 只带设备设置块、不带新块的旧包必须保持兼容。
  auto legacy = full_settings();
  legacy.has_settings_page = false;
  const auto legacy_encoded = moto::ble::encode_message(Message{legacy});
  expect(legacy_encoded.ok(), "旧设备设置块仍应编码成功");
  if (legacy_encoded.ok()) {
    const auto legacy_decoded = moto::ble::decode_message(
        MessageType::DisplaySettings, ByteView(legacy_encoded.value));
    expect(legacy_decoded.ok(), "旧设备设置块应解码成功");
    if (legacy_decoded.ok()) {
      const auto* actual = std::get_if<DisplaySettings>(&legacy_decoded.value);
      expect(actual != nullptr && actual->has_device_settings &&
                 !actual->has_settings_page,
             "旧包不应误判出设置页同步块");
    }
  }

  auto invalid = full_settings();
  invalid.travel_mode = 3;
  const auto invalid_encoded = moto::ble::encode_message(Message{invalid});
  expect(!invalid_encoded.ok() && invalid_encoded.error == Error::InvalidEnum,
         "travel_mode 必须限制为 0..2");

  auto orphan = full_settings();
  orphan.has_device_settings = false;
  const auto orphan_encoded = moto::ble::encode_message(Message{orphan});
  expect(!orphan_encoded.ok() && orphan_encoded.error == Error::InvalidArgument,
         "设置页同步块不能脱离设备设置块");
}

}  // namespace

int main() {
  static_assert(moto::ble::CapabilityDeviceSettings == (1U << 30U),
                "CapabilityDeviceSettings 位值错误");
  static_assert(moto::ble::CapabilitySettingsPage == (1U << 31U),
                "CapabilitySettingsPage 位值错误");
  static_assert(static_cast<std::uint8_t>(DeviceCommandKind::SettingChanged) == 24,
                "SettingChanged 命令号错误");
  static_assert(static_cast<std::uint8_t>(DisplayPage::Settings) == 7,
                "Settings 页号错误");

  test_setting_changed_round_trip();
  test_command_validation_and_legacy_payload();
  test_display_settings_round_trip_and_equality();
  test_display_settings_legacy_and_validation();
  test_settings_page_block();

  if (failures != 0) {
    std::cerr << failures << " 项设置同步协议测试失败\n";
    return 1;
  }
  std::cout << "BLE 设置同步协议测试全部通过\n";
  return 0;
}
