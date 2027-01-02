// SPDX-License-Identifier: Apache-2.0
#include "dsh/session/store.h"

#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <filesystem>
#include <fstream>
#include <iterator>
#include <limits>
#include <system_error>
#include <utility>

namespace dsh {
namespace {

namespace fs = std::filesystem;

// UTF-8 字符串 -> path。MSVC 的 path::value_type 是 wchar_t，直接用窄串构造会按
// 当前 ANSI 代码页解释，中文 cwd 会变乱码；char8_t 源才明确按 UTF-8 转。
fs::path Utf8Path(std::string_view utf8) {
  return fs::path(std::u8string(reinterpret_cast<const char8_t*>(utf8.data()), utf8.size()));
}

// path -> UTF-8。对外一律用 UTF-8，避免上层在不同平台处理 wstring。

/// 读取偏移 `anchor-1` 处的一个字节，作为「文件未被重写」的哨兵。
/// 追加不会改变它；compaction 重写 / 截断 / 外部替换会改变它。
/// @returns 字节值 0..255；文件太短或打不开时返回 -1（调用方据此判增量失效）。
std::int64_t AnchorSentinel(const fs::path& file_path, std::int64_t anchor) {
  if (anchor <= 0) return -1;
  std::ifstream file(file_path, std::ios::in | std::ios::binary);
  if (!file) return -1;
  file.seekg(static_cast<std::streamoff>(anchor - 1));
  if (!file) return -1;
  char c = 0;
  if (!file.get(c)) return -1;
  return static_cast<std::int64_t>(static_cast<unsigned char>(c));
}
std::string PathUtf8(const fs::path& path) {
  const std::u8string s = path.u8string();
  return std::string(reinterpret_cast<const char*>(s.data()), s.size());
}

// Windows 设备名（CON/NUL/COM1…）即使带扩展名也会被当成设备打开，必须整名拒绝。
bool IsReservedDeviceName(std::string_view stem) {
  std::string upper(stem);
  std::transform(upper.begin(), upper.end(), upper.begin(), [](unsigned char c) {
    return static_cast<char>(c >= 'a' && c <= 'z' ? c - 'a' + 'A' : c);
  });
  if (upper == "CON" || upper == "PRN" || upper == "AUX" || upper == "NUL") return true;
  if (upper.size() == 4 && (upper.compare(0, 3, "COM") == 0 || upper.compare(0, 3, "LPT") == 0)) {
    return upper[3] >= '1' && upper[3] <= '9';
  }
  return false;
}

constexpr char kSuffix[] = ".jsonl";

/// 非负安全整数：原版 format.ts:168-174 要求 createdAt / delegationDepth 是
/// Number.isSafeInteger 且 >= 0，并且显式拒绝 -0（Object.is(v, -0) 检查）。
/// 本内核用 int64 承载，-0 在整数语义下就是 0，不需要单独判。
bool IsNonNegativeSafeInteger(const Json* value) {
  if (value == nullptr || !value->is_number()) return false;
  const double as_double = value->as_double();
  if (as_double < 0) return false;
  // 2^53：JS 的 Number.MAX_SAFE_INTEGER + 1；超出后 JSON 数字已无法无损表示整数。
  constexpr double kMaxSafeInteger = 9007199254740992.0;
  return as_double < kMaxSafeInteger;
}

/// 读一个可选字符串键：键不存在返回 true 且 out 保持空串；存在但不是字符串返回 false。
bool ReadOptionalString(const Json& object, std::string_view key, std::string* out,
                        bool* present) {
  const Json* value = object.find(key);
  if (value == nullptr) {
    out->clear();
    if (present != nullptr) *present = false;
    return true;
  }
  if (!value->is_string()) return false;
  *out = value->as_string();
  if (present != nullptr) *present = true;
  return true;
}

}  // namespace

Json SessionHeaderToJson(const SessionHeader& header) {
  // 键序逐字照 dsh-session-format-v1-to-v2/src/codec.ts:164-175（v4 codec 复用同一
  // 函数再把 version 改成 4，见 dsh-session-format-v3-to-v4/src/codec.ts:42-45）。
  // 可选字段为空串时整个键不写，对应原版的 `...(x === undefined ? {} : {x})`。
  JsonObject obj;
  obj.emplace_back("type", Json(std::string("session")));
  obj.emplace_back("version", Json(header.version));
  obj.emplace_back("id", Json(header.id));
  obj.emplace_back("createdAt", Json(header.created_at));
  if (!header.cwd.empty()) obj.emplace_back("cwd", Json(header.cwd));
  if (!header.parent_session.empty()) {
    obj.emplace_back("parentSession", Json(header.parent_session));
  }
  obj.emplace_back("isSeeded", Json(header.is_seeded));
  if (!header.origin.empty()) obj.emplace_back("origin", Json(header.origin));
  obj.emplace_back("delegationDepth", Json(header.delegation_depth));
  if (!header.agent_preset.empty()) {
    obj.emplace_back("agentPreset", Json(header.agent_preset));
  }
  return Json(std::move(obj));
}

bool LooksLikeSessionHeader(const Json& value) {
  if (!value.is_object()) return false;
  return value.get_string("type") == "session" && value.find("version") != nullptr;
}

bool SessionHeaderFromJson(const Json& value, SessionHeader* out) {
  if (out == nullptr || !value.is_object()) return false;

  // required 键：原版 format.ts:96 `HEADER_REQUIRED_KEYS`。
  const Json* type = value.find("type");
  if (type == nullptr || !type->is_string() || type->as_string() != "session") return false;
  const Json* version = value.find("version");
  if (version == nullptr || !version->is_number()) return false;
  const Json* id = value.find("id");
  if (id == nullptr || !id->is_string()) return false;
  const Json* created_at = value.find("createdAt");
  if (!IsNonNegativeSafeInteger(created_at)) return false;
  const Json* is_seeded = value.find("isSeeded");
  if (is_seeded == nullptr || !is_seeded->is_bool()) return false;
  const Json* delegation_depth = value.find("delegationDepth");
  if (!IsNonNegativeSafeInteger(delegation_depth)) return false;

  SessionHeader header;
  header.version = version->as_int64();
  header.id = id->as_string();
  header.created_at = created_at->as_int64();
  header.is_seeded = is_seeded->as_bool(false);
  header.delegation_depth = delegation_depth->as_int64();

  // optional 键：原版 format.ts:97 `HEADER_OPTIONAL_KEYS`。类型不对就整条判非法
  // （原版 format.ts:175-184 同样是类型不符即 false），但未知键**不**判非法 ——
  // 见 header.h 注释里的第 2 条放宽理由。
  if (!ReadOptionalString(value, "cwd", &header.cwd, nullptr)) return false;
  if (!ReadOptionalString(value, "parentSession", &header.parent_session, nullptr)) {
    return false;
  }
  if (!ReadOptionalString(value, "agentPreset", &header.agent_preset, nullptr)) return false;
  bool has_origin = false;
  if (!ReadOptionalString(value, "origin", &header.origin, &has_origin)) return false;
  // 原版 rc2 dsh-session/src/validation.ts:46-48：origin 存在时取值只能是
  // "subagent" / "side" / "rewind"，别的值判非法（不是「当没写」，原版就是
  // 拒绝这份 header）。rc2 types.ts:131-139 的 SessionOrigin 三值说明：
  //   subagent = 子智能体子级；side = 由另一会话分出的侧会话；
  //   rewind = 撤回消息后顶替源会话的子级（它在侧栏里当普通会话列出与使用）。
  if (has_origin && header.origin != "subagent" && header.origin != "side" &&
      header.origin != "rewind") {
    return false;
  }

  *out = std::move(header);
  return true;
}

std::string SessionStore::SanitizeCwd(std::string_view cwd) {
  // 原版把 "G:\proj\x" 这类路径塞进一个目录名里，所以分隔符与盘符冒号都换下划线。
  // 反斜杠必须处理：Windows 上它既是分隔符，也是不能出现在文件名里的字符。
  std::string out;
  out.reserve(cwd.size());
  for (const char c : cwd) {
    switch (c) {
      case '\\':
      case '/':
      case ':':
        out.push_back('_');
        break;
      default:
        out.push_back(c);
        break;
    }
  }
  // 尾部下划线是分隔符残留，削掉让目录名好看些；全削光时留一个占位符。
  while (!out.empty() && out.back() == '_') out.pop_back();
  if (out.empty()) out = "_";
  return out;
}

bool SessionStore::IsValidSessionId(std::string_view session_id) {
  // 空名无法落盘；过长的名字在 Windows 上会撞 MAX_PATH，直接当非法。
  if (session_id.empty() || session_id.size() > 128) return false;
  for (const char c : session_id) {
    const unsigned char u = static_cast<unsigned char>(c);
    // 控制字符、路径分隔符、Windows 保留字符与冒号一律拒绝：前四者同时构成目录穿越面。
    if (u < 0x20 || u == 0x7f) return false;
    switch (c) {
      case '/':
      case '\\':
      case ':':
      case '*':
      case '?':
      case '"':
      case '<':
      case '>':
      case '|':
        return false;
      default:
        break;
    }
  }
  // "." / ".." 以及任何含 ".." 的片段都可能跳目录，虽已被分隔符挡住，仍显式拦一道。
  if (session_id == "." || session_id == "..") return false;
  if (session_id.find("..") != std::string_view::npos) return false;
  // Windows 会静默吃掉名字末尾的空格和点，导致 id 与实际文件不符。
  if (session_id.back() == ' ' || session_id.back() == '.') return false;
  return !IsReservedDeviceName(session_id);
}

SessionStore::SessionStore(std::string home_dir) : dir_(std::move(home_dir)) {}

SessionStore::SessionStore(std::string dsh_home, std::string_view cwd) {
  // 目录布局与原版一致：<home>/sessions/--<消毒 cwd>--。两边各两个下划线，
  // 让目录名在列表里一眼看出是路径编码而不是普通名字。
  dir_ = std::move(dsh_home);
  while (!dir_.empty() && (dir_.back() == '/' || dir_.back() == '\\')) dir_.pop_back();
  dir_ += "/sessions/--";
  dir_ += SanitizeCwd(cwd);
  dir_ += "--";
}

std::string SessionStore::FilePath(const std::string& session_id) const {
  std::string path = dir_;
  if (!path.empty() && path.back() != '/' && path.back() != '\\') path.push_back('/');
  path += session_id;
  path += kSuffix;
  return path;
}

Status SessionStore::Append(const std::string& session_id, const Json& event) {
  if (!IsValidSessionId(session_id)) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "非法的 session id: " + session_id);
  }
  const fs::path dir_path = Utf8Path(dir_);
  std::error_code ec;
  fs::create_directories(dir_path, ec);
  // create_directories 在"已存在"时不报错；其余失败仍可能留下可写目录，故复查一次。
  if (ec && !fs::is_directory(dir_path, ec)) {
    return Status::Error(ErrorCode::kIo, "创建会话目录失败: " + dir_ + ": " + ec.message());
  }

  // 整行序列化完再一次写出：中途不做部分 flush，减少别的读者看到半行的窗口。
  std::string line = event.dump();
  line.push_back('\n');

  std::lock_guard<std::mutex> lock(mu_);
  const std::string path = FilePath(session_id);
  std::ofstream file(Utf8Path(path), std::ios::out | std::ios::app | std::ios::binary);
  if (!file) {
    return Status::Error(ErrorCode::kIo, "打开会话日志失败: " + path);
  }
  file.write(line.data(), static_cast<std::streamsize>(line.size()));
  file.flush();
  if (!file) {
    // 不 fsync：和原版一致，靠操作系统回写；断电最多丢尾部若干条，不影响已有记录。
    return Status::Error(ErrorCode::kIo, "写入会话日志失败: " + path);
  }
  return Status();
}

Status SessionStore::ReadAll(const std::string& session_id, std::vector<Json>* out) {
  std::size_t ignored = 0;
  return ReadAll(session_id, out, &ignored);
}

Status SessionStore::ReadAll(const std::string& session_id, std::vector<Json>* out,
                             std::size_t* bad_lines) {
  return ReadLog(session_id, out, bad_lines, nullptr, nullptr);
}

Status SessionStore::ReadLog(const std::string& session_id, std::vector<Json>* out,
                             std::size_t* bad_lines, SessionHeader* header,
                             bool* has_header) {
  if (out == nullptr) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "out 不能为空");
  }
  if (!IsValidSessionId(session_id)) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "非法的 session id: " + session_id);
  }
  const std::string path = FilePath(session_id);
  const fs::path file_path = Utf8Path(path);

  std::error_code ec;
  if (!fs::is_regular_file(file_path, ec)) {
    // 文件不存在是"会话不存在"，不是 IO 故障；上层据此回 session/not-found。
    return Status::Error(ErrorCode::kSessionNotFound, "会话日志不存在: " + path);
  }

  // ---- 锁纪律（1.9.46 回归）：SessionStore::mu_ 只护「取字节快照」，**JSON 解析放锁外** ----
  //
  // mu_ 是进程内所有会话共用的一把锁：Append 也取它。而调用 ReadAll 的线程往往还持着
  // Engine::mu_（AppendEvent、MaybeGenerateSessionTitle:3249-3256 每次 user/message 后
  // 都在 mu_ 内读整份日志、RunPrompt 等）。持着 store 锁逐行 Json::Parse 一个很大的旧会话
  // 日志，会把别的会话的 Append 卡在 store 锁上，而那个 Append 又握着 Engine::mu_ ——
  // 所有 RPC / session/follow 一起停摆：用户看到的就是「切回主页后旧会话点不开 / app 卡死」。
  // 锁序本身不是 ABBA（store 是叶子锁），问题是临界区太长。
  //
  // 现在锁内只把文件字节读成内存快照（纯拷贝/页缓存），逐行解析在锁外做。快照语义不变：
  // 写入方 Append 只在锁内整行追加，所以快照里不会出现别的线程写了一半的行。
  std::string bytes;
  bool read_failed = false;
  {
    std::lock_guard<std::mutex> lock(mu_);
    std::ifstream file(file_path, std::ios::in | std::ios::binary);
    if (!file) {
      return Status::Error(ErrorCode::kIo, "打开会话日志失败: " + path);
    }
    bytes.assign(std::istreambuf_iterator<char>(file),
                 std::istreambuf_iterator<char>());
    read_failed = file.bad();
  }

  std::vector<Json> events;
  std::size_t bad = 0;
  bool first_line = true;
  bool seen_header = false;
  SessionHeader parsed_header;
  // 等价 std::getline 的切行：'\n' 分隔，文件末尾没有换行的残行也算一行（交给解析器判坏）。
  std::size_t line_pos = 0;
  while (line_pos < bytes.size()) {
    const std::size_t nl = bytes.find('\n', line_pos);
    const std::size_t line_end = nl == std::string::npos ? bytes.size() : nl;
    std::string_view line(bytes.data() + line_pos, line_end - line_pos);
    line_pos = nl == std::string::npos ? bytes.size() : nl + 1;
    // 只去掉 CR：行内其它字节原样交给解析器，别替它猜编码。
    if (!line.empty() && line.back() == '\r') line.remove_suffix(1);
    if (line.empty()) continue;  // 空行通常是截断留下的，不算坏数据
    Json value;
    const Status parsed = Json::Parse(line, &value);
    if (!parsed.ok()) {
      ++bad;  // 单行坏了就丢这一行：日志是追加写的，前面的记录仍然可信
      first_line = false;
      continue;
    }
    // ---- 首行 header 的识别（这是 task-67 引入的全部读侧改动）----
    //
    // 原版的位置：header 是**独立的第一条记录**，不是事件（format.ts:79-82、:313-324
    // 的 eventLines 只序列化事件）。所以读事件流时必须把它摘掉，否则它会带着
    // type:"session" 流进 SessionEventFromJson，被当成一条 seq=0 的未知事件：
    //   * EventFolder::Apply 会把 cursor_ 顶成 0，第一条真实事件若也是 seq 0 就被当成
    //     「重放」整条丢掉（Apply 的 seq <= cursor_ 判定，events.cc:119）；
    //   * RebuildHistoryFromEvents 虽然会跳过非表面事件，但 cursor/seq 锚点已经偏了。
    //
    // 判据用 LooksLikeSessionHeader（type==="session" 且有 version），不是
    // SessionHeaderFromJson：一条字段不全的 header 必须仍然被摘掉，不能降级成事件。
    //
    // **兼容旧日志**（硬要求）：只有「第一条成功解析的行」才做这个判定。旧内核写的
    // 日志首行是事件（type 是 turn/start 之类），看起来不像 header，于是原样进事件流，
    // 与改动前逐字节一致。单条坏行不会让 header 判定跑到第二行上去 —— first_line
    // 在解析失败时已经置 false。
    if (first_line) {
      first_line = false;
      if (LooksLikeSessionHeader(value)) {
        seen_header = true;
        if (!SessionHeaderFromJson(value, &parsed_header)) {
          // 形状像 header 但字段不合法（比如 createdAt 是负数）：不把它当事件，
          // 也不把整个文件判成损坏 —— 旧内核或将来版本写坏的 header 不该让
          // 用户的会话从列表里消失。header 用默认值（id 由调用方补）。
          parsed_header = SessionHeader();
        }
        continue;
      }
    }
    events.push_back(std::move(value));
  }
  // 读失败（不是 EOF）才算 IO 错；已解析的事件仍交出去，避免整段历史一起丢。
  // （read_failed 是上面持锁取字节快照时记下的 file.bad()；解析在锁外。）
  out->insert(out->end(), std::make_move_iterator(events.begin()),
              std::make_move_iterator(events.end()));
  if (bad_lines != nullptr) *bad_lines = bad;
  if (header != nullptr) *header = std::move(parsed_header);
  if (has_header != nullptr) *has_header = seen_header;
  if (read_failed) {
    return Status::Error(ErrorCode::kIo, "读取会话日志失败: " + path);
  }
  return Status();
}

/// 文件指纹：大小 + 最后写时间（纳秒，取不到则用秒）。
///
/// 为什么用这两项：日志是**追加**写的，正常情况下 offset 续读就够；但 compaction
/// 会重写/截断文件，外部工具也可能替换它。此时「大小变小」或「mtime 变化」都能
/// 立刻发现，从而放弃增量、整份重读 —— 宁可多读一次，也绝不用旧文本。
Status SessionStore::Cursor(const std::string& session_id, ReadCursor* out) {
  if (out == nullptr) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "out 不能为空");
  }
  if (!IsValidSessionId(session_id)) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "非法的 session id: " + session_id);
  }
  const std::string path = FilePath(session_id);
  const fs::path file_path = Utf8Path(path);
  std::error_code ec;
  if (!fs::is_regular_file(file_path, ec)) {
    return Status::Error(ErrorCode::kSessionNotFound, "会话日志不存在: " + path);
  }
  const std::uintmax_t size = fs::file_size(file_path, ec);
  if (ec) {
    return Status::Error(ErrorCode::kIo, "读取会话日志大小失败: " + path);
  }
  const auto mtime = fs::last_write_time(file_path, ec);
  (void)mtime;
  out->offset = static_cast<std::int64_t>(size);
  out->signature = 0;  // 由 ReadFrom 在消费后按「锚点处哨兵」重写
  return Status();
}

Status SessionStore::ReadFrom(const std::string& session_id, const ReadCursor& from,
                              std::vector<Json>* out, std::size_t* bad_lines,
                              ReadCursor* next, bool* restarted) {
  if (out == nullptr || next == nullptr) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "out/next 不能为空");
  }
  ReadCursor current;
  const Status cursor_status = Cursor(session_id, &current);
  if (!cursor_status.ok()) return cursor_status;

  // 增量前提（见 store.h 的 ReadCursor 注释）：
  //   * offset 落在 [0, size]（文件没变小 -> 没被截断）；
  //   * offset 处的**哨兵字节**与调用方保存的一致（文件没被重写/替换）。
  // 追加不会改变 offset 之前的字节，所以正常追加**始终命中**；
  // 只有 compaction 重写、截断、外部替换才会让前提失效，走整份重读。
  // 无锚点（offset==0 且没有哨兵）= 首次读，按整份重读处理（restarted=true），
  // 让调用方明确知道「这一轮是全量」。
  bool can_increment = from.offset > 0 && from.offset <= current.offset;
  if (can_increment) {
    const std::int64_t sentinel = AnchorSentinel(Utf8Path(FilePath(session_id)), from.offset);
    if (sentinel < 0 || sentinel != from.signature) can_increment = false;
  }
  if (!can_increment) {
    const Status read = ReadAll(session_id, out, bad_lines);
    if (!read.ok()) return read;
    *next = current;
    // **整份重读分支同样要写哨兵**，否则下一轮会拿 signature=0 去比对、
    // 永远判失效 —— 那样增量永不命中（这正是它最初被误判的原因）。
    next->signature = next->offset > 0
                          ? AnchorSentinel(Utf8Path(FilePath(session_id)), next->offset)
                          : 0;
    if (next->signature < 0) next->signature = 0;
    if (restarted != nullptr) *restarted = true;
    return Status();
  }

  const std::string path = FilePath(session_id);
  const fs::path file_path = Utf8Path(path);
  // 与 ReadLog 同一把锁纪律：锁内只取「从 from.offset 到文件尾」的字节快照，
  // 逐行 Json::Parse 放到锁外（避免长时间占着 SessionStore::mu_ 把别的会话 Append 卡住）。
  std::string bytes;
  bool read_failed = false;
  {
    std::lock_guard<std::mutex> lock(mu_);
    std::ifstream file(file_path, std::ios::in | std::ios::binary);
    if (!file) return Status::Error(ErrorCode::kIo, "打开会话日志失败: " + path);

    // 从 offset 开始读。注意：offset 是「上一轮已经消费完的字节数」，正常情况下它
    // 正好落在某个 '\n' 之后（见下面对齐修正）。
    if (from.offset > 0) {
      file.seekg(static_cast<std::streamoff>(from.offset));
      if (!file) return Status::Error(ErrorCode::kIo, "定位会话日志失败: " + path);
    }
    bytes.assign(std::istreambuf_iterator<char>(file),
                 std::istreambuf_iterator<char>());
    read_failed = file.bad();
  }

  std::size_t bad = 0;
  // 最后一条**完整行**（以 '\n' 结束）之后的字节偏移；初值 = 起点（还没有新行）。
  //
  // 为什么要显式跟踪而不是循环后取 tellg：文件末尾可能是**写了一半的行**（没换行），
  // getline 会把它读成一行但并未被 '\n' 终结。若把 offset 记到文件末尾，下一次续读
  // 就会从这条半行中间开始，把它错切成两条垃圾。
  std::int64_t last_complete_line_end = from.offset;
  std::int64_t line_start = from.offset;
  // 等价 std::getline 的切行（'\n' 分隔；末尾无换行的残行也算一行）。
  std::size_t line_pos = 0;
  while (line_pos < bytes.size()) {
    const std::size_t nl = bytes.find('\n', line_pos);
    const std::size_t line_end_in_buf = nl == std::string::npos ? bytes.size() : nl;
    std::string_view line(bytes.data() + line_pos, line_end_in_buf - line_pos);
    line_pos = nl == std::string::npos ? bytes.size() : nl + 1;
    // 本行在文件里的结束偏移：以 '\n' 结尾时 getline 已消费掉它；
    // 文件最后一行没有 '\n' 时 getline 只消费到文件末尾。
    const std::int64_t line_bytes = static_cast<std::int64_t>(line.size());
    const std::int64_t line_end_full = line_start + line_bytes + 1;  // +1 = 假设有 '\n'
    const bool has_newline = line_end_full <= current.offset;
    const std::int64_t line_end = has_newline ? line_end_full : line_start + line_bytes;
    if (has_newline) last_complete_line_end = line_end;
    line_start = line_end;

    if (!line.empty() && line.back() == '\r') line.remove_suffix(1);
    if (line.empty()) continue;
    Json value;
    const Status parsed = Json::Parse(line, &value);
    if (!parsed.ok()) {
      ++bad;
      continue;
    }
    // 首行 header：增量读时不会遇到（header 在 offset 0 处、上一轮已消费）。
    // 但为稳妥仍按同一判据摘掉，避免「从头整份读」与「增量读」出现语义分叉。
    if (LooksLikeSessionHeader(value)) continue;
    out->push_back(std::move(value));
  }
  if (bad_lines != nullptr) *bad_lines += bad;

  next->offset = last_complete_line_end;
  // 哨兵：offset-1 处那个字节（日志行以 '\n' 结尾，通常就是 '\n'）。
  // 追加不改它，重写/截断会改它 —— 这就是增量是否仍可信的判据。
  next->signature = next->offset > 0 ? AnchorSentinel(file_path, next->offset) : 0;
  if (next->signature < 0) next->signature = 0;
  if (read_failed) {
    return Status::Error(ErrorCode::kIo, "读取会话日志失败: " + path);
  }
  if (restarted != nullptr) *restarted = false;
  return Status();
}

Status SessionStore::ReadHeader(const std::string& session_id, SessionHeader* header,
                                bool* has_header) {
  if (header == nullptr || has_header == nullptr) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "header/has_header 不能为空");
  }
  *has_header = false;
  if (!IsValidSessionId(session_id)) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "非法的 session id: " + session_id);
  }
  const std::string path = FilePath(session_id);
  const fs::path file_path = Utf8Path(path);
  std::error_code ec;
  if (!fs::is_regular_file(file_path, ec)) {
    return Status::Error(ErrorCode::kSessionNotFound, "会话日志不存在: " + path);
  }

  std::lock_guard<std::mutex> lock(mu_);
  std::ifstream file(file_path, std::ios::in | std::ios::binary);
  if (!file) {
    return Status::Error(ErrorCode::kIo, "打开会话日志失败: " + path);
  }
  // 只读一行：原版 list/stat 也「只选并转换 header，不读事件行」（README.zh.md:87）。
  std::string line;
  while (std::getline(file, line)) {
    if (!line.empty() && line.back() == '\r') line.pop_back();
    if (line.empty()) continue;
    Json value;
    if (!Json::Parse(line, &value).ok()) {
      // 首行坏了：这不是 header。当作旧日志处理，把选择权交给事件读路径。
      return Status();
    }
    if (!LooksLikeSessionHeader(value)) return Status();
    *has_header = SessionHeaderFromJson(value, header);
    return Status();
  }
  return Status();
}

Status SessionStore::EnsureHeader(const std::string& session_id,
                                  const SessionHeader& header) {
  if (!IsValidSessionId(session_id)) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "非法的 session id: " + session_id);
  }
  const fs::path dir_path = Utf8Path(dir_);
  std::error_code ec;
  fs::create_directories(dir_path, ec);
  if (ec && !fs::is_directory(dir_path, ec)) {
    return Status::Error(ErrorCode::kIo, "创建会话目录失败: " + dir_ + ": " + ec.message());
  }

  std::lock_guard<std::mutex> lock(mu_);
  const std::string path = FilePath(session_id);
  const fs::path file_path = Utf8Path(path);

  // 文件已存在且非空 ⇒ 已经有内容（旧格式日志或已经写过 header），一个字节都不动。
  //
  // 为什么不去检测「有没有 header 再补」：向旧日志头部插入 header 必须整文件重写，
  // 中途崩溃就把用户历史弄坏。旧日志保持旧格式、由 ReadAll 兼容，是唯一不冒数据
  // 风险的选择（task-57 的教训：为了「规范」去改旧数据 = 用户历史消失）。
  std::error_code size_ec;
  const auto size = fs::file_size(file_path, size_ec);
  if (!size_ec && size > 0) return Status();

  std::ofstream file(file_path, std::ios::out | std::ios::app | std::ios::binary);
  if (!file) {
    return Status::Error(ErrorCode::kIo, "打开会话日志失败: " + path);
  }
  std::string line = SessionHeaderToJson(header).dump();
  line.push_back('\n');
  file.write(line.data(), static_cast<std::streamsize>(line.size()));
  file.flush();
  if (!file) {
    return Status::Error(ErrorCode::kIo, "写入会话头失败: " + path);
  }
  return Status();
}

Status SessionStore::List(std::vector<std::string>* out) {
  if (out == nullptr) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "out 不能为空");
  }
  out->clear();
  const fs::path dir_path = Utf8Path(dir_);
  std::error_code ec;
  if (!fs::is_directory(dir_path, ec)) {
    return Status();  // 还没有任何会话：空列表，不是错误
  }
  for (fs::directory_iterator it(dir_path, ec), end; it != end; it.increment(ec)) {
    if (ec) break;  // 枚举中途出错就交出已收集到的部分
    const fs::path& entry = it->path();
    std::error_code type_ec;
    if (!fs::is_regular_file(entry, type_ec)) continue;
    const std::string name = PathUtf8(entry.filename());
    if (!name.ends_with(kSuffix)) continue;
    const std::string id = name.substr(0, name.size() - (sizeof(kSuffix) - 1));
    // 目录里的陈旧/临时文件不该出现在会话列表里，按同一套规则复核。
    if (!IsValidSessionId(id)) continue;
    out->push_back(id);
  }
  if (ec) {
    return Status::Error(ErrorCode::kIo, "枚举会话目录失败: " + dir_ + ": " + ec.message());
  }
  std::sort(out->begin(), out->end());
  return Status();
}

}  // namespace dsh