// SPDX-License-Identifier: Apache-2.0
// src/account/probe/account_wire_probe.cc —— account/* 的**线缆层**探针（Router 实派发）。
//
// endpoints 探针（account_endpoint_probe.cc）只证明「函数本身的返回值」；
// 这一份证明「客户端真的把请求发到内核时会拿到什么信封」：
// 走 Router::Dispatch（src/wire/router.cc）——与 engine 的 HTTP 一元入口同一条路径，
// 连 args 剥壳（ArgsShape::kFlat 的 exactKeys 校验）与 ok/error 信封一起验。
//
// 验证目标：
//   [1] 五个端点都已注册（Router::Contains），且用**原版描述符的形状**调用成功：
//       getState  args {}
//       getProfile/getBalance/signOut  args {client:{...}}
//       startSignIn  args {client,callbackOrigin,loginSource}
//   [2] 信封形状：type=server-response / rpcId 原样回传 / result.{ok,value}。
//   [3] args 形状写错时（多带 request 包装）必须被 ArgsShape::kFlat 挡下，报
//       gateway/arguments-invalid —— 证明扁平形状是按契约来的、不是侥幸通过。
//   [4] startSignIn 在信封层是 ok:false + gateway/unsupported，不是 HTTP 层错误。
#include <cstdio>
#include <string>

#include "dsh/account/endpoints.h"
#include "dsh/core/json.h"
#include "dsh/wire/router.h"

namespace {

int g_failures = 0;

void Check(bool cond, const std::string& what) {
  std::printf("%s %s\n", cond ? "PASS" : "FAIL", what.c_str());
  if (!cond) ++g_failures;
}

const char* kClientArgs =
    "\"client\":{\"version\":\"0.1.0\",\"locale\":\"zh-CN\",\"timezoneOffsetSeconds\":28800}";

/// 组一个请求信封（与客户端发的完全一致，见 docs/WIRE-CONTRACT.md §2）。
std::string Envelope(const std::string& rpc_id, const std::string& method,
                     const std::string& args_object) {
  return "{\"type\":\"client-request\",\"rpcId\":\"" + rpc_id + "\",\"method\":\"" + method +
         "\",\"payload\":{\"args\":" + args_object + "}}";
}

dsh::Json Dispatch(const dsh::Router& router, const std::string& envelope_json) {
  dsh::Json envelope;
  const dsh::Status parse = dsh::Json::Parse(envelope_json, &envelope);
  if (!parse.ok()) {
    std::printf("FAIL probe envelope is not valid JSON: %s\n", envelope_json.c_str());
    ++g_failures;
    return dsh::Json();
  }
  dsh::Json response;
  router.Dispatch(envelope, &response);
  return response;
}

/// result.ok 是否为 true；顺带断言信封骨架三键。
bool IsOkEnvelope(const dsh::Json& response, const std::string& rpc_id) {
  if (!response.is_object()) return false;
  if (response.get_string("type") != "server-response") return false;
  if (response.get_string("rpcId") != rpc_id) return false;
  const dsh::Json* result = response.find("result");
  return result != nullptr && result->is_object() && result->get_bool("ok");
}

std::string ErrorCode(const dsh::Json& response) {
  const dsh::Json* result = response.find("result");
  if (result == nullptr) return std::string();
  const dsh::Json* error = result->find("error");
  return error == nullptr ? std::string() : error->get_string("code");
}

dsh::Json Value(const dsh::Json& response) {
  const dsh::Json* result = response.find("result");
  if (result == nullptr) return dsh::Json();
  const dsh::Json* value = result->find("value");
  return value == nullptr ? dsh::Json() : *value;
}

}  // namespace

int main() {
  std::setvbuf(stdout, nullptr, _IONBF, 0);

  dsh::Router router;
  router.Register("account/getState", &dsh::account::AccountGetState, nullptr,
                  dsh::ArgsShape::kFlat);
  router.Register("account/getProfile", &dsh::account::AccountGetProfile, nullptr,
                  dsh::ArgsShape::kFlat);
  router.Register("account/getBalance", &dsh::account::AccountGetBalance, nullptr,
                  dsh::ArgsShape::kFlat);
  router.Register("account/startSignIn", &dsh::account::AccountStartSignIn, nullptr,
                  dsh::ArgsShape::kFlat);
  router.Register("account/signOut", &dsh::account::AccountSignOut, nullptr,
                  dsh::ArgsShape::kFlat);

  // ================================================================
  // [1] 五个端点都已注册，且各能派发成功
  // ================================================================
  std::printf("[1] 注册与派发（ArgsShape::kFlat）\n");
  {
    for (const char* name : {"account/getState", "account/getProfile", "account/getBalance",
                             "account/startSignIn", "account/signOut"}) {
      Check(router.Contains(name), std::string("已注册 ") + name);
    }
    Check(router.size() == 5, "Router 里正好 5 个端点");

    // getState：args 是空对象（原版描述符 parameters: []）。
    const dsh::Json state = Dispatch(router, Envelope("r-1", "account/getState", "{}"));
    Check(IsOkEnvelope(state, "r-1"), "getState 信封 ok=true 且 rpcId 回传 r-1");
    const dsh::Json value = Value(state);
    Check(value.dump() == "{\"status\":\"signed-out\",\"attempt\":null,"
                          "\"links\":{\"usageUrl\":\"\",\"topUpUrl\":\"\"}}",
          "信封里的 value 是未登录 AccountView");
    std::printf("     getState value: %s\n", value.dump().c_str());

    // getProfile / getBalance / signOut：args {client:{...}}。
    const std::string profile_args = std::string("{") + kClientArgs + "}";
    const dsh::Json profile = Dispatch(router, Envelope("r-2", "account/getProfile", profile_args));
    Check(IsOkEnvelope(profile, "r-2"), "getProfile 信封 ok=true");
    Check(Value(profile).is_null(), "getProfile 的 value 是 null（JSON 字面量）");

    const dsh::Json balance = Dispatch(router, Envelope("r-3", "account/getBalance", profile_args));
    Check(IsOkEnvelope(balance, "r-3"), "getBalance 信封 ok=true");
    Check(Value(balance).is_null(), "getBalance 的 value 是 null");

    const dsh::Json signout = Dispatch(router, Envelope("r-4", "account/signOut", profile_args));
    Check(IsOkEnvelope(signout, "r-4"), "signOut 信封 ok=true（幂等 no-op）");
    Check(Value(signout).get_string("status") == "signed-out", "signOut 的 value 是未登录态");

    // startSignIn：三参数（typert.host.js:574-638），但本内核回明确错误。
    const std::string signin_args = std::string("{") + kClientArgs +
        ",\"callbackOrigin\":\"http://127.0.0.1:27123\",\"loginSource\":\"web\"}";
    const dsh::Json signin = Dispatch(router, Envelope("r-5", "account/startSignIn", signin_args));
    Check(!IsOkEnvelope(signin, "r-5"), "startSignIn 信封 ok=false（不是假成功）");
    Check(ErrorCode(signin) == "gateway/unsupported",
          "错误码是 gateway/unsupported（kUnsupported 的 wire 名）");
    const dsh::Json* result = signin.find("result");
    const dsh::Json* error = result != nullptr ? result->find("error") : nullptr;
    Check(error != nullptr && error->get_string("message").rfind(
              "account/sign-in-unsupported:", 0) == 0,
          "error.message 带稳定子码前缀");
    Check(error != nullptr && error->find("details") != nullptr &&
              error->find("details")->get_string("code") == "account/sign-in-unsupported",
          "error.details 被还原成对象且带 code（路由器会解析 details 的 JSON 文本）");
    std::printf("     startSignIn error: code=%s\n", ErrorCode(signin).c_str());
  }

  // ================================================================
  // [2] args 形状写错必须被挡下（证明扁平形状是按契约来的）
  // ================================================================
  std::printf("\n[2] args 形状校验（kFlat 的 exactKeys）\n");
  {
    // 多带 request 包装 —— 这正是 session/create 的正确形状，account/* 必须拒绝。
    const std::string wrapped =
        std::string("{\"request\":{") + kClientArgs + "}}";
    const dsh::Json bad = Dispatch(router, Envelope("r-6", "account/getProfile", wrapped));
    Check(!IsOkEnvelope(bad, "r-6"), "带 request 包装被拒");
    Check(ErrorCode(bad) == "gateway/arguments-invalid",
          "报 gateway/arguments-invalid（router.cc:35-41 的 unexpected \"request\"）");
    const dsh::Json* result = bad.find("result");
    const dsh::Json* error = result != nullptr ? result->find("error") : nullptr;
    Check(error != nullptr && error->get_string("message").find("unexpected \"request\"") !=
              std::string::npos,
          "错误信息点名 unexpected \"request\"");
    std::printf("     形状错误信息: %s\n",
                error != nullptr ? error->get_string("message").c_str() : "(none)");

    // MAP 到 _request 同样被拒。
    const dsh::Json bad2 = Dispatch(router, Envelope("r-7", "account/getState", "{\"_request\":{}}"));
    Check(!IsOkEnvelope(bad2, "r-7") && ErrorCode(bad2) == "gateway/arguments-invalid",
          "带 _request 包装同样被拒");
  }

  // ================================================================
  // [3] 未注册的方法不串到 account（避免前缀匹配的错觉）
  // ================================================================
  std::printf("\n[3] 未注册的同组端点明确 not-found\n");
  {
    for (const char* name : {"account/watch", "account/cancelSignIn",
                             "account/hasRunningAccountTasks"}) {
      const dsh::Json missing = Dispatch(router, Envelope("r-8", name, "{}"));
      Check(ErrorCode(missing) == "gateway/not-found",
            std::string("未注册 -> gateway/not-found: ") + name);
    }
    std::printf("     刻意未注册的理由见 src/account/endpoints.cc 文件头「未实现的同组端点」。\n");
  }

  std::printf("\n=== 失败项: %d ===\n", g_failures);
  return g_failures == 0 ? 0 : 1;
}
