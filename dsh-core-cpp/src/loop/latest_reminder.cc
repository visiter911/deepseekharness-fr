// SPDX-License-Identifier: Apache-2.0
// src/loop/latest_reminder.cc —— 「最新提醒」行的渲染与消息构造。
//
// 逐字对照原版 rc2 packages/context/latest-reminder/src/reminder.ts:1-68 与
// packages/context/latest-reminder/src/index.ts:55-62。
#include "dsh/loop/latest_reminder.h"

#include <cctype>
#include <cstdint>
#include <ctime>
#include <string>
#include <vector>

#include "dsh/core/json.h"

namespace dsh {
namespace {

// -------- 词表（原版 reminder.ts:25-37 的 VOCABULARY，逐条照抄） --------
// 星期按 weekday 索引取值：0=Sunday … 6=Saturday（与 tm_wday / std::tm 一致）。
struct Weekdays {
  const char* days[7];  // 0=Sunday
};

struct LanguageEntry {
  const char* code;
  const char* name;
  Weekdays weekdays;
};

constexpr LanguageEntry kLanguages[] = {
    {"zh", "中文", {{"星期日", "星期一", "星期二", "星期三", "星期四", "星期五", "星期六"}}},
    {"en", "English", {{"Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"}}},
    {"ja", "日本語", {{"日曜日", "月曜日", "火曜日", "水曜日", "木曜日", "金曜日", "土曜日"}}},
    {"es", "español", {{"Domingo", "Lunes", "Martes", "Miércoles", "Jueves", "Viernes", "Sábado"}}},
    {"fr", "français", {{"Dimanche", "Lundi", "Mardi", "Mercredi", "Jeudi", "Vendredi", "Samedi"}}},
    {"de", "Deutsch", {{"Sonntag", "Montag", "Dienstag", "Mittwoch", "Donnerstag", "Freitag", "Samstag"}}},
    {"ru", "русский", {{"Воскресенье", "Понедельник", "Вторник", "Среда", "Четверг", "Пятница", "Суббота"}}},
    {"pt",
     "português",
     {{"Domingo", "Segunda-feira", "Terça-feira", "Quarta-feira", "Quinta-feira",
       "Sexta-feira", "Sábado"}}},
};

const LanguageEntry& LanguageOf(const std::string& code) {
  for (const LanguageEntry& entry : kLanguages) {
    if (code == entry.code) return entry;
  }
  // 原版 reminder.ts:47-50：不在词表里回落 'en'。
  return kLanguages[1];
}

// -------- 时区（内核零依赖：只认 IANA 名表与固定偏移写法） --------
// 与 src/schedule/store.cc:190-259 同一套已知简化（不建模夏令时）。这里单独
// 抄一份，避免把 schedule 模块的匿名命名空间工具暴露成公共 API。
bool IsIanaZone(const std::string& zone, int* out_minutes) {
  struct ZoneRow {
    const char* name;
    int minutes;
  };
  static constexpr ZoneRow kZones[] = {
      {"UTC", 0},            {"Etc/UTC", 0},          {"GMT", 0},            {"UCT", 0},
      {"Zulu", 0},           {"Asia/Shanghai", 480},  {"Asia/Chongqing", 480}, {"Asia/Hong_Kong", 480},
      {"Asia/Taipei", 480},  {"Asia/Singapore", 480}, {"Asia/Macau", 480},   {"Asia/Tokyo", 540},
      {"Asia/Seoul", 540},   {"Asia/Pyongyang", 540}, {"Asia/Bangkok", 420}, {"Asia/Jakarta", 420},
      {"Asia/Ho_Chi_Minh", 420}, {"Asia/Kolkata", 330}, {"Asia/Calcutta", 330}, {"Asia/Karachi", 300},
      {"Asia/Dubai", 240},   {"Asia/Kathmandu", 345}, {"Asia/Tehran", 210},  {"Europe/London", 0},
      {"Europe/Dublin", 0},  {"Europe/Lisbon", 0},    {"Europe/Paris", 60},  {"Europe/Berlin", 60},
      {"Europe/Madrid", 60}, {"Europe/Rome", 60},     {"Europe/Amsterdam", 60}, {"Europe/Stockholm", 60},
      {"Europe/Warsaw", 60}, {"Europe/Zurich", 60},   {"Europe/Athens", 120}, {"Europe/Helsinki", 120},
      {"Europe/Kiev", 120},  {"Europe/Moscow", 180},  {"Europe/Istanbul", 180},
      {"America/New_York", -300}, {"America/Toronto", -300}, {"America/Chicago", -360},
      {"America/Mexico_City", -360}, {"America/Denver", -420}, {"America/Phoenix", -420},
      {"America/Los_Angeles", -480}, {"America/Vancouver", -480}, {"America/Anchorage", -540},
      {"America/Sao_Paulo", -180}, {"America/Argentina/Buenos_Aires", -180},
      {"America/Bogota", -300}, {"America/Lima", -300},
      {"Australia/Sydney", 600}, {"Australia/Melbourne", 600}, {"Australia/Brisbane", 600},
      {"Australia/Perth", 480}, {"Australia/Adelaide", 570},
      {"Pacific/Auckland", 720}, {"Pacific/Honolulu", -600}, {"Pacific/Fiji", 720},
      {"Africa/Cairo", 120}, {"Africa/Johannesburg", 120}, {"Africa/Nairobi", 180},
      {"Africa/Lagos", 60},
  };
  for (const ZoneRow& row : kZones) {
    if (zone == row.name) {
      *out_minutes = row.minutes;
      return true;
    }
  }
  // 'UTC+8' / 'GMT-05:00' / '+08:00' / '-0530' 这类固定偏移写法。
  std::string rest = zone;
  if (rest.size() >= 3 && (rest.compare(0, 3, "UTC") == 0 || rest.compare(0, 3, "GMT") == 0)) {
    rest.erase(0, 3);
  }
  if (rest.empty() || (rest[0] != '+' && rest[0] != '-')) return false;
  const int sign = rest[0] == '-' ? -1 : 1;
  rest.erase(0, 1);
  const auto digits = [](const std::string& text, std::size_t at, std::size_t count, int* out) {
    if (at + count > text.size()) return false;
    for (std::size_t i = 0; i < count; ++i) {
      if (!std::isdigit(static_cast<unsigned char>(text[at + i]))) return false;
    }
    *out = std::stoi(text.substr(at, count));
    return true;
  };
  int hour = 0;
  int minute = 0;
  std::size_t index = rest.size() >= 2 ? 2 : 1;
  if (!digits(rest, 0, index, &hour)) return false;
  if (index < rest.size()) {
    if (rest[index] == ':') ++index;
    if (index >= rest.size() || !digits(rest, index, 2, &minute)) return false;
    index += 2;
  }
  if (index != rest.size()) return false;
  if (hour > 14 || minute > 59) return false;
  *out_minutes = sign * (hour * 60 + minute);
  return true;
}

/// 时区名 -> 分钟偏移；空串或认不出的名字按**本地时区**（原版缺省就是 Host 时区）。
int OffsetMinutesOf(const std::string& timezone) {
  if (timezone.empty()) {
    // 本地时区：用 std::localtime 换算一次，取那一刻的偏移。
    const std::time_t now = std::time(nullptr);
    std::tm local{};
#if defined(_WIN32)
    if (localtime_s(&local, &now) != 0) return 0;
#else
    if (localtime_r(&now, &local) == nullptr) return 0;
#endif
#if defined(__linux__) || defined(__APPLE__)
    return static_cast<int>(local.tm_gmtoff) / 60;
#else
    return 0;
#endif
  }
  int minutes = 0;
  if (IsIanaZone(timezone, &minutes)) return minutes;
  return 0;  // 认不出的 IANA 名：按 UTC，绝不抛（原版这里是 RangeError->配置错误）
}

std::string Pad2(int value) {
  std::string text = std::to_string(value);
  if (text.size() < 2) text.insert(text.begin(), '0');
  return text;
}

}  // namespace

const char kReminderPlatform[] = "App";

bool IsReminderLanguage(const std::string& language) {
  for (const LanguageEntry& entry : kLanguages) {
    if (language == entry.code) return true;
  }
  return false;
}

std::string ReminderLanguageOf(const std::string& locale) {
  // 原版 reminder.ts:47-50 用 Intl.Locale(locale).language：取首个 subtag。
  std::string language = locale;
  const std::size_t dash = language.find('-');
  if (dash != std::string::npos) language.erase(dash);
  const std::size_t under = language.find('_');
  if (under != std::string::npos) language.erase(under);
  for (char& c : language) c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
  if (IsReminderLanguage(language)) return language;
  return "en";
}

std::string RenderReminder(std::int64_t epoch_millis, const std::string& timezone,
                           const std::string& language) {
  // 原版 reminder.ts:62-65：按给定 IANA 时区的**日历日**取 year/month/day/weekday。
  const std::int64_t offset_ms = static_cast<std::int64_t>(OffsetMinutesOf(timezone)) * 60000;
  const std::time_t seconds = static_cast<std::time_t>(epoch_millis + offset_ms) / 1000;
  std::tm utc{};
#if defined(_WIN32)
  if (gmtime_s(&utc, &seconds) != 0) return std::string();
#else
  if (gmtime_r(&seconds, &utc) == nullptr) return std::string();
#endif
  const LanguageEntry& entry = LanguageOf(language);
  const int weekday = utc.tm_wday < 0 ? 0 : (utc.tm_wday > 6 ? 6 : utc.tm_wday);
  // 原版 :67 的模板 `${year}-${month}-${day},${weekday},,${PLATFORM},${name}`：
  // 地点段留空（:53-54「Host has no location for the person」）。
  // tm_year 是从 1900 起的年差（2026 岁 -> tm_year = 126）。
  return std::to_string(utc.tm_year + 1900) + "-" + Pad2(utc.tm_mon + 1) + "-" +
         Pad2(utc.tm_mday) + "," + entry.weekdays.days[weekday] + ",," +
         kReminderPlatform + "," + entry.name;
}

Json LatestReminderMessage(const std::string& line, const std::string& message_id) {
  // 原版 index.ts:55-62 的 reminderMessage：content 是**单块**文本，外层套
  // <system-reminder>；source 走 ContextFormed（form=snapshot + sections）。
  JsonArray content;
  Json block(JsonObject{});
  block["type"] = Json(std::string("text"));
  block["text"] = Json(std::string("<system-reminder>\n") + line + "\n</system-reminder>");
  content.push_back(std::move(block));

  JsonArray sections;
  JsonObject section;
  section.emplace_back("name", Json(std::string("latest-reminder")));
  section.emplace_back("text", Json(line));
  sections.push_back(Json(JsonObject(std::move(section))));

  JsonObject source;
  source.emplace_back("kind", Json(std::string("latest-reminder")));
  source.emplace_back("form", Json(std::string("snapshot")));
  source.emplace_back("sections", Json(std::move(sections)));

  JsonObject message;
  message.emplace_back("id", Json(message_id));
  message.emplace_back("role", Json(std::string("user")));
  message.emplace_back("content", Json(std::move(content)));
  message.emplace_back("source", Json(JsonObject(std::move(source))));
  return Json(JsonObject(std::move(message)));
}

}  // namespace dsh
