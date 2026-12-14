// SPDX-License-Identifier: Apache-2.0
// include/dsh/net/bridge_forward.h —— 一元远程转发（手机 -> 电脑 LAN bridge）。
//
// 只做一件事：把一次 Typert 一元调用包装成 LAN bridge 的 POST /bridge/rpc，
// 拿回 {ok:true,value} 或 {ok:false,error}。协议以 notes/LAN-BRIDGE-WIRE.md §3
// 为准，字段名大小写敏感：
//
//   请求  {"rpcId":"<任意>","endpoint":"<ns>/<method>","args":{...}}
//   头    x-bridge-ticket / x-bridge-device / content-type: application/json
//   成功  {"ok":true,"value":{...},"rpcId":"<原样>"}
//   失败  200 + {"ok":false,"rpcId":"...","error":{"code":"...","message":"..."}}
//         401/403 + {"ok":false,"error":{...}}（ticket 无效 / endpoint 不在白名单）
//
// 刻意不做：不重试、不连接池、不缓存 ticket。一次调用一条连接（Connection: close），
// 因为桥接侧本来就按「一次一元调用一次」设计，复用带来的收益抵不过状态复杂度。
#pragma once

#include <cstdint>
#include <string>

#include "dsh/core/status.h"

namespace dsh {
namespace net {

/// 桥接对端与凭据（由设置层 bridge namespace 提供）。
struct BridgeEndpoint {
  /// 电脑侧局域网 IP 字面量或主机名。
  std::string host;
  std::uint16_t port = 0;
  /// 设备 id（配对时登记的那个，桥接侧用它找 peer）。
  std::string device_id;
  /// auth 换来的 ticket（有效期 15min，本层不刷新）。
  std::string ticket;
  /// 钉住的自签证书（PEM 路径）。桥接必须给：对端是自签叶子（CA:FALSE），
  /// 这张证书会被逐字节比对，不是当 CA 做链校验（见 net.h 的 ca_file）。
  std::string ca_file;
  /// TLS SNI / 证书主机名校验名；空表示用 host。
  /// 生产上 host 就是证书里的 IP SAN 所在，留空即可；探针/转发场景里
  /// 证书可能是发给域名而不是 127.0.0.1 的，那时用它压过 host。
  std::string tls_server_name;
  /// 是否走 TLS。默认 true；只有桥接降级到明文时才设 false（仅调试）。
  bool tls = true;
  /// 建连 + 整轮读写的总超时。
  int timeout_ms = 15000;
};

/// 执行一次一元远程转发。
/// @param endpoint 对端与凭据。
/// @param rpc_id 任意请求 id，原样回传（日志/对拍用）。
/// @param remote_endpoint 对端端点名，如 "session/list"。
/// @param args_json 参数对象的 JSON 文本（"{}" 表示空参数）。
/// @param value_json_out 成功时写入 value 的 JSON 文本（原样，不包装）。
/// @param error_out 失败时写入错误的 JSON 文本（{"code":...,"message":...}）；
///        也可以给 nullptr。
/// @returns 传输/协议层失败返回非 ok；**业务失败（ok:false）也返回非 ok**，
///          但 value_json_out 为空而 error_out 有内容，调用方据此区分。
Status BridgeInvoke(const BridgeEndpoint& endpoint, const std::string& rpc_id,
                    const std::string& remote_endpoint, const std::string& args_json,
                    std::string* value_json_out, std::string* error_out);

/// 组一次 /bridge/rpc 的请求体（暴露出来是为了让探针/单测能对拍报文，
/// 不必真起一条 TLS 连接）。
/// @param args_json 必须是**对象**的 JSON 文本；解析失败返回 kParse。
std::string BuildBridgeRpcBody(const std::string& rpc_id, const std::string& remote_endpoint,
                               const std::string& args_json, Status* out_status);

/// POST /bridge/import：把一段 jsonl 会话日志交给电脑侧，返回新会话 id。
///
/// 这一条是「把手机上的会话搬到电脑」的唯一入口：手机侧只负责把
/// SessionStore 里的**全部事件**序列化成一行一条的 jsonl（每行就是
/// session/messages 里那条 {type,seq,time,data} 的 dump），电脑侧用
/// lan-bridge/src/convert/phone-to-v4.js 的 phoneLogToV4Draft 把它翻成
/// desktop v4 会话。所以本函数对 log_text 只当不透明文本处理，不做任何
/// 解析——两端的语义翻译全在电脑侧那一个转换器里，避免出现两份口径。
///
/// 请求体：{"logText":"<jsonl>","cwd":"<dir>","sessionId":"<可选目标 id>","createdAt":<ms>}
/// 响应体：{"ok":true,"sessionId":"...","eventCount":N} 或 {"ok":false,"error":{...}}
/// 请求头与 /bridge/rpc 同一套：x-bridge-ticket / x-bridge-device。
///
/// @param endpoint 对端与凭据。
/// @param log_text 会话事件日志（每行一个事件的 JSON，行尾 '\n'）。
/// @param cwd 电脑侧工作目录（会写进 v4 会话 header）。
/// @param session_id 目标会话 id；空串表示让电脑侧自己起一个（"session-imported-..."）。
/// @param created_at_ms 会话创建时间（毫秒）。
/// @param session_id_out 成功时写入电脑侧落的会话 id。
/// @param event_count_out 成功时写入电脑侧 v4 会话的事件条数
///        （注意：它 = 3 条配置事件 + 转换器认得的手机事件，不等同于 log_text 行数）。
/// @param error_out 失败时写入 {"code","message"} 的 JSON 文本；可给 nullptr。
/// @returns 传输/协议层失败、401/403、以及电脑侧 ok:false 都返回非 ok，
///          调用方据 error_out 区分（与 BridgeInvoke 同一口径）。
Status BridgeImport(const BridgeEndpoint& endpoint, const std::string& log_text,
                    const std::string& cwd, const std::string& session_id,
                    std::int64_t created_at_ms, std::string* session_id_out,
                    int* event_count_out, std::string* error_out);

}  // namespace net
}  // namespace dsh
