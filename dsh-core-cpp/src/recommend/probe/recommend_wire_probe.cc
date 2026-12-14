// SPDX-License-Identifier: Apache-2.0
// src/recommend/probe/recommend_wire_probe.cc —— 端点接线探针。
//
// 只验一件事：四个 pluginMarket/* 与 pluginRecommendations/describe 真的
// 挂在 Router 上，且 args 形状是 kFlat（不剥壳、送错壳会报
// unexpected "request"）。用的是一份**最小 Router**（真 wire/router.cc）+
// 同一份 EndpointContext，所以它验的是「注册 + 分发」这条链路，不是业务。

#include <cstdio>
#include <string>

#include "dsh/core/json.h"
#include "dsh/recommend/plugin_market.h"
#include "dsh/settings/store.h"
#include "dsh/wire/router.h"

namespace {

int failures = 0;

void Check(bool condition, const char* what, const std::string& detail = std::string()) {
  if (condition) {
    std::printf("  PASS  %s\n", what);
    return;
  }
  ++failures;
  std::printf("  FAIL  %s  %s\n", what, detail.c_str());
}

/// 分发一次一元 RPC，回响应信封的 result 部分。
dsh::Json Call(const dsh::Router& router, const std::string& method, const dsh::Json& args) {
  dsh::JsonObject envelope;
  envelope.emplace_back("type", dsh::Json(std::string("client-request")));
  envelope.emplace_back("rpcId", dsh::Json(std::string("probe-1")));
  envelope.emplace_back("method", dsh::Json(method));
  dsh::JsonObject payload;
  payload.emplace_back("args", args);
  envelope.emplace_back("payload", dsh::Json(std::move(payload)));
  dsh::Json response;
  const dsh::Status status = router.Dispatch(dsh::Json(std::move(envelope)), &response);
  (void)status;
  const dsh::Json* result = response.find("result");
  return result == nullptr ? dsh::Json(dsh::JsonObject{}) : *result;
}

}  // namespace

int main() {
  using dsh::Json;
  using dsh::JsonObject;

  dsh::settings::SettingsStore store("recommend-wire-home");
  {
    JsonObject defaults;
    defaults.emplace_back("indexes", Json(std::string()));
    JsonObject dict;
    dict.emplace_back("indexes", Json(JsonObject{{"type", Json(std::string("string"))}}));
    Json schema(JsonObject{{"type", Json(std::string("object"))},
                          {"dict", Json(std::move(dict))}});
    store.Register("plugin-market", schema, Json(std::move(defaults)));
  }

  dsh::recommend::EndpointContext context;
  context.store = &store;

  dsh::Router router;
  router.Register("pluginMarket/listIndexes", &dsh::recommend::PluginMarketListIndexes,
                  &context, dsh::ArgsShape::kFlat);
  router.Register("pluginMarket/setIndexes", &dsh::recommend::PluginMarketSetIndexes,
                  &context, dsh::ArgsShape::kFlat);
  router.Register("pluginMarket/search", &dsh::recommend::PluginMarketSearch,
                  &context, dsh::ArgsShape::kFlat);
  router.Register("pluginMarket/readEntryDetail",
                  &dsh::recommend::PluginMarketReadEntryDetail, &context,
                  dsh::ArgsShape::kFlat);
  router.Register("pluginRecommendations/describe",
                  &dsh::recommend::PluginRecommendationDescribe, nullptr,
                  dsh::ArgsShape::kFlat);

  std::printf("== endpoint registration / args shape ==\n");
  for (const char* method : {"pluginMarket/listIndexes", "pluginMarket/setIndexes",
                             "pluginMarket/search", "pluginMarket/readEntryDetail",
                             "pluginRecommendations/describe"}) {
    Check(router.Contains(method), (std::string("registered: ") + method).c_str());
  }

  // listIndexes：空参数 -> ok:true + value 是空数组。
  {
    const Json result = Call(router, "pluginMarket/listIndexes", Json(JsonObject{}));
    Check(result.get_bool("ok") == true, "listIndexes returns ok:true", result.dump());
    const Json* value = result.find("value");
    Check(value != nullptr && value->is_array() && value->array().empty(),
          "listIndexes value is an empty array", value == nullptr ? std::string() : value->dump());
  }

  // 形状守卫：kFlat 端点收到 {request:{...}} 必须报 unexpected "request"
  // （docs/WIRE-CONTRACT.md §2 的实测行为，router.cc:35-40）。
  {
    const Json result = Call(router, "pluginMarket/search",
                             Json(JsonObject{{"request", Json(JsonObject{})}}));
    Check(result.get_bool("ok") == false, "flat endpoint rejects a request wrapper",
          result.dump());
    const Json* error = result.find("error");
    const bool unexpected = error != nullptr && error->is_object() &&
                            error->get_string("message").find("unexpected") != std::string::npos;
    Check(unexpected, "the rejection says unexpected \\\"request\\\"",
          error == nullptr ? std::string() : error->dump());
  }

  // describe：空态 refused/unknown 经信封回来。
  {
    const Json result = Call(router, "pluginRecommendations/describe",
                             Json(JsonObject{{"agentId", Json(std::string("session-1"))},
                                             {"callId", Json(std::string("call_1"))}}));
    Check(result.get_bool("ok") == true, "describe returns ok:true", result.dump());
    const Json* value = result.find("value");
    Check(value != nullptr && value->get_string("status") == "refused" &&
              value->get_string("reason") == "unknown",
          "describe value is refused/unknown", value == nullptr ? std::string() : value->dump());
  }

  // readEntryDetail：如实回 detail-unavailable，且 details.reason = git-unavailable。
  {
    const Json result = Call(router, "pluginMarket/readEntryDetail",
                             Json(JsonObject{{"url", Json(std::string("http://127.0.0.1:1/i.json"))},
                                             {"name", Json(std::string("p"))},
                                             {"version", Json(std::string("1.0.0"))},
                                             {"language", Json(std::string("en"))}}));
    Check(result.get_bool("ok") == false, "readEntryDetail is refused", result.dump());
    const Json* error = result.find("error");
    const Json* code = error == nullptr ? nullptr : error->find("code");
    Check(code != nullptr && code->is_string(),
          "readEntryDetail error carries a code", error == nullptr ? std::string() : error->dump());
    const Json* details = error == nullptr ? nullptr : error->find("details");
    const bool wired = details != nullptr && details->is_object() &&
                       details->get_string("code") == "plugin-market/detail-unavailable" &&
                       details->get_string("reason") == "git-unavailable";
    Check(wired, "readEntryDetail details say detail-unavailable/git-unavailable",
          details == nullptr ? std::string() : details->dump());
  }

  std::printf("\n%s (%d failure(s))\n",
              failures == 0 ? "ALL CHECKS PASSED" : "FAILURES", failures);
  return failures == 0 ? 0 : 1;
}
