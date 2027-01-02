// SPDX-License-Identifier: Apache-2.0
#include "dsh/schedule/store.h"

#include <algorithm>
#include <chrono>
#include <cctype>
#include <cstdio>
#include <ctime>
#include <filesystem>
#include <fstream>
#include <iterator>
#include <string_view>
#include <utility>

#include "dsh/core/bytes.h"

namespace dsh::schedule {
namespace {

namespace fs = std::filesystem;

// u8string 在各平台都是 UTF-8，用它做 path <-> string 的桥，避免 Windows 上
// 掉进 ANSI 代码页（中文路径会直接坏掉）。
std::string ToUtf8(const fs::path& path) {
  const std::u8string text = path.u8string();
  return std::string(reinterpret_cast<const char*>(text.data()), text.size());
}

fs::path FromUtf8(const std::string& text) {
  if (text.empty()) return fs::path();
  const auto* data = reinterpret_cast<const char8_t*>(text.data());
  return fs::path(std::u8string(data, text.size()));
}

std::int64_t NowMs() {
  using namespace std::chrono;
  return duration_cast<milliseconds>(system_clock::now().time_since_epoch()).count();
}

bool IsSpace(char c) {
  return c == ' ' || c == '\t' || c == '\r' || c == '\n';
}

// trim 只去掉首尾空白；不折叠中间空白，因为标题里的连续空格是用户本意。
std::string Trim(std::string_view text) {
  std::size_t begin = 0;
  std::size_t end = text.size();
  while (begin < end && IsSpace(text[begin])) ++begin;
  while (end > begin && IsSpace(text[end - 1])) --end;
  return std::string(text.substr(begin, end - begin));
}

// 按 Unicode 码点数计长度：标题上限 120 是「字符」不是字节，
// 否则中文标题会被按 3 字节算，上限提前 2/3 就用完了。
std::size_t Utf8Length(std::string_view text) {
  std::size_t count = 0;
  for (char c : text) {
    if ((static_cast<unsigned char>(c) & 0xC0) != 0x80) ++count;
  }
  return count;
}

// 年月日 -> 距 1970-01-01 的天数（Howard Hinnant 的 civil_from_days 逆运算）。
// 自己算而不是用 mktime：mktime 走本地时区，本模块内部一律 UTC。
std::int64_t DaysFromCivil(int year, int month, int day) {
  std::int64_t y = year;
  y -= month <= 2 ? 1 : 0;
  const std::int64_t era = (y >= 0 ? y : y - 399) / 400;
  const auto yoe = static_cast<unsigned>(y - era * 400);
  const unsigned doy = static_cast<unsigned>((153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1);
  const unsigned doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
  return era * 146097 + static_cast<std::int64_t>(doe) - 719468;
}

// 1970-01-01 是周四，ISO 周编号里周一=1 .. 周日=7。
int IsoWeekday(std::int64_t days_since_epoch) {
  const std::int64_t shifted = ((days_since_epoch + 3) % 7 + 7) % 7;
  return static_cast<int>(shifted) + 1;
}

// ISO 8601 毫秒 + Z；原版 new Date().toISOString() 就是这个精度与写法。
std::string FormatIsoMs(std::int64_t epoch_ms) {
  if (epoch_ms < 0) epoch_ms = 0;  // 系统时钟回拨时不产生负年份
  const auto seconds = static_cast<std::time_t>(epoch_ms / 1000);
  const long remainder = static_cast<long>(epoch_ms % 1000);

  std::tm utc{};
#if defined(_WIN32)
  if (gmtime_s(&utc, &seconds) != 0) return std::string();
#else
  if (gmtime_r(&seconds, &utc) == nullptr) return std::string();
#endif
  char buffer[40];
  std::snprintf(buffer, sizeof(buffer), "%04d-%02d-%02dT%02d:%02d:%02d.%03ldZ",
                utc.tm_year + 1900, utc.tm_mon + 1, utc.tm_mday, utc.tm_hour,
                utc.tm_min, utc.tm_sec, remainder);
  return std::string(buffer);
}

bool IsDigit(char c) { return c >= '0' && c <= '9'; }

bool ReadFixed(std::string_view text, std::size_t offset, std::size_t count, int* out) {
  if (offset + count > text.size()) return false;
  int value = 0;
  for (std::size_t i = 0; i < count; ++i) {
    const char c = text[offset + i];
    if (!IsDigit(c)) return false;
    value = value * 10 + (c - '0');
  }
  *out = value;
  return true;
}

// 解析 RFC3339（允许小数秒与 Z/±HH:MM 偏移）。客户端按契约给的是 UTC+Z，
// 但仍接受偏移，避免客户端换个写法就整条请求失败。
bool ParseIsoMs(std::string_view text, std::int64_t* out) {
  if (text.size() < 19) return false;
  int year = 0;
  int month = 0;
  int day = 0;
  int hour = 0;
  int minute = 0;
  int second = 0;
  if (!ReadFixed(text, 0, 4, &year)) return false;
  if (text[4] != '-') return false;
  if (!ReadFixed(text, 5, 2, &month)) return false;
  if (text[7] != '-') return false;
  if (!ReadFixed(text, 8, 2, &day)) return false;
  if (text[10] != 'T' && text[10] != 't' && text[10] != ' ') return false;
  if (!ReadFixed(text, 11, 2, &hour)) return false;
  if (text[13] != ':') return false;
  if (!ReadFixed(text, 14, 2, &minute)) return false;
  if (text[16] != ':') return false;
  if (!ReadFixed(text, 17, 2, &second)) return false;
  if (month < 1 || month > 12 || day < 1 || day > 31) return false;
  if (hour > 23 || minute > 59 || second > 60) return false;

  std::size_t index = 19;
  std::int64_t millis = 0;
  if (index < text.size() && (text[index] == '.' || text[index] == ',')) {
    ++index;
    int scale = 100;
    bool any = false;
    while (index < text.size() && IsDigit(text[index])) {
      if (scale > 0) {
        millis += static_cast<std::int64_t>(text[index] - '0') * scale;
        scale /= 10;
      }
      any = true;
      ++index;
    }
    if (!any) return false;
  }

  int offset_minutes = 0;
  if (index < text.size()) {
    const char zone = text[index];
    if (zone == 'Z' || zone == 'z') {
      ++index;
    } else if (zone == '+' || zone == '-') {
      int zone_hour = 0;
      int zone_minute = 0;
      ++index;
      if (!ReadFixed(text, index, 2, &zone_hour)) return false;
      index += 2;
      if (index < text.size() && text[index] == ':') {
        ++index;
        if (!ReadFixed(text, index, 2, &zone_minute)) return false;
        index += 2;
      } else if (index + 2 <= text.size() && IsDigit(text[index])) {
        if (!ReadFixed(text, index, 2, &zone_minute)) return false;
        index += 2;
      }
      offset_minutes = zone_hour * 60 + zone_minute;
      if (zone == '-') offset_minutes = -offset_minutes;
    } else {
      return false;
    }
  }
  if (index != text.size()) return false;

  const std::int64_t days = DaysFromCivil(year, month, day);
  const std::int64_t seconds_of_day =
      static_cast<std::int64_t>(hour) * 3600 + static_cast<std::int64_t>(minute) * 60 + second;
  *out = days * 86400000 + seconds_of_day * 1000 + millis -
         static_cast<std::int64_t>(offset_minutes) * 60000;
  return true;
}

// 内置 IANA -> UTC 偏移表。这是**已知简化**：只给标准时偏移，不建模夏令时，
// 也不引第三方 tzdata（内核要保持零依赖）。因此 Europe/London 在夏天会差一小时，
// America/New_York 在夏天会差一小时 —— 定时提醒场景可接受，改日出勤类需求再补。
struct ZoneEntry {
  const char* name;
  int offset_minutes;  // 相对 UTC，东正西负
};

constexpr ZoneEntry kZones[] = {
    {"UTC", 0},            {"Etc/UTC", 0},          {"GMT", 0},
    {"UCT", 0},            {"Zulu", 0},
    {"Asia/Shanghai", 480},   {"Asia/Chongqing", 480},  {"Asia/Hong_Kong", 480},
    {"Asia/Taipei", 480},     {"Asia/Singapore", 480},  {"Asia/Macau", 480},
    {"Asia/Tokyo", 540},      {"Asia/Seoul", 540},      {"Asia/Pyongyang", 540},
    {"Asia/Bangkok", 420},    {"Asia/Jakarta", 420},    {"Asia/Ho_Chi_Minh", 420},
    {"Asia/Kolkata", 330},    {"Asia/Calcutta", 330},   {"Asia/Karachi", 300},
    {"Asia/Dubai", 240},      {"Asia/Kathmandu", 345},  {"Asia/Tehran", 210},
    {"Europe/London", 0},     {"Europe/Dublin", 0},     {"Europe/Lisbon", 0},
    {"Europe/Paris", 60},     {"Europe/Berlin", 60},    {"Europe/Madrid", 60},
    {"Europe/Rome", 60},      {"Europe/Amsterdam", 60}, {"Europe/Stockholm", 60},
    {"Europe/Warsaw", 60},    {"Europe/Zurich", 60},    {"Europe/Athens", 120},
    {"Europe/Helsinki", 120}, {"Europe/Kiev", 120},     {"Europe/Moscow", 180},
    {"Europe/Istanbul", 180},
    {"America/New_York", -300},  {"America/Toronto", -300},  {"America/Chicago", -360},
    {"America/Mexico_City", -360}, {"America/Denver", -420}, {"America/Phoenix", -420},
    {"America/Los_Angeles", -480}, {"America/Vancouver", -480}, {"America/Anchorage", -540},
    {"America/Sao_Paulo", -180}, {"America/Argentina/Buenos_Aires", -180},
    {"America/Bogota", -300},    {"America/Lima", -300},
    {"Australia/Sydney", 600},  {"Australia/Melbourne", 600}, {"Australia/Brisbane", 600},
    {"Australia/Perth", 480},   {"Australia/Adelaide", 570},
    {"Pacific/Auckland", 720},  {"Pacific/Honolulu", -600},   {"Pacific/Fiji", 720},
    {"Africa/Cairo", 120},      {"Africa/Johannesburg", 120}, {"Africa/Nairobi", 180},
    {"Africa/Lagos", 60},
};

// 固定偏移写法：'UTC+8'、'GMT-05:00'、'+08:00'、'-0530'。
bool ParseFixedOffset(std::string_view name, int* out_minutes) {
  std::string_view rest = name;
  if (rest.size() >= 3 && (rest.substr(0, 3) == "UTC" || rest.substr(0, 3) == "GMT")) {
    rest.remove_prefix(3);
  }
  if (rest.empty() || (rest[0] != '+' && rest[0] != '-')) return false;
  const int sign = rest[0] == '-' ? -1 : 1;
  rest.remove_prefix(1);
  int hour = 0;
  int minute = 0;
  if (!ReadFixed(rest, 0, rest.size() >= 2 ? 2 : 1, &hour)) return false;
  std::size_t index = rest.size() >= 2 ? 2 : 1;
  if (index < rest.size()) {
    if (rest[index] == ':') ++index;
    if (index >= rest.size() || !ReadFixed(rest, index, 2, &minute)) return false;
    index += 2;
  }
  if (index != rest.size()) return false;
  if (hour > 14 || minute > 59) return false;
  *out_minutes = sign * (hour * 60 + minute);
  return true;
}

// 时区名 -> 分钟偏移。未知时区返回 false（由调用方转成 schedule/input-invalid）。
bool ZoneOffsetMinutes(std::string_view zone, int* out_minutes) {
  const std::string trimmed = Trim(zone);
  for (const ZoneEntry& entry : kZones) {
    if (trimmed == entry.name) {
      *out_minutes = entry.offset_minutes;
      return true;
    }
  }
  return ParseFixedOffset(trimmed, out_minutes);
}

// 'HH:MM'（也接受 'H:MM'）。返回 false 表示格式非法。
bool ParseClock(std::string_view text, int* hour, int* minute) {
  if (text.size() != 5 || text[2] != ':') return false;
  int h = 0;
  int m = 0;
  if (!ReadFixed(text, 0, 2, &h)) return false;
  if (!ReadFixed(text, 3, 2, &m)) return false;
  if (h > 23 || m > 59) return false;
  *hour = h;
  *minute = m;
  return true;
}

// 下一个「本地 HH:MM」。在本地时区里对齐整天，再换回 UTC，
// 这样跨日计算不会被 UTC 日期边界带偏。
std::int64_t NextDailyMs(int hour, int minute, int offset_minutes, std::int64_t now_ms) {
  constexpr std::int64_t kDayMs = 86400000;
  const std::int64_t offset_ms = static_cast<std::int64_t>(offset_minutes) * 60000;
  const std::int64_t local_now = now_ms + offset_ms;
  const std::int64_t local_day_start = local_now - ((local_now % kDayMs) + kDayMs) % kDayMs;
  std::int64_t candidate = local_day_start + static_cast<std::int64_t>(hour) * 3600000 +
                           static_cast<std::int64_t>(minute) * 60000;
  if (candidate <= local_now) candidate += kDayMs;
  return candidate - offset_ms;
}

// 下一个「星期几 + 本地 HH:MM」。weekdays 用 ISO 编号（周一=1..周日=7）。
std::int64_t NextWeeklyMs(const std::vector<int>& weekdays, int hour, int minute,
                          int offset_minutes, std::int64_t now_ms) {
  constexpr std::int64_t kDayMs = 86400000;
  const std::int64_t offset_ms = static_cast<std::int64_t>(offset_minutes) * 60000;
  const std::int64_t local_now = now_ms + offset_ms;
  const std::int64_t local_day_start = local_now - ((local_now % kDayMs) + kDayMs) % kDayMs;
  const int today = IsoWeekday(local_day_start / kDayMs);

  std::int64_t best = 0;
  for (int weekday : weekdays) {
    if (weekday < 1 || weekday > 7) continue;
    std::int64_t delta_days = (weekday - today) % 7;
    if (delta_days < 0) delta_days += 7;
    std::int64_t candidate = local_day_start + delta_days * kDayMs +
                             static_cast<std::int64_t>(hour) * 3600000 +
                             static_cast<std::int64_t>(minute) * 60000;
    if (candidate <= local_now) candidate += 7 * kDayMs;
    if (best == 0 || candidate < best) best = candidate;
  }
  if (best == 0) return 0;
  return best - offset_ms;
}

Status Invalid(std::string detail) {
  return Status::Error(ErrorCode::kArgumentsInvalid,
                       "schedule/input-invalid: " + std::move(detail));
}

// invalid_rule 子码：原版 storedCreate / validateTarget / adopt 的输入错误都带它，
// 客户端按这个子码分辨「规则/目标写错了」而不是笼统的参数错误。
Status InvalidRule(std::string detail) {
  return Status::Error(ErrorCode::kArgumentsInvalid,
                       "schedule/input-invalid: invalid_rule: " + std::move(detail),
                       "{\"code\":\"invalid_rule\"}");
}

Json JsonArrayOfStrings(const std::vector<std::string>& values) {
  JsonArray array;
  array.reserve(values.size());
  for (const std::string& value : values) array.emplace_back(Json(value));
  return Json(std::move(array));
}

Json JsonArrayOfInts(const std::vector<int>& values) {
  JsonArray array;
  array.reserve(values.size());
  for (int value : values) array.emplace_back(Json(static_cast<std::int64_t>(value)));
  return Json(std::move(array));
}

// target 的 wire 形状只有 kind + 可选 sessionId；new/new_once 的 create 由调用方决定。
//
// 兜底值必须是 new_once，不能是 new：
//   原版 dsh-schedule/src/index.ts:389  const target = await this.resolveTarget(request.target ?? { kind: 'new_once' }, signal)
//   原版 dsh-schedule/src/storage.ts:87  读取旧记录（无 target 字段）时同样落成 { kind: 'new_once', sessionId: defaultSessionId(...) }
// 也就是说「没写 target」在原版是 new_once。wire 兜底与缺省必须同一个值，否则
// 缺省建出来的任务在 list/view 里显示成另一种投递语义。
// 创建目标的 wire 形状（原版 storage.ts:createSpecOf / publicTarget）：
//   workspace -> { workspaceId, agentPreset? }
//   directory -> { cwd, agentPreset? }
//   none      -> { agentPreset? }
// session 档不出 create（原版 targetSchema：session 只有 kind + sessionId）。
Json CreateToJson(const CreateTarget& create) {
  JsonObject out;
  out.reserve(2);
  switch (create.kind) {
    case CreateDestinationKind::workspace:
      out.emplace_back("workspaceId", Json(create.workspace_id));
      break;
    case CreateDestinationKind::directory:
      out.emplace_back("cwd", Json(create.cwd));
      break;
    case CreateDestinationKind::none:
      break;
  }
  if (!create.agent_preset.empty()) {
    out.emplace_back("agentPreset", Json(create.agent_preset));
  }
  return Json(std::move(out));
}

Json TargetToJson(const Task& task) {
  JsonObject target;
  target.reserve(3);
  target.emplace_back("kind", Json(task.target_kind.empty() ? std::string("new_once")
                                                            : task.target_kind));
  if (!task.target_session_id.empty()) {
    target.emplace_back("sessionId", Json(task.target_session_id));
  }
  // 域 v3：new_once / new 带 create（原版 publicTarget 对非 session 目标都带）。
  if (task.target_kind != "session") {
    target.emplace_back("create", CreateToJson(task.target_create));
  }
  return Json(std::move(target));
}

// 为 new_once 预留的会话 id：逐字复刻原版 dsh-schedule/src/index.ts:635
//   return { kind: 'new_once', sessionId: toSessionId(`session-${randomUUID()}`), create: ... }
// 读旧记录（storage.ts:58-60 的 defaultSessionId）走的是稳定推导
//   session-schedule-<sha256(task id)>
// 两者都在这里：新建用随机 uuid（与 session/create 的 id 形状一致，客户端
// 不需要区分「预留」与「已存在」），旧记录用 sha256 稳定补，绝不写盘。
std::string ReserveSessionId() { return "session-" + RandomUuidV4(); }

// storage.ts:58-60：defaultSessionId(id) = session-schedule-<sha256(id) hex>
std::string LegacyDefaultSessionId(const std::string& task_id) {
  return "session-schedule-" + Sha256Hex(Bytes(task_id));
}

// 解析并校验 target.create（原版 index.ts:175-185 的 storedCreate）。
//
// 规则逐字照抄：
//   * 出现空串 -> invalid_rule（workspaceId / cwd / agentPreset 都必须非空）；
//   * workspaceId 与 cwd 同时出现 -> invalid_rule（一个目标至多带两者之一）；
//   * 都缺 -> destination kind:'default'（这里表现为 none）；
//   * workspaceId 是否存在由调用方在装配层注入查表后校验。
Status ParseCreate(const Json* value, CreateTarget* out) {
  out->kind = CreateDestinationKind::none;
  out->workspace_id.clear();
  out->cwd.clear();
  out->agent_preset.clear();
  out->legacy_directory = false;
  if (value == nullptr || value->is_null()) return Status();
  if (!value->is_object()) return Invalid("'create' must be an object");
  const Json* workspace = value->find("workspaceId");
  const Json* cwd = value->find("cwd");
  if (workspace != nullptr && !workspace->is_null() && !workspace->is_string()) {
    return InvalidRule("'target.create.workspaceId' must be a string");
  }
  if (cwd != nullptr && !cwd->is_null() && !cwd->is_string()) {
    return InvalidRule("'target.create.cwd' must be a string");
  }
  const bool has_workspace = workspace != nullptr && !workspace->is_null();
  const bool has_cwd = cwd != nullptr && !cwd->is_null();
  if (has_workspace && has_cwd) {
    return InvalidRule("target create accepts workspaceId or cwd, not both");
  }
  if (has_workspace && workspace->as_string().empty()) {
    return InvalidRule(
        "target create workspaceId, cwd, and agentPreset must be non-empty when present");
  }
  if (has_cwd && cwd->as_string().empty()) {
    return InvalidRule(
        "target create workspaceId, cwd, and agentPreset must be non-empty when present");
  }
  if (has_workspace) {
    out->kind = CreateDestinationKind::workspace;
    out->workspace_id = workspace->as_string();
  } else if (has_cwd) {
    out->kind = CreateDestinationKind::directory;
    out->cwd = cwd->as_string();
  }
  const Json* preset = value->find("agentPreset");
  if (preset != nullptr && !preset->is_null()) {
    if (!preset->is_string() || preset->as_string().empty()) {
      return InvalidRule(
          "target create workspaceId, cwd, and agentPreset must be non-empty when present");
    }
    out->agent_preset = preset->as_string();
  }
  return Status();
}

// 读回落盘记录的 create（v1/v2 只有 cwd?/agentPreset?，v3 才有 destination）。
// 旧行的 cwd 是「当时用来指工作区的目录」，标记 legacy_directory 交启动迁移处理
// （原版 storage.ts:legacyDirectoryOf）；v3 写入的 directory 不标。
Status ParseStoredCreate(const Json& create, std::size_t index, bool legacy, CreateTarget* out) {
  out->kind = CreateDestinationKind::none;
  out->workspace_id.clear();
  out->cwd.clear();
  out->agent_preset.clear();
  out->legacy_directory = false;
  if (!create.is_object()) {
    return Status::Error(ErrorCode::kParse, "schedule record #" + std::to_string(index) +
                         " has a non-object 'create'");
  }
  if (!legacy) {
    const Json* destination = create.find("destination");
    if (destination != nullptr && !destination->is_null() && destination->is_object()) {
      const std::string kind = destination->get_string("kind");
      if (kind == "workspace") {
        out->kind = CreateDestinationKind::workspace;
        out->workspace_id = destination->get_string("workspaceId");
        if (out->workspace_id.empty()) {
          return Status::Error(ErrorCode::kParse,
                               "schedule record #" + std::to_string(index) +
                                   " names a workspace destination without workspaceId");
        }
      } else if (kind == "directory") {
        out->kind = CreateDestinationKind::directory;
        out->cwd = destination->get_string("cwd");
        if (out->cwd.empty()) {
          return Status::Error(ErrorCode::kParse,
                               "schedule record #" + std::to_string(index) +
                                   " names a directory destination without cwd");
        }
      }
    }
  }
  // 旧行（以及 v3 的 default）用 cwd 键表示目录；旧行同时登记为待迁移。
  if (out->kind == CreateDestinationKind::none) {
    const Json* cwd = create.find("cwd");
    if (cwd != nullptr && cwd->is_string() && !cwd->as_string().empty()) {
      out->kind = CreateDestinationKind::directory;
      out->cwd = cwd->as_string();
      out->legacy_directory = legacy;
    }
  }
  const Json* preset = create.find("agentPreset");
  if (preset != nullptr && preset->is_string()) out->agent_preset = preset->as_string();
  return Status();
}

Status ParseTarget(const Json* value, std::string* kind, std::string* session_id,
                   CreateTarget* create, std::vector<std::string>* involved,
                   const std::function<bool(const std::string&)>& workspace_exists) {
  *create = CreateTarget{};
  if (value == nullptr || value->is_null()) {
    // 缺省 new_once：原版 index.ts:389 之后马上进 resolveTarget 的
    // case 'new_once'（:633-635），在**创建时**就预留 sessionId；
    // 随后 create() 用 involved()（:183-188）把它记进 involvedSessionIds
    // （非 'new' 目标都要记），所以这里也补一条，否则任务的参与会话是空的。
    *kind = "new_once";
    *session_id = ReserveSessionId();
    involved->push_back(*session_id);
    return Status();
  }
  if (!value->is_object()) return Invalid("target is not an object");
  const std::string target_kind = value->get_string("kind");
  if (target_kind != "session" && target_kind != "new_once" && target_kind != "new") {
    return Invalid("unknown target kind '" + target_kind + "'");
  }
  *kind = target_kind;
  session_id->clear();
  involved->clear();
  if (target_kind != "session") {
    // 原版 validateTarget（index.ts:736-745）：arming 时校验 workspace 存在，
    // 不存在就 invalid_rule；投递阶段的 workspace/not-found 由装配层报。
    Status create_status = ParseCreate(value->find("create"), create);
    if (!create_status.ok()) return create_status;
    if (create->kind == CreateDestinationKind::workspace && workspace_exists &&
        !workspace_exists(create->workspace_id)) {
      return InvalidRule("target project '" + create->workspace_id + "' does not exist");
    }
  }
  if (target_kind == "session") {
    const std::string bound = value->get_string("sessionId");
    if (bound.empty()) return Invalid("target session has no sessionId");
    *session_id = bound;
    involved->push_back(bound);
  } else if (target_kind == "new_once") {
    // 原版 index.ts:633-635：new_once 的预留 id 由 Host 生成
    // （session-<uuid>），resolveTarget 不读调用方给的 sessionId。
    // 但「读旧记录后编辑」必须先认已经落盘的那个 id，否则每次 edit 都会换预留号，
    // 之前投递过的会话就被丢下了 —— 所以请求里给了 sessionId 就沿用，没给才现生成。
    const std::string reserved = value->get_string("sessionId");
    *session_id = reserved.empty() ? ReserveSessionId() : reserved;
    involved->push_back(*session_id);
  }
  return Status();
}

// 落盘记录的字段读取：缺失/类型不符一律 kParse，避免半条记录进内存。
Status RequireString(const Json& object, std::string_view key, std::size_t index,
                     std::string* out) {
  const Json* value = object.find(key);
  if (value == nullptr || !value->is_string()) {
    return Status::Error(ErrorCode::kParse,
                         "schedule record #" + std::to_string(index) + " misses string field '" +
                             std::string(key) + "'");
  }
  *out = value->as_string();
  return Status();
}

Status RequireTime(const Json& object, std::string_view key, std::size_t index,
                   std::int64_t* out) {
  std::string text;
  Status status = RequireString(object, key, index, &text);
  if (!status.ok()) return status;
  if (!ParseIsoMs(text, out)) {
    return Status::Error(ErrorCode::kParse,
                         "schedule record #" + std::to_string(index) + " has an invalid '" +
                             std::string(key) + "' timestamp");
  }
  return Status();
}

}  // namespace

// ------------------------------------------------------------------ Task

Json Task::ToJson() const {
  JsonObject object;
  object.reserve(20);
  object.emplace_back("id", Json(id));
  object.emplace_back("kind", Json(kind));
  object.emplace_back("title", Json(title));
  object.emplace_back("prompt", Json(prompt));
  object.emplace_back("scheduledAt", Json(FormatIsoMs(scheduled_at_ms)));
  object.emplace_back("target", TargetToJson(*this));
  object.emplace_back("involvedSessionIds", JsonArrayOfStrings(involved_session_ids));
  object.emplace_back("status", Json(status));
  object.emplace_back("createdAt", Json(FormatIsoMs(created_at_ms)));
  object.emplace_back("updatedAt", Json(FormatIsoMs(updated_at_ms)));

  // 只有对应 kind 才带 timing 细节：多带字段会让客户端表单出现无意义的输入框。
  if (kind == "after") {
    object.emplace_back("afterSeconds", Json(after_seconds));
  } else if (kind == "every") {
    object.emplace_back("everySeconds", Json(every_seconds));
  } else if (kind == "daily") {
    object.emplace_back("time", Json(time));
    object.emplace_back("timeZone", Json(time_zone));
  } else if (kind == "weekly") {
    object.emplace_back("time", Json(time));
    object.emplace_back("timeZone", Json(time_zone));
    object.emplace_back("weekdays", JsonArrayOfInts(weekdays));
  } else if (kind == "cron") {
    object.emplace_back("expression", Json(expression));
    object.emplace_back("timeZone", Json(time_zone));
  } else if (kind == "rrule") {
    object.emplace_back("rrule", Json(rrule));
  }
  return Json(std::move(object));
}

// ------------------------------------------------------------- NextOccurrence

std::int64_t NextOccurrenceMs(const Task& task, std::int64_t after_now_ms) {
  if (task.kind == "after") {
    const std::int64_t delay = task.after_seconds * 1000;
    if (delay <= 0) return task.scheduled_at_ms;
    const std::int64_t base = task.created_at_ms + delay;
    // 暂停后恢复的一次性任务：原定时刻多半已过，从此刻重新计时，
    // 否则一恢复就会立刻连着触发。
    return base > after_now_ms ? base : after_now_ms + delay;
  }
  if (task.kind == "at") {
    return task.scheduled_at_ms;
  }
  if (task.kind == "every") {
    const std::int64_t step = task.every_seconds * 1000;
    if (step <= 0) return task.scheduled_at_ms;
    std::int64_t next = task.scheduled_at_ms > 0
                            ? task.scheduled_at_ms
                            : task.created_at_ms + step;
    if (next > after_now_ms) return next;
    // 直接算跳几步，避免「停机很久后一轮轮加」把线程卡住。
    const std::int64_t hops = (after_now_ms - next) / step + 1;
    return next + hops * step;
  }
  if (task.kind == "daily" || task.kind == "weekly") {
    int hour = 0;
    int minute = 0;
    if (!ParseClock(task.time, &hour, &minute)) return task.scheduled_at_ms;
    int offset = 0;
    if (!ZoneOffsetMinutes(task.time_zone, &offset)) return task.scheduled_at_ms;
    if (task.kind == "daily") {
      return NextDailyMs(hour, minute, offset, after_now_ms);
    }
    const std::int64_t next = NextWeeklyMs(task.weekdays, hour, minute, offset, after_now_ms);
    return next > 0 ? next : task.scheduled_at_ms;
  }
  // cron / rrule 本实现不产生；给调用方一个确定值而不是 0。
  return task.scheduled_at_ms;
}

// ------------------------------------------------------ RenderReminderFraming

std::string RenderReminderFraming(const Task& task) {
  // JSON.stringify 对字符串的编码规则：双引号包裹、引号/反斜杠/控制字符转义，
  // 非 ASCII 原样保留（JS 的 JSON.stringify 不把非 ASCII 转成转义序列）。
  // 内核的 Json(string).dump() 采用同一规则，所以直接用它给内嵌字段做转义。
  const auto js_string = [](const std::string& value) { return Json(value).dump(); };
  std::string out;
  out += "[SCHEDULE REMINDER]\n";
  out += "This is a scheduled message from the user\n";
  out += "schedule_id_json: " + js_string(task.id) + "\n";
  out += "occurrence_at: " + FormatIsoMs(task.scheduled_at_ms) + "\n";
  out += "reminder_prompt_json: " + js_string(task.prompt);
  return out;
}

// ------------------------------------------------------- RenderSessionTitle

std::string RenderSessionTitle(const Task& task, std::int64_t now_ms) {
  if (task.target_kind != "new") return task.title;
  // 目标 kind 为 new 时每次都新建会话：标题后面加本次启动的本地时间
  // （原版 runtime.ts:498 的 formatScheduleLocalTime(...).slice(0,16)
  // 即 YYYY-MM-DD HH:MM）。用本地时间而不是 UTC：用户在侧栏里看到的是
  // 自己时区的钟点。
  const auto seconds = static_cast<std::time_t>(now_ms / 1000);
  std::tm local{};
#if defined(_WIN32)
  if (localtime_s(&local, &seconds) != 0) return task.title;
#else
  if (localtime_r(&seconds, &local) == nullptr) return task.title;
#endif
  char buffer[32];
  std::snprintf(buffer, sizeof(buffer), "%04d-%02d-%02d %02d:%02d", local.tm_year + 1900,
                local.tm_mon + 1, local.tm_mday, local.tm_hour, local.tm_min);
  const std::string stamp(buffer);
  if (task.title.empty()) return stamp;
  // 分隔符照原版：空格 + U+00B7（中点）+ 空格。
  return task.title + " \xC2\xB7 " + stamp;
}

// ------------------------------------------------- CanonicalScheduleDirectory

std::string CanonicalScheduleDirectory(const std::string& directory) {
  if (directory.empty()) return std::string();
  const auto* bytes = reinterpret_cast<const char8_t*>(directory.data());
  const fs::path given(std::u8string(bytes, directory.size()));
  std::error_code ec;
  const fs::path normalized = fs::weakly_canonical(given, ec);
  const fs::path chosen = ec ? given.lexically_normal() : normalized;
  const std::u8string text = chosen.u8string();
  return std::string(reinterpret_cast<const char*>(text.data()), text.size());
}

// ------------------------------------------------------------- PlanDelivery

DeliveryPlan PlanDelivery(const Task& task) {
  DeliveryPlan plan;
  // 原版 runtime.ts:425-451 resolveTarget：
  //   session  -> { sessionId: target.sessionId, agent: await activate(...) }
  //   new_once -> sessionId = target.sessionId; agent = await reservedAgent(sessionId)
  //   new      -> sessionId = pendingDelivery?.targetSessionId ?? `session-${randomUUID()}`
  if (task.target_kind == "session") {
    plan.session_id = task.target_session_id;
    plan.create_if_missing = false;
    return plan;
  }
  if (task.target_kind == "new_once") {
    // 预留 id 应该在建任务时就落盘（ParseTarget / Load 的 defaultSessionId 都保证
    // 非空）。真出现空值（手工改坏的文件）就现生成一个，别把 "new_once" 偷偷
    // 降级成 "new"——那正是这一版要修的病。
    plan.session_id = task.target_session_id.empty() ? ReserveSessionId() : task.target_session_id;
    plan.create_if_missing = true;
    plan.bind_after_delivery = true;
    // 建会话用的目标（workspace / directory / default）随计划交给装配层：
    // 原版 createAgent(sessionId, target.create) 就是拿这份值去 session/create。
    plan.create = task.target_create;
    return plan;
  }
  // 其余（含 'new' 与未知值）：每次一个新会话。
  plan.session_id = ReserveSessionId();
  plan.create = task.target_create;
  plan.create_if_missing = true;
  return plan;
}

// --------------------------------------------------------------- ScheduleStore

ScheduleStore::ScheduleStore(std::string home_dir) : home_dir_(std::move(home_dir)) {}

std::string ScheduleStore::FilePath() const {
  if (home_dir_.empty()) return std::string("schedules.json");
  fs::path path = FromUtf8(home_dir_);
  path /= "schedules.json";
  return ToUtf8(path);
}

Status ScheduleStore::Load() {
  const std::string file_path = FilePath();
  const fs::path source = FromUtf8(file_path);
  std::ifstream stream(source, std::ios::binary);
  if (!stream) {
    std::error_code ec;
    const bool exists = fs::exists(source, ec);
    if (!ec && !exists) {
      // 首次启动：没有落盘文件不是错误，任务表就是空的。
      const std::lock_guard<std::mutex> lock(mutex_);
      tasks_.clear();
      return Status();
    }
    return Status::Error(ErrorCode::kIo, "cannot open '" + file_path + "'");
  }

  const std::string text((std::istreambuf_iterator<char>(stream)), std::istreambuf_iterator<char>());
  if (stream.bad()) {
    return Status::Error(ErrorCode::kIo, "cannot read '" + file_path + "'");
  }

  Json document;
  Status status = Json::Parse(text, &document);
  if (!status.ok()) return status;
  if (!document.is_object()) {
    return Status::Error(ErrorCode::kParse, "schedule file is not a JSON object: '" + file_path + "'");
  }
  // 版本闸（原版 storage.ts: name:'schedule', version:3, compatibleVersions:[1,2]；
  // 子系统文档：unsupported versions reject before tasks activate）。
  // 缺 version 视为 v1：本内核早期写的文件就是 {version:1, tasks:[...]}。
  const Json* version = document.find("version");
  const std::int64_t file_version =
      version == nullptr ? std::int64_t{1} : version->as_int64(0);
  if (file_version < 1 || file_version > 3) {
    return Status::Error(ErrorCode::kParse,
                         "version-mismatch: schedule file claims version " +
                             std::to_string(file_version) + " (this Host reads 1..3): '" +
                             file_path + "'");
  }
  const Json* records = document.find("tasks");
  if (records == nullptr || !records->is_array()) {
    return Status::Error(ErrorCode::kParse,
                         "schedule file misses 'tasks' array: '" + file_path + "'");
  }

  std::vector<Task> parsed;
  parsed.reserve(records->array().size());
  std::size_t index = 0;
  for (const Json& record : records->array()) {
    if (!record.is_object()) {
      return Status::Error(ErrorCode::kParse,
                           "schedule record #" + std::to_string(index) + " is not an object");
    }
    Task task;
    status = RequireString(record, "id", index, &task.id);
    if (!status.ok()) return status;
    status = RequireString(record, "kind", index, &task.kind);
    if (!status.ok()) return status;
    status = RequireString(record, "title", index, &task.title);
    if (!status.ok()) return status;
    status = RequireString(record, "prompt", index, &task.prompt);
    if (!status.ok()) return status;
    status = RequireString(record, "status", index, &task.status);
    if (!status.ok()) return status;
    status = RequireTime(record, "scheduledAt", index, &task.scheduled_at_ms);
    if (!status.ok()) return status;
    status = RequireTime(record, "createdAt", index, &task.created_at_ms);
    if (!status.ok()) return status;
    status = RequireTime(record, "updatedAt", index, &task.updated_at_ms);
    if (!status.ok()) return status;

    task.after_seconds = record.get_int64("afterSeconds", 0);
    task.every_seconds = record.get_int64("everySeconds", 0);
    task.time = record.get_string("time");
    task.time_zone = record.get_string("timeZone");
    task.expression = record.get_string("expression");
    task.rrule = record.get_string("rrule");

    const Json* weekdays = record.find("weekdays");
    if (weekdays != nullptr && weekdays->is_array()) {
      for (const Json& day : weekdays->array()) {
        task.weekdays.push_back(static_cast<int>(day.as_int64(0)));
      }
    }
    const Json* target = record.find("target");
    if (target != nullptr && target->is_object()) {
      task.target_kind = target->get_string("kind");
      task.target_session_id = target->get_string("sessionId");
      // 域 v3：create 的形态随文件版本而定 —— v1/v2 的 cwd 是「指工作区的目录」，
      // v3 才有 destination（原版 storage.ts:legacyDirectoryOf）。
      const Json* create = target->find("create");
      if (create != nullptr && !create->is_null()) {
        Status create_status =
            ParseStoredCreate(*create, index, file_version < 3, &task.target_create);
        if (!create_status.ok()) return create_status;
      }
    }
    // 缺 target 字段的旧记录按原版 dsh-schedule/src/storage.ts:84-90 的规则补：
    //   savedTarget === undefined -> { kind: 'new_once', sessionId: defaultSessionId(record.id) }
    //   savedTarget.kind === 'new_once' 且缺 sessionId -> 同样补 defaultSessionId(record.id)
    // defaultSessionId 是 storage.ts:58-60 的稳定推导：
    //   SessionId(`session-schedule-${sha256(task id) hex}`)
    // 稳定是关键：读记录不写盘（原版注释「reads never allocate or persist a Session」），
    // 但每次读必须得到**同一个**预留 id，否则重启一次就换一个会话。
    // 已被旧版本用 "new" 默认值写进文件的记录：target 是显式落盘的，走上面分支，
    // 读回仍是 "new"——那是当时的选择，保留不动。
    if (task.target_kind.empty()) {
      task.target_kind = "new_once";
      task.target_session_id = LegacyDefaultSessionId(task.id);
    } else if (task.target_kind == "new_once" && task.target_session_id.empty()) {
      task.target_session_id = LegacyDefaultSessionId(task.id);
    }

    const Json* involved = record.find("involvedSessionIds");
    if (involved != nullptr && involved->is_array()) {
      for (const Json& session : involved->array()) {
        if (session.is_string()) task.involved_session_ids.push_back(session.as_string());
      }
    }
    // 原版 storage.ts:117：involvedSessionIds 缺失时按
    //   target.kind === 'new' ? [] : [target.sessionId]
    // 补。缺了它，任务变成 session 绑定后「哪些会话参与过」就空着，
    // 客户端的目标列表面板与变更通知都会漏掉这个会话。
    if (task.involved_session_ids.empty() && task.target_kind != "new" &&
        !task.target_session_id.empty()) {
      task.involved_session_ids.push_back(task.target_session_id);
    }
    if (task.id.empty()) {
      return Status::Error(ErrorCode::kParse,
                           "schedule record #" + std::to_string(index) + " has an empty id");
    }
    parsed.push_back(std::move(task));
    ++index;
  }

  const std::lock_guard<std::mutex> lock(mutex_);
  tasks_ = std::move(parsed);
  return Status();
}

// 已持锁的写盘：**调用方已持有 mutex_**，快照直接拷（不再加锁 → 不会重入）。
Status ScheduleStore::WriteLockedNoRelock() const {
  std::vector<Task> snapshot(tasks_);
  // 调用方持 mutex_：拷快照并领递增序号（同一把锁下，序号顺序 == 快照先后）。
  const std::uint64_t seq = ++snapshot_seq_;
  return WriteSnapshot(snapshot, seq);
}

// 锁外入口：取一次快照（这是 mutex_ 唯一的加锁点），再交给 WriteSnapshot。
Status ScheduleStore::WriteLocked() const {
  std::vector<Task> snapshot;
  std::uint64_t seq = 0;
  std::function<void()> before_write;
  {
    const std::lock_guard<std::mutex> lock(mutex_);
    snapshot = tasks_;
    seq = ++snapshot_seq_;
    before_write = write_before_write_hook_;
  }
  // 测试钩子：只在锁外调（钩子里可能回调本 store）。生产代码不设置，为空。
  if (before_write) before_write();
  // 注意：此处已放掉 mutex_。与持 mutex_ 的 WriteLockedNoRelock 并发时，靠序号
  // 判断谁新谁旧（见 WriteSnapshot），不会让旧快照覆盖新快照。
  return WriteSnapshot(snapshot, seq);
}

void ScheduleStore::SetWriteBeforeWriteHookForTest(std::function<void()> hook) {
  const std::lock_guard<std::mutex> lock(mutex_);
  write_before_write_hook_ = std::move(hook);
}

Status ScheduleStore::WriteSnapshot(const std::vector<Task>& snapshot,
                                   std::uint64_t snapshot_seq) const {
  // ---- 写盘串行化 + 旧快照跳过（P1）----
  //
  // 锁序：mutex_ → write_mu_。本函数不取 mutex_（纯 IO），所以持 write_mu_ 时不会
  // 再要 mutex_，不成环。WriteLocked() 已在进本函数前放掉 mutex_，所以它在等
  // write_mu_ 时不会挡住持 mutex_ 的写者；WriteLockedNoRelock 的调用方持 mutex_
  // 进本函数等 write_mu_，而 write_mu_ 的持有者（另一个写盘）不再需要 mutex_。
  //
  // 旧快照：snapshot_seq < last_write_seq_ 说明另一个写者已经用更新的快照写过/
  // 尝试写过（包括它先拿到 write_mu_ 的情形），此时直接跳过并返回成功 —— 文件里
  // 要么已是更新的状态，要么由那一次负责；绝不能拿旧快照覆盖它。
  std::lock_guard<std::mutex> write_lock(write_mu_);
  if (snapshot_seq < last_write_seq_) return Status();
  last_write_seq_ = snapshot_seq;

  // 只做序列化与写盘：不持 mutex_（1.9.21 审查高 #3 的连带项；现在由上面的 write_mu_ 串行化）。
  //
  // 原实现持 mutex_ 一路写文件：写盘是几毫秒到几十毫秒的系统调用，期间任何
  // 其它线程的 schedule/create、list、Find 以及 tick 全被挡住。而 Task 按值
  // 语义之后，快照与表之间已无共享，锁外写盘不会破坏"内存是权威"的语义：
  // 下一次成功写盘会把积压的变更一起写下去（见 scheduler.cc 的注释）。
  const std::string file_path = FilePath();
  JsonArray records;
  records.reserve(snapshot.size());
  for (const Task& task : snapshot) records.emplace_back(task.ToJson());
  JsonObject root;
  root.reserve(2);
  // 域 v3：写 3；读 1/2 照旧接受（旧行的 create 只有 cwd，见 ParseStoredCreate）。
  root.emplace_back("version", Json(std::int64_t{3}));
  root.emplace_back("tasks", Json(std::move(records)));
  const std::string text = Json(std::move(root)).dump();

  const fs::path target = FromUtf8(file_path);
  std::error_code ec;
  if (target.has_parent_path()) {
    fs::create_directories(target.parent_path(), ec);
    if (ec) {
      return Status::Error(ErrorCode::kIo,
                           "cannot create schedule directory: " + ec.message());
    }
  }

  fs::path temporary = target;
  temporary += ".tmp";
  {
    std::ofstream stream(temporary, std::ios::binary | std::ios::trunc);
    if (!stream) {
      return Status::Error(ErrorCode::kIo,
                           "cannot open temporary file: '" + ToUtf8(temporary) + "'");
    }
    stream.write(text.data(), static_cast<std::streamsize>(text.size()));
    stream.flush();
    if (!stream) {
      stream.close();
      std::error_code ignored;
      fs::remove(temporary, ignored);
      return Status::Error(ErrorCode::kIo,
                           "cannot write temporary file: '" + ToUtf8(temporary) + "'");
    }
    stream.close();
    if (stream.fail()) {
      std::error_code ignored;
      fs::remove(temporary, ignored);
      return Status::Error(ErrorCode::kIo,
                           "cannot flush temporary file: '" + ToUtf8(temporary) + "'");
    }
  }

  ec.clear();
  fs::rename(temporary, target, ec);
  if (ec) {
    // Windows 的 rename 不覆盖已存在文件：先删目标再改名。仅在必要时才删，
    // 这样常规路径上仍是单步原子替换。
    ec.clear();
    fs::remove(target, ec);
    ec.clear();
    fs::rename(temporary, target, ec);
    if (ec) {
      std::error_code ignored;
      fs::remove(temporary, ignored);
      return Status::Error(ErrorCode::kIo,
                           "cannot replace '" + file_path + "': " + ec.message());
    }
  }
  return Status();
}

Status ScheduleStore::Save() const {
  // 锁外调用：交给持锁版。WriteLocked() 里的 lock_guard 是 mutex_ 的**唯一**加锁点，
  // 这里再包一层就会重入非递归 mutex（std::system_error → terminate → 0xC0000409）。
  return WriteLocked();
}

std::vector<Task> ScheduleStore::All() const {
  const std::lock_guard<std::mutex> lock(mutex_);
  return tasks_;
}

std::vector<Task> ScheduleStore::Page(bool has_active_filter, bool active, int limit,
                                      int offset, int* out_total) const {
  // 锁内**只**做一件事：把 tasks_ 拷成快照（Task 是值类型，拷完与 tasks_ 全无关系）。
  // 筛选 / 排序 / 分页全部在锁外做：Page() 是最热的读取路径（schedule/list 每次列表
  // 刷新都调），稳定的 stable_sort 若占着 mutex_，会把唤醒线程的写路径一起堵住。
  std::vector<Task> snapshot;
  {
    const std::lock_guard<std::mutex> lock(mutex_);
    snapshot = tasks_;
  }
  std::vector<Task> selected;
  selected.reserve(snapshot.size());
  for (const Task& task : snapshot) {
    if (has_active_filter && (task.status == "active") != active) continue;
    selected.push_back(task);
  }
  std::stable_sort(selected.begin(), selected.end(), [](const Task& a, const Task& b) {
    const bool a_active = a.status == "active";
    const bool b_active = b.status == "active";
    if (a_active != b_active) return a_active;  // active 优先
    if (a.scheduled_at_ms != b.scheduled_at_ms) return a.scheduled_at_ms < b.scheduled_at_ms;
    return a.id < b.id;  // 同刻按 id 稳定，翻页不会重复/漏项
  });

  if (out_total != nullptr) *out_total = static_cast<int>(selected.size());

  const int start = offset > 0 ? offset : 0;
  if (start >= static_cast<int>(selected.size())) return {};
  const int available = static_cast<int>(selected.size()) - start;
  const int count = (limit > 0 && limit < available) ? limit : available;
  std::vector<Task> page;
  page.reserve(static_cast<std::size_t>(count));
  for (int i = 0; i < count; ++i) {
    page.push_back(selected[static_cast<std::size_t>(start + i)]);
  }
  return page;
}

std::optional<Task> ScheduleStore::Find(const std::string& id) const {
  const std::lock_guard<std::mutex> lock(mutex_);
  for (const Task& task : tasks_) {
    if (task.id == id) return task;  // 拷贝在锁内完成：返回后与 tasks_ 再无关系
  }
  return std::nullopt;
}

ScheduleStore::Snapshot ScheduleStore::CaptureSnapshot() const {
  const std::lock_guard<std::mutex> lock(mutex_);
  Snapshot snapshot;
  snapshot.tasks = tasks_;
  snapshot.home_dir = home_dir_;
  return snapshot;
}



Status ScheduleStore::Create(const Json& request, Task* out) {
  if (out == nullptr) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "Create requires a non-null out");
  }
  if (!request.is_object()) return Invalid("request is not an object");

  Task task;
  task.title = Trim(request.get_string("title"));
  if (task.title.empty()) return Invalid("title is empty");
  if (Utf8Length(task.title) > 120) return Invalid("title exceeds 120 characters");
  task.prompt = Trim(request.get_string("prompt"));
  if (task.prompt.empty()) return Invalid("prompt is empty");

  const Json* timing = request.find("timing");
  if (timing == nullptr || !timing->is_object()) return Invalid("timing is missing");
  task.kind = timing->get_string("kind");

  const std::int64_t now = NowMs();
  if (task.kind == "after") {
    task.after_seconds = timing->get_int64("after_seconds", 0);
    if (task.after_seconds <= 0) return Invalid("after_seconds must be positive");
    task.scheduled_at_ms = now + task.after_seconds * 1000;
  } else if (task.kind == "at") {
    const Json* at = timing->find("at");
    std::string text;
    if (at != nullptr && at->is_object()) {
      text = at->get_string("at");
    } else if (at != nullptr && at->is_string()) {
      text = at->as_string();  // 容错：客户端直接给字符串也认
    }
    if (text.empty()) return Invalid("at.at is missing");
    if (!ParseIsoMs(text, &task.scheduled_at_ms)) return Invalid("at.at is not RFC3339");
    if (task.scheduled_at_ms <= now) return Invalid("at.at is in the past");
  } else if (task.kind == "every") {
    task.every_seconds = timing->get_int64("every_seconds", 0);
    if (task.every_seconds <= 0) return Invalid("every_seconds must be positive");
    task.scheduled_at_ms = now + task.every_seconds * 1000;
  } else if (task.kind == "daily" || task.kind == "weekly") {
    const char* key = task.kind == "daily" ? "daily" : "weekly";
    const Json* detail = timing->find(key);
    if (detail == nullptr || !detail->is_object()) return Invalid(std::string(key) + " is missing");
    task.time = detail->get_string("time");
    int hour = 0;
    int minute = 0;
    if (!ParseClock(task.time, &hour, &minute)) return Invalid("time is not 'HH:MM'");
    task.time_zone = detail->get_string("timeZone");
    if (task.time_zone.empty()) return Invalid("timeZone is missing");
    int offset = 0;
    if (!ZoneOffsetMinutes(task.time_zone, &offset)) {
      return Invalid("unknown time zone '" + task.time_zone + "'");
    }
    if (task.kind == "daily") {
      task.scheduled_at_ms = NextDailyMs(hour, minute, offset, now);
    } else {
      const Json* weekdays = detail->find("weekdays");
      if (weekdays == nullptr || !weekdays->is_array() || weekdays->array().empty()) {
        return Invalid("weekdays is empty");
      }
      for (const Json& day : weekdays->array()) {
        const std::int64_t value = day.as_int64(0);
        if (value < 1 || value > 7) return Invalid("weekday out of range 1..7");
        task.weekdays.push_back(static_cast<int>(value));
      }
      task.scheduled_at_ms = NextWeeklyMs(task.weekdays, hour, minute, offset, now);
    }
  } else if (task.kind == "cron" || task.kind == "rrule") {
    // 本实现不建模 cron/rrule 的下一次推导；宁可明确拒绝，也不落一条永不触发的记录。
    return Status::Error(ErrorCode::kArgumentsInvalid,
                         "schedule/input-invalid: invalid_rule: unsupported timing kind '" +
                             task.kind + "'");
  } else {
    return Invalid("unknown timing kind '" + task.kind + "'");
  }

  Status status = ParseTarget(request.find("target"), &task.target_kind,
                              &task.target_session_id, &task.target_create,
                              &task.involved_session_ids, workspace_exists_);
  if (!status.ok()) return status;

  task.id = "schedule-" + RandomUuidV4();
  task.status = "active";
  task.created_at_ms = now;
  task.updated_at_ms = now;

  const std::lock_guard<std::mutex> lock(mutex_);
  tasks_.push_back(task);
  status = WriteLockedNoRelock();
  if (!status.ok()) {
    tasks_.pop_back();  // 落盘失败就回滚，内存与文件保持一致
    return status;
  }
  *out = task;
  return Status();
}

Status ScheduleStore::Edit(const Json& request, Json* result) {
  if (result == nullptr) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "Edit requires a non-null result");
  }
  if (!request.is_object()) return Invalid("request is not an object");

  const std::string id = request.get_string("id");
  if (id.empty()) return Invalid("id is missing");
  const std::string action = request.get_string("action");
  if (action != "update" && action != "delete") {
    return Invalid("action must be 'update' or 'delete'");
  }

  const std::lock_guard<std::mutex> lock(mutex_);
  std::size_t index = tasks_.size();
  for (std::size_t i = 0; i < tasks_.size(); ++i) {
    if (tasks_[i].id == id) {
      index = i;
      break;
    }
  }
  if (index == tasks_.size()) {
    // 契约规定「不存在」是值里的 code，不是 RemoteError。
    JsonObject missing;
    missing.reserve(2);
    missing.emplace_back("id", Json(id));
    missing.emplace_back("code", Json(std::string("schedule_not_found")));
    *result = Json(std::move(missing));
    return Status();
  }

  const Json* expected = request.find("expectedUpdatedAt");
  if (expected != nullptr && expected->is_string() && !expected->as_string().empty()) {
    if (expected->as_string() != FormatIsoMs(tasks_[index].updated_at_ms)) {
      return Status::Error(ErrorCode::kGatewayInternal,
                           "schedule_conflict: '" + id + "' was modified while editing");
    }
  }

  if (action == "delete") {
    Task removed = tasks_[index];
    tasks_.erase(tasks_.begin() + static_cast<std::ptrdiff_t>(index));
    Status status = WriteLockedNoRelock();
    if (!status.ok()) {
      tasks_.insert(tasks_.begin() + static_cast<std::ptrdiff_t>(index), std::move(removed));
      return status;
    }
    JsonObject deleted;
    deleted.reserve(2);
    deleted.emplace_back("id", Json(id));
    deleted.emplace_back("deleted", Json(true));
    *result = Json(std::move(deleted));
    return Status();
  }

  Task updated = tasks_[index];
  const Json* rrule = request.find("rrule");
  if (rrule != nullptr && !rrule->is_null()) {
    return Status::Error(ErrorCode::kArgumentsInvalid,
                         "schedule/input-invalid: invalid_rule: rrule editing is unsupported");
  }
  const Json* title = request.find("title");
  if (title != nullptr && !title->is_null()) {
    if (!title->is_string()) return Invalid("title is not a string");
    updated.title = Trim(title->as_string());
    if (updated.title.empty()) return Invalid("title is empty");
    if (Utf8Length(updated.title) > 120) return Invalid("title exceeds 120 characters");
  }
  const Json* prompt = request.find("prompt");
  if (prompt != nullptr && !prompt->is_null()) {
    if (!prompt->is_string()) return Invalid("prompt is not a string");
    updated.prompt = Trim(prompt->as_string());
    if (updated.prompt.empty()) return Invalid("prompt is empty");
  }
  const Json* target = request.find("target");
  if (target != nullptr && !target->is_null()) {
    // 原版 index.ts:183-188 的 involved()：新目标替换后，involvedSessionIds 是
    // 「旧集合 + 新目标的 sessionId」的并集（保持首次出现顺序），不是把旧集合丢掉。
    std::vector<std::string> replaced;
    Status status = ParseTarget(target, &updated.target_kind, &updated.target_session_id,
                                &updated.target_create, &replaced, workspace_exists_);
    if (!status.ok()) return status;
    for (const std::string& session : replaced) {
      if (std::find(updated.involved_session_ids.begin(), updated.involved_session_ids.end(),
                    session) == updated.involved_session_ids.end()) {
        updated.involved_session_ids.push_back(session);
      }
    }
  }
  const Json* active = request.find("active");
  if (active != nullptr && !active->is_null()) {
    if (!active->is_bool()) return Invalid("active is not a boolean");
    if (active->as_bool()) {
      // 从暂停恢复的任务可能已经错过了本来该触发的时刻，这里顺手补算。
      updated.status = "active";
      if (updated.scheduled_at_ms <= NowMs()) {
        updated.scheduled_at_ms = NextOccurrenceMs(updated, NowMs());
      }
    } else {
      updated.status = "paused";
    }
  }
  updated.updated_at_ms = NowMs();

  const Task previous = tasks_[index];
  tasks_[index] = updated;
  Status written = WriteLockedNoRelock();
  if (!written.ok()) {
    tasks_[index] = previous;  // 落盘失败就回滚，内存与文件保持一致
    return written;
  }
  *result = updated.ToJson();
  return Status();
}

std::vector<Task> ScheduleStore::DueTasks(std::int64_t now_ms) const {
  const std::lock_guard<std::mutex> lock(mutex_);
  std::vector<Task> due;
  for (const Task& task : tasks_) {
    if (task.status == "active" && task.scheduled_at_ms <= now_ms) {
      due.push_back(task);  // 值拷贝：返回后与 tasks_ 再无关系
    }
  }
  return due;
}

Status ScheduleStore::Advance(const std::string& id, std::int64_t now_ms) {
  const std::lock_guard<std::mutex> lock(mutex_);
  for (Task& task : tasks_) {
    if (task.id != id) continue;
    const Task previous = task;
    if (task.kind == "after" || task.kind == "at") {
      task.status = "ended";  // 一次性任务没有下一次
    } else {
      task.scheduled_at_ms = NextOccurrenceMs(task, now_ms);
    }
    task.updated_at_ms = now_ms;
    Status status = WriteLockedNoRelock();
    if (!status.ok()) task = previous;  // 落盘失败就回滚，内存与文件保持一致
    return status;
  }
  return Status::Error(ErrorCode::kNotFound, "schedule not found: '" + id + "'");
}

Status ScheduleStore::BindDeliveredSession(const std::string& id, const std::string& session_id) {
  if (session_id.empty()) return Invalid("BindDeliveredSession requires a session id");
  const std::lock_guard<std::mutex> lock(mutex_);
  for (Task& task : tasks_) {
    if (task.id != id) continue;
    // 幂等：只有 new_once 才固化。'session' 已经是终态，'new' 每次新建不该被绑定
    // （原版 runtime.ts:393 的 delivered() 同样只对 new_once 动手）。
    if (task.target_kind != "new_once") return Status();
    const Task previous = task;
    task.target_kind = "session";
    task.target_session_id = session_id;
    // involvedSessionIds 并集（原版 :395-397：非 'new' 时把本次投递的会话并进去，
    // 保持首次出现顺序）。
    if (std::find(task.involved_session_ids.begin(), task.involved_session_ids.end(),
                  session_id) == task.involved_session_ids.end()) {
      task.involved_session_ids.push_back(session_id);
    }
    // updatedAt 必须严格变大：原版 revisedAt 取 max(now, 旧值+1)，否则客户端按
    // updatedAt 做的增量刷新会漏掉这次变更（毫秒粒度下同一次投递很容易相等）。
    const std::int64_t now = NowMs();
    task.updated_at_ms = now > task.updated_at_ms ? now : task.updated_at_ms + 1;
    Status status = WriteLockedNoRelock();
    if (!status.ok()) task = previous;  // 落盘失败就回滚，内存不能领先于文件
    return status;
  }
  return Status::Error(ErrorCode::kNotFound, "schedule not found: '" + id + "'");
}

Status ScheduleStore::SetStatus(const std::string& id, const std::string& status) {
  if (status != "active" && status != "paused" && status != "ended") {
    return Invalid("status must be 'active', 'paused' or 'ended'");
  }
  const std::lock_guard<std::mutex> lock(mutex_);
  for (Task& task : tasks_) {
    if (task.id != id) continue;
    const Task previous = task;
    task.status = status;
    if (status == "active" && task.scheduled_at_ms <= NowMs()) {
      task.scheduled_at_ms = NextOccurrenceMs(task, NowMs());
    }
    task.updated_at_ms = NowMs();
    Status written = WriteLockedNoRelock();
    if (!written.ok()) task = previous;  // 同上，内存不能领先于文件
    return written;
  }
  return Status::Error(ErrorCode::kNotFound, "schedule not found: '" + id + "'");
}

void ScheduleStore::SetWorkspaceExists(std::function<bool(const std::string&)> exists) {
  workspace_exists_ = std::move(exists);
}

bool ScheduleStore::AdoptLegacyDirectoryTargets(
    const std::function<std::string(const std::string&)>& sole_main_directory) {
  // 原版 workspace-targets.ts:adoptWorkspaceTargets：逐条任务单独决定
  // （一个目录改不成不影响别的任务），只处理旧版本用目录指工作区的 new_once/new；
  // v3 写入的 directory 不参与（legacy_directory 只在读 v1/v2 时为 true）。
  if (!sole_main_directory) return false;
  std::vector<Task> snapshot;
  {
    const std::lock_guard<std::mutex> lock(mutex_);
    snapshot = tasks_;
  }
  std::vector<std::string> adopted;
  for (const Task& task : snapshot) {
    if (task.target_kind != "new_once" && task.target_kind != "new") continue;
    if (task.target_create.kind != CreateDestinationKind::directory) continue;
    if (!task.target_create.legacy_directory) continue;
    std::string workspace_id;
    try {
      workspace_id = sole_main_directory(task.target_create.cwd);
    } catch (...) {
      // 目录无法检查：保持原样，下次投递前再试（原版只记一条 warn）。
      continue;
    }
    if (workspace_id.empty()) continue;
    // 四元组：id / 新 workspaceId / agentPreset / 旧目录（末项用于并发校验）。
    adopted.push_back(task.id);
    adopted.push_back(workspace_id);
    adopted.push_back(task.target_create.agent_preset);
    adopted.push_back(task.target_create.cwd);
  }
  if (adopted.empty()) return false;
  {
    const std::lock_guard<std::mutex> lock(mutex_);
    for (std::size_t i = 0; i + 3 < adopted.size(); i += 4) {
      for (Task& candidate : tasks_) {
        if (candidate.id != adopted[i]) continue;
        // 只在目标仍是同一条旧目录时才改写：并发编辑换了目标就不动。
        if (candidate.target_create.kind != CreateDestinationKind::directory ||
            !candidate.target_create.legacy_directory ||
            candidate.target_create.cwd != adopted[i + 3]) {
          break;
        }
        CreateTarget next;
        next.kind = CreateDestinationKind::workspace;
        next.workspace_id = adopted[i + 1];
        next.agent_preset = adopted[i + 2];
        next.legacy_directory = false;
        candidate.target_create = next;
        // 原版不改 updatedAt：迁移只换目标的记录形态，不是用户编辑。
        break;
      }
    }
  }
  // 落盘失败也算成功返回：内存已是新形态，下一次成功写盘会带上它；
  // 事件由调用方发（原版 adoptTargets 的 finally 里 emitChanged）。
  WriteLocked();
  return true;
}

}  // namespace dsh::schedule
