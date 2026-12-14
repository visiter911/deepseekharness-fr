// SPDX-License-Identifier: Apache-2.0
// src/account/probe/account_endpoint_probe.cc —— account/* 占位端点的独立探针。
//
// 验证目标（task-163）：
//   [1] account/getState 回原版 AccountView 的未登录态形状
//       （src/index.ts:212-217、types.ts:33-42）：三个字段 status / attempt / links，
//       键序与取值逐字对拍；未配置平台 origin 时 links 两个 URL 是空串。
//   [2] account/getProfile / getBalance 未登录恒回 **null**，不是 {status:'failed'}
//       （src/index.ts:230-231 与 :348-350）。客户端靠这个区分「没登录」与「查失败」。
//   [3] account/startSignIn 回**明确错误**（gateway/unsupported + details.code），
//       并断言它**没有**假装开始登录（value 不被写）。
//   [4] account/signOut 未登录回成功 + 未登录态（原版 :556-568 的幂等 no-op）。
//   [5] 平台 origin 的「可配置」面：合法 origin 才出链接，非法配置一律当未配置
//       （判定规则照 protocol.ts:23-32 的 platformOrigin）。
//   [6] 全量输出里**不出现任何公司服务端域名**（本内核不硬编码账号平台地址）。
//
// 为什么是独立探针：五个端点全是纯函数（不联网、不落盘、不持状态），
// 直接在翻译单元层调它们即可。NDK 交叉编译见同目录 build_probe.ps1。
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>

#include "dsh/account/endpoints.h"
#include "dsh/core/json.h"

namespace {

int g_failures = 0;

void Check(bool cond, const std::string& what) {
  std::printf("%s %s\n", cond ? "PASS" : "FAIL", what.c_str());
  if (!cond) ++g_failures;
}

/// 设置/清除环境变量：MSVC 用 _putenv_s，其余（Linux/Android）用 POSIX setenv。
void SetEnv(const char* name, const char* value) {
#if defined(_MSC_VER)
  _putenv_s(name, value == nullptr ? "" : value);
#else
  if (value == nullptr) {
    ::unsetenv(name);
  } else {
    ::setenv(name, value, 1);
  }
#endif
}

dsh::Json Call(dsh::Status (*fn)(const dsh::Json&, dsh::Json*, void*),
               const std::string& args_json) {
  dsh::Json args;
  if (!args_json.empty()) {
    const dsh::Status parse = dsh::Json::Parse(args_json, &args);
    if (!parse.ok()) {
      std::printf("FAIL probe args are not valid JSON: %s\n", args_json.c_str());
      ++g_failures;
    }
  }
  dsh::Json value;
  (void)fn(args, &value, nullptr);
  return value;
}

/// 只调一次，连 Status 一起拿回来（startSignIn 要断言失败码）。
dsh::Status CallStatus(dsh::Status (*fn)(const dsh::Json&, dsh::Json*, void*),
                       const std::string& args_json, dsh::Json* value) {
  dsh::Json args;
  if (!args_json.empty()) {
    const dsh::Status parse = dsh::Json::Parse(args_json, &args);
    if (!parse.ok()) {
      std::printf("FAIL probe args are not valid JSON: %s\n", args_json.c_str());
      ++g_failures;
    }
  }
  return fn(args, value, nullptr);
}

/// 未登录 AccountView 的期望 JSON（键序 status -> attempt -> links -> usageUrl -> topUpUrl，
/// 逐字照 src/index.ts:212-217 的对象字面量键序）。
std::string ExpectedSignedOut(const std::string& usage, const std::string& topup) {
  return "{\"status\":\"signed-out\",\"attempt\":null,\"links\":{\"usageUrl\":\"" + usage +
         "\",\"topUpUrl\":\"" + topup + "\"}}";
}

/// 断言一个 Json 对象恰好有这些键（顺序也一致）——防止多塞原版没有的字段。
bool HasExactKeys(const dsh::Json& value, const std::vector<std::string>& keys) {
  if (!value.is_object()) return false;
  if (value.object().size() != keys.size()) return false;
  std::size_t index = 0;
  for (const auto& kv : value.object()) {
    if (kv.first != keys[index]) return false;
    ++index;
  }
  return true;
}

}  // namespace

int main() {
  std::setvbuf(stdout, nullptr, _IONBF, 0);

  // ================================================================
  // [1] getState：原版 AccountView 的未登录态
  // ================================================================
  std::printf("[1] account/getState -> AccountView（未登录态）\n");
  {
    SetEnv("DSH_ACCOUNT_PLATFORM_ORIGIN", nullptr);
    const dsh::Json state = Call(&dsh::account::AccountGetState, "{}");
    Check(state.is_object(), "返回是对象（不是 null / 不是错误）");
    Check(state.get_string("status") == "signed-out",
          "status == 'signed-out'（types.ts:39，本内核永无凭据）");
    const dsh::Json* attempt = state.find("attempt");
    Check(attempt != nullptr && attempt->is_null(),
          "attempt == null（src/index.ts:211 'this.attempt?.view ?? null'）");
    const dsh::Json* links = state.find("links");
    Check(links != nullptr && links->is_object(), "links 是对象（types.ts:40 必填）");
    Check(links != nullptr && links->get_string("usageUrl").empty(),
          "未配置 origin 时 usageUrl 是空串（不硬编码公司地址）");
    Check(links != nullptr && links->get_string("topUpUrl").empty(),
          "未配置 origin 时 topUpUrl 是空串");
    Check(HasExactKeys(state, {"status", "attempt", "links"}),
          "顶层恰好三键且键序 status/attempt/links（逐字对 src/index.ts:212-217）");
    if (links != nullptr) {
      Check(HasExactKeys(*links, {"usageUrl", "topUpUrl"}),
            "links 恰好两键且键序 usageUrl/topUpUrl（对 types.ts:33-36）");
    }
    const std::string dump = state.dump();
    Check(dump == ExpectedSignedOut("", ""),
          std::string("整体 JSON 逐字对拍：") + ExpectedSignedOut("", ""));
    std::printf("     实际输出: %s\n", dump.c_str());
    Check(dump.find("deepseek.com") == std::string::npos,
          "输出里不含任何 deepseek.com 域名（离线自足，不硬编码公司服务端）");
  }

  // ================================================================
  // [2] getProfile / getBalance：未登录恒 null（不是 failed 分支）
  // ================================================================
  std::printf("\n[2] account/getProfile / account/getBalance 未登录 -> null\n");
  {
    // 原版描述符里两者都只有 client 一个参数（typert.host.js:414-444）。
    const std::string with_client =
        "{\"client\":{\"version\":\"0.1.0\",\"locale\":\"zh-CN\",\"timezoneOffsetSeconds\":28800}}";
    const dsh::Json profile = Call(&dsh::account::AccountGetProfile, with_client);
    Check(profile.is_null(), "getProfile 回 null（src/index.ts:230-231）");
    Check(profile.dump() == "null", "null 的序列化就是 null（不是 {} 也不是 'failed'）");

    const dsh::Json balance = Call(&dsh::account::AccountGetBalance, with_client);
    Check(balance.is_null(), "getBalance 回 null（经 getDetail :348-350 的 grant 缺席分支）");

    // 原版参数是可省略的宽松边界：漏传 client 也得给 null，不能因此报错。
    const dsh::Json profile_noargs = Call(&dsh::account::AccountGetProfile, "{}");
    Check(profile_noargs.is_null(), "漏传 client 仍然回 null（不因缺参数改成报错）");
    std::printf("     实际输出: getProfile=%s getBalance=%s\n", profile.dump().c_str(),
                balance.dump().c_str());
  }

  // ================================================================
  // [3] startSignIn：明确错误，不假装开始登录
  // ================================================================
  std::printf("\n[3] account/startSignIn -> 明确错误（本内核不支持登录）\n");
  {
    // 原版三参数（typert.host.js:574-638）：client / callbackOrigin / loginSource。
    const std::string args =
        "{\"client\":{\"version\":\"0.1.0\",\"locale\":\"zh-CN\",\"timezoneOffsetSeconds\":28800},"
        "\"callbackOrigin\":\"http://127.0.0.1:27123\",\"loginSource\":\"web\"}";
    dsh::Json value;
    const dsh::Status st = CallStatus(&dsh::account::AccountStartSignIn, args, &value);
    Check(!st.ok(), "返回非 ok（不是假成功）");
    Check(st.code() == dsh::ErrorCode::kUnsupported,
          "错误码 kUnsupported（wire = gateway/unsupported）");
    Check(std::strcmp(dsh::ErrorCodeName(st.code()), "gateway/unsupported") == 0,
          "wire 错误码字符串正好是 gateway/unsupported");
    Check(st.message().rfind("account/sign-in-unsupported:", 0) == 0,
          "message 以子码开头，客户端可前缀判别");
    Check(st.details().find("\"code\":\"account/sign-in-unsupported\"") != std::string::npos,
          "details 带 {\"code\":\"account/sign-in-unsupported\"}（沿用 schedule 的子码写法）");
    Check(value.is_null(), "失败路径没有写 value（不留半个 AccountView）");
    std::printf("     实际输出: code=%s details=%s\n", dsh::ErrorCodeName(st.code()),
                st.details().c_str());
    std::printf("               message=%s\n", st.message().c_str());

    // 明确断言它没有伪造 attempt：如果哪天有人把它改成「假开始」，这条会先炸。
    Check(st.message().find("initializing") == std::string::npos &&
              st.message().find("waiting-browser") == std::string::npos,
          "错误信息里没有伪造任何 attempt phase");

    // 缺参数也必须同一条错误（不能因为形状不对就改报 arguments-invalid —— 那会
    // 让客户端以为「补参数再试一次就行」）。
    dsh::Json value2;
    const dsh::Status st2 = CallStatus(&dsh::account::AccountStartSignIn, "{}", &value2);
    Check(!st2.ok() && st2.code() == dsh::ErrorCode::kUnsupported,
          "空参数同样回 kUnsupported（不是 arguments-invalid）");
    Check(st2.details() == st.details(), "两次的 details 逐字相同（同一条稳定子码）");
  }

  // ================================================================
  // [4] signOut：未登录是成功的幂等 no-op
  // ================================================================
  std::printf("\n[4] account/signOut -> 成功 + 未登录态（幂等）\n");
  {
    dsh::Json value;
    const dsh::Status st = CallStatus(&dsh::account::AccountSignOut,
        "{\"client\":{\"version\":\"0.1.0\",\"locale\":\"zh-CN\",\"timezoneOffsetSeconds\":28800}}",
        &value);
    Check(st.ok(), "返回成功（未登录时点「退出登录」不该失败）");
    Check(value.dump() == ExpectedSignedOut("", ""),
          "回的是 getState 的未登录态（src/index.ts:568 'return this.getState()'）");
    std::printf("     实际输出: %s\n", value.dump().c_str());

    // 幂等：连调两次结果一致。
    dsh::Json value2;
    (void)CallStatus(&dsh::account::AccountSignOut, "{}", &value2);
    Check(value2.dump() == value.dump(), "第二次调用结果逐字相同（幂等）");
  }

  // ================================================================
  // [5] 平台 origin 可配置（DSH_ACCOUNT_PLATFORM_ORIGIN），非法配置当未配置
  // ================================================================
  std::printf("\n[5] links 的 origin 可配置（判定规则照 protocol.ts:23-32）\n");
  {
    struct Case {
      const char* env;
      const char* usage;
      const char* topup;
      const char* why;
    };
    const Case cases[] = {
        {"https://account.example.example", "https://account.example.example/usage",
         "https://account.example.example/top_up", "合法 https origin -> 出链接"},
        {"https://account.example.example/", "https://account.example.example/usage",
         "https://account.example.example/top_up", "尾部单个 / 不算路径（pathname == '/'）"},
        {"https://ACCOUNT.Example.Example", "https://account.example.example/usage",
         "https://account.example.example/top_up", "主机名小写归一（URL.host 本来就小写）"},
        {"https://account.example.example:8443", "https://account.example.example:8443/usage",
         "https://account.example.example:8443/top_up", "显式端口保留"},
        {"http://127.0.0.1:8080", "http://127.0.0.1:8080/usage",
         "http://127.0.0.1:8080/top_up", "http + 回环允许（allowLoopbackHttp 分支）"},
        {"http://localhost:9999", "http://localhost:9999/usage", "http://localhost:9999/top_up",
         "http + localhost 允许"},
        {"http://account.example.example", "", "", "http + 非回环 -> 当未配置（原版拒绝）"},
        {"https://account.example.example/dsh", "", "", "带路径 -> 当未配置（pathname 必须 '/'）"},
        {"https://account.example.example?a=1", "", "", "带查询 -> 当未配置"},
        {"https://user:pw@account.example.example", "", "", "带口令 -> 当未配置"},
        {"ftp://account.example.example", "", "", "非 http(s) -> 当未配置"},
        {"", "", "", "空串 -> 未配置"},
        {"   ", "", "", "空白 -> 未配置"},
    };
    for (const Case& item : cases) {
      SetEnv("DSH_ACCOUNT_PLATFORM_ORIGIN", item.env[0] == '\0' ? nullptr : item.env);
      const dsh::Json state = Call(&dsh::account::AccountGetState, "{}");
      const std::string dump = state.dump();
      const std::string expected = ExpectedSignedOut(item.usage, item.topup);
      Check(dump == expected, std::string(item.why) + " [" + item.env + "]");
      if (dump != expected) {
        std::printf("     期望: %s\n     实际: %s\n", expected.c_str(), dump.c_str());
      }
    }
    SetEnv("DSH_ACCOUNT_PLATFORM_ORIGIN", nullptr);

    // 配置面：换 origin 只改 links，status/attempt 不受影响。
    SetEnv("DSH_ACCOUNT_PLATFORM_ORIGIN", "https://account.example.example");
    const dsh::Json state = Call(&dsh::account::AccountGetState, "{}");
    Check(state.get_string("status") == "signed-out", "配了 origin 也仍是 signed-out");
    Check(state.find("attempt") != nullptr && state.find("attempt")->is_null(),
          "配了 origin 也仍是 attempt=null");
    const std::string with_origin = state.dump();
    std::printf("     配了 origin 的实际输出: %s\n", with_origin.c_str());
    Check(with_origin.find("deepseek.com") == std::string::npos,
          "配置面本身也不含默认公司域名");
    SetEnv("DSH_ACCOUNT_PLATFORM_ORIGIN", nullptr);
  }

  // ================================================================
  // [6] 五个端点都不联网/不落盘：这里只能断言「调用是可重入的纯函数」
  // ================================================================
  std::printf("\n[6] 可重入与无状态\n");
  {
    const dsh::Json a = Call(&dsh::account::AccountGetState, "{}");
    const dsh::Json b = Call(&dsh::account::AccountGetState, "{}");
    Check(a.dump() == b.dump(), "连调两次 getState 结果一致（无内部状态）");
    const dsh::Json p1 = Call(&dsh::account::AccountGetProfile, "{}");
    const dsh::Json p2 = Call(&dsh::account::AccountGetProfile, "{}");
    Check(p1.is_null() && p2.is_null(), "getProfile 每次都是 null");
    // 失败端点不该把状态弄脏：startSignIn 失败之后 getState 仍是未登录态。
    dsh::Json scratch;
    (void)CallStatus(&dsh::account::AccountStartSignIn, "{}", &scratch);
    const dsh::Json after = Call(&dsh::account::AccountGetState, "{}");
    Check(after.dump() == a.dump(), "startSignIn 失败后 getState 完全没变（没有半截 attempt）");
  }

  std::printf("\n=== 失败项: %d ===\n", g_failures);
  return g_failures == 0 ? 0 : 1;
}
