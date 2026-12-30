// SPDX-License-Identifier: Apache-2.0
// tests/router_args_contract_tests.cc —— 参数壳契约回归（审计 L1）。
//
// 背景：Dart 侧把 4 个端点的参数按**错误的壳**发出去（session/updateQueue 发扁平、
// 3 个 workspace 端点发 {request:{...}}），而 C++ 注册的 ArgsShape 恰好相反，于是
// Router 在**进 handler 之前**就拒掉，真机 100% 失败，而只有假 transport 的单测全绿。
//
// 本文件的价值：用**真实的 Router::Dispatch**（不 mock）逐条验证「正确的壳能进
// handler、错误的壳被 Router 拒在门外」。断言的是**可观察结果**（handler 有没有被
// 调用、返回的 code 是什么），不是内部实现。
//
// 端点的 ArgsShape 以 endpoints.cc 的注册为准（此处照抄并注明出处）：
//   * session/updateQueue ......... ArgsShape::kRequest（endpoints.cc:253）
//   * workspace/delete ........... ArgsShape::kFlat    （endpoints.cc:288）
//   * workspace/edit ............. ArgsShape::kFlat    （endpoints.cc:283）
//   * workspace/updateEnvironment . ArgsShape::kFlat    （endpoints.cc:284-285）
//
// 注意：本文件**不**注册真正的 Engine handler（引擎链 quickjs，在本机 MSVC 上编不了），
// 而是用同形状的探针 handler —— 测的是 Router 的剥壳这一环，这正是 L1 出问题的那一环。
#include <cstdio>
#include <sstream>
#include <string>

#include "dsh/core/json.h"
#include "dsh/core/status.h"
#include "dsh/wire/router.h"

namespace dsh_test {
template <typename T>
inline std::string Str(const T& v) {
  std::ostringstream os;
  os << v;
  return os.str();
}
bool Register(const char* name, void (*fn)());
void Expect(bool ok, const char* file, int line, const char* what,
            const std::string& expected, const std::string& actual);
}  // namespace dsh_test

#define EXPECT_TRUE(expr)                                                    \
  do {                                                                       \
    const bool dsh_ok_ = static_cast<bool>(expr);                            \
    ::dsh_test::Expect(dsh_ok_, __FILE__, __LINE__, #expr, "true",           \
                       dsh_ok_ ? "true" : "false");                          \
  } while (0)

#define EXPECT_EQ(actual, expected)                                          \
  do {                                                                       \
    const auto dsh_actual_ = (actual);                                       \
    const auto dsh_expected_ = (expected);                                   \
    ::dsh_test::Expect(static_cast<bool>(dsh_actual_ == dsh_expected_),      \
                       __FILE__, __LINE__, #actual " == " #expected,          \
                       ::dsh_test::Str(dsh_expected_),                        \
                       ::dsh_test::Str(dsh_actual_));                         \
  } while (0)

#define RUN_TEST(fn)                                                         \
  static void fn();                                                          \
  [[maybe_unused]] static const bool dsh_reg_##fn =                          \
      ::dsh_test::Register(#fn, &fn);                                        \
  static void fn()

namespace {

/// 探针 handler：记录「有没有被 Router 调用」，并把收到参数的键集回传。
struct Probe {
  int calls = 0;
  std::string seen_keys;
};

/// 把参数对象的键按**插入序**拼成 "a,b,c"。
///
/// dsh::Json 的对象保持插入顺序（不是 std::map 的字典序），所以断言直接按插入序写。
std::string KeysOf(const dsh::Json& object) {
  std::string keys;
  if (!object.is_object()) return "<not-object>";
  for (const auto& kv : object.object()) {
    if (!keys.empty()) keys += ",";
    keys += kv.first;
  }
  return keys;
}

dsh::Status ProbeHandler(const dsh::Json& args, dsh::Json* value, void* user) {
  Probe* probe = static_cast<Probe*>(user);
  if (probe == nullptr) {
    return dsh::Status::Error(dsh::ErrorCode::kGatewayInternal, "probe missing");
  }
  ++probe->calls;
  probe->seen_keys = KeysOf(args);
  *value = dsh::Json(dsh::JsonObject{});
  return dsh::Status();
}

/// 造一封最小 RPC 信封：{type:'client-request', rpcId, method, payload:{args}}。
///
/// 字段名与 Router::Dispatch 的解析逐字一致（src/wire/router.cc:133-186）：
///   * `rpcId`：可选，但要回传配对，所以带上；
///   * `type`：缺省容忍，**写错**会被拒（router.cc:154-161），这里写正确值，
///     避免测成「type 写错」而不是「壳写错」；
///   * `method`：端点名（**不是** `endpoint`，那是 Dart 侧的叫法）；
///   * `payload.args`：未剥壳的原始参数对象。
dsh::Json Envelope(const std::string& method, const dsh::Json& args) {
  dsh::Json payload(dsh::JsonObject{});
  payload["args"] = args;
  dsh::Json envelope(dsh::JsonObject{});
  envelope["type"] = dsh::Json(std::string("client-request"));
  envelope["rpcId"] = dsh::Json(std::string("rpc-1"));
  envelope["method"] = dsh::Json(method);
  envelope["payload"] = std::move(payload);
  return envelope;
}

/// 从响应信封里取 result.ok 与 result.error.code。
struct Outcome {
  bool ok = false;
  std::string code;
};

Outcome ReadOutcome(const dsh::Json& response) {
  Outcome outcome;
  const dsh::Json* result = response.find("result");
  if (result == nullptr || !result->is_object()) return outcome;
  outcome.ok = result->get_bool("ok", false);
  const dsh::Json* error = result->find("error");
  if (error != nullptr && error->is_object()) outcome.code = error->get_string("code");
  return outcome;
}

}  // namespace

// ------------------------------------------------------------- session/updateQueue（kRequest）

RUN_TEST(RouterArgs_UpdateQueueRequestShellReachesHandler) {
  // 审计 L1 的正确壳：Dart 应发 {request:{sessionId, itemId, action}}。
  dsh::Router router;
  Probe probe;
  router.Register("session/updateQueue", &ProbeHandler, &probe, dsh::ArgsShape::kRequest);
  dsh::Json inner(dsh::JsonObject{});
  inner["sessionId"] = dsh::Json(std::string("s1"));
  inner["itemId"] = dsh::Json(std::string("i1"));
  inner["action"] = dsh::Json(std::string("steer"));
  dsh::Json args(dsh::JsonObject{});
  args["request"] = inner;
  dsh::Json response;
  const dsh::Status st = router.Dispatch(Envelope("session/updateQueue", args), &response);
  EXPECT_TRUE(st.ok());
  EXPECT_TRUE(ReadOutcome(response).ok);
  EXPECT_EQ(probe.calls, 1);
  // handler 收到的是剥壳后的内层（不是带 request 的外层）。
  EXPECT_EQ(probe.seen_keys, std::string("sessionId,itemId,action"));
}

RUN_TEST(RouterArgs_UpdateQueueFlatShellIsRejectedBeforeHandler) {
  // 审计 L1 的错误壳（Dart 当时就这么发）：扁平三键。Router 必须拒，且 handler 不得被调用。
  dsh::Router router;
  Probe probe;
  router.Register("session/updateQueue", &ProbeHandler, &probe, dsh::ArgsShape::kRequest);
  dsh::Json args(dsh::JsonObject{});
  args["sessionId"] = dsh::Json(std::string("s1"));
  args["itemId"] = dsh::Json(std::string("i1"));
  args["action"] = dsh::Json(std::string("steer"));
  dsh::Json response;
  const dsh::Status st = router.Dispatch(Envelope("session/updateQueue", args), &response);
  EXPECT_TRUE(!st.ok());
  EXPECT_TRUE(st.code() == dsh::ErrorCode::kArgumentsInvalid);
  EXPECT_EQ(dsh::ErrorCodeName(st.code()), std::string("gateway/arguments-invalid"));
  EXPECT_EQ(probe.calls, 0);
  EXPECT_TRUE(ReadOutcome(response).code == std::string("gateway/arguments-invalid"));
}

// ------------------------------------------------ workspace/delete（kFlat）

RUN_TEST(RouterArgs_WorkspaceDeleteFlatShellReachesHandler) {
  dsh::Router router;
  Probe probe;
  router.Register("workspace/delete", &ProbeHandler, &probe, dsh::ArgsShape::kFlat);
  dsh::Json args(dsh::JsonObject{});
  args["workspaceId"] = dsh::Json(std::string("w1"));
  dsh::Json response;
  const dsh::Status st = router.Dispatch(Envelope("workspace/delete", args), &response);
  EXPECT_TRUE(st.ok());
  EXPECT_EQ(probe.calls, 1);
  EXPECT_EQ(probe.seen_keys, std::string("workspaceId"));
}

RUN_TEST(RouterArgs_WorkspaceDeleteRequestShellIsRejectedBeforeHandler) {
  // Dart 当时发的 {'request': {'workspaceId': ...}} —— Router 直接拒，handler 不执行。
  dsh::Router router;
  Probe probe;
  router.Register("workspace/delete", &ProbeHandler, &probe, dsh::ArgsShape::kFlat);
  dsh::Json inner(dsh::JsonObject{});
  inner["workspaceId"] = dsh::Json(std::string("w1"));
  dsh::Json args(dsh::JsonObject{});
  args["request"] = inner;
  dsh::Json response;
  const dsh::Status st = router.Dispatch(Envelope("workspace/delete", args), &response);
  EXPECT_TRUE(!st.ok());
  EXPECT_TRUE(st.code() == dsh::ErrorCode::kArgumentsInvalid);
  EXPECT_EQ(probe.calls, 0);
  EXPECT_TRUE(st.message().find("unexpected") != std::string::npos);
}

// ----------------------------------------------------------- workspace/edit（kFlat）

RUN_TEST(RouterArgs_WorkspaceEditFlatShellReachesHandler) {
  dsh::Router router;
  Probe probe;
  router.Register("workspace/edit", &ProbeHandler, &probe, dsh::ArgsShape::kFlat);
  dsh::Json args(dsh::JsonObject{});
  args["workspaceId"] = dsh::Json(std::string("w1"));
  args["title"] = dsh::Json(std::string("新名字"));
  dsh::Json response;
  const dsh::Status st = router.Dispatch(Envelope("workspace/edit", args), &response);
  EXPECT_TRUE(st.ok());
  EXPECT_EQ(probe.calls, 1);
  EXPECT_EQ(probe.seen_keys, std::string("workspaceId,title"));
}

RUN_TEST(RouterArgs_WorkspaceEditMixedShellIsRejectedBeforeHandler) {
  // Dart 当时发的 {'workspaceId': ..., 'request': {'title': ...}} —— 外层多一个 request 键就被拒。
  dsh::Router router;
  Probe probe;
  router.Register("workspace/edit", &ProbeHandler, &probe, dsh::ArgsShape::kFlat);
  dsh::Json inner(dsh::JsonObject{});
  inner["title"] = dsh::Json(std::string("新名字"));
  dsh::Json args(dsh::JsonObject{});
  args["workspaceId"] = dsh::Json(std::string("w1"));
  args["request"] = inner;
  dsh::Json response;
  const dsh::Status st = router.Dispatch(Envelope("workspace/edit", args), &response);
  EXPECT_TRUE(!st.ok());
  EXPECT_TRUE(st.code() == dsh::ErrorCode::kArgumentsInvalid);
  EXPECT_EQ(probe.calls, 0);
}

// ---------------------------------------------- workspace/updateEnvironment（kFlat）

RUN_TEST(RouterArgs_WorkspaceUpdateEnvironmentFlatShellReachesHandler) {
  dsh::Router router;
  Probe probe;
  router.Register("workspace/updateEnvironment", &ProbeHandler, &probe, dsh::ArgsShape::kFlat);
  dsh::Json resource(dsh::JsonObject{});
  resource["kind"] = dsh::Json(std::string("dir"));
  resource["path"] = dsh::Json(std::string("/tmp/a"));
  dsh::JsonArray resources;
  resources.push_back(resource);
  dsh::Json args(dsh::JsonObject{});
  args["environmentId"] = dsh::Json(std::string("e1"));
  args["resources"] = dsh::Json(std::move(resources));
  dsh::Json response;
  const dsh::Status st = router.Dispatch(Envelope("workspace/updateEnvironment", args), &response);
  EXPECT_TRUE(st.ok());
  EXPECT_EQ(probe.calls, 1);
}

RUN_TEST(RouterArgs_WorkspaceUpdateEnvironmentRequestShellIsRejectedBeforeHandler) {
  dsh::Router router;
  Probe probe;
  router.Register("workspace/updateEnvironment", &ProbeHandler, &probe, dsh::ArgsShape::kFlat);
  dsh::Json inner(dsh::JsonObject{});
  inner["environmentId"] = dsh::Json(std::string("e1"));
  inner["resources"] = dsh::Json(dsh::JsonArray{});
  dsh::Json args(dsh::JsonObject{});
  args["request"] = inner;
  dsh::Json response;
  const dsh::Status st = router.Dispatch(Envelope("workspace/updateEnvironment", args), &response);
  EXPECT_TRUE(!st.ok());
  EXPECT_TRUE(st.code() == dsh::ErrorCode::kArgumentsInvalid);
  EXPECT_EQ(probe.calls, 0);
}

// ---------------------------------------- 顺带：其余 workspace kFlat 端点同样只认扁平

RUN_TEST(RouterArgs_OtherWorkspaceFlatEndpointsRejectRequestWrapper) {
  // pin/unpin/archive/unarchive/checkResources 都是 kFlat；handler 里的 `request` 兼容分支
  // 已被删除（审计 L1），这里钉住「Router 那一层本来就不接受包装键」。
  for (const char* endpoint : {"workspace/pinSession", "workspace/unpinSession",
                               "workspace/archiveSession", "workspace/unarchiveSession",
                               "workspace/checkResources"}) {
    dsh::Router router;
    Probe probe;
    router.Register(endpoint, &ProbeHandler, &probe, dsh::ArgsShape::kFlat);
    dsh::Json inner(dsh::JsonObject{});
    inner["sessionId"] = dsh::Json(std::string("s1"));
    dsh::Json args(dsh::JsonObject{});
    args["request"] = inner;
    dsh::Json response;
    const dsh::Status st = router.Dispatch(Envelope(endpoint, args), &response);
    EXPECT_TRUE(!st.ok());
    EXPECT_EQ(probe.calls, 0);
    // 扁平壳则能进 handler。
    dsh::Json flat(dsh::JsonObject{});
    flat["sessionId"] = dsh::Json(std::string("s1"));
    flat["resources"] = dsh::Json(dsh::JsonArray{});
    dsh::Json flat_response;
    const dsh::Status flat_status = router.Dispatch(Envelope(endpoint, flat), &flat_response);
    EXPECT_TRUE(flat_status.ok());
    EXPECT_EQ(probe.calls, 1);
  }
}

// ------------------------------------------------ 未知端点 / 空 args 的边界

RUN_TEST(RouterArgs_UnknownEndpointIsNotFound) {
  dsh::Router router;
  Probe probe;
  router.Register("workspace/delete", &ProbeHandler, &probe, dsh::ArgsShape::kFlat);
  dsh::Json args(dsh::JsonObject{});
  dsh::Json response;
  const dsh::Status st = router.Dispatch(Envelope("workspace/doesNotExist", args), &response);
  EXPECT_TRUE(!st.ok());
  EXPECT_TRUE(st.code() == dsh::ErrorCode::kNotFound);
  EXPECT_EQ(probe.calls, 0);
}