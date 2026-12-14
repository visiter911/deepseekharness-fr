// SPDX-License-Identifier: Apache-2.0
// src/recommend/probe/recommend_probe.cc —— 插件市场索引服务 + 推荐空态的探针。
//
// 两个场景（对应任务的验证要求）：
//   A. **无配置**：settings plugin-market.indexes 为空 ->
//      pluginMarket/listIndexes 回 []；pluginMarket/search 回 unknown-index；
//      pluginRecommendations/describe 回 refused/unknown。
//   B. **配一个本地假索引**：起一个回环 HTTP 服务发真索引 JSON ->
//      listIndexes 回一条可用源；search 解析出条目、默认版本、安装参数、
//      兼容性；并且逐条验证 format-1 校验器与 SemVer 的行为。
//   C. 校验器的错误路径（非法 format / 未声明 id / versions 排序 / 图标解析）。

#include <atomic>
#include <chrono>
#include <cstdio>
#include <cstdint>
#include <map>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <utility>
#include <vector>

#include "dsh/core/json.h"
#include "dsh/core/net.h"
#include "dsh/core/status.h"
#include "dsh/recommend/market_index.h"
#include "dsh/recommend/plugin_market.h"
#include "dsh/settings/store.h"

namespace {

int failures = 0;

using dsh::Json;
using dsh::JsonArray;
using dsh::JsonObject;
using dsh::Status;

void Check(bool condition, const char* what, const std::string& detail = std::string()) {
  if (condition) {
    std::printf("  PASS  %s\n", what);
    return;
  }
  ++failures;
  std::printf("  FAIL  %s  %s\n", what, detail.c_str());
}

/// 一个回环 HTTP 服务：把固定 body 以 200 回给任何请求。
///
/// 为什么不用 mock socket：本探针要验的是「从 URL 抓 -> 解析 -> 投影」整条链路，
/// 而这条链路里的 HTTP 是真的（net::HttpRequest -> net::Connect）。所以这里
/// 起一个真监听。
class FakeIndexServer final {
 public:
  explicit FakeIndexServer(std::string body_text, std::string content_type = "application/json",
                           int status = 200)
      : body_(std::move(body_text)), content_type_(std::move(content_type)), status_(status) {}
  ~FakeIndexServer() { Stop(); }

  bool Start() {
    Status status = dsh::Listen("127.0.0.1", 0, 8, &listener_);
    if (!status.ok()) return false;
    port_ = listener_->Port();
    thread_ = std::thread([this]() { AcceptLoop(); });
    return true;
  }
  void Stop() {
    running_.store(false);
    if (listener_ != nullptr) listener_->Close();
    if (thread_.joinable()) thread_.join();
    listener_.reset();
  }
  std::uint16_t port() const { return port_; }
  std::string url() const { return "http://127.0.0.1:" + std::to_string(port_) + "/index.json"; }

 private:
  void AcceptLoop() {
    while (running_.load()) {
      std::unique_ptr<dsh::Connection> connection;
      Status status = listener_->Accept(200, &connection);
      if (!status.ok()) {
        if (!running_.load()) return;
        continue;  // 超时：继续等
      }
      ServeOne(connection.get());
      connection->Close();
    }
  }
  void ServeOne(dsh::Connection* connection) {
    // 读请求头（只读到空行为止，本探针不看方法）。
    std::string request;
    char buffer[1024];
    for (int i = 0; i < 8; ++i) {
      std::size_t n = 0;
      if (!connection->ReadSome(buffer, sizeof(buffer), &n).ok() || n == 0) break;
      request.append(buffer, n);
      if (request.find("\r\n\r\n") != std::string::npos) break;
    }
    std::string response = "HTTP/1.1 " + std::to_string(status_) + " OK\r\n";
    response += "Content-Type: " + content_type_ + "\r\n";
    response += "Content-Length: " + std::to_string(body_.size()) + "\r\n";
    response += "Connection: close\r\n\r\n";
    response += body_;
    connection->WriteAll(response.data(), response.size());
  }

  std::string body_;
  std::string content_type_;
  int status_;
  std::atomic<bool> running_{true};
  std::unique_ptr<dsh::Listener> listener_;
  std::thread thread_;
  std::uint16_t port_ = 0;
};

/// 一份合法的 format-1 索引（两个插件，第二个带 git 源与 prerelease 版本）。
std::string SampleIndex(const std::string& icon_url) {
  return std::string("{") +
         "\"format\":1," +
         "\"title\":{\"en\":\"Local test market\",\"zh\":\"本地测试市场\"}," +
         "\"description\":\"Probe fixture\"," +
         "\"metadata\":{" +
         "\"categories\":{\"tools\":{\"title\":{\"en\":\"Tools\",\"zh\":\"工具\"}}}," +
         "\"labels\":{\"featured\":{\"title\":{\"en\":\"Featured\",\"zh\":\"精选\"}}}," +
         "\"sortKeys\":{\"stars\":{\"title\":{\"en\":\"Stars\"},\"order\":\"desc\"}}" +
         "}," +
         "\"plugins\":[{" +
         "\"name\":\"dsh-probe-alpha\"," +
         "\"title\":{\"en\":\"Probe Alpha\",\"zh\":\"探针阿尔法\"}," +
         "\"description\":\"Adds a toolbar button\"," +
         "\"icon\":\"" + icon_url + "\"," +
         "\"author\":\"probe\"," +
         "\"homepage\":\"https://example.com/alpha#readme\"," +
         "\"repository\":{\"url\":\"https://example.com/alpha\"}," +
         "\"metadata\":{\"category\":\"tools\",\"keywords\":[\"toolbar\",\"ui\"]," +
         "\"labels\":[\"featured\"],\"sortKeys\":{\"stars\":12}}," +
         "\"versions\":[{" +
         "\"version\":\"1.0.0\",\"publishTimestamp\":1700000000," +
         "\"source\":{\"type\":\"npm\"},\"engines\":{}" +
         "}]" +
         "},{" +
         "\"name\":\"@scope/probe-beta\"," +
         "\"title\":\"Probe Beta\"," +
         "\"metadata\":{\"keywords\":[\"beta\"]}," +
         "\"versions\":[{" +
         "\"version\":\"0.2.0\",\"publishTimestamp\":1700000100," +
         "\"source\":{\"type\":\"git\",\"url\":\"https://github.com/probe/repo\"," +
         "\"commit\":\"0123456789abcdef0123456789abcdef01234567\",\"path\":\"packages/beta\"}," +
         "\"engines\":{}" +
         "},{\"version\":\"0.1.0\",\"publishTimestamp\":1600000000," +
         "\"source\":{\"type\":\"npm\"},\"engines\":{}}]" +
         "}]" +
         "}";
}

std::string EndpointErrorCode(const dsh::Status& status) {
  dsh::Json details;
  if (!dsh::Json::Parse(status.details(), &details).ok()) return std::string();
  return details.get_string("code");
}

}  // namespace

int main() {
  // ---------------------------------------------------------------- 设置存储
  // 用一个临时 home 建真 SettingsStore：探针要验的正是「从设置层现读」这条链路。
  const std::string home = "recommend-probe-home";
  dsh::settings::SettingsStore store(home);
  // 命名空间注册由 settings/endpoints.cc 负责；本探针不链 core，所以手工注册
  // 同一份 defaults（只关心 indexes 的读取行为）。
  {
    JsonObject defaults;
    defaults.emplace_back("indexes", Json(std::string()));
    defaults.emplace_back("fetchTimeoutMs", Json(std::string("15000")));
    defaults.emplace_back("maxBytes", Json(std::string("134217728")));
    defaults.emplace_back("cacheTtlMs", Json(std::string("600000")));
    defaults.emplace_back("detailMaxBytes", Json(std::string("1048576")));
    JsonObject dict;
    dict.emplace_back("indexes", Json(JsonObject{{"type", Json(std::string("string"))}}));
    Json object;
    object.object() = dict;
    Json schema(JsonObject{{"type", Json(std::string("object"))}, {"dict", std::move(object)}});
    store.Register("plugin-market", schema, Json(std::move(defaults)));
  }
  std::remove((home + "/settings.json").c_str());

  dsh::recommend::EndpointContext context;
  context.store = &store;
  context.list_installed = [](std::vector<dsh::recommend::InstalledBundle>* out) {
    dsh::recommend::InstalledBundle bundle;
    bundle.name = "dsh-probe-alpha";
    bundle.version = "1.0.0";
    out->push_back(bundle);
  };

  std::printf("== A. no index configured ==\n");
  {
    Json value;
    const Status status = dsh::recommend::PluginMarketListIndexes(Json(JsonObject{}), &value, &context);
    Check(status.ok(), "listIndexes succeeds without settings", status.message());
    std::printf("  listIndexes -> %s\n", value.dump().c_str());
    Check(value.is_array() && value.array().empty(), "listIndexes returns an empty array");

    Json query;
    query["url"] = Json(std::string("http://127.0.0.1:1/index.json"));
    query["query"] = Json(JsonObject{{"sort", Json(JsonObject{{"kind", Json(std::string("index"))}})},
                                     {"offset", Json(static_cast<double>(0))},
                                     {"limit", Json(static_cast<double>(25))}});
    Json search_value;
    const Status search_status =
        dsh::recommend::PluginMarketSearch(query, &search_value, &context);
    Check(!search_status.ok(), "search on an unconfigured URL fails");
    Check(EndpointErrorCode(search_status) == "plugin-market/unknown-index",
          "search error code is plugin-market/unknown-index",
          EndpointErrorCode(search_status));
    std::printf("  search error -> %s | %s\n", EndpointErrorCode(search_status).c_str(),
                search_status.message().c_str());

    Json describe_value;
    const Status describe_status =
        dsh::recommend::PluginRecommendationDescribe(
            Json(JsonObject{{"agentId", Json(std::string("session-1"))},
                            {"callId", Json(std::string("call_1"))}}),
            &describe_value, nullptr);
    Check(describe_status.ok(), "pluginRecommendations/describe succeeds");
    std::printf("  describe -> %s\n", describe_value.dump().c_str());
    Check(describe_value.get_string("status") == "refused" &&
              describe_value.get_string("reason") == "unknown",
          "describe returns refused/unknown (no actionCards in this kernel)");
  }

  // ---------------------------------------------------------------- B. 假索引
  std::printf("\n== B. configured local fake index ==\n");
  {
    FakeIndexServer server(SampleIndex("https://example.com/icon.png"));
    if (!server.Start()) {
      std::printf("  FAIL  cannot start the fake index server\n");
      ++failures;
    } else {
      const std::string url = server.url();
      // 写设置：与原版 setIndexes 的行为一致（经 settings store 的 Update）。
      JsonArray urls;
      urls.push_back(Json(url));
      Json set_value;
      const Status set_status = dsh::recommend::PluginMarketSetIndexes(
          Json(JsonObject{{"urls", Json(std::move(urls))}}), &set_value, &context);
      Check(set_status.ok(), "setIndexes commits the URL", set_status.message());

      Json list_value;
      dsh::recommend::PluginMarketListIndexes(Json(JsonObject{}), &list_value, &context);
      std::printf("  listIndexes -> %s\n", list_value.dump().c_str());
      Check(list_value.is_array() && list_value.array().size() == 1 &&
                list_value.array()[0].get_string("url") == url &&
                list_value.array()[0].find("error") == nullptr,
            "listIndexes reports the configured source without an error");

      Json query;
      query["url"] = Json(url);
      JsonObject q;
      q.emplace_back("sort", Json(JsonObject{{"kind", Json(std::string("index"))}}));
      q.emplace_back("offset", Json(static_cast<double>(0)));
      q.emplace_back("limit", Json(static_cast<double>(25)));
      query["query"] = Json(std::move(q));
      Json search_value;
      const Status search_status =
          dsh::recommend::PluginMarketSearch(query, &search_value, &context);
      Check(search_status.ok(), "search fetches and validates the index",
            search_status.message());
      std::printf("  search -> %s\n", search_value.dump().c_str());
      Check(search_value.get_int64("total") == 2, "search reports both plugins");
      const Json* entries = search_value.find("entries");
      Check(entries != nullptr && entries->is_array() && entries->array().size() == 2,
            "search returns two entries");
      // nextOffset 必须反映**分页**而不是「entries 的数量算错」：两页规则见原版
      // index.ts:240-250 —— next = offset + page.length，只有 next < total 才给值。
      Check(search_value.find("nextOffset") != nullptr &&
                search_value.find("nextOffset")->is_null(),
            "nextOffset is null on the last page",
            search_value.find("nextOffset")->dump());
      {
        Json paged = query;
        JsonObject pq;
        pq.emplace_back("sort", Json(JsonObject{{"kind", Json(std::string("index"))}}));
        pq.emplace_back("offset", Json(static_cast<double>(0)));
        pq.emplace_back("limit", Json(static_cast<double>(1)));
        paged["query"] = Json(std::move(pq));
        Json paged_value;
        dsh::recommend::PluginMarketSearch(paged, &paged_value, &context);
        Check(paged_value.find("nextOffset") != nullptr &&
                  paged_value.find("nextOffset")->as_int64(-1) == 1,
              "nextOffset is 1 when one of two items is returned",
              paged_value.find("nextOffset") == nullptr
                  ? std::string("(missing)")
                  : paged_value.find("nextOffset")->dump());
        Check(paged_value.get_int64("total") == 2, "total counts all matches, not the page");
      }
      if (entries != nullptr && entries->array().size() == 2) {
        const Json& alpha = entries->array()[0];
        Check(alpha.get_string("defaultVersion") == "1.0.0",
              "alpha default version is 1.0.0", alpha.get_string("defaultVersion"));
        Check(alpha.get_string("installation").empty(),
              "installation is an object (not a string)");
        const Json* install = alpha.find("versions");
        if (install != nullptr && install->is_array() && !install->array().empty()) {
          const Json* entry = install->array()[0].find("install");
          Check(entry != nullptr && entry->get_string("spec") == "dsh-probe-alpha@1.0.0",
                "npm install spec is name@version",
                entry == nullptr ? std::string() : entry->dump());
        }
        const Json* installation = alpha.find("installation");
        Check(installation != nullptr && installation->get_string("status") == "installed",
              "installed bundle is reported as installed",
              installation == nullptr ? std::string() : installation->dump());
        const Json& beta = entries->array()[1];
        Check(beta.get_string("defaultVersion") == "0.2.0",
              "beta default version is highest (0.2.0)", beta.get_string("defaultVersion"));
        const Json* beta_versions = beta.find("versions");
        if (beta_versions != nullptr && beta_versions->is_array() &&
            beta_versions->array().size() == 2) {
          const Json* git_install = beta_versions->array()[0].find("install");
          Check(git_install != nullptr &&
                    git_install->get_string("spec").find("git+https://github.com/probe/repo.git") == 0,
                "git install spec uses git+url#commit",
                git_install == nullptr ? std::string() : git_install->dump());
          Check(beta_versions->array()[0].get_string("version") == "0.2.0",
                "versions are in descending SemVer order",
                beta_versions->array()[0].get_string("version"));
        }
      }
      // 文本查询（原版 relevance/index）与本机 filters。
      Json filtered;
      filtered["url"] = Json(url);
      JsonObject fq;
      fq.emplace_back("category", Json(std::string("tools")));
      fq.emplace_back("labels", Json(JsonArray{Json(std::string("featured"))}));
      fq.emplace_back("sort", Json(JsonObject{{"kind", Json(std::string("index"))}}));
      fq.emplace_back("offset", Json(static_cast<double>(0)));
      fq.emplace_back("limit", Json(static_cast<double>(25)));
      filtered["query"] = Json(std::move(fq));
      Json filtered_value;
      const Status filtered_status =
          dsh::recommend::PluginMarketSearch(filtered, &filtered_value, &context);
      Check(filtered_status.ok(), "filtered search succeeds", filtered_status.message());
      Check(filtered_value.get_int64("total") == 1,
            "category+label filter matches one plugin",
            std::to_string(filtered_value.get_int64("total")));

      // 抓取失败路径：把源指向一个没人监听的端口。
      JsonArray bad_urls;
      bad_urls.push_back(Json(std::string("http://127.0.0.1:1/index.json")));
      // setIndexes 只写配置，不抓；用一个独立 context 读同一 store 即可。
      Json value;
      dsh::recommend::PluginMarketSetIndexes(Json(JsonObject{{"urls", Json(std::move(bad_urls))}}),
                                             &value, &context);
      Json bad_query;
      bad_query["url"] = Json(std::string("http://127.0.0.1:1/index.json"));
      bad_query["query"] = Json(JsonObject{{"sort", Json(JsonObject{{"kind", Json(std::string("index"))}})},
                                           {"offset", Json(static_cast<double>(0))},
                                           {"limit", Json(static_cast<double>(25))}});
      Json bad_value;
      const Status bad_status = dsh::recommend::PluginMarketSearch(bad_query, &bad_value, &context);
      std::printf("  unreachable source -> %s | %s\n", EndpointErrorCode(bad_status).c_str(),
                  bad_status.message().c_str());
      Check(!bad_status.ok() && EndpointErrorCode(bad_status) == "plugin-market/fetch-failed",
            "an unreachable source reports plugin-market/fetch-failed",
            EndpointErrorCode(bad_status));

      // 非法索引：body 不是 format-1 -> invalid-index（path 指向出错值）。
      FakeIndexServer bad_body("{\"format\":2,\"title\":\"x\",\"plugins\":[]}");
      bad_body.Start();
      JsonArray bad_body_urls;
      bad_body_urls.push_back(Json(bad_body.url()));
      dsh::recommend::PluginMarketSetIndexes(
          Json(JsonObject{{"urls", Json(std::move(bad_body_urls))}}), &value, &context);
      Json bad_body_query;
      bad_body_query["url"] = Json(bad_body.url());
      bad_body_query["query"] = Json(JsonObject{{"sort", Json(JsonObject{{"kind", Json(std::string("index"))}})},
                                                {"offset", Json(static_cast<double>(0))},
                                                {"limit", Json(static_cast<double>(25))}});
      Json bad_body_value;
      const Status bad_body_status =
          dsh::recommend::PluginMarketSearch(bad_body_query, &bad_body_value, &context);
      std::printf("  invalid index -> %s | %s\n", EndpointErrorCode(bad_body_status).c_str(),
                  bad_body_status.message().c_str());
      Check(!bad_body_status.ok() &&
                EndpointErrorCode(bad_body_status) == "plugin-market/invalid-index" &&
                bad_body_status.details().find("$.format") != std::string::npos,
            "a non-format-1 document reports plugin-market/invalid-index at $.format",
            bad_body_status.details());
      bad_body.Stop();
      server.Stop();
    }
  }

  // ---------------------------------------------------------------- C. 校验器
  std::printf("\n== C. format-1 validator ==\n");
  {
    const std::string index_url = "http://127.0.0.1:8080/index.json";
    // 合法：相对图标引用按 index URL 解析。
    {
      Json document;
      Check(Json::Parse(SampleIndex("icon.png"), &document).ok(), "fixture parses as JSON");
      dsh::recommend::MarketIndexParseResult parsed =
          dsh::recommend::ParseMarketIndex(document, index_url);
      Check(parsed.ok, "relative icon resolves against the index URL",
            parsed.error.path + " " + parsed.error.reason);
      if (parsed.ok) {
        const Json* plugins = parsed.index.find("plugins");
        const Json* icon = plugins->array()[0].find("icon");
        std::printf("  resolved icon -> %s\n",
                    icon == nullptr ? "(none)" : icon->as_string().c_str());
        Check(icon != nullptr && icon->as_string() == "http://127.0.0.1:8080/icon.png",
              "relative icon becomes an absolute URL on the index origin");
        // metadata 缺席 -> 三组空记录。
        const Json* metadata = parsed.index.find("metadata");
        Check(metadata != nullptr && metadata->find("categories") != nullptr &&
                  metadata->find("labels") != nullptr &&
                  metadata->find("sortKeys") != nullptr,
              "absent metadata groups become empty records");
      }
    }
    // 各条失败规则（文案逐字对齐原版）。
    struct Case {
      const char* json;
      const char* path;
      const char* reason;
    };
    const Case cases[] = {
        {"{\"format\":2,\"title\":\"x\",\"plugins\":[]}", "$.format", "must be 1"},
        {"[]", "$", "must be an object"},
        {"{\"format\":1,\"title\":\"x\",\"plugins\":{}}", "$.plugins", "must be an array"},
        {"{\"format\":1,\"title\":{},\"plugins\":[]}", "$.title", "must contain en"},
        {"{\"format\":1,\"title\":\"x\",\"plugins\":[{\"name\":\"Bad Name\",\"versions\":[]}]}",
         "$.plugins[0].name", "must be a valid npm package name"},
        {"{\"format\":1,\"title\":\"x\",\"plugins\":[{\"name\":\"p\",\"versions\":["
         "{\"version\":\"1.0\",\"publishTimestamp\":1,\"source\":{\"type\":\"npm\"}}]}]}",
         "$.plugins[0].versions[0].version", "must be an exact SemVer version"},
        {"{\"format\":1,\"title\":\"x\",\"plugins\":[{\"name\":\"p\",\"versions\":["
         "{\"version\":\"1.0.0\",\"publishTimestamp\":-1,\"source\":{\"type\":\"npm\"}}]}]}",
         "$.plugins[0].versions[0].publishTimestamp",
         "must be an integer number of Unix seconds in [0, 10^11)"},
        {"{\"format\":1,\"title\":\"x\",\"metadata\":{\"categories\":{}},"
         "\"plugins\":[{\"name\":\"p\",\"metadata\":{\"category\":\"nope\"},\"versions\":["
         "{\"version\":\"1.0.0\",\"publishTimestamp\":1,\"source\":{\"type\":\"npm\"}}]}]}",
         "$.plugins[0].metadata.category", "references undeclared id \"nope\""},
        {"{\"format\":1,\"title\":\"x\",\"metadata\":{\"labels\":{\"a\":{\"title\":\"A\"}}},"
         "\"plugins\":[{\"name\":\"p\",\"metadata\":{\"labels\":[\"a\",\"a\"]},\"versions\":["
         "{\"version\":\"1.0.0\",\"publishTimestamp\":1,\"source\":{\"type\":\"npm\"}}]}]}",
         "$.plugins[0].metadata.labels", "must not repeat a label"},
        {"{\"format\":1,\"title\":\"x\",\"plugins\":[{\"name\":\"p\",\"versions\":["
         "{\"version\":\"1.0.0\",\"publishTimestamp\":1,"
         "\"source\":{\"type\":\"git\",\"url\":\"https://example.com/a/b.git\","
         "\"commit\":\"ABC\"}}]}]}",
         "$.plugins[0].versions[0].source.commit",
         "must be a lowercase 40-hex-digit commit SHA"},
        {"{\"format\":1,\"title\":\"x\",\"plugins\":[{\"name\":\"p\",\"versions\":["
         "{\"version\":\"1.0.0\",\"publishTimestamp\":1,\"source\":{\"type\":\"npm\"},"
         "\"engines\":{\"dsh\":\"workspace:*\"}}]}]}",
         "$.plugins[0].versions[0].engines.dsh", "must not be a workspace: range"},
        {"{\"format\":1,\"title\":\"x\",\"plugins\":[{\"name\":\"p\",\"versions\":["
         "{\"version\":\"1.0.0\",\"publishTimestamp\":1,\"source\":{\"type\":\"npm\"},"
         "\"engines\":{\"dsh\":\"nonsense\"}}]}]}",
         "$.plugins[0].versions[0].engines.dsh", "must be a SemVer range"},
    };
    for (const Case& item : cases) {
      Json document;
      if (!Json::Parse(item.json, &document).ok()) {
        std::printf("  FAIL  fixture does not parse: %s\n", item.json);
        ++failures;
        continue;
      }
      dsh::recommend::MarketIndexParseResult parsed =
          dsh::recommend::ParseMarketIndex(document, index_url);
      Check(!parsed.ok && parsed.error.path == item.path &&
                parsed.error.reason == item.reason,
            (std::string("validator: ") + item.path + " " + item.reason).c_str(),
            parsed.error.path + " " + parsed.error.reason);
    }
    // SemVer 行为。
    Check(dsh::recommend::IsExactSemver("1.2.3") &&
              dsh::recommend::IsExactSemver("1.2.3-rc.1") &&
              dsh::recommend::IsExactSemver("1.2.3+build.5") &&
              !dsh::recommend::IsExactSemver("1.2") &&
              !dsh::recommend::IsExactSemver("01.2.3"),
          "exact SemVer grammar matches SEMVER");
    Check(dsh::recommend::CompareSemver("1.2.3", "1.2.4") < 0 &&
              dsh::recommend::CompareSemver("1.2.3-rc.1", "1.2.3") < 0 &&
              dsh::recommend::CompareSemver("1.2.3+b", "1.2.3+a") == 0,
          "SemVer precedence ignores build metadata and orders prereleases");
    Check(dsh::recommend::IsSemverRange("^1.2.0") &&
              dsh::recommend::IsSemverRange(">=0.5 <2") &&
              dsh::recommend::IsSemverRange("~1.2.3") &&
              dsh::recommend::IsSemverRange("1.x") &&
              dsh::recommend::IsSemverRange("*") &&
              dsh::recommend::IsSemverRange("1.2.3 - 2.0.0"),
          "SemVer range grammar accepts caret/tilde/comparators/x/hyphen");
    // URL 规范化。
    {
      dsh::recommend::NormalizedIndexUrl ok =
          dsh::recommend::NormalizeIndexUrl("  http://Example.COM/index.json  ");
      Check(ok.ok && ok.url == "http://example.com/index.json",
            "normalizeIndexUrl lowercases the host and trims", ok.url);
      dsh::recommend::NormalizedIndexUrl ftp =
          dsh::recommend::NormalizeIndexUrl("ftp://example.com/index.json");
      Check(!ftp.ok && dsh::recommend::IndexUrlReasonName(ftp.reason) ==
                           std::string("not-absolute"),
            "normalizeIndexUrl rejects non-http(s)", ftp.message);
      dsh::recommend::NormalizedIndexUrl fragment =
          dsh::recommend::NormalizeIndexUrl("https://example.com/index.json#x");
      Check(!fragment.ok &&
                dsh::recommend::IndexUrlReasonName(fragment.reason) ==
                    std::string("credentials-or-fragment"),
            "normalizeIndexUrl rejects fragments", fragment.message);
    }
    // data: 图标上限（32 KiB 解码后）。
    {
      std::string payload;
      while (payload.size() < 44 * 1024) payload += "QUJD";  // "ABC" 的 base64
      Json document;
      const std::string json =
          "{\"format\":1,\"title\":\"x\",\"plugins\":[{\"name\":\"p\",\"icon\":\"data:image/png;base64," +
          payload + "\",\"versions\":[{\"version\":\"1.0.0\",\"publishTimestamp\":1,"
          "\"source\":{\"type\":\"npm\"}}]}]}";
      Check(Json::Parse(json, &document).ok(), "oversized icon fixture parses");
      dsh::recommend::MarketIndexParseResult parsed =
          dsh::recommend::ParseMarketIndex(document, index_url);
      Check(!parsed.ok && parsed.error.path == "$.plugins[0].icon" &&
                parsed.error.reason.find("32 KiB") != std::string::npos,
            "inline icons above 32 KiB are rejected", parsed.error.reason);
    }
  }

  std::printf("\n%s (%d failure(s))\n", failures == 0 ? "ALL CHECKS PASSED" : "FAILURES", failures);
  return failures == 0 ? 0 : 1;
}
