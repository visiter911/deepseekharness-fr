// SPDX-License-Identifier: Apache-2.0
// src/recommend/plugin_market.cc —— pluginMarket 四个 @Remote + 推荐描述空态。
//
// 逐条对照 @deepseek-ai/dsh-plugin-market/src/index.ts 与
// @deepseek-ai/dsh-plugin-recommendations/src/index.ts。
//
// **没有硬编码任何 URL**：索引来源只有一个出处 —— 设置层 plugin-market.indexes
// （用户自己在设置页填），与原版 Config.indexes 完全一致（原版默认 []）。
//
// 缓存：原版 plugin-market 有 cacheTtlMs 的文档缓存（index.ts:369-372）。
// 本内核的 handler 是一次同步 HTTP 往返，**不**在进程里留第二份文档状态
// （那份状态需要后台失效线程，而手机内核没有事件循环）。于是每次 search 都
// 重新抓一次；refresh / fetchedAt 两个字段因此只做形状接受、没有额外语义
// （README 的偏离清单里写明）。这仍是原版行为的一个保守子集：结果永远是最新的，
// 绝不会拿旧文档骗客户端。

#include "dsh/recommend/plugin_market.h"

#include <algorithm>
#include <chrono>
#include <cstdint>
#include <map>
#include <mutex>
#include <string>
#include <utility>
#include <vector>

#include "dsh/net/http_request.h"
#include "dsh/recommend/market_index.h"
#include "dsh/settings/store.h"

namespace dsh::recommend {
namespace {

/// 原版 index.ts:92 的 MAX_LIMIT：一页最多 100 条。
inline constexpr std::int64_t kMaxLimit = 100;

/// 本内核的 DSH 运行时版本。
///
/// 原版用 getDshRuntimeVersion()（dsh-app-boot/src/plugin-compatibility.ts:48-52）
/// 判 engines.dsh 是否满足。手机内核是独立实现，没有桌面发行版的版本号，
/// 也**不该**冒充 0.2.2-rc.5（那会让「兼容」这道判据变成谎话）。所以如实给出
/// 本内核自己的版本，并如实体现在 MarketCompatibility.runtimeVersion 里。
inline constexpr char kKernelRuntimeVersion[] = "0.1.0";

std::int64_t NowMs() {
  using namespace std::chrono;
  return duration_cast<milliseconds>(system_clock::now().time_since_epoch()).count();
}

EndpointContext* Context(void* user) { return static_cast<EndpointContext*>(user); }

/// 一条带 details.code 的领域错误。
///
/// ErrorCode 是公共头（include/dsh/core/status.h），不许加新值；所以 plugin-market
/// 的七个错误码走 error.details.code —— 与 settings 模块的 settings/rejected 同一口径。
Status DomainError(const char* code, const std::string& message, JsonObject details) {
  bool has_code = false;
  for (const auto& kv : details) {
    if (kv.first == "code") has_code = true;
  }
  if (!has_code) details.emplace_back("code", Json(std::string(code)));
  // message 前缀带上 code，让只读 message 的调用方也能看到是哪一类。
  return Status::Error(ErrorCode::kGatewayInternal, std::string(code) + ": " + message,
                       Json(std::move(details)).dump());
}

Status InvalidIndexUrl(const std::string& url, const std::string& reason,
                       const std::string& message) {
  JsonObject details;
  details.emplace_back("url", Json(url));
  details.emplace_back("reason", Json(reason));
  return DomainError(kPluginMarketInvalidIndexUrl, message, std::move(details));
}

Status FetchFailed(const std::string& url, const std::string& reason,
                   const std::string& message) {
  JsonObject details;
  details.emplace_back("url", Json(url));
  details.emplace_back("reason", Json(reason));
  return DomainError(kPluginMarketFetchFailed, message, std::move(details));
}

/// 服务参数快照（原版 pluginMarket.Config，index.ts:111-124 的默认值逐条照抄）。
struct Settings {
  std::vector<std::string> indexes;
  int fetch_timeout_ms = 15000;
  std::int64_t max_bytes = 128ll * 1024 * 1024;
};

/// 从设置层读索引源与抓取参数。
///
/// 字段名逐字照抄原版 Config 的 camelCase（indexes / fetchTimeoutMs / maxBytes）
/// —— 与 settings/endpoints.cc 里 compaction 那块同一条决策（有原版对应物的
/// 必须跟原版字段名）。
Settings ReadSettings(const settings::SettingsStore* store) {
  Settings settings;
  if (store == nullptr) return settings;
  const settings::NamespaceView* view = store->Find("plugin-market");
  if (view == nullptr) return settings;
  const Json* node = view->has_user ? &view->user : &view->value;

  // indexes：本内核的设置层只有 string 字段类型（schemastery 子集没有数组表单，
  // 见 settings/endpoints.cc 的 ArrayField 用法 —— 它只用于 models.providers），
  // 所以 plugin-market.indexes 在设置页是「一行一个 URL」的多行文本框，
  // 这里按行拆开。空行忽略。数组形状也接受（探针/未来表单都可能直接给数组）。
  const Json* indexes = node->find("indexes");
  if (indexes != nullptr) {
    if (indexes->is_array()) {
      for (const Json& url : indexes->array()) {
        if (url.is_string() && !url.as_string().empty()) {
          settings.indexes.push_back(url.as_string());
        }
      }
    } else if (indexes->is_string()) {
      std::string line;
      for (char c : indexes->as_string()) {
        if (c == '\n' || c == '\r') {
          if (!line.empty()) settings.indexes.push_back(line);
          line.clear();
          continue;
        }
        line.push_back(c);
      }
      if (!line.empty()) settings.indexes.push_back(line);
    }
  }
  const Json* timeout = node->find("fetchTimeoutMs");
  if (timeout != nullptr && timeout->is_number()) {
    settings.fetch_timeout_ms = static_cast<int>(timeout->as_int64(15000));
  }
  const Json* max_bytes = node->find("maxBytes");
  if (max_bytes != nullptr && max_bytes->is_number()) {
    settings.max_bytes = max_bytes->as_int64(128ll * 1024 * 1024);
  }
  if (settings.fetch_timeout_ms < 1) settings.fetch_timeout_ms = 1;
  if (settings.max_bytes < 1) settings.max_bytes = 1;
  return settings;
}

// ---------------------------------------------------------------- 搜索辅助

/// 原版 LocalizedText 的所有语言变体（search.ts:34-37）。
std::vector<std::string> Variants(const Json* text) {
  std::vector<std::string> out;
  if (text == nullptr) return out;
  if (text->is_string()) {
    out.push_back(text->as_string());
    return out;
  }
  if (text->is_object()) {
    for (const auto& kv : text->object()) {
      if (kv.second.is_string()) out.push_back(kv.second.as_string());
    }
  }
  return out;
}

std::string Lowered(const std::string& text) {
  std::string out(text);
  for (char& c : out) {
    if (c >= 'A' && c <= 'Z') c = static_cast<char>(c - 'A' + 'a');
  }
  return out;
}

/// 一个插件的可搜索文本（原版 search.ts:39-49 的 SearchDocument 六个字段：
/// name / title / keywords / description / author / taxonomy）。
std::string SearchableText(const Json& plugin, const Json& metadata) {
  std::string text;
  text += plugin.get_string("name") + "\n";
  for (const std::string& variant : Variants(plugin.find("title"))) text += variant + "\n";
  for (const std::string& variant : Variants(plugin.find("description"))) {
    text += variant + "\n";
  }
  text += plugin.get_string("author") + "\n";
  const Json* plugin_metadata = plugin.find("metadata");
  if (plugin_metadata != nullptr) {
    const Json* keywords = plugin_metadata->find("keywords");
    if (keywords != nullptr && keywords->is_array()) {
      for (const Json& keyword : keywords->array()) {
        if (keyword.is_string()) text += keyword.as_string() + "\n";
      }
    }
    // taxonomy：category 标题 + 每个 label 标题的所有语言变体。
    const std::string category = plugin_metadata->get_string("category");
    if (!category.empty()) {
      const Json* categories = metadata.find("categories");
      const Json* declaration = categories == nullptr ? nullptr : categories->find(category);
      if (declaration != nullptr) {
        for (const std::string& variant : Variants(declaration->find("title"))) {
          text += variant + "\n";
        }
      }
    }
    const Json* labels = metadata.find("labels");
    const Json* own_labels = plugin_metadata->find("labels");
    if (labels != nullptr && own_labels != nullptr && own_labels->is_array()) {
      for (const Json& label : own_labels->array()) {
        if (!label.is_string()) continue;
        const Json* declaration = labels->find(label.as_string());
        if (declaration == nullptr) continue;
        for (const std::string& variant : Variants(declaration->find("title"))) {
          text += variant + "\n";
        }
      }
    }
  }
  return Lowered(text);
}

/// 原版 searchTerms（search.ts:24-31）的等价切词。
///
/// 原版做 NFKC 归一 + 按「CJK 连续段」切重叠二元组 + 其余按字母数字段切。
/// 本内核只做「小写 + 按非字母数字/非 ASCII 边界切同段」：ASCII 部分行为与原版
/// 一致；CJK 原版会把一段汉字切成重叠二元组以便无分词匹配，这里退化成
/// 「整段当一个词」—— 也就是「中文查询必须在该字段里连续出现」。
/// 这个偏差只影响召回率，不影响形状与错误码，写在 README。
std::vector<std::string> SearchTerms(const std::string& text) {
  std::vector<std::string> terms;
  const std::string lowered = Lowered(text);
  std::string token;
  auto flush = [&]() {
    if (!token.empty()) terms.push_back(token);
    token.clear();
  };
  for (char c : lowered) {
    const unsigned char u = static_cast<unsigned char>(c);
    if (u >= 0x80) {
      // 非 ASCII（含 CJK）：按字节累积，整段当一个词（见上面的偏差说明）。
      token.push_back(c);
      continue;
    }
    const bool alnum = (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9');
    if (alnum) {
      token.push_back(c);
    } else {
      flush();
    }
  }
  flush();
  return terms;
}

/// 原版 MarketQuery（dsh-plugin-market/src/types.ts:106-129）。
struct Query {
  std::string text;
  std::string category;
  std::vector<std::string> labels;
  std::string sort_kind = "index";
  std::string sort_direction = "desc";
  std::string sort_key;
  std::int64_t offset = 0;
  std::int64_t limit = 25;
  bool refresh = false;
};

bool ReadQuery(const Json* raw, Query* out, Status* error) {
  if (raw == nullptr) return true;
  if (!raw->is_object()) {
    *error = Status::Error(ErrorCode::kArgumentsInvalid, "query must be an object");
    return false;
  }
  out->text = raw->get_string("text");
  out->category = raw->get_string("category");
  const Json* labels = raw->find("labels");
  if (labels != nullptr && labels->is_array()) {
    for (const Json& label : labels->array()) {
      if (label.is_string()) out->labels.push_back(label.as_string());
    }
  }
  const Json* sort = raw->find("sort");
  if (sort != nullptr && sort->is_object()) {
    out->sort_kind = sort->get_string("kind");
    if (out->sort_kind.empty()) out->sort_kind = "index";
    out->sort_direction = sort->get_string("direction");
    out->sort_key = sort->get_string("id");
  }
  const Json* offset = raw->find("offset");
  if (offset != nullptr && offset->is_number()) {
    out->offset = offset->as_int64(0);
  }
  const Json* limit = raw->find("limit");
  if (limit != nullptr && limit->is_number()) {
    out->limit = limit->as_int64(25);
  }
  const Json* refresh = raw->find("refresh");
  if (refresh != nullptr && refresh->is_bool()) out->refresh = refresh->as_bool(false);
  return true;
}

/// 原版 listingOf / installationOf 的等价投影（index.ts:476-511）。
///
/// defaultVersion 的口径（index.ts:489-493）：「最高 compatible 且不带 prerelease
/// 的版本；若一个都没有，则最高 compatible 的 prerelease 版本。」
/// 本内核的 compatible 判据只有一个：engines.dsh 为空即 compatible；声明了
/// engines.dsh 就不 compatible —— 因为我们无法评估它是否满足本内核版本。
/// 这是如实，不是猜。exempted 恒 false（内核没有 version exemption 概念）。
Json ListingOf(const Json& plugin, const std::vector<InstalledBundle>& bundles) {
  Json entry = plugin;
  const std::string name = plugin.get_string("name");
  const Json* versions = plugin.find("versions");

  struct VersionView {
    const Json* version = nullptr;
    std::string text;
    bool compatible = false;
  };
  std::vector<VersionView> views;
  if (versions != nullptr && versions->is_array()) {
    for (const Json& version : versions->array()) {
      VersionView view;
      view.version = &version;
      view.text = version.get_string("version");
      const Json* engines = version.find("engines");
      const std::string range = engines == nullptr ? std::string() : engines->get_string("dsh");
      view.compatible = range.empty();
      views.push_back(view);
    }
  }

  JsonArray listed_versions;
  for (const VersionView& view : views) {
    Json listed = *view.version;
    MarketInstallTarget target = InstallTargetOf(name, *view.version);
    JsonObject install;
    install.emplace_back("spec", Json(target.spec));
    if (!target.registry.empty()) install.emplace_back("registry", Json(target.registry));
    listed["install"] = Json(std::move(install));

    JsonObject compatibility;
    if (view.compatible) {
      compatibility.emplace_back("compatible", Json(true));
    } else {
      compatibility.emplace_back("compatible", Json(false));
      compatibility.emplace_back("runtimeVersion", Json(std::string(kKernelRuntimeVersion)));
      const Json* engines = view.version->find("engines");
      JsonObject requirements;
      requirements.emplace_back(
          "engines.dsh", Json(engines == nullptr ? std::string() : engines->get_string("dsh")));
      compatibility.emplace_back("requirements", Json(std::move(requirements)));
      compatibility.emplace_back("exempted", Json(false));
    }
    listed["compatibility"] = Json(std::move(compatibility));
    // 原版 update 需要 pluginManager 知道「已装副本来自哪个 git 提交」
    // （pinnedGitOrigin）；本内核的 plugin/list 只记 source 字符串，故恒 false。
    listed["update"] = Json(false);
    listed_versions.push_back(std::move(listed));
  }
  entry["versions"] = Json(std::move(listed_versions));

  // defaultVersion（index.ts:489-493）。
  std::string default_version;
  std::string fallback;
  for (const VersionView& view : views) {
    if (!view.compatible) continue;
    if (!HasPrerelease(view.text)) {
      if (default_version.empty() || CompareSemver(view.text, default_version) > 0) {
        default_version = view.text;
      }
    }
    if (fallback.empty() || CompareSemver(view.text, fallback) > 0) fallback = view.text;
  }
  if (default_version.empty()) default_version = fallback;
  if (!default_version.empty()) entry["defaultVersion"] = Json(default_version);

  // installation（index.ts:502-511）：bundle 命中且版本相同 -> installed；
  // 版本不同 -> different-version / update-available；没装 -> not-installed。
  JsonObject installation;
  const InstalledBundle* bundle = nullptr;
  for (const InstalledBundle& candidate : bundles) {
    if (candidate.name == name) bundle = &candidate;
  }
  const std::string measured = default_version.empty() && !views.empty()
                                   ? views.front().text
                                   : default_version;
  if (bundle == nullptr || !bundle->installed) {
    installation.emplace_back("status", Json(std::string("not-installed")));
  } else if (bundle->version.empty()) {
    installation.emplace_back("status", Json(std::string("different-version")));
  } else if (bundle->version == measured) {
    installation.emplace_back("status", Json(std::string("installed")));
    installation.emplace_back("installedVersion", Json(bundle->version));
  } else {
    const bool newer = IsExactSemver(measured) && IsExactSemver(bundle->version) &&
                       CompareSemver(measured, bundle->version) > 0;
    installation.emplace_back(
        "status", Json(std::string(newer ? "update-available" : "different-version")));
    installation.emplace_back("installedVersion", Json(bundle->version));
  }
  entry["installation"] = Json(std::move(installation));
  return entry;
}

}  // namespace

// ---------------------------------------------------------------- listIndexes

Status PluginMarketListIndexes(const Json& args, Json* value, void* user) {
  (void)args;  // 原版 listIndexes() 形参表为空
  if (value == nullptr) {
    return Status::Error(ErrorCode::kGatewayInternal,
                         "pluginMarket/listIndexes needs an output slot");
  }
  EndpointContext* ctx = Context(user);
  const Settings settings = ReadSettings(ctx == nullptr ? nullptr : ctx->store);
  // 原版 sources()（index.ts:386-397）：同一 URL 只算一次；不可用的源**仍然
  // 出现在列表里**，只是多一个 error 字段（不是从列表消失）。
  JsonArray items;
  std::vector<std::string> seen;
  for (const std::string& url : settings.indexes) {
    if (std::find(seen.begin(), seen.end(), url) != seen.end()) continue;
    seen.push_back(url);
    JsonObject row;
    row.emplace_back("url", Json(url));
    NormalizedIndexUrl normalized = NormalizeIndexUrl(url);
    if (!normalized.ok) {
      row.emplace_back("error", Json(normalized.message));
    } else if (normalized.url != url) {
      row.emplace_back("error",
                       Json("Index URL is not in canonical form; use " + normalized.url));
    }
    items.push_back(Json(std::move(row)));
  }
  *value = Json(std::move(items));
  return Status();
}

// ---------------------------------------------------------------- setIndexes

Status PluginMarketSetIndexes(const Json& args, Json* value, void* user) {
  (void)value;  // 原版返回 void
  EndpointContext* ctx = Context(user);
  const Json* urls = args.find("urls");
  if (urls == nullptr) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "missing urls");
  }
  if (!urls->is_array()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "urls must be an array");
  }
  std::vector<std::string> normalized;
  const Settings settings = ReadSettings(ctx == nullptr ? nullptr : ctx->store);
  for (const Json& item : urls->array()) {
    if (!item.is_string()) {
      return Status::Error(ErrorCode::kArgumentsInvalid,
                           "urls must contain only strings");
    }
    const std::string text = item.as_string();
    // 原版 index.ts:203-205：已在配置里的 URL **原样保留**（哪怕它不合法），
    // 这样客户端能在一个坏源旁边继续增删别的源。
    if (std::find(settings.indexes.begin(), settings.indexes.end(), text) !=
        settings.indexes.end()) {
      normalized.push_back(text);
      continue;
    }
    NormalizedIndexUrl result = NormalizeIndexUrl(text);
    if (!result.ok) {
      return InvalidIndexUrl(text, IndexUrlReasonName(result.reason), result.message);
    }
    normalized.push_back(result.url);
  }
  // 查重（原版 index.ts:205-209，按规范化后的 href 比较）。
  for (std::size_t i = 0; i < normalized.size(); ++i) {
    for (std::size_t j = i + 1; j < normalized.size(); ++j) {
      if (normalized[i] != normalized[j]) continue;
      JsonObject details;
      details.emplace_back("url", Json(normalized[i]));
      details.emplace_back("reason", Json(std::string("duplicate")));
      return DomainError(kPluginMarketInvalidIndexUrl,
                         "Index source listed twice: " + normalized[i],
                         std::move(details));
    }
  }
  // 原版 index.ts:210-215：需要 settings 服务与 profile entry。
  if (ctx == nullptr || ctx->store == nullptr ||
      ctx->store->Find("plugin-market") == nullptr) {
    return DomainError(kPluginMarketSettingsUnavailable,
                       "Index sources require the settings service and its namespace",
                       JsonObject{});
  }
  JsonArray list;
  for (const std::string& url : normalized) list.push_back(Json(url));
  JsonObject patch;
  patch.emplace_back("indexes", Json(std::move(list)));
  settings::NamespaceView view;
  // store 只暴露非 const 的写接口；本 handler 从 const 指针进来，这里显式转掉
  // —— 与 settings 端点的既有做法同源（那些 handler 拿到的本来就是非 const）。
  Status status = const_cast<settings::SettingsStore*>(ctx->store)
                      ->Update("plugin-market", Json(std::move(patch)),
                               settings::kAnyRevision, &view);
  if (!status.ok()) return status;
  return const_cast<settings::SettingsStore*>(ctx->store)->Save();
}

// ---------------------------------------------------------------- search

Status PluginMarketSearch(const Json& args, Json* value, void* user) {
  if (value == nullptr) {
    return Status::Error(ErrorCode::kGatewayInternal,
                         "pluginMarket/search needs an output slot");
  }
  EndpointContext* ctx = Context(user);
  const std::string url = args.get_string("url");
  if (url.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "missing url");
  }
  const Json* raw_query = args.find("query");
  if (raw_query == nullptr) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "missing query");
  }
  Query query;
  Status query_error;
  if (!ReadQuery(raw_query, &query, &query_error)) return query_error;

  // 原版 index.ts:230-235 的两条 invalid-query，文案逐字照抄。
  if (query.offset < 0) {
    JsonObject details;
    details.emplace_back("field", Json(std::string("offset")));
    details.emplace_back("reason", Json(std::string("range")));
    return DomainError(kPluginMarketInvalidQuery,
                       "offset must be a non-negative integer", std::move(details));
  }
  if (query.limit < 1 || query.limit > kMaxLimit) {
    JsonObject details;
    details.emplace_back("field", Json(std::string("limit")));
    details.emplace_back("reason", Json(std::string("range")));
    return DomainError(kPluginMarketInvalidQuery,
                       "limit must be an integer from 1 to " + std::to_string(kMaxLimit),
                       std::move(details));
  }

  const Settings settings = ReadSettings(ctx == nullptr ? nullptr : ctx->store);
  // 原版 document()（index.ts:363-372）：先确认 url 是已配置的源。
  bool configured = false;
  for (const std::string& candidate : settings.indexes) {
    if (candidate == url) configured = true;
  }
  if (!configured) {
    JsonObject details;
    details.emplace_back("url", Json(url));
    return DomainError(kPluginMarketUnknownIndex,
                       "Not a configured index source: " + url, std::move(details));
  }
  NormalizedIndexUrl normalized = NormalizeIndexUrl(url);
  if (!normalized.ok) {
    return InvalidIndexUrl(url, IndexUrlReasonName(normalized.reason), normalized.message);
  }
  if (normalized.url != url) {
    return InvalidIndexUrl(url, "configured",
                           "Index URL is not in canonical form; use " + normalized.url);
  }

  // ---- 抓取 + 校验（原版 fetchIndex，index.ts:424-444）----
  net::HttpRequestOptions options;
  options.url = url;
  options.method = "GET";
  options.headers.emplace_back("accept", "application/json");
  options.timeout_ms = settings.fetch_timeout_ms;
  // 原版 maxBytes 默认 128 MiB、detail 相关另有上限；HttpRequest 自身硬顶 8 MiB，
  // 这里同样收口到 8 MiB（README 的偏离清单写明）。
  options.max_response_bytes = static_cast<int>(
      std::min<std::int64_t>(settings.max_bytes, 8ll * 1024 * 1024));
  net::HttpResponseData response;
  std::string error_text;
  const Status fetch_status = net::HttpRequest(options, &response, &error_text);
  if (!fetch_status.ok()) {
    const std::string reason = error_text.empty() ? fetch_status.message() : error_text;
    return FetchFailed(url, reason, "Could not fetch " + url + ": " + reason);
  }
  if (response.status >= 300 && response.status <= 399) {
    return FetchFailed(url, "redirected",
                       "Could not fetch " + url + ": redirect is not followed");
  }
  if (response.status < 200 || response.status > 299) {
    const std::string reason = "HTTP " + std::to_string(response.status);
    return FetchFailed(url, reason, "Could not fetch " + url + ": " + reason);
  }
  Json document;
  const Status parse_status = Json::Parse(response.body, &document);
  if (!parse_status.ok()) {
    return FetchFailed(url, parse_status.message(),
                       "Could not fetch " + url + ": " + parse_status.message());
  }
  MarketIndexParseResult parsed = ParseMarketIndex(document, url);
  if (!parsed.ok) {
    JsonObject details;
    details.emplace_back("url", Json(url));
    details.emplace_back("path", Json(parsed.error.path));
    details.emplace_back("reason", Json(parsed.error.reason));
    return DomainError(kPluginMarketInvalidIndex,
                       url + ": " + parsed.error.path + " " + parsed.error.reason,
                       std::move(details));
  }

  // ---- 匹配与排序（原版 search.ts:69-87 / :132-153）----
  const Json* plugins = parsed.index.find("plugins");
  const Json* metadata = parsed.index.find("metadata");
  const Json empty_metadata(JsonObject{});
  const Json& index_metadata = metadata == nullptr ? empty_metadata : *metadata;
  const JsonArray& plugin_list = plugins->array();
  const std::vector<std::string> terms = SearchTerms(query.text);
  std::vector<std::size_t> matching;
  for (std::size_t i = 0; i < plugin_list.size(); ++i) {
    const Json& plugin = plugin_list[i];
    const Json* plugin_metadata = plugin.find("metadata");
    if (!query.category.empty()) {
      const std::string category = plugin_metadata == nullptr
                                       ? std::string()
                                       : plugin_metadata->get_string("category");
      if (category != query.category) continue;
    }
    bool labels_match = true;
    for (const std::string& label : query.labels) {
      const Json* own = plugin_metadata == nullptr ? nullptr : plugin_metadata->find("labels");
      bool found = false;
      if (own != nullptr && own->is_array()) {
        for (const Json& item : own->array()) {
          if (item.is_string() && item.as_string() == label) found = true;
        }
      }
      if (!found) {
        labels_match = false;
        break;
      }
    }
    if (!labels_match) continue;
    if (!terms.empty()) {
      const std::string haystack = SearchableText(plugin, index_metadata);
      bool all_terms = true;
      for (const std::string& term : terms) {
        if (haystack.find(term) == std::string::npos) {
          all_terms = false;
          break;
        }
      }
      if (!all_terms) continue;
    }
    matching.push_back(i);
  }
  if (query.sort_kind == "published") {
    const bool ascending = query.sort_direction == "asc";
    std::stable_sort(matching.begin(), matching.end(),
                     [&](std::size_t left, std::size_t right) {
                       auto latest = [&](std::size_t position) {
                         std::int64_t stamp = 0;
                         const Json* versions = plugin_list[position].find("versions");
                         if (versions == nullptr || !versions->is_array()) return stamp;
                         for (const Json& version : versions->array()) {
                           stamp = std::max(stamp, version.get_int64("publishTimestamp", 0));
                         }
                         return stamp;
                       };
                       const std::int64_t a = latest(left);
                       const std::int64_t b = latest(right);
                       if (a == b) return false;
                       return ascending ? a < b : a > b;
                     });
  } else if (query.sort_kind == "key") {
    const bool ascending = query.sort_direction == "asc";
    std::stable_sort(matching.begin(), matching.end(),
                     [&](std::size_t left, std::size_t right) {
                       auto value_of = [&](std::size_t position) -> const Json* {
                         const Json* plugin_metadata = plugin_list[position].find("metadata");
                         if (plugin_metadata == nullptr) return nullptr;
                         const Json* sort_keys = plugin_metadata->find("sortKeys");
                         return sort_keys == nullptr ? nullptr : sort_keys->find(query.sort_key);
                       };
                       const Json* a = value_of(left);
                       const Json* b = value_of(right);
                       // 原版 search.ts:144-149：没有值的排在任何有值之后。
                       if (a == nullptr || b == nullptr) {
                         if (a == b) return false;
                         return a == nullptr;
                       }
                       const double x = a->as_double();
                       const double y = b->as_double();
                       if (x == y) return false;
                       return ascending ? x < y : x > y;
                     });
  }
  // relevance：本内核的文本匹配是布尔匹配、没有分数，于是与 index 同序
  // （README 的偏离清单里写明）。

  // ---- 本机已装清单（原版 pluginManager.listBundles 的等价物）----
  std::vector<InstalledBundle> bundles;
  if (ctx != nullptr && ctx->list_installed) ctx->list_installed(&bundles);

  // ---- 分页与投影（原版 index.ts:238-251）----
  const std::int64_t total = static_cast<std::int64_t>(matching.size());
  JsonArray entries;
  for (std::int64_t position = query.offset; position < total; ++position) {
    if (static_cast<std::int64_t>(entries.size()) >= query.limit) break;
    entries.push_back(ListingOf(plugin_list[static_cast<std::size_t>(position)], bundles));
  }
  // next 必须**先算**：下面 emplace_back("entries", move(entries)) 之后，
  // entries 就是空的 moved-from 向量，再取 size() 会恒得 0（探针实测抓到）。
  const std::int64_t next = query.offset + static_cast<std::int64_t>(entries.size());
  JsonObject out;
  out.emplace_back("url", Json(url));
  const Json* title = parsed.index.find("title");
  out.emplace_back("title", title == nullptr ? Json(std::string()) : *title);
  const Json* description = parsed.index.find("description");
  if (description != nullptr) out.emplace_back("description", *description);
  out.emplace_back("metadata", index_metadata);
  out.emplace_back("fetchedAt", Json(NowMs()));
  out.emplace_back("entries", Json(std::move(entries)));
  out.emplace_back("total", Json(total));
  out.emplace_back("nextOffset", next < total ? Json(next) : Json());
  *value = Json(std::move(out));
  return Status();
}

// ---------------------------------------------------------------- readEntryDetail

Status PluginMarketReadEntryDetail(const Json& args, Json* value, void* user) {
  (void)user;
  if (value == nullptr) {
    return Status::Error(ErrorCode::kGatewayInternal,
                         "pluginMarket/readEntryDetail needs an output slot");
  }
  (void)args;
  // 原版 index.ts:285-314：详情文档的 Markdown 来自
  //   * npm file CDN（jsdelivr / unpkg / npmmirror，dsh-plugin-detail 的 npmFiles），或
  //   * 钉住提交的 Git 部分克隆（dsh-plugin-market/src/detail-files.ts）。
  // 手机内核既没有 Git 客户端，也没有那三套 CDN 的读文件逻辑，把详情页做成
  // 「半真半假」比不做更糟。按本任务硬约束「宿主能力不够就如实写进报告」，
  // 这里只回原版既有的 detail-unavailable 形状（DetailFailureReason 含
  // git-unavailable）。
  JsonObject details;
  details.emplace_back("reason", Json(std::string("git-unavailable")));
  return DomainError(kPluginMarketDetailUnavailable,
                     "Detail documents need npm CDN or Git reads, which this kernel does "
                     "not implement",
                     std::move(details));
}

// ---------------------------------------------------------------- 推荐描述

Status PluginRecommendationDescribe(const Json& args, Json* value, void* user) {
  (void)user;
  if (value == nullptr) {
    return Status::Error(ErrorCode::kGatewayInternal,
                         "pluginRecommendations/describe needs an output slot");
  }
  (void)args;
  // 原版 plugin-recommendations/src/index.ts:87-98 的四步判定：
  //   1. 服务正在卸载          -> refused closing
  //   2. agent 不是 live root  -> refused not-live-root
  //   3. 卡片提案里没有该 callId -> refused unknown
  //   4. bundle 不在 eligible 目录 -> refused unavailable
  //   否则 available{title, description, enabled}
  //
  // 手机内核缺两样**真源**：
  //   * actionCards 的卡片记录（第 3 步的数据源）—— 内核没有 actionCards 服务；
  //   * pluginManager 的 bundle 清单与 eligible()（第 4 步的数据源）—— 内核的
  //     plugin/list 只有 name/version/entry/source，没有 official / optional /
  //     availability / readOnlyReason / error 这五个 eligible 判据。
  // 于是第 3 步恒成立、第 4 步也恒成立：本内核**只会**回 refused。
  // 回 unknown 正是原版「这条 callId 不在卡片记录里」的字面结论；刻意
  // **不编造** title/description —— 那等于凭空造目录，比空态更糟。
  JsonObject out;
  out.emplace_back("status", Json(std::string("refused")));
  out.emplace_back("reason", Json(std::string("unknown")));
  *value = Json(std::move(out));
  return Status();
}

}  // namespace dsh::recommend
