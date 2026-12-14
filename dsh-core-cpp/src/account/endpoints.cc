// SPDX-License-Identifier: Apache-2.0
// src/account/endpoints.cc —— account/* 端点组（**占位实现**，不含任何登录流程）。
//
// 为什么是占位而不是真实现（用户已明确的部署前提：账号设置先不预置、不留登录）：
//   原版的账号服务 @deepseek-ai/dsh-deepseek-account 是 **DeepSeek 公司云服务的客户端**：
//   OAuth PKCE 换票（index.ts:683-773）、platform 侧 /auth-api 与 /api 的 HTTP 请求
//   （protocol.ts:95-182）、本地凭据库（dsh-credentials）、平台页面嵌入（PlatformSession,
//   types.ts:114-124）。它的每一条真实路径都要求一个在线平台账号，本内核是**离线自足**
//   的手机内核（模型走用户自配的 OpenAI 兼容网关），把公司服务端的 URL / OAuth 流程
//   硬编码进来既违背「离线自足」，也与「先不预置账号」的用户决定冲突。
//   所以这里只给客户端一个**形状正确、恒为未登录**的账号面：客户端不必为「内核没有
//   account 端点」单独开一条缺失分支（Flutter 侧现在的 UnavailableAccountPort 就是这么来的，
//   见 dsh-flutter/lib/ui/settings/account_widgets.dart:924-931）。
//
// 形状出处（逐字段照抄，值恒为未登录）：
//   AccountView        dsh-deepseek-account/src/types.ts:38-42
//   AccountLinks       types.ts:33-36
//   SignInAttemptView  types.ts:24-31
//   AccountProfile     types.ts:53-60
//   AccountDetails     types.ts:66-70（profile / balance 两条独立结果）
//   getState           src/index.ts:205-218（返回值对象字面量在 :212-217）
//   getProfile         src/index.ts:227-239（未登录 -> null，:230-231）
//   getBalance         src/index.ts:246-249（未登录 -> null，由 getDetail :350 判）
//   startSignIn        src/index.ts:479-526（唯一入口要 callbackOrigin，见描述符
//                      lib/typert.host.js:574-638：三个参数 client / callbackOrigin / loginSource）
//   signOut            src/index.ts:551-571（未登录 -> 直接回 getState 的未登录态，:556-568）
//   参数形状           lib/typert.host.js:446-459（getState 无参数 -> args {}）、
//                      :414-444（getProfile / getBalance / signOut 只有 client）、
//                      :574-638（startSignIn 三个参数）
//
// 上游平台 origin 的来源：**可配置、缺省为空**。
//   原版把 AccountLinks 从 platformOrigin 派生（src/index.ts:216 的
//   `new URL('/usage', this.origin)`），默认值是 https://platform.deepseek.com
//   （src/index.ts:74）。本内核**不**把该默认值写进代码（那就是硬编码公司服务端 URL），
//   改为读环境变量 DSH_ACCOUNT_PLATFORM_ORIGIN（与内核其它部署参数同口径：
//   src/ffi/api.cc:119-141 读 DSH_HOME、src/foundation/net_posix.cc:385-425 读
//   DSH_SSL_DIR 都是这种「部署方能配、出厂为空」的做法）。
//   未配置时 links 的两个 URL 是**空串**（原版 AccountLinks 两个字段 required 且是
//   string，不能给 null），这就是「空态兜底」：客户端拿到非空 view、空链接，
//   渲染原版 AccountSection.tsx:141-154 的未登录分支，链接点了没去处。
//
// 与原版的**刻意偏离**（都在报告里列明）：
//   1. 不做任何 HTTP 请求、不落任何凭据、没有 OAuth/PKCE、没有 device id：
//      startSignIn 恒回明确错误（见 AccountStartSignIn）。
//   2. client（AccountClientMetadata）参数只**接受不校验**：原版拿它派生平台请求头
//      （index.ts:368-370 detailHeaders），本实现不发请求，用不上；而严格按描述符
//      required 校验只会在客户端漏传时把它挡在门外 —— 对一个恒不联网的端点，
//      宽松接受是无害的（形状仍是原版的 {client:{...}}）。
//   3. links 的 URL 是 origin + 固定路径的字符串拼接，不做 URL 规范化
//      （原版 new URL 会把 :443 这类默认端口消掉）。差别只出现在显式写了默认端口的配置上。
//
// 未实现的同组端点（原版有、本任务范围外，**刻意不注册**，注册了就是假承诺）：
//   account/watch、account/watchExpiry（都是 stream，真要做得落在 engine.cc 的
//   HandleStreamOpen，见 docs/WIRE-CONTRACT.md §3）、account/cancelSignIn、
//   account/hasRunningAccountTasks、account/getNotifications / getNotificationContent /
//   reportNotificationEvent（后三个同样是平台在线服务）。

#include "dsh/account/endpoints.h"

#include <cstdlib>
#include <string>

#include "dsh/core/json.h"
#include "dsh/core/status.h"

namespace dsh {
namespace account {
namespace {

/// 部署方可配的账号平台 origin；空串表示「没有配置」= 未登录态的 links 为空。
/// 每次调用现读（改环境变量即刻生效；Android 上宿主就在进程启动时注入）。
constexpr char kPlatformOriginEnv[] = "DSH_ACCOUNT_PLATFORM_ORIGIN";

/// 读环境变量；MSVC 的 getenv 会报 C4996，用 _dupenv_s 走同一语义
/// （与 src/ffi/api.cc:119-131 的 GetEnv 是两份独立的内部小工具，不跨相译单元复用）。
std::string GetEnv(const char* name) {
#if defined(_MSC_VER)
  char* value = nullptr;
  std::size_t len = 0;
  if (_dupenv_s(&value, &len, name) != 0 || value == nullptr) return std::string();
  std::string out(value);
  std::free(value);
  return out;
#else
  const char* value = std::getenv(name);
  return (value != nullptr && value[0] != '\0') ? std::string(value) : std::string();
#endif
}

bool IsAsciiAlpha(char c) { return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z'); }
char ToLowerAscii(char c) { return (c >= 'A' && c <= 'Z') ? static_cast<char>(c - 'A' + 'a') : c; }

/// 原版 platformOrigin（protocol.ts:23-32）的判定规则：只接受 origin，
/// 不许带用户名/口令/路径/查询/片段；https 任意主机，http 只许回环。
/// @returns 归一化后的 origin（"scheme://host[:port]"）；不合规返回空串。
std::string NormalizeOrigin(const std::string& value) {
  const std::string https = "https://";
  const std::string http = "http://";
  bool loopback_scheme = false;
  std::size_t begin = 0;
  if (value.compare(0, https.size(), https) == 0) {
    begin = https.size();
  } else if (value.compare(0, http.size(), http) == 0) {
    begin = http.size();
    // 原版 allowLoopbackHttp 分支（protocol.ts:26-28）：http 只许 localhost/127.0.0.1/[::1]。
    loopback_scheme = true;
  } else {
    return std::string();
  }
  if (begin >= value.size()) return std::string();

  std::string authority = value.substr(begin);
  // 路径只允许是空或单个 "/"（原版要求 url.pathname === '/'）。
  if (!authority.empty() && authority.back() == '/') authority.pop_back();
  for (char c : authority) {
    if (c == '/' || c == '?' || c == '#' || c == '@') return std::string();
  }
  if (authority.empty() || authority[0] == ':' || authority.back() == ':') return std::string();

  // 主机段与端口段分开取：IPv6 是方括号形式（冒号只在 ']' 之后才算端口分隔）。
  std::string host;
  std::string port;
  if (authority[0] == '[') {
    const std::size_t close = authority.find(']');
    if (close == std::string::npos) return std::string();
    host = authority.substr(0, close + 1);
    const std::string rest = authority.substr(close + 1);
    if (!rest.empty()) {
      if (rest[0] != ':') return std::string();
      port = rest;
    }
  } else {
    const std::size_t colon = authority.find(':');
    if (colon == std::string::npos) {
      host = authority;
    } else {
      host = authority.substr(0, colon);
      port = authority.substr(colon);
    }
  }
  // 端口必须是非空的十进制串；原版 new URL 对非法端口同样判解析失败（-> 当未配置）。
  if (!port.empty()) {
    for (std::size_t i = 1; i < port.size(); ++i) {
      if (port[i] < '0' || port[i] > '9') return std::string();
    }
  }
  if (host.empty()) return std::string();

  std::string lower_host = host;
  for (char& c : lower_host) c = ToLowerAscii(c);
  if (loopback_scheme && lower_host != "localhost" && lower_host != "127.0.0.1" &&
      lower_host != "[::1]") {
    return std::string();
  }
  // 主机名首字符必须是字母/数字/方括号：挡掉 "https://:8080" 这类半截配置。
  const char lead = lower_host[0];
  if (!IsAsciiAlpha(lead) && lead != '[' && !(lead >= '0' && lead <= '9')) return std::string();
  return std::string(loopback_scheme ? "http://" : "https://") + lower_host + port;
}

/// 配置的 origin；未配置或不合规一律当「没有配置」（不报错、不落空半截链接）。
std::string PlatformOrigin() { return NormalizeOrigin(GetEnv(kPlatformOriginEnv)); }

/// 原版 AccountLinks（types.ts:33-36）+ src/index.ts:216 的派生规则。
/// 未配置 origin 时两个字段都必须是**空串**（原版声明 required string，不能给 null）。
Json MakeLinks() {
  const std::string origin = PlatformOrigin();
  JsonObject links;
  links.reserve(2);
  if (origin.empty()) {
    links.emplace_back("usageUrl", Json(std::string()));
    links.emplace_back("topUpUrl", Json(std::string()));
  } else {
    links.emplace_back("usageUrl", Json(origin + "/usage"));
    links.emplace_back("topUpUrl", Json(origin + "/top_up"));
  }
  return Json(std::move(links));
}

/// 原版未登录态 AccountView，逐字段照抄 src/index.ts:212-217 的对象字面量
/// （键序 status -> attempt -> links，与本文件探针的逐字对拍一致）。
///
/// 三个分支的取值依据：
///   status  : 本地没有凭据记录 -> 'signed-out'（:213）。本内核永不写凭据，恒为它。
///   attempt : this.attempt?.view ?? null（:211、:215）。没有登录尝试，恒 null。
///   links   : MakeLinks()。
Json SignedOutView() {
  JsonObject view;
  view.reserve(3);
  view.emplace_back("status", Json(std::string("signed-out")));
  view.emplace_back("attempt", Json());
  view.emplace_back("links", MakeLinks());
  return Json(std::move(view));
}

}  // namespace

// ---------------------------------------------------------------- getState

Status AccountGetState(const Json& args, Json* value, void* user) {
  (void)args;
  (void)user;
  if (value == nullptr) {
    return Status::Error(ErrorCode::kGatewayInternal, "account/getState has no output value");
  }
  *value = SignedOutView();
  return Status();
}

// --------------------------------------------------------------- getProfile

Status AccountGetProfile(const Json& args, Json* value, void* user) {
  (void)args;
  (void)user;
  if (value == nullptr) {
    return Status::Error(ErrorCode::kGatewayInternal, "account/getProfile has no output value");
  }
  // 原版 src/index.ts:230-231：未登录（本地没有 grant）直接回 null，
  // 不是 {status:'failed'}、更不是空 Profile —— 客户端据此区分「没登录」与「查失败」
  // （AccountSection.tsx:93 的 details?.profile?.status === 'ready' 判据）。
  *value = Json();
  return Status();
}

// --------------------------------------------------------------- getBalance

Status AccountGetBalance(const Json& args, Json* value, void* user) {
  (void)args;
  (void)user;
  if (value == nullptr) {
    return Status::Error(ErrorCode::kGatewayInternal, "account/getBalance has no output value");
  }
  // 同 getProfile：未登录恒 null（经 getDetail 的 readCurrentGrant 缺席分支，
  // src/index.ts:348-350）。**不能**回 {"status":"failed"} —— 那会让客户端
  // 以为「登录了但查询失败」，画错原版 AccountSection.tsx:186-188 的「登录后查看」。
  *value = Json();
  return Status();
}

// ------------------------------------------------------------- startSignIn

Status AccountStartSignIn(const Json& args, Json* value, void* user) {
  (void)args;
  (void)user;
  if (value == nullptr) {
    return Status::Error(ErrorCode::kGatewayInternal, "account/startSignIn has no output value");
  }
  // 明确失败，不假装开始登录（回一个 attempt.phase='initializing' 的 view 会骗客户端
  // 去等一个永远不会完成的浏览器回调 —— 原版 AccountSection.tsx:99-100 会因此把
  // 界面卡在「正在发起登录…」并禁用登录按钮，比报错更糟）。
  //
  // 错误码选 ErrorCode::kUnsupported（wire：gateway/unsupported）：本内核里它的既定
  // 含义就是「端点在原版存在但本实现没有」（include/dsh/core/status.h:23），
  // 与 router.cc:199-204 的门禁错误区分得开（那是「被插件开关禁用」）。
  // 子码沿用 schedule 模块的写法（src/schedule/endpoints.cc:37-42 的
  // details {"code":"invalid_rule"}）：客户端可以按 details.code 做精确分支，
  // 不必解析 message。
  Json details(JsonObject{});
  details["code"] = Json(std::string("account/sign-in-unsupported"));
  return Status::Error(
      ErrorCode::kUnsupported,
      "account/sign-in-unsupported: 本内核不支持 DeepSeek 账号登录（离线自足部署，"
      "不连接账号平台服务；请改用 API Key 配置模型，见设置页 llm.api_key）",
      details.dump());
}

// ------------------------------------------------------------------ signOut

Status AccountSignOut(const Json& args, Json* value, void* user) {
  (void)args;
  (void)user;
  if (value == nullptr) {
    return Status::Error(ErrorCode::kGatewayInternal, "account/signOut has no output value");
  }
  // 原版 src/index.ts:503-568：把本地 grant 删掉（本内核没有），
  // 然后 emit signed-out 并回 getState() 的未登录态。未登录时它是**成功的幂等
  // no-op**（:556-568 的 record === undefined 分支直接跳过删除），所以这里同样
  // 回成功 + 未登录 AccountView，而不是报错：客户端点「退出登录」永远不该失败。
  // 顺带不出任何事件：原版 emit 'deepseek-account/signed-out'（:566）的语义是
  // 「凭据刚被移除」，本内核没有凭据可移除，无条件推一条就是假事件。
  *value = SignedOutView();
  return Status();
}

}  // namespace account
}  // namespace dsh
