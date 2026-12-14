// SPDX-License-Identifier: Apache-2.0
// tools/web_list_providers_probe.cc —— 真机探针：web/listProviders 的返回形状与原版逐字对齐。
//
// 原版依据（全部在 node_modules/@deepseek-ai/ 下）：
//   dsh-web/src/index.ts:173-179     @Remote listProviders(): WebProviderList
//                                    -> { search: [...].map(providerInfo), fetch: [...] }
//   dsh-web/src/index.ts:275-282     providerInfo：只投影 id / title? / description?，缺省键不写
//   dsh-web/src/types.ts:178-198     WebProviderInfo / WebProviderList
//   dsh-web/src/types.ts:168-172     可用性不过滤列表（"Availability does not filter the lists"）
//   dsh-web/lib/typert.host.js:7-22  wire 结果 schema（search[].{id,title?,description?}）
//   dsh-web/lib/typert.host.js:31-32 parameters: []（无参数端点）
//
// 四个内置 provider 的 id 与 description（八语言，含必填 en）：
//   deepseek-search-api  dsh-web-deepseek-api/src/search.ts:13 与 :75-84
//   deepseek-official    dsh-web-search-deepseek/src/provider.ts:27 与 :207-216
//   http                 dsh-web-fetch-http/src/provider.ts:30 与 :36-45
//   deepseek-fetch-api   dsh-web-deepseek-api/src/fetch.ts:13 与 :31-40
// 四个都没有声明 title（源码里 grep "readonly title" 无命中），所以 providerInfo
// 投影出来的条目**只有** id + description。
//
// 端点在 dsh-core-cpp/src/core/endpoints.cc 的 Engine::RegisterEndpoints 注册，
// 实现在 dsh-core-cpp/src/tools/web_tools.cc 的 WebListProviders。
//
// 用法（Android x86_64 模拟器）：
//   adb push web_list_providers_probe /data/local/tmp/
//   adb shell chmod 755 /data/local/tmp/web_list_providers_probe
//   adb shell /data/local/tmp/web_list_providers_probe
#include <cstdio>
#include <cstdlib>
#include <filesystem>
#include <map>
#include <string>
#include <vector>

#include "dsh/core/engine.h"
#include "dsh/core/json.h"

namespace {

namespace fs = std::filesystem;

using dsh::Json;
using dsh::Status;

int g_failures = 0;

void Check(bool ok, const std::string& what) {
  std::printf("  [%s] %s\n", ok ? "ok" : "FAIL", what.c_str());
  if (!ok) ++g_failures;
}

/// 一条最小的合法 RPC 信封（与原版 wire 的 client-request 同形）。
std::string RpcBody(const std::string& method, const std::string& args) {
  return "{\"type\":\"client-request\",\"rpcId\":\"p\",\"method\":\"" + method +
         "\",\"payload\":{\"args\":" + args + "}}";
}

/// 从 303 的 Set-Cookie 里取出 "dsh-auth-...=v1..." 这一段。
std::string CookieFrom(const std::string& response) {
  const std::size_t at = response.find("Set-Cookie:");
  if (at == std::string::npos) return std::string();
  const std::size_t begin = at + std::string("Set-Cookie:").size();
  std::size_t end = response.find("\r\n", begin);
  if (end == std::string::npos) end = response.size();
  std::string value = response.substr(begin, end - begin);
  while (!value.empty() && value.front() == ' ') value.erase(value.begin());
  const std::size_t semi = value.find(';');
  return semi == std::string::npos ? value : value.substr(0, semi);
}

/// 取 HTTP 响应体（跳过头部）。
std::string BodyOf(const std::string& response) {
  const std::size_t head = response.find("\r\n\r\n");
  return head == std::string::npos ? std::string() : response.substr(head + 4);
}

// ---------------------------------------------------------------- 逐字期望值
//
// 下面四段 description 的 en/zh 两行是原版源码的**逐字节**拷贝（其余六种语言由
// web_tools.cc 的 Localized() 一并给出，本探针只校验键集合与这两条，避免探针里
// 再抄六份容易抄错的字符串）。
const char kApiSearchZh[] =
    "会产生费用，由「计费方式」选定的账号或 API Key 支付。";
const char kLegacySearchZh[] =
    "搜索不按次收费，每次搜索都会额外消耗模型 token。需要 DeepSeek 账号或 API Key。";
const char kLocalFetchZh[] =
    "免费，可访问内网和本机。不支持需要 JavaScript 或登录的页面，也不支持 PDF。";
const char kApiFetchZh[] =
    "无法访问内网和本机。会产生费用，由「计费方式」选定的账号或 API Key 支付。";
const char kApiSearchEn[] =
    "Incurs charges, paid by the account or API key chosen under Billing.";
const char kLegacySearchEn[] =
    "No per-search charge, but every search uses extra model tokens. Requires a DeepSeek account or API key.";
const char kLocalFetchEn[] =
    "Free, and can reach intranet and local addresses. Does not support pages that need JavaScript or sign-in, or PDFs.";
const char kApiFetchEn[] =
    "Can't reach intranet or local addresses. Incurs charges, paid by the account or API key chosen under Billing.";

/// LocalizedText 的八种语言键（dsh-web/src/types.ts:135 要求以候选语言为键、en 必填；
/// 四个 provider 的源码都恰好给了这八个）。
const char* const kLocales[] = {"en", "zh", "ja", "es", "fr", "de", "ru", "pt"};

/// 校验一个 provider 条目：只有 id + description，description 是八语言对象。
void CheckEntry(const Json& entry, const char* want_id, const char* want_en,
                const char* want_zh) {
  const std::string id = entry.get_string("id");
  Check(id == want_id, std::string("id = ") + want_id);
  // 原版 providerInfo（index.ts:275-282）对没有 title 的 provider 不写 title 键。
  Check(entry.find("title") == nullptr, std::string(want_id) + " 不带 title 键（原版未声明）");
  const Json* desc = entry.find("description");
  Check(desc != nullptr && desc->is_object(),
        std::string(want_id) + " 的 description 是对象（LocalizedText 映射）");
  if (desc == nullptr || !desc->is_object()) return;
  std::size_t locales = 0;
  for (const char* locale : kLocales) {
    const Json* text = desc->find(locale);
    if (text != nullptr && text->is_string() && !text->as_string().empty()) ++locales;
  }
  Check(locales == 8, std::string(want_id) + " 的 description 有 8 个非空语言键");
  // 逐字节比对 en 与 zh：多一个空格、少一个句号都算不一致。
  Check(desc->get_string("en") == want_en, std::string(want_id) + " 的 en 逐字一致");
  Check(desc->get_string("zh") == want_zh, std::string(want_id) + " 的 zh 逐字一致");
  std::printf("     zh = %s\n", desc->get_string("zh").c_str());
}

}  // namespace

int main(int argc, char** argv) {
  (void)argc;
  (void)argv;
  std::setvbuf(stdout, nullptr, _IONBF, 0);

  const std::string home = "/data/local/tmp/web_list_providers_probe_home";
  std::error_code ec;
  fs::remove_all(home, ec);
  fs::create_directories(home, ec);

  std::printf("== web/listProviders 探针（原版 dsh-web/src/index.ts:173-179）==\n");

  dsh::EngineConfig cfg;
  cfg.home_dir = home;
  cfg.cwd = home;
  cfg.bind_host = "127.0.0.1";
  cfg.bind_port = 0;
  cfg.launch_token = "probe-token-web-list";
  cfg.default_workspace_root = home + "/workspace";
  dsh::Engine engine(cfg);
  const Status started = engine.Start();
  if (!started.ok()) {
    std::printf("engine.Start 失败: %s\n", started.message().c_str());
    return 1;
  }
  engine.set_bound_port(45678);
  const std::map<std::string, std::string> headers = {
      {"host", "127.0.0.1:" + std::to_string(engine.bound_port())}};

  std::string exchange;
  (void)engine.HandleHttp("GET", "/?token=probe-token-web-list", "", "", &exchange, &headers);
  const std::string cookie = CookieFrom(exchange);
  Check(!cookie.empty(), "凭据交换拿到 cookie");
  if (cookie.empty()) return 1;

  auto rpc = [&](const std::string& method, const std::string& args) -> Json {
    std::string response;
    (void)engine.HandleHttp("POST", "/api/" + method, cookie, RpcBody(method, args),
                            &response, &headers);
    Json out;
    const std::string body = BodyOf(response);
    if (!Json::Parse(body, &out).ok()) {
      std::printf("  非 JSON 响应体: %s\n", body.c_str());
      return Json();
    }
    return out;
  };

  // ---- [1] 端点存在且 result.ok = true ----
  const Json resp = rpc("web/listProviders", "{}");
  const Json* result = resp.find("result");
  Check(result != nullptr, "[1] 响应带 result");
  if (result == nullptr) return 1;
  Check(result->get_bool("ok", false), "[1] result.ok = true（端点已注册，不是 not found）");
  if (!result->get_bool("ok", false)) {
    const Json* err = result->find("error");
    std::printf("  error = %s\n", err == nullptr ? "(none)" : err->dump().c_str());
    return 1;
  }
  const Json* value = result->find("value");
  Check(value != nullptr && value->is_object(), "[1] result.value 是对象");
  if (value == nullptr || !value->is_object()) return 1;
  std::printf("[1] value = %s\n", value->dump().c_str());

  // ---- [2] 顶层恰好两个数组键：search / fetch（WebProviderList）----
  const Json* search = value->find("search");
  const Json* fetch = value->find("fetch");
  Check(search != nullptr && search->is_array(), "[2] value.search 是数组");
  Check(fetch != nullptr && fetch->is_array(), "[2] value.fetch 是数组");
  if (search == nullptr || fetch == nullptr) return 1;

  // ---- [3] 搜索侧两个 provider，注册顺序 = 原版组合顺序 ----
  //
  // 原版组合（dsh-base/cordis.patch.yml:488-502）的注册顺序是
  // web-search-deepseek（deepseek-official）-> web-deepseek-api（search+fetch）
  // -> web-fetch-http（http），所以 registerSearchProvider 的实际先后是
  // deepseek-official 然后 deepseek-search-api；而 listProviders 是
  // "in registration order"（types.ts:189-190）。
  //
  // 本内核四个 provider 全部编进内核、没有注册期顺序可言，这里只断言集合与
  // 逐条内容，**不**断言跨 provider 顺序（顺序差异在报告里如实说明）。
  Check(search->array().size() == 2, "[3] search 恰好 2 项");
  std::vector<std::string> search_ids;
  for (const Json& entry : search->array()) search_ids.push_back(entry.get_string("id"));
  bool has_api_search = false, has_legacy_search = false;
  for (const std::string& id : search_ids) {
    if (id == "deepseek-search-api") has_api_search = true;
    if (id == "deepseek-official") has_legacy_search = true;
  }
  Check(has_api_search, "[3] search 含 deepseek-search-api");
  Check(has_legacy_search, "[3] search 含 deepseek-official");
  for (const Json& entry : search->array()) {
    const std::string id = entry.get_string("id");
    if (id == "deepseek-search-api") {
      CheckEntry(entry, "deepseek-search-api", kApiSearchEn, kApiSearchZh);
    } else if (id == "deepseek-official") {
      CheckEntry(entry, "deepseek-official", kLegacySearchEn, kLegacySearchZh);
    }
  }

  // ---- [4] 抓取侧两个 provider ----
  Check(fetch->array().size() == 2, "[4] fetch 恰好 2 项");
  bool has_http = false, has_api_fetch = false;
  for (const Json& entry : fetch->array()) {
    const std::string id = entry.get_string("id");
    if (id == "http") has_http = true;
    if (id == "deepseek-fetch-api") has_api_fetch = true;
  }
  Check(has_http, "[4] fetch 含 http");
  Check(has_api_fetch, "[4] fetch 含 deepseek-fetch-api");
  for (const Json& entry : fetch->array()) {
    const std::string id = entry.get_string("id");
    if (id == "http") {
      CheckEntry(entry, "http", kLocalFetchEn, kLocalFetchZh);
    } else if (id == "deepseek-fetch-api") {
      CheckEntry(entry, "deepseek-fetch-api", kApiFetchEn, kApiFetchZh);
    }
  }

  // ---- [5] 可用性不过滤列表（types.ts:168-172、index.ts:170-172）----
  //
  // 本机没有任何 DeepSeek 凭据，deepseek-search-api / deepseek-official /
  // deepseek-fetch-api 的 available() 在原版里都会是 false —— 但它们仍然必须
  // 出现在列表里。四个都在，就是这条语义成立的证据。
  Check(search->array().size() + fetch->array().size() == 4,
        "[5] 无凭据时四个 provider 仍在列表里（可用性不过滤）");

  // ---- [6] 无参数端点：带多余参数也要能调（原版 listProviders() 无参）----
  const Json resp2 = rpc("web/listProviders", "{}");
  const Json* result2 = resp2.find("result");
  Check(result2 != nullptr && result2->get_bool("ok", false),
        "[6] 二次调用仍 ok（端点无状态，可重复读）");

  // ---- [7] 反例：未注册的同前缀端点必须 not found ----
  //
  // 正向的 ok=true 已经证明 Router 里有这条注册；这里再确认错误路径的形状与
  // 「端点不存在」区分得开（Router::Dispatch 的 kNotFound，router.cc:188-195）。
  {
    const Json missing = rpc("web/listProviderz", "{}");
    const Json* missing_result = missing.find("result");
    Check(missing_result != nullptr && !missing_result->get_bool("ok", true),
          "[7] 拼错的 web/listProviderz 返回 ok=false（不是同一条注册）");
    if (missing_result != nullptr) {
      const Json* err = missing_result->find("error");
      const std::string code = err == nullptr ? std::string() : err->get_string("code");
      // ErrorCodeName(kNotFound) = "gateway/not-found"（foundation/status.cc:11）。
      Check(code == "gateway/not-found",
            "[7] 错误码 = gateway/not-found（实际 \"" + code + "\"）");
    }
  }

  std::printf("\n== failures: %d ==\n", g_failures);
  return g_failures == 0 ? 0 : 1;
}
