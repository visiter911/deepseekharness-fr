// SPDX-License-Identifier: Apache-2.0
// src/session/include/dsh/session/store.h —— 会话存储：一个会话一个 JSONL 追加日志。
//
// 为什么是追加日志而不是整文件重写：一次对话会落几百上千条事件，每条都重写整个文件
// 是 O(n^2) 的写放大；追加写只付一条记录的代价，进程崩掉时最多丢最后半行。
// 为什么不做逐条 fsync：原版也不做。每条事件一次 fsync 会把落盘延迟从微秒抬到毫秒，
// 对话吞吐掉一个数量级；代价是断电可能丢最后几条。坏行由 ReadAll 跳过，不会拖垮恢复。
//
// 目录布局（与原版一致）：<home>/sessions/--<cwd 消毒后>--/<session_id>.jsonl
// 消毒规则见 SanitizeCwd：把 \ / : 换成 _，再削掉尾部下划线。
#pragma once

#include <cstddef>
#include <cstdint>
#include <mutex>
#include <string>
#include <string_view>
#include <vector>

#include "dsh/core/json.h"
#include "dsh/core/status.h"
// 会话头（JSONL 首行）：结构、序列化与校验都在 dsh/session/header.h，
// store 与 events 共用那一份定义，避免两处各写一套字段。
#include "dsh/session/header.h"

namespace dsh {

/// 单会话目录下的 JSONL 事件日志。
///
/// 线程安全：Append 内部加锁，同一实例可被多线程并发追加（单进程内串行化，
/// 保证一行的 write 不被别的线程切开）。跨进程并发追加不在保证范围内，见 store.cc。
class SessionStore final {
 public:
  /// 直接指定会话目录，即 "$DSH_HOME/sessions/--<cwd>--"。
  explicit SessionStore(std::string home_dir);

  /// 由 DSH home 与工作目录拼出会话目录；目录不存在不算错，Append 时创建。
  SessionStore(std::string dsh_home, std::string_view cwd);

  SessionStore(const SessionStore&) = delete;
  SessionStore& operator=(const SessionStore&) = delete;

  /// 追加一条事件。写入单行（事件文本 + '\n'），不重写已有内容。
  /// @returns 失败时 code 为 kArgumentsInvalid（session_id 不安全）或 kIo。
  Status Append(const std::string& session_id, const Json& event);

  /// 确保日志首行是 header 行：文件不存在或为空时写入 header，其余情况**一个字节都不动**。
  ///
  /// 为什么是「确保」而不是「创建」：本内核的会话是**延迟实体化**的（原版同语义，
  /// dsh-session-persistence-jsonl/README.zh.md:77：create 不写盘，首次 append 才发布
  /// header + 首批）。Engine 只在第一条内容事件落盘时调本函数，空白会话仍然不产生文件。
  ///
  /// 兼容性：文件已存在（旧内核写的纯事件行日志）时**绝不补写/重写**。向旧日志头部
  /// 插入 header 需要整文件重写，一旦中途崩溃就把用户历史弄坏；宁可让它保持无 header
  /// 的「旧格式」，读侧本来就兼容（见 ReadAll 的跳过逻辑）。
  /// @returns 失败时 code 为 kArgumentsInvalid（session_id 不安全）或 kIo。
  Status EnsureHeader(const std::string& session_id, const SessionHeader& header);

  /// 只读首行 header，**不读事件正文**（原版 list/stat 也是这样：README.zh.md:87）。
  /// @param has_header 输出：false 表示这是没有 header 的旧日志（不是错误）。
  /// @returns 文件不存在时 code=kSessionNotFound；打开/读失败 code=kIo。
  Status ReadHeader(const std::string& session_id, SessionHeader* header, bool* has_header);

  /// 读出全部事件，按写入顺序。
  /// 单行解析失败只跳过该行并继续，整体仍返回成功。
  /// 首行若是一条合法 header 行，**不当作事件返回**（header 不是事件、不占 seq）。
  /// @returns 文件不存在时 code=kSessionNotFound；打开/读失败 code=kIo。
  Status ReadAll(const std::string& session_id, std::vector<Json>* out);

  /// 同上，额外给出被跳过的坏行数（便于上层写日志/告警）。
  Status ReadAll(const std::string& session_id, std::vector<Json>* out,
                 std::size_t* bad_lines);

  /// 与 ReadAll 相同，但额外交出 header（没有 header 的旧日志：has_header=false、
  /// header 保持默认值）。Engine::LoadSessions 用它一次读完 cwd + 血缘 + 事件，
  /// 避免「先 ReadHeader 再 ReadAll」把文件打开两遍。
  Status ReadLog(const std::string& session_id, std::vector<Json>* out,
                 std::size_t* bad_lines, SessionHeader* header, bool* has_header);

  /// 列出目录下所有 session id（去掉 .jsonl 后缀，字典序，已过滤非法文件名）。
  /// 目录尚不存在时返回成功且为空——"没有会话"不是错误。
  Status List(std::vector<std::string>* out);

  /// @returns 会话目录（UTF-8，不带结尾分隔符）。
  const std::string& dir() const noexcept { return dir_; }

  /// cwd -> 目录名片段：\ / : 一律换成 _，去掉尾部 _；空 cwd 落到 "_"。
  static std::string SanitizeCwd(std::string_view cwd);

  /// session_id 是否可安全当文件名用（防目录穿越与 Windows 非法名）。
  static bool IsValidSessionId(std::string_view session_id);

 private:
  /// 拼出 "<dir>/<session_id>.jsonl"。
  std::string FilePath(const std::string& session_id) const;

  std::string dir_;  ///< 已消毒的会话目录
  std::mutex mu_;    ///< 串行化同进程内的追加，避免两行交错
};

}  // namespace dsh
