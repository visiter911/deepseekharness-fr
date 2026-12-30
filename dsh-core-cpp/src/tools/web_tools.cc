// SPDX-License-Identifier: Apache-2.0
// src/tools/web_tools.cc —— 原版 dsh-tool-web 的 web_search / web_fetch 内核实现。
//
// 原版逐条对照（行号即 node_modules/@deepseek-ai/ 下文件的行号）：
//
// 【工具面】
//   * 两个工具的 name/description/parameters：search.ts:365-402、fetch.ts:458-497。
//   * web_search 参数校验 parseSearchArgs：search.ts:51-63（非空数组、数量上限、
//     非空白串、完全相同串去重保首现顺序）。报错原文见 search.ts:56/59/61。
//   * 多 query 并发 + 合并 mergeSearchResults：search.ts:265-329（轮询取同一排名、
//     按 URL 去重、maxResults 截断并置 droppedSource、每段答案加 "### <query>" 标题）。
//   * 输出格式 formatSearchOutput：search.ts:85-107。
//   * meta 形状 WebSearchMeta：search.ts:128-135 + searchMetaFromValue:186-192 +
//     projectSource:146-158（sources 只带 url/title/snippet/publishedAt）。
//   * web_fetch 参数校验 parseFetchArgs：fetch.ts:106-109。
//   * renderBody / 截断页脚 / renderFetchOutput：fetch.ts:242-262/265/328-337。
//   * meta 形状 WebFetchMeta：fetch.ts:371-378 + fetchMetaFromValue:392-394。
//   * 上限常量：search.ts:20-31、index.ts:20-36。
//   * trust.ts:7 EXTERNAL_WEB_CONTENT_NOTICE。
//
// 【提供方协议】
//   * DeepSeek Search API：dsh-web-deepseek-api/src/search.ts:99-114（POST {base}/search，
//     body {query, count, need_content:false, ori_question?}，count = min(配置, 请求上限)）；
//     响应映射 mapSearchResponse:48-64；base 默认 DEEPSEEK_WEB_API_BASE_URL:16；
//     5 QPS 限速 search.ts:121-136；传输头 transport.ts:194-206（redirect:'error'、
//     content-type/accept/user-agent 'deepseek-harness/0.0.1'）。
//   * DeepSeek Fetch API：dsh-web-deepseek-api/src/fetch.ts:51-62（POST {base}/fetch，
//     body {url}，响应 {content}，statusCode 固定 200、truncated false）。
//   * 旧版 Anthropic Messages 搜索：dsh-web-search-deepseek/src/provider.ts:235-323
//     （POST {base}/messages，tools:[{type:'web_search_20250305',name:'web_search',
//     max_uses}]，thinking:{type:'disabled'}），响应映射 mapAnthropicResponse:159-188，
//     citation 补齐 citationSnippets:135-146，默认 base/model/version/maxTokens/maxUses
//     见 provider.ts:34-46。
//   * 本地 HTTP 抓取：dsh-web-fetch-http/src/provider.ts:55-165（User-Agent
//     index.ts:23、maxResponseBytes 5MB / maxBodyChars 100000 / timeout 30s /
//     maxRedirects 5 且只跟同源 provider.ts:71-105、content-type 分类 policy.ts:78-84、
//     charset policy.ts:92-115、Content-Length 超限直接拒 provider.ts:174-181）。
//
// 【提供方选择】dsh-web/src/index.ts:229-239（搜索优先级）/266-272（抓取）/
//   304-329（解析与错误码）。内核只有 llm/models 一条模型路由，没有原版的
//   deepseek-official / deepseek-account 路由 id，因此搜索优先级固定按
//   OTHER_ROUTE_SEARCH_PROVIDER（index.ts:67 = deepseek-search-api）处理。
//
// 与原文的**有意偏差**（每条都在报告里列明）：
//   1) 抓取未配置 fetchProvider 时优先 deepseek-fetch-api（任务要求「抓取默认走
//      DeepSeek Fetch API」）；原版此时两个提供方都可用会报 WEB_PROVIDER_AMBIGUOUS
//      （index.ts:324-327）。
//   2) 字符长度按 UTF-8 码点计，原版按 UTF-16 code unit 计（只在 emoji 等星平面
//      字符上差 1，行为见 report）。
//   3) 并发搜索用 std::thread；原版是同一事件循环上的 Promise 并发。

#include "dsh/tools/web_tools.h"

#include <algorithm>
#include <chrono>
#include <cstdint>
#include <cstdlib>
#include <mutex>
#include <string>
#include <string_view>
#include <thread>
#include <utility>
#include <vector>

#include "dsh/tools/web_http.h"
#include "dsh/tools/web_markdown.h"
#include "dsh/settings/store.h"

namespace dsh::tools {
namespace {

// ---------------------------------------------------------------- 字面量
//
// 全部逐字取自原版；改字就是改模型可见契约。

/// dsh-web-deepseek-api/src/search.ts:16。
constexpr char kDeepSeekWebApiBaseUrl[] = "https://api.deepseek.com/v1/tools";
/// dsh-web-deepseek-api/src/transport.ts:10。
constexpr char kDeepSeekLanguageUserAgent[] = "deepseek-harness/0.0.1";
/// dsh-web-search-deepseek/src/provider.ts:34。
constexpr char kLegacyDefaultBaseUrl[] = "https://api.deepseek.com/anthropic/v1";
/// provider.ts:37。
constexpr char kLegacyDefaultModel[] = "deepseek-v4-flash";
/// provider.ts:40。
constexpr char kLegacyDefaultApiVersion[] = "2023-06-01";
/// provider.ts:43。
constexpr std::int64_t kLegacyDefaultMaxTokens = 4096;
/// provider.ts:46。
constexpr std::int64_t kLegacyDefaultMaxUses = 5;
/// dsh-web-fetch-http/src/index.ts:23 DEFAULT_USER_AGENT。
constexpr char kLocalFetchUserAgent[] =
    "deepseek-harness/0.0.1 (+https://github.com/deepseek-ai)";
/// dsh-web-fetch-http/src/index.ts:46-51 的 Config 默认值。
constexpr std::size_t kLocalFetchMaxResponseBytes = 5000000;
constexpr std::int64_t kLocalFetchMaxBodyChars = 100000;
constexpr int kLocalFetchTimeoutMs = 30000;
constexpr int kLocalFetchMaxRedirects = 5;
/// dsh-web-fetch-http/src/policy.ts:13。
constexpr std::size_t kWebFetchMaxUrlLength = 2048;
/// search.ts:34 SUMMARY_ELLIPSIS。
constexpr char kSummaryEllipsis[] = "\xE2\x80\xA6";  // U+2026
/// dsh-web-deepseek-api/src/search.ts:25 ORIGINAL_QUESTION_MAX_CHARS。
constexpr std::size_t kOriginalQuestionMaxChars = 128;
/// dsh-web-deepseek-api/src/search.ts:19 DEEPSEEK_DEFAULT_COUNT。
constexpr std::int64_t kDeepSeekDefaultCount = 10;
/// dsh-web-deepseek-api/src/search.ts:22 DEEPSEEK_SEARCH_REQUESTS_PER_SECOND。
constexpr std::int64_t kDeepSeekSearchRequestsPerSecond = 5;

std::int64_t MonotonicMs() {
  using namespace std::chrono;
  return duration_cast<milliseconds>(steady_clock::now().time_since_epoch()).count();
}

std::string TrimSpace(std::string_view text) {
  std::size_t begin = 0;
  while (begin < text.size() && (text[begin] == ' ' || text[begin] == '\t' ||
                                 text[begin] == '\r' || text[begin] == '\n' ||
                                 text[begin] == '\f' || text[begin] == '\v')) {
    ++begin;
  }
  std::size_t end = text.size();
  while (end > begin && (text[end - 1] == ' ' || text[end - 1] == '\t' ||
                         text[end - 1] == '\r' || text[end - 1] == '\n' ||
                         text[end - 1] == '\f' || text[end - 1] == '\v')) {
    --end;
  }
  return std::string(text.substr(begin, end - begin));
}

std::string LowerText(std::string_view text) {
  std::string out(text);
  for (char& c : out) {
    if (c >= 'A' && c <= 'Z') c = static_cast<char>(c - 'A' + 'a');
  }
  return out;
}

/// UTF-8 码点数（原版用 string.length，即 UTF-16 code unit 数；见文件头偏差 2）。
std::size_t Utf8Length(const std::string& text) {
  std::size_t count = 0;
  for (std::size_t i = 0; i < text.size();) {
    const unsigned char c = static_cast<unsigned char>(text[i]);
    if (c < 0x80) i += 1;
    else if ((c >> 5) == 0x6) i += 2;
    else if ((c >> 4) == 0xE) i += 3;
    else if ((c >> 3) == 0x1E) i += 4;
    else i += 1;
    ++count;
  }
  return count;
}

/// 按 UTF-8 码点截断，绝不切在多字节序列中间。
std::string Utf8Prefix(const std::string& text, std::size_t max_chars) {
  std::size_t count = 0;
  for (std::size_t i = 0; i < text.size();) {
    if (count == max_chars) return text.substr(0, i);
    const unsigned char c = static_cast<unsigned char>(text[i]);
    if (c < 0x80) i += 1;
    else if ((c >> 5) == 0x6) i += 2;
    else if ((c >> 4) == 0xE) i += 3;
    else if ((c >> 3) == 0x1E) i += 4;
    else i += 1;
    if (i > text.size()) i = text.size();
    ++count;
  }
  return text;
}

/// JS 的 /\s+/gu 折叠成单个空格（含全角/不换行空格）。
std::string CollapseWhitespaceToSpaces(const std::string& text) {
  static const char* const kSpaces[] = {"\xC2\xA0", "\xE3\x80\x80"};  // NBSP / IDEOGRAPHIC SPACE
  std::string replaced;
  replaced.reserve(text.size());
  for (std::size_t i = 0; i < text.size();) {
    bool matched = false;
    for (const char* sequence : kSpaces) {
      const std::size_t length = std::string(sequence).size();
      if (text.compare(i, length, sequence) == 0) {
        replaced.push_back(' ');
        i += length;
        matched = true;
        break;
      }
    }
    if (matched) continue;
    char c = text[i];
    if (c == '\t' || c == '\n' || c == '\r' || c == '\f' || c == '\v') c = ' ';
    replaced.push_back(c);
    ++i;
  }
  std::string out;
  bool previous_space = false;
  for (const char c : replaced) {
    if (c == ' ') {
      if (previous_space) continue;
      previous_space = true;
    } else {
      previous_space = false;
    }
    out.push_back(c);
  }
  return TrimSpace(out);
}

// ---------------------------------------------------------------- URL 工具

/// 取 URL 的 hostname（search.ts:66-75 sourceLabel 用：new URL(url).hostname）。
/// 解析不出来返回空串，调用方回落成原始 URL。
std::string HostnameOf(const std::string& url) {
  const std::size_t scheme = url.find("://");
  if (scheme == std::string::npos) return std::string();
  std::string rest = url.substr(scheme + 3);
  const std::size_t end = rest.find_first_of("/?#");
  if (end != std::string::npos) rest = rest.substr(0, end);
  const std::size_t at = rest.rfind('@');
  if (at != std::string::npos) rest = rest.substr(at + 1);
  if (!rest.empty() && rest.front() == '[') {
    const std::size_t close = rest.find(']');
    if (close != std::string::npos) return rest.substr(0, close + 1);
  }
  const std::size_t colon = rest.rfind(':');
  if (colon != std::string::npos) rest = rest.substr(0, colon);
  return rest;
}

/// search.ts:66-75 sourceLabel：有 title 用 title，否则 hostname，再不行原始 URL。
std::string SourceLabel(const std::string& url, const std::string& title) {
  if (!title.empty()) return title;
  const std::string host = HostnameOf(url);
  return host.empty() ? url : host;
}

// ---------------------------------------------------------------- 数据形状

/// 搜图结果里的图片信息（官方文档的 results[].image 对象）。
///
/// 字段：originurl（原图地址）/ image_alt（图片描述）/ url（可直接展示的图片地址）/
/// thumbnail_url（缩略图）。文本搜索结果没有这个对象。
struct WebSourceImage {
  bool present = false;
  std::string origin_url;
  std::string alt;
  std::string url;
  std::string thumbnail_url;
};

/// 一个搜索来源（dsh-web/types.ts 的 WebSearchSource 投影）。
struct WebSource {
  std::string url;
  std::string title;
  std::string snippet;
  std::string summary;
  std::string published_at;
  /// 0.4 搜图：图片来源信息；文本搜索时 present=false（不影响既有形状）。
  WebSourceImage image;
};

/// 一次搜索的接缝结果（dsh-web 的 WebSearchResult）。
struct WebSearchResult {
  bool has_content = false;
  std::string content;
  std::vector<WebSource> sources;
  bool truncated = false;
};

/// 一次抓取的正文（dsh-web 的 WebFetchBody）。
struct WebFetchBody {
  bool html = false;  ///< true = kind 'html'；false = kind 'text'
  std::string content;
};

/// 一次抓取的接缝结果（dsh-web 的 WebFetchResult）。
struct WebFetchResult {
  std::string url;
  int status_code = 0;
  WebFetchBody body;
  bool truncated = false;
};

// ---------------------------------------------------------------- JSON 帮助

/// 从 JSON 里取一个字符串成员（缺失或非字符串返回空串）。
std::string JsonString(const Json& object, std::string_view key) {
  const Json* value = object.find(key);
  if (value == nullptr || !value->is_string()) return std::string();
  return value->as_string();
}

// ---------------------------------------------------------------- 5 QPS 限速
//
// dsh-web-deepseek-api/src/search.ts:121-136 waitForRequestSlot：一秒窗口内最多
// limit 次请求，超过就等到最老的那次滑出窗口（+1001ms）。进程内共享。

class RequestRateLimiter final {
 public:
  void Wait(std::int64_t limit) {
    if (limit <= 0) return;
    for (;;) {
      std::int64_t wait_ms = 0;
      {
        std::lock_guard<std::mutex> lock(mutex_);
        const std::int64_t now = MonotonicMs();
        while (!starts_.empty() && starts_.front() < now - 1000) starts_.erase(starts_.begin());
        if (static_cast<std::int64_t>(starts_.size()) < limit) {
          starts_.push_back(now);
          return;
        }
        wait_ms = starts_.front() + 1001 - now;
      }
      if (wait_ms <= 0) wait_ms = 1;
      std::this_thread::sleep_for(std::chrono::milliseconds(wait_ms));
    }
  }

 private:
  std::mutex mutex_;
  std::vector<std::int64_t> starts_;
};

RequestRateLimiter* GlobalRateLimiter() {
  static RequestRateLimiter limiter;
  return &limiter;
}

// ---------------------------------------------------------------- 提供商 id
//
// dsh-web-deepseek-api/src/search.ts:13、fetch.ts:13、
// dsh-web-search-deepseek/src/provider.ts:27、dsh-web-fetch-http/src/provider.ts:30。

constexpr char kApiSearchProviderId[] = "deepseek-search-api";
constexpr char kLegacySearchProviderId[] = "deepseek-official";
constexpr char kApiFetchProviderId[] = "deepseek-fetch-api";
constexpr char kLocalFetchProviderId[] = "http";

// ---------------------------------------------------------------- 凭据

/// 读环境变量（原版从 credentials 服务读；内核没有那个服务，退回启动环境变量）。
std::string EnvOrEmpty(const std::string& name) {
  if (name.empty()) return std::string();
  const char* value = std::getenv(name.c_str());
  return value == nullptr ? std::string() : std::string(value);
}

/// Search/Fetch API 使用的凭据：
///   1) 能力自带的 *ApiKeyEnv（原版 index.ts:222-230 的 own-endpoint 分支）；
///   2) 当前模型路由的 api_key（原版 ruleSources 的 officialSource，index.ts:266-273）。
std::string ApiCredential(const std::string& own_env, const std::string& llm_api_key) {
  if (!own_env.empty()) {
    const std::string from_env = EnvOrEmpty(own_env);
    if (!from_env.empty()) return from_env;
  }
  return llm_api_key;
}

/// 旧版 Messages 搜索的凭据（provider.ts:332-369 authHeaders 的顺序）：
///   1) 字面量 apiKey；2) apiKeyEnv 环境变量；3) 当前模型路由的 api_key。
std::string LegacyCredential(const WebToolSettings& settings) {
  if (!settings.legacy_api_key.empty()) return settings.legacy_api_key;
  const std::string from_env = EnvOrEmpty(settings.legacy_api_key_env);
  if (!from_env.empty()) return from_env;
  return settings.llm_api_key;
}

std::string ApiSearchBaseUrl(const WebToolSettings& settings) {
  return settings.api_search_base_url.empty() ? std::string(kDeepSeekWebApiBaseUrl)
                                              : settings.api_search_base_url;
}

std::string ApiFetchBaseUrl(const WebToolSettings& settings) {
  return settings.api_fetch_base_url.empty() ? std::string(kDeepSeekWebApiBaseUrl)
                                             : settings.api_fetch_base_url;
}

std::string LegacyBaseUrl(const WebToolSettings& settings) {
  return settings.legacy_base_url.empty() ? std::string(kLegacyDefaultBaseUrl)
                                         : settings.legacy_base_url;
}

/// 拼 {base}{path}，不重复尾斜杠（transport.ts:349-352 joinPath）。
std::string JoinPath(const std::string& base_url, const std::string& path) {
  std::string base = base_url;
  while (!base.empty() && base.back() == '/') base.pop_back();
  return base + path;
}

// ---------------------------------------------------------------- 响应解析
//
// 逐条对齐 dsh-web-deepseek-api/src/search.ts:48-64 mapSearchResponse。

struct ParseFailure {
  bool failed = false;
  std::string message;
};

ParseFailure InvalidResponse() {
  // transport.ts:159-161 invalidResponse()。
  ParseFailure failure;
  failure.failed = true;
  failure.message = "DeepSeek returned an invalid response body";
  return failure;
}

/// 上游 HTTP 失败的错误文本（transport.ts:217-248）。
std::string HttpErrorText(int status, const std::string& body) {
  std::string message = "DeepSeek API error (HTTP " + std::to_string(status) + ")";
  Json parsed;
  if (Json::Parse(body, &parsed).ok() && parsed.is_object()) {
    std::string detail;
    const Json* error = parsed.find("error");
    if (error != nullptr) {
      if (error->is_string()) {
        detail = error->as_string();
      } else if (error->is_object()) {
        detail = error->get_string("message");
      }
    }
    if (detail.empty()) detail = parsed.get_string("message");
    if (!detail.empty()) message += ": " + detail;
  }
  return message;
}

/// 从搜索结果项里读 image 对象（0.4 搜图）。
///
/// 官方文档：每项可能有 image{originurl?, image_alt, url?, thumbnail_url?}。
/// 字段是**可选**的，缺失/非字符串一律当空串（不因此判整个响应非法 ——
/// 图片字段是装饰信息，缺了仍然有 title/url/snippet 可用）。
WebSourceImage ReadSourceImage(const Json& item) {
  WebSourceImage image;
  const Json* node = item.find("image");
  if (node == nullptr || !node->is_object()) return image;
  image.present = true;
  image.origin_url = JsonString(*node, "originurl");
  image.alt = JsonString(*node, "image_alt");
  image.url = JsonString(*node, "url");
  image.thumbnail_url = JsonString(*node, "thumbnail_url");
  return image;
}

/// Search API 响应 -> WebSearchResult（search.ts:48-64）。
///
/// 0.4：兼容 **文本搜索** 与 **搜图** 两种响应。判据是每个结果项有没有 image 对象：
///   * 文本项：沿用原严格校验（url/title/snippet 必须存在且是字符串，缺一个整份非法）；
///   * 图片项：官方文档里 title/url/snippet 仍是必填，但 image 里的字段都可选；
///     所以这里对**带 image 的项**放宽 —— 只要 url 或 image.url 有一个非空即可。
/// 这是有意的放宽：搜图接口的 image_alt 可能为空、url 可能为空，硬按文本口径会
/// 把合法响应判成非法。
bool MapSearchResponse(const Json& payload, WebSearchResult* out, ParseFailure* failure) {
  const Json* results = payload.is_object() ? payload.find("results") : nullptr;
  if (results == nullptr || !results->is_array()) {
    *failure = InvalidResponse();
    return false;
  }
  for (const Json& item : results->array()) {
    if (!item.is_object()) {
      *failure = InvalidResponse();
      return false;
    }
    const Json* image_node = item.find("image");
    if (image_node != nullptr && image_node->is_object()) {
      // ---- 搜图项（宽松口径）----
      WebSource source;
      source.url = JsonString(item, "url");
      if (const Json* title = item.find("title"); title != nullptr && title->is_string()) {
        source.title = title->as_string();
      }
      if (const Json* snippet = item.find("snippet");
          snippet != nullptr && snippet->is_string()) {
        source.snippet = snippet->as_string();
      }
      source.summary = JsonString(item, "summary");
      source.published_at = JsonString(item, "date");
      source.image = ReadSourceImage(item);
      // 来源 URL：优先顶层的 url（引用地址），没有再退回图片地址。
      if (source.url.empty()) source.url = source.image.url;
      if (source.url.empty() && source.image.thumbnail_url.empty()) {
        *failure = InvalidResponse();
        return false;
      }
      if (source.url.empty()) source.url = source.image.thumbnail_url;
      out->sources.push_back(std::move(source));
      continue;
    }
    const Json* url = item.find("url");
    const Json* title = item.find("title");
    const Json* snippet = item.find("snippet");
    if (url == nullptr || !url->is_string() || url->as_string().empty() || title == nullptr ||
        !title->is_string() || snippet == nullptr || !snippet->is_string()) {
      *failure = InvalidResponse();
      return false;
    }
    const Json* summary = item.find("summary");
    if (summary != nullptr && !summary->is_null() && !summary->is_string()) {
      *failure = InvalidResponse();
      return false;
    }
    const Json* date = item.find("date");
    if (date != nullptr && !date->is_null() && !date->is_string()) {
      *failure = InvalidResponse();
      return false;
    }
    WebSource source;
    source.url = url->as_string();
    // search.ts:57-60：空 title/snippet 不写；summary/date 只在非空字符串时写。
    if (!title->as_string().empty()) source.title = title->as_string();
    if (!snippet->as_string().empty()) source.snippet = snippet->as_string();
    if (summary != nullptr && summary->is_string() && !summary->as_string().empty()) {
      source.summary = summary->as_string();
    }
    if (date != nullptr && date->is_string() && !date->as_string().empty()) {
      source.published_at = date->as_string();
    }
    out->sources.push_back(std::move(source));
  }
  out->truncated = false;
  return true;
}

/// provider.ts:135-146 citationSnippets：从 text 块的 citations[] 建 url->cited_text
/// （首次出现胜）。
void CollectCitationSnippets(const Json& blocks,
                             std::vector<std::pair<std::string, std::string>>* out) {
  if (!blocks.is_array()) return;
  for (const Json& block : blocks.array()) {
    if (!block.is_object() || JsonString(block, "type") != "text") continue;
    const Json* citations = block.find("citations");
    if (citations == nullptr || !citations->is_array()) continue;
    for (const Json& cite : citations->array()) {
      if (!cite.is_object()) continue;
      const std::string url = JsonString(cite, "url");
      const std::string cited = JsonString(cite, "cited_text");
      if (url.empty() || cited.empty()) continue;
      bool seen = false;
      for (const auto& kv : *out) {
        if (kv.first == url) {
          seen = true;
          break;
        }
      }
      if (!seen) out->emplace_back(url, cited);
    }
  }
}

/// provider.ts:159-188 mapAnthropicResponse。
bool MapAnthropicResponse(const Json& payload, WebSearchResult* out, ParseFailure* failure) {
  const Json* blocks = payload.is_object() ? payload.find("content") : nullptr;
  std::vector<const Json*> result_blocks;
  std::vector<std::pair<std::string, std::string>> snippets;
  if (blocks != nullptr && blocks->is_array()) {
    for (const Json& block : blocks->array()) {
      if (!block.is_object()) continue;
      if (JsonString(block, "type") == "web_search_tool_result") result_blocks.push_back(&block);
    }
    CollectCitationSnippets(*blocks, &snippets);
  }
  if (result_blocks.empty()) {
    // provider.ts:164-169：没有原生搜索结果块就是错误，不做「抓正文」兜底。
    failure->failed = true;
    failure->message =
        "DeepSeek returned no web_search_tool_result blocks; the request may not have "
        "triggered native web search";
    return false;
  }
  std::vector<std::string> seen;
  for (const Json* block : result_blocks) {
    const Json* content = block->find("content");
    if (content == nullptr || !content->is_array()) continue;
    for (const Json& item : content->array()) {
      if (!item.is_object()) continue;
      if (JsonString(item, "type") != "web_search_result") continue;
      const std::string url = JsonString(item, "url");
      if (url.empty()) continue;
      bool duplicate = false;
      for (const std::string& existing : seen) {
        if (existing == url) {
          duplicate = true;
          break;
        }
      }
      if (duplicate) continue;
      seen.push_back(url);
      WebSource source;
      source.url = url;
      const std::string title = JsonString(item, "title");
      if (!title.empty()) source.title = title;
      std::string snippet = JsonString(item, "snippet");
      if (snippet.empty()) {
        for (const auto& kv : snippets) {
          if (kv.first == url) {
            snippet = kv.second;
            break;
          }
        }
      }
      if (!snippet.empty()) source.snippet = snippet;
      const std::string page_age = JsonString(item, "page_age");
      if (!page_age.empty()) source.published_at = page_age;
      out->sources.push_back(std::move(source));
    }
  }
  out->truncated = false;
  return true;
}

/// 传输失败 -> 人读文本（transport.ts:207-215/281-299 的语义：
/// 网络失败带端点与恢复指引；超时/取消要能分辨）。
std::string TransportMessage(const WebHttpFailure& failure, const Status& status,
                             const std::string& endpoint) {
  switch (failure) {
    case WebHttpFailure::kTimeout:
      return "DeepSeek web request timed out (30s budget); the web request used endpoint \"" +
             endpoint + "\"";
    case WebHttpFailure::kTooLarge:
      return "DeepSeek returned a response larger than the allowed limit";
    case WebHttpFailure::kBlockedRedirect:
      return "DeepSeek web request was redirected, and redirects are not followed: " +
             status.message();
    case WebHttpFailure::kInvalidUrl:
      return "DeepSeek web request used an invalid endpoint \"" + endpoint + "\"";
    case WebHttpFailure::kParse:
      return "DeepSeek returned an unprocessable response body: " + status.message();
    case WebHttpFailure::kNetwork:
    case WebHttpFailure::kNone:
    default:
      return "DeepSeek web request failed: " + status.message() + " (endpoint \"" + endpoint +
             "\")";
  }
}

// ---------------------------------------------------------------- 搜索提供方

struct SearchOutcome {
  bool ok = false;
  std::string message;  ///< ok=false 时的人读原因
  WebSearchResult result;
};

/// DeepSeek Search API（search.ts:99-114）。
SearchOutcome SearchViaApi(const WebToolSettings& settings, const std::string& query,
                           std::int64_t max_results, const std::string& original_question) {
  SearchOutcome outcome;
  const std::string credential =
      ApiCredential(settings.api_search_api_key_env, settings.llm_api_key);
  if (credential.empty()) {
    // transport.ts:343-346 WEB_PROVIDER_CREDENTIAL_MISSING 的可读版。
    outcome.message =
        "DeepSeek Search API has no credential to send; configure the API key on the Models "
        "page (settings llm.api_key) or set web-deepseek-api.searchApiKeyEnv";
    return outcome;
  }
  // search.ts:106：count = min(配置, 请求的 maxResults)。
  std::int64_t count = settings.api_count > 0 ? settings.api_count : kDeepSeekDefaultCount;
  if (max_results > 0 && max_results < count) count = max_results;
  JsonObject body;
  body.emplace_back("query", Json(query));
  body.emplace_back("count", Json(count));
  // search.ts:107 need_content:false：只要来源列表，不要正文。
  body.emplace_back("need_content", Json(false));
  // search.ts:101/108 + index.ts:183-185：sendOriginalQuestion 打开且问题非空时带
  // ori_question，并按 search.ts:160-164 折叠空白、截到 128 个码点。
  if (settings.api_send_original_question) {
    const std::string collapsed = CollapseWhitespaceToSpaces(original_question);
    if (!collapsed.empty()) {
      body.emplace_back("ori_question", Json(Utf8Prefix(collapsed, kOriginalQuestionMaxChars)));
    }
  }
  const std::string body_text = Json(JsonObject(std::move(body))).dump();
  const std::string endpoint = JoinPath(ApiSearchBaseUrl(settings), "/search");

  // search.ts:121-136 的 QPS 限速（按配置值，默认 5）。
  GlobalRateLimiter()->Wait(settings.api_requests_per_second > 0
                                ? settings.api_requests_per_second
                                : kDeepSeekSearchRequestsPerSecond);

  WebHttpRequest request;
  request.url = endpoint;
  request.method = "POST";
  request.headers.emplace_back("content-type", "application/json");
  request.headers.emplace_back("accept", "application/json");
  request.headers.emplace_back("user-agent", kDeepSeekLanguageUserAgent);
  // transport.ts:333-336：API key 走 Authorization: Bearer。
  request.headers.emplace_back("authorization", "Bearer " + credential);
  request.body = body_text;
  request.timeout_ms =
      settings.search_timeout_ms > 0 ? settings.search_timeout_ms : kWebToolTimeoutMs;
  request.max_response_bytes = 8u * 1024u * 1024u;
  // transport.ts:196 redirect:'error'：一个重定向都不跟。
  request.max_redirects = 0;

  WebHttpResponse response;
  WebHttpFailure failure = WebHttpFailure::kNone;
  const Status status = WebHttpDo(request, &response, &failure);
  if (!status.ok()) {
    outcome.message = TransportMessage(failure, status, endpoint);
    return outcome;
  }
  if (response.status < 200 || response.status >= 300) {
    outcome.message = HttpErrorText(response.status, response.body);
    return outcome;
  }
  Json payload;
  if (!Json::Parse(response.body, &payload).ok()) {
    outcome.message = "DeepSeek returned an unprocessable response body";
    return outcome;
  }
  ParseFailure parse;
  if (!MapSearchResponse(payload, &outcome.result, &parse)) {
    outcome.message = parse.message;
    return outcome;
  }
  outcome.ok = true;
  return outcome;
}

/// 旧版 Anthropic Messages 搜索（dsh-web-search-deepseek/src/provider.ts:235-323）。
SearchOutcome SearchViaLegacyMessages(const WebToolSettings& settings,
                                      const std::string& query) {
  SearchOutcome outcome;
  const std::string credential = LegacyCredential(settings);
  if (credential.empty()) {
    // provider.ts:361-368 的可读版。
    outcome.message =
        "DeepSeek search has no API key for \"" +
        (settings.legacy_api_key_env.empty() ? std::string("DEEPSEEK_API_KEY")
                                             : settings.legacy_api_key_env) +
        "\"; configure the API key on the Models page or set a literal \"apiKey\" in the "
        "web-search-deepseek config";
    return outcome;
  }
  const std::string endpoint = JoinPath(LegacyBaseUrl(settings), "/messages");
  const std::string model =
      settings.legacy_model.empty() ? std::string(kLegacyDefaultModel) : settings.legacy_model;
  const std::string api_version = settings.legacy_api_version.empty()
                                      ? std::string(kLegacyDefaultApiVersion)
                                      : settings.legacy_api_version;
  const std::int64_t max_tokens =
      settings.legacy_max_tokens > 0 ? settings.legacy_max_tokens : kLegacyDefaultMaxTokens;
  const std::int64_t max_uses =
      settings.legacy_max_uses > 0 ? settings.legacy_max_uses : kLegacyDefaultMaxUses;

  // provider.ts:243-252 的请求体（字段名逐个照抄）。
  JsonObject message;
  message.emplace_back("role", Json(std::string("user")));
  {
    JsonArray content;
    JsonObject text_block;
    text_block.emplace_back("type", Json(std::string("text")));
    text_block.emplace_back(
        "text", Json(std::string("Perform a web search for the query: ") + query));
    content.emplace_back(Json(JsonObject(std::move(text_block))));
    message.emplace_back("content", Json(std::move(content)));
  }
  JsonArray messages;
  messages.emplace_back(Json(JsonObject(std::move(message))));
  JsonObject tool;
  tool.emplace_back("type", Json(std::string("web_search_20250305")));
  tool.emplace_back("name", Json(std::string("web_search")));
  tool.emplace_back("max_uses", Json(max_uses));
  JsonArray tools;
  tools.emplace_back(Json(JsonObject(std::move(tool))));
  JsonObject thinking;
  thinking.emplace_back("type", Json(std::string("disabled")));
  JsonObject body;
  body.emplace_back("model", Json(model));
  body.emplace_back("max_tokens", Json(max_tokens));
  body.emplace_back("messages", Json(std::move(messages)));
  body.emplace_back("tools", Json(std::move(tools)));
  body.emplace_back("thinking", Json(JsonObject(std::move(thinking))));
  const std::string body_text = Json(JsonObject(std::move(body))).dump();

  WebHttpRequest request;
  request.url = endpoint;
  request.method = "POST";
  // provider.ts:264-270：官方要 x-api-key，Anthropic 兼容代理可能要 Bearer，两个都发。
  request.headers.emplace_back("x-api-key", credential);
  request.headers.emplace_back("authorization", "Bearer " + credential);
  request.headers.emplace_back("anthropic-version", api_version);
  request.headers.emplace_back("content-type", "application/json");
  request.headers.emplace_back("accept", "application/json");
  request.headers.emplace_back("user-agent", kDeepSeekLanguageUserAgent);
  request.body = body_text;
  request.timeout_ms =
      settings.search_timeout_ms > 0 ? settings.search_timeout_ms : kWebToolTimeoutMs;
  request.max_response_bytes = 8u * 1024u * 1024u;
  request.max_redirects = 0;

  WebHttpResponse response;
  WebHttpFailure failure = WebHttpFailure::kNone;
  const Status status = WebHttpDo(request, &response, &failure);
  if (!status.ok()) {
    outcome.message = TransportMessage(failure, status, endpoint);
    return outcome;
  }
  if (response.status < 200 || response.status >= 300) {
    outcome.message = HttpErrorText(response.status, response.body);
    return outcome;
  }
  Json payload;
  if (!Json::Parse(response.body, &payload).ok()) {
    outcome.message = "DeepSeek returned an unprocessable response body";
    return outcome;
  }
  ParseFailure parse;
  if (!MapAnthropicResponse(payload, &outcome.result, &parse)) {
    outcome.message = parse.message;
    return outcome;
  }
  outcome.ok = true;
  return outcome;
}

// ---------------------------------------------------------------- 抓取提供方

struct FetchOutcome {
  bool ok = false;
  std::string message;
  WebFetchResult result;
};

/// DeepSeek Fetch API（dsh-web-deepseek-api/src/fetch.ts:51-62）。
FetchOutcome FetchViaApi(const WebToolSettings& settings, const std::string& url) {
  FetchOutcome outcome;
  const std::string credential =
      ApiCredential(settings.api_fetch_api_key_env, settings.llm_api_key);
  if (credential.empty()) {
    outcome.message =
        "DeepSeek Fetch API has no credential to send; configure the API key on the Models "
        "page (settings llm.api_key) or set web-deepseek-api.fetchApiKeyEnv";
    return outcome;
  }
  const std::string endpoint = JoinPath(ApiFetchBaseUrl(settings), "/fetch");
  JsonObject body;
  body.emplace_back("url", Json(url));
  const std::string body_text = Json(JsonObject(std::move(body))).dump();

  WebHttpRequest request;
  request.url = endpoint;
  request.method = "POST";
  request.headers.emplace_back("content-type", "application/json");
  request.headers.emplace_back("accept", "application/json");
  request.headers.emplace_back("user-agent", kDeepSeekLanguageUserAgent);
  request.headers.emplace_back("authorization", "Bearer " + credential);
  request.body = body_text;
  request.timeout_ms =
      settings.fetch_timeout_ms > 0 ? settings.fetch_timeout_ms : kWebToolTimeoutMs;
  request.max_response_bytes = 8u * 1024u * 1024u;
  request.max_redirects = 0;

  WebHttpResponse response;
  WebHttpFailure failure = WebHttpFailure::kNone;
  const Status status = WebHttpDo(request, &response, &failure);
  if (!status.ok()) {
    outcome.message = TransportMessage(failure, status, endpoint);
    return outcome;
  }
  if (response.status < 200 || response.status >= 300) {
    outcome.message = HttpErrorText(response.status, response.body);
    return outcome;
  }
  Json payload;
  if (!Json::Parse(response.body, &payload).ok()) {
    outcome.message = "DeepSeek returned an unprocessable response body";
    return outcome;
  }
  const Json* content = payload.is_object() ? payload.find("content") : nullptr;
  if (content == nullptr || !content->is_string()) {
    outcome.message = "DeepSeek returned an invalid response body";
    return outcome;
  }
  // fetch.ts:58：url 是**请求**的 URL（API 不回最终 URL），statusCode 固定 200，
  // body.kind 固定 'text'（content 本身就是 markdown），truncated 固定 false。
  outcome.result.url = url;
  outcome.result.status_code = 200;
  outcome.result.body.html = false;
  outcome.result.body.content = content->as_string();
  outcome.result.truncated = false;
  outcome.ok = true;
  return outcome;
}

/// policy.ts:92-95 parseCharset。
std::string ParseCharset(const std::string& content_type) {
  const std::string lower = LowerText(content_type);
  const std::size_t at = lower.find("charset");
  if (at == std::string::npos) return std::string();
  std::size_t cursor = at + 7;
  while (cursor < lower.size() && (lower[cursor] == ' ' || lower[cursor] == '\t')) ++cursor;
  if (cursor >= lower.size() || lower[cursor] != '=') return std::string();
  ++cursor;
  while (cursor < lower.size() && (lower[cursor] == ' ' || lower[cursor] == '\t')) ++cursor;
  if (cursor < lower.size() && lower[cursor] == '"') ++cursor;
  const std::size_t begin = cursor;
  while (cursor < lower.size() && lower[cursor] != '"' && lower[cursor] != ';' &&
         lower[cursor] != ' ') {
    ++cursor;
  }
  return LowerText(lower.substr(begin, cursor - begin));
}

/// policy.ts:78-84 classifyContentType：html / text / 不支持。
std::string ClassifyContentType(const std::string& content_type) {
  const std::string lower = LowerText(content_type);
  const std::size_t semi = lower.find(';');
  const std::string mime = TrimSpace(semi == std::string::npos ? lower : lower.substr(0, semi));
  if (mime.empty()) return std::string();
  if (mime == "text/html" || mime == "application/xhtml+xml") return "html";
  if (mime.rfind("text/", 0) == 0) return "text";
  if (mime == "application/json" || mime == "application/xml") return "text";
  if (mime.size() > 5 && (mime.compare(mime.size() - 5, 5, "+json") == 0 ||
                          mime.compare(mime.size() - 4, 4, "+xml") == 0)) {
    return "text";
  }
  return std::string();
}

/// 本地 HTTP 抓取（dsh-web-fetch-http/src/provider.ts:55-165）。
FetchOutcome FetchViaLocalHttp(const WebToolSettings& settings, const std::string& url) {
  FetchOutcome outcome;
  // provider.ts:66 validateFetchUrl：长度上限 + 协议/凭据校验（后者在 WebHttpDo 里）。
  if (url.size() > kWebFetchMaxUrlLength) {
    outcome.message = "URL exceeds the maximum length of " +
                      std::to_string(kWebFetchMaxUrlLength);
    return outcome;
  }
  WebHttpRequest request;
  request.url = url;
  request.method = "GET";
  // provider.ts:113-116 的请求头。
  request.headers.emplace_back("user-agent", kLocalFetchUserAgent);
  request.headers.emplace_back("accept",
                               "text/html,application/xhtml+xml,text/*;q=0.9,application/json;q=0.8");
  request.timeout_ms = kLocalFetchTimeoutMs;
  // provider.ts:60 的 deadline 用 30s；配置的 fetchTimeoutMs 是工具级预算，
  // 这里取两者较小值（原版由 tool-call-timeout-policy 在外层强制）。
  if (settings.fetch_timeout_ms > 0 && settings.fetch_timeout_ms < request.timeout_ms) {
    request.timeout_ms = settings.fetch_timeout_ms;
  }
  request.max_response_bytes = kLocalFetchMaxResponseBytes;
  // provider.ts:73 + index.ts:49：最多 5 跳，且只跟同源（provider.ts:91-96）。
  request.max_redirects = kLocalFetchMaxRedirects;
  request.same_origin_redirects_only = true;

  WebHttpResponse response;
  WebHttpFailure failure = WebHttpFailure::kNone;
  const Status status = WebHttpDo(request, &response, &failure);
  if (!status.ok()) {
    switch (failure) {
      case WebHttpFailure::kTooLarge:
        // provider.ts:174-181 WEB_FETCH_TOO_LARGE。
        outcome.message = "response exceeds the maximum of " +
                          std::to_string(kLocalFetchMaxResponseBytes) + " bytes";
        break;
      case WebHttpFailure::kBlockedRedirect:
        // provider.ts:75/82/92-95 WEB_REDIRECT_BLOCKED。
        outcome.message = "redirect is not followed automatically: " + status.message();
        break;
      case WebHttpFailure::kTimeout:
        // provider.ts:256 WEB_FETCH_TIMEOUT。
        outcome.message = "web fetch timed out";
        break;
      case WebHttpFailure::kInvalidUrl:
        // policy.ts:31/34/37 的三条（非法 URL / 非 http(s) / 带凭据）。
        outcome.message = "invalid URL: " + url;
        break;
      case WebHttpFailure::kParse:
      case WebHttpFailure::kNetwork:
      case WebHttpFailure::kNone:
      default:
        // provider.ts:258 WEB_PROVIDER_ERROR。
        outcome.message = "web fetch failed: " + status.message();
        break;
    }
    return outcome;
  }

  const std::string content_type = response.Header("content-type");
  const std::string kind = ClassifyContentType(content_type);
  if (kind.empty()) {
    // provider.ts:130-133 WEB_UNSUPPORTED_CONTENT_TYPE。
    outcome.message = "unsupported content type \"" +
                      (content_type.empty() ? std::string("unknown") : content_type) + "\"";
    return outcome;
  }
  const std::string charset = ParseCharset(content_type);
  std::string decoded;
  if (!DecodeBodyToUtf8(response.body, charset, &decoded)) {
    // policy.ts:113 WEB_UNSUPPORTED_CONTENT_TYPE。
    outcome.message = "unsupported charset \"" + charset + "\"";
    return outcome;
  }
  // provider.ts:155-157：解码后按 maxBodyChars 截断（截断也算 truncated）。
  bool truncated_by_chars = false;
  if (Utf8Length(decoded) > static_cast<std::size_t>(kLocalFetchMaxBodyChars)) {
    decoded = Utf8Prefix(decoded, static_cast<std::size_t>(kLocalFetchMaxBodyChars));
    truncated_by_chars = true;
  }
  outcome.result.url = response.final_url;
  outcome.result.status_code = response.status;
  outcome.result.body.html = (kind == "html");
  outcome.result.body.content = std::move(decoded);
  // provider.ts:159-164：字节上限截断或字符上限截断都算 truncated。
  outcome.result.truncated = response.truncated || truncated_by_chars;
  outcome.ok = true;
  return outcome;
}

// ---------------------------------------------------------------- 提供方选择
//
// dsh-web/src/index.ts:304-329 resolveProvider 的错误码文案。

std::string ProviderSelectionError(const std::string& configured_id, bool registered,
                                   bool available) {
  if (!registered) {
    return "configured web provider \"" + configured_id + "\" is not registered";
  }
  if (!available) {
    return "configured web provider \"" + configured_id + "\" is registered but unavailable";
  }
  return "no usable web provider is registered";
}

// ---------------------------------------------------------------- 输出格式化

/// search.ts:170-177 modelSource 的摘要处理：空白折叠 + 上限截断（带省略号）。
std::string BoundSummary(const std::string& summary, std::int64_t summary_max_chars) {
  const std::string collapsed = CollapseWhitespaceToSpaces(summary);
  if (collapsed.empty()) return std::string();
  const std::size_t max_chars = summary_max_chars > 0
                                    ? static_cast<std::size_t>(summary_max_chars)
                                    : static_cast<std::size_t>(kWebSearchSummaryMaxChars);
  const std::size_t ellipsis_chars = 1;  // '…' 是一个码点
  if (Utf8Length(collapsed) <= max_chars) return collapsed;
  const std::size_t keep =
      max_chars > ellipsis_chars ? max_chars - ellipsis_chars : 0;
  return Utf8Prefix(collapsed, keep) + kSummaryEllipsis;
}

/// search.ts:85-107 formatSearchOutput。
std::string FormatSearchOutput(const WebSearchResult& result) {
  std::vector<std::string> parts;
  parts.emplace_back(kExternalWebContentNotice);
  if (result.has_content && !result.content.empty()) parts.push_back(result.content);
  if (!result.sources.empty()) {
    std::string lines;
    for (const WebSource& source : result.sources) {
      const std::string label = SourceLabel(source.url, source.title);
      std::vector<std::string> meta;
      // search.ts:93：摘要优先，其次 snippet。
      const std::string& excerpt = !source.summary.empty() ? source.summary : source.snippet;
      if (!excerpt.empty()) meta.push_back(excerpt);
      if (!source.published_at.empty()) meta.push_back("(" + source.published_at + ")");
      std::string suffix;
      if (!meta.empty()) {
        suffix = " \xE2\x80\x94 ";  // " — "
        for (std::size_t i = 0; i < meta.size(); ++i) {
          if (i > 0) suffix += " ";
          suffix += meta[i];
        }
      }
      if (!lines.empty()) lines += "\n";
      lines += "- [" + label + "](" + source.url + ")" + suffix;
    }
    parts.push_back("Sources:\n" + lines);
  } else if (!(result.has_content && !result.content.empty())) {
    parts.push_back("No results found.");
  }
  if (result.truncated) {
    parts.push_back("(Showing the first " + std::to_string(result.sources.size()) +
                    " sources. Refine the query for more.)");
  }
  parts.push_back("Cite the relevant URLs above as markdown links in your answer.");
  std::string out;
  for (std::size_t i = 0; i < parts.size(); ++i) {
    if (i > 0) out += "\n\n";
    out += parts[i];
  }
  return out;
}

/// search.ts:294-329 mergeSearchResults：按排名轮询、URL 去重、maxResults 截断。
WebSearchResult MergeSearchResults(const std::vector<std::string>& queries,
                                   const std::vector<WebSearchResult>& results,
                                   std::int64_t max_results) {
  WebSearchResult merged;
  std::size_t source_ranks = 0;
  for (const WebSearchResult& result : results) {
    source_ranks = std::max(source_ranks, result.sources.size());
  }
  bool dropped_source = false;
  std::vector<std::string> seen;
  const std::size_t cap = max_results > 0 ? static_cast<std::size_t>(max_results) : 0;
  for (std::size_t rank = 0; rank < source_ranks && !dropped_source; ++rank) {
    for (const WebSearchResult& result : results) {
      if (rank >= result.sources.size()) continue;
      const WebSource& source = result.sources[rank];
      bool duplicate = false;
      for (const std::string& url : seen) {
        if (url == source.url) {
          duplicate = true;
          break;
        }
      }
      if (duplicate) continue;
      seen.push_back(source.url);
      if (merged.sources.size() == cap) {
        dropped_source = true;
        break;
      }
      merged.sources.push_back(source);
    }
  }
  // search.ts:320-323：每段答案加 "### <query>" 标题。
  std::string content;
  for (std::size_t i = 0; i < results.size(); ++i) {
    if (!results[i].has_content || results[i].content.empty()) continue;
    if (!content.empty()) content += "\n\n";
    content += "### " + queries[i] + "\n\n" + results[i].content;
  }
  if (!content.empty()) {
    merged.has_content = true;
    merged.content = std::move(content);
  }
  for (const WebSearchResult& result : results) {
    if (result.truncated) {
      merged.truncated = true;
      break;
    }
  }
  if (dropped_source) merged.truncated = true;
  return merged;
}

/// fetch.ts:242-262 renderBody：HTML 走转换器，text 原样；都在 maxInputChars 处截断。
std::string RenderBody(const WebFetchBody& body, std::int64_t max_input_chars,
                       bool* source_truncated) {
  const std::size_t limit = max_input_chars > 0
                                ? static_cast<std::size_t>(max_input_chars)
                                : static_cast<std::size_t>(kWebFetchMaxOutputChars);
  const std::string content = Utf8Length(body.content) > limit
                                  ? Utf8Prefix(body.content, limit)
                                  : body.content;
  *source_truncated = content.size() != body.content.size();
  if (body.html) return HtmlToMarkdown(content).text;
  return content;
}

/// fetch.ts:328-337 computeFetchOutput。
struct RenderedFetch {
  std::string text;
  bool truncated = false;
};

RenderedFetch ComputeFetchOutput(const WebFetchResult& result,
                                 std::int64_t max_output_chars) {
  const std::size_t cap = max_output_chars > 0
                              ? static_cast<std::size_t>(max_output_chars)
                              : static_cast<std::size_t>(kWebFetchMaxOutputChars);
  // fetch.ts:329 的头两行。
  const std::string header = "Fetched " + result.url + " (HTTP " +
                             std::to_string(result.status_code) + ")\n\n" +
                             kExternalWebContentNotice + "\n\n";
  bool source_truncated = false;
  const std::string rendered = RenderBody(result.body, max_output_chars, &source_truncated);
  const std::string prefix = header + rendered;
  const std::size_t footer_size = std::string(kWebFetchTruncationFooter).size();
  const bool truncated =
      result.truncated || source_truncated || Utf8Length(prefix) > cap;
  const std::string footer = kWebFetchTruncationFooter;
  const std::string full = prefix + (truncated ? footer : std::string());
  RenderedFetch out;
  out.truncated = truncated;
  if (Utf8Length(full) <= cap) {
    out.text = full;
    return out;
  }
  if (cap < footer_size) {
    out.text = Utf8Prefix(full, cap);
    return out;
  }
  out.text = Utf8Prefix(prefix, cap - footer_size) + footer;
  return out;
}

// ---------------------------------------------------------------- 参数校验

/// search.ts:51-63 parseSearchArgs。失败时 error 是原版逐字的报错文本。
bool ParseSearchArgs(const Json& args, std::int64_t max_queries,
                     std::vector<std::string>* queries, std::string* error) {
  const Json* list = args.find("queries");
  if (list == nullptr || !list->is_array()) {
    // schema 层会先拒（类型不符）；这里兜一句同样的文案。
    *error = "Error: queries must be an array of strings";
    return false;
  }
  // 元素类型：非字符串在 schema 层就被拒，这里仍按同一句兜底。
  for (const Json& item : list->array()) {
    if (!item.is_string()) {
      *error = "Error: queries must be an array of strings";
      return false;
    }
  }
  if (list->array().empty()) {
    *error = "Error: queries must contain at least one query";  // search.ts:56
    return false;
  }
  if (static_cast<std::int64_t>(list->array().size()) > max_queries) {
    // search.ts:57-60：单数/复数分开（maxQueries == 1 时用 query）。
    const std::string noun = max_queries == 1 ? "query" : "queries";
    *error = "Error: queries must contain at most " + std::to_string(max_queries) + " " + noun;
    return false;
  }
  for (const Json& item : list->array()) {
    if (TrimSpace(item.as_string()).empty()) {
      *error = "Error: each query must be a non-empty string";  // search.ts:61
      return false;
    }
  }
  // search.ts:62：完全相同串折叠，保留首现顺序。
  std::vector<std::string> unique;
  for (const Json& item : list->array()) {
    const std::string& value = item.as_string();
    bool seen = false;
    for (const std::string& existing : unique) {
      if (existing == value) {
        seen = true;
        break;
      }
    }
    if (!seen) unique.push_back(value);
  }
  *queries = std::move(unique);
  return true;
}

/// fetch.ts:106-109 parseFetchArgs。
bool ParseFetchArgs(const Json& args, std::string* url, std::string* error) {
  const Json* value = args.find("url");
  if (value == nullptr || !value->is_string()) {
    *error = "Error: url must be a non-empty string";
    return false;
  }
  if (TrimSpace(value->as_string()).empty()) {
    *error = "Error: url must be a non-empty string";  // fetch.ts:107
    return false;
  }
  *url = value->as_string();
  return true;
}

}  // namespace

// ---------------------------------------------------------------- 工具声明

namespace {

/// OpenAI function 声明信封（与 engine.cc 的 list_tools 同形）。
Json ToolDeclaration(const char* name, const char* description, JsonObject properties,
                     std::vector<const char*> required) {
  JsonArray required_list;
  for (const char* key : required) {
    required_list.emplace_back(Json(std::string(key)));
  }
  JsonObject schema;
  schema.emplace_back("type", Json(std::string("object")));
  schema.emplace_back("properties", Json(JsonObject(std::move(properties))));
  schema.emplace_back("required", Json(std::move(required_list)));
  JsonObject function;
  function.emplace_back("name", Json(std::string(name)));
  function.emplace_back("description", Json(std::string(description)));
  function.emplace_back("parameters", Json(JsonObject(std::move(schema))));
  JsonObject entry;
  entry.emplace_back("type", Json(std::string("function")));
  entry.emplace_back("function", Json(JsonObject(std::move(function))));
  return Json(JsonObject(std::move(entry)));
}

}  // namespace

// ---------------------------------------------------------------- 搜图（0.4）

namespace {

/// 图片输入的解析结果（校验通过后交给请求体构造）。
struct ImageSearchInput {
  std::string type;          ///< "text_to_image" / "image_to_image"
  std::string query;
  /// 四选一由调用方保证已归一：这里只可能填 base64 或 url。
  std::string image_base64;
  std::string image_url;
  bool has_region = false;
  double x_min = 0, y_min = 0, x_max = 0, y_max = 0;
};

/// 计数上限：min(web-deepseek-api.count, tool-web.searchMaxResults, 50)。
std::int64_t ImageSearchCount(const WebToolSettings& settings) {
  std::int64_t count = settings.api_count > 0 ? settings.api_count : kDeepSeekDefaultCount;
  if (settings.search_max_results > 0 && settings.search_max_results < count) {
    count = settings.search_max_results;
  }
  if (count > kImageSearchMaxCount) count = kImageSearchMaxCount;
  if (count < kImageSearchMinCount) count = kImageSearchMinCount;
  return count;
}

/// 校验 image.url：http/https、<=8192 字符、不得带 userinfo。
bool ValidateImageUrl(const std::string& url, std::string* error) {
  if (url.empty()) {
    *error = "image.url must not be empty";
    return false;
  }
  if (url.size() > kImageSearchMaxUrlChars) {
    *error = "image.url exceeds " + std::to_string(kImageSearchMaxUrlChars) + " characters";
    return false;
  }
  const std::size_t scheme_end = url.find("://");
  if (scheme_end == std::string::npos) {
    *error = "image.url must be an absolute http(s) URL";
    return false;
  }
  std::string scheme = url.substr(0, scheme_end);
  for (char& c : scheme) c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
  if (scheme != "http" && scheme != "https") {
    *error = "image.url must use http or https";
    return false;
  }
  const std::size_t authority_start = scheme_end + 3;
  std::size_t authority_end = url.find_first_of("/?#", authority_start);
  if (authority_end == std::string::npos) authority_end = url.size();
  const std::string authority = url.substr(authority_start, authority_end - authority_start);
  if (authority.empty()) {
    *error = "image.url has no host";
    return false;
  }
  // userinfo：authority 里的 '@'（RFC 3986 的 userinfo@host）。
  if (authority.rfind('@') != std::string::npos) {
    *error = "image.url must not contain userinfo (user:password@host)";
    return false;
  }
  return true;
}

/// 校验 base64：不得带 data: 前缀；字符集合法；解码后 <= 32 MiB。
bool ValidateImageBase64(const std::string& base64, std::string* error) {
  if (base64.empty()) {
    *error = "image.base64 must not be empty";
    return false;
  }
  std::string lower = base64.substr(0, std::min<std::size_t>(base64.size(), 5));
  for (char& c : lower) c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
  if (lower.rfind("data:", 0) == 0) {
    *error = "image.base64 must be raw base64 without a data: URI prefix";
    return false;
  }
  std::size_t padding = 0;
  for (std::size_t i = 0; i < base64.size(); ++i) {
    const char c = base64[i];
    const bool ok = (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') ||
                    c == '+' || c == '/' || c == '=';
    if (!ok) {
      *error = "image.base64 contains characters outside the base64 alphabet";
      return false;
    }
    if (c == '=') ++padding;
  }
  if (padding > 2) {
    *error = "image.base64 has invalid padding";
    return false;
  }
  // 估算解码字节数：4 个 base64 字符 = 3 字节。
  const std::int64_t chars = static_cast<std::int64_t>(base64.size());
  const std::int64_t decoded = chars / 4 * 3 - static_cast<std::int64_t>(padding);
  if (decoded > kImageSearchMaxBase64Bytes) {
    *error = "image.base64 decodes to more than " +
             std::to_string(kImageSearchMaxBase64Bytes / (1024 * 1024)) + " MiB";
    return false;
  }
  return true;
}

/// 校验 region：四个 0..1 的数，x_max > x_min、y_max > y_min。
bool ReadRegion(const Json& node, ImageSearchInput* out, std::string* error) {
  if (!node.is_object()) {
    *error = "image.region must be an object";
    return false;
  }
  struct Field {
    const char* key;
    double* slot;
  };
  double x_min = 0, y_min = 0, x_max = 0, y_max = 0;
  const Field fields[] = {
      {"x_min", &x_min},
      {"y_min", &y_min},
      {"x_max", &x_max},
      {"y_max", &y_max},
  };
  for (const Field& field : fields) {
    const Json* value = node.find(field.key);
    if (value == nullptr || !value->is_number()) {
      *error = std::string("image.region.") + field.key + " must be a number";
      return false;
    }
    const double number = value->as_double();
    if (!(number >= 0.0 && number <= 1.0)) {
      *error = std::string("image.region.") + field.key + " must be between 0 and 1";
      return false;
    }
    *field.slot = number;
  }
  if (!(x_max > x_min)) {
    *error = "image.region.x_max must be greater than x_min";
    return false;
  }
  if (!(y_max > y_min)) {
    *error = "image.region.y_max must be greater than y_min";
    return false;
  }
  out->has_region = true;
  out->x_min = x_min;
  out->y_min = y_min;
  out->x_max = x_max;
  out->y_max = y_max;
  return true;
}

/// 请求体（官方 shape）：{type,query?,image?,count,need_content:false,ori_question?}。
Json BuildImageSearchBody(const ImageSearchInput& input, std::int64_t count,
                          const std::string& original_question, bool send_original_question) {
  JsonObject body;
  body.emplace_back("type", Json(input.type));
  if (!input.query.empty()) body.emplace_back("query", Json(input.query));
  if (input.type == "image_to_image") {
    JsonObject image;
    if (!input.image_url.empty()) {
      image.emplace_back("url", Json(input.image_url));
    } else if (!input.image_base64.empty()) {
      image.emplace_back("base64", Json(input.image_base64));
    }
    if (input.has_region) {
      JsonObject region;
      region.emplace_back("x_min", Json(input.x_min));
      region.emplace_back("y_min", Json(input.y_min));
      region.emplace_back("x_max", Json(input.x_max));
      region.emplace_back("y_max", Json(input.y_max));
      image.emplace_back("region", Json(JsonObject(std::move(region))));
    }
    body.emplace_back("image", Json(JsonObject(std::move(image))));
  }
  body.emplace_back("count", Json(count));
  body.emplace_back("need_content", Json(false));
  if (send_original_question) {
    const std::string collapsed = CollapseWhitespaceToSpaces(original_question);
    if (!collapsed.empty()) {
      body.emplace_back("ori_question",
                        Json(Utf8Prefix(collapsed, kOriginalQuestionMaxChars)));
    }
  }
  return Json(JsonObject(std::move(body)));
}

}  // namespace

bool ClampImageSearchSources(JsonArray* sources, std::int64_t max_results) {
  if (sources == nullptr) return false;
  if (max_results <= 0) return false;
  if (static_cast<std::int64_t>(sources->size()) <= max_results) return false;
  sources->resize(static_cast<std::size_t>(max_results));
  return true;
}

/// 内部入口：把 WebSource 向量交给公开的截断判定（**同一份规则**，不另写一遍）。
void ClampSources(WebSearchResult* result, std::int64_t max_results) {
  if (result == nullptr) return;
  if (max_results <= 0) return;
  if (static_cast<std::int64_t>(result->sources.size()) <= max_results) return;
  result->sources.resize(static_cast<std::size_t>(max_results));
  result->truncated = true;
}
Json ImageSearchToolDeclaration() {
  // 顶层 {type, query, image}；image 里 {url, base64, path, latest, region}。
  auto property = [](const char* type, const char* description) {
    JsonObject field;
    field.emplace_back("type", Json(std::string(type)));
    field.emplace_back("description", Json(std::string(description)));
    return Json(JsonObject(std::move(field)));
  };
  JsonObject properties;
  {
    JsonObject type;
    type.emplace_back("type", Json(std::string("string")));
    JsonArray values;
    values.push_back(Json(std::string("text_to_image")));
    values.push_back(Json(std::string("image_to_image")));
    type.emplace_back("enum", Json(std::move(values)));
    type.emplace_back("description",
                      Json(std::string("Search mode; required. text_to_image searches images "
                                       "by text query; image_to_image searches by image (optionally "
                                       "refined by query).")));
    properties.emplace_back("type", Json(JsonObject(std::move(type))));
  }
  properties.emplace_back(
      "query",
      property("string",
               "Search text. Required for text_to_image; optional for image_to_image "
               "(narrows the image search). Do not pass image with text_to_image."));
  {
    JsonObject region_props;
    for (const char* key : {"x_min", "y_min", "x_max", "y_max"}) {
      JsonObject coord;
      coord.emplace_back("type", Json(std::string("number")));
      coord.emplace_back("description", Json(std::string("Fraction of the image, 0..1.")));
      region_props.emplace_back(key, Json(JsonObject(std::move(coord))));
    }
    JsonObject region;
    region.emplace_back("type", Json(std::string("object")));
    region.emplace_back(
        "description",
        Json(std::string("Optional crop region: four 0..1 fractions with x_max > x_min "
                         "and y_max > y_min.")));
    region.emplace_back("properties", Json(JsonObject(std::move(region_props))));
    JsonArray region_required;
    for (const char* key : {"x_min", "y_min", "x_max", "y_max"}) {
      region_required.push_back(Json(std::string(key)));
    }
    region.emplace_back("required", Json(std::move(region_required)));

    JsonObject image_props;
    image_props.emplace_back(
        "url", property("string",
                         "http(s) URL of an image (no userinfo, at most 8192 characters)."));
    image_props.emplace_back(
        "base64", property("string",
                            "Raw base64 image bytes without a data: prefix (at most 32 MiB "
                            "after decoding)."));
    image_props.emplace_back(
        "path", property("string",
                          "Absolute path of a local image file; the kernel reads it and "
                          "sends its base64 bytes."));
    image_props.emplace_back(
        "latest", property("boolean",
                            "true to reuse the last image attached to the user's latest "
                            "message."));
    image_props.emplace_back("region", Json(JsonObject(std::move(region))));
    JsonObject image;
    image.emplace_back("type", Json(std::string("object")));
    image.emplace_back(
        "description",
        Json(std::string("Image input for image_to_image; pass exactly one of url, base64, "
                         "path or latest.")));
    image.emplace_back("properties", Json(JsonObject(std::move(image_props))));
    properties.emplace_back("image", Json(JsonObject(std::move(image))));
  }
  return ToolDeclaration(
      "image_search",
      "Search for images through the DeepSeek Search API. text_to_image searches by a text "
      "query; image_to_image searches by an image you supply (url, base64, a local path, or "
      "latest:true for the user's last attached image) and may be narrowed by a query. "
      "Returns image sources with picture URLs and alt text.",
      std::move(properties), {"type"});
}
Json WebSearchToolDeclaration() {
  // search.ts:365-402 逐字：name / description / queries 的 type/required/items/description。
  JsonObject items;
  items.emplace_back("type", Json(std::string("string")));
  JsonObject queries;
  queries.emplace_back("type", Json(std::string("array")));
  queries.emplace_back("items", Json(JsonObject(std::move(items))));
  queries.emplace_back(
      "description",
      Json(std::string("1\xE2\x80\x93") + std::to_string(kWebSearchMaxQueries) +
         " search queries; their results are merged."));
  JsonObject properties;
  properties.emplace_back("queries", Json(JsonObject(std::move(queries))));
  return ToolDeclaration(
      "web_search",
      "Search the web for current information. Returns an optional summary answer and a list "
      "of source URLs.",
      std::move(properties), {"queries"});
}

Json WebFetchToolDeclaration() {
  // fetch.ts:458-497 逐字。
  JsonObject url;
  url.emplace_back("type", Json(std::string("string")));
  url.emplace_back("description", Json(std::string("The HTTP(S) URL to fetch.")));
  JsonObject properties;
  properties.emplace_back("url", Json(JsonObject(std::move(url))));
  return ToolDeclaration(
      "web_fetch",
      "Fetch the content of a specific HTTP(S) URL and return it decoded to text.",
      std::move(properties), {"url"});
}

// ---------------------------------------------------------------- WebTools

WebTools::WebTools(WebToolSettings settings) : settings_(std::move(settings)) {}

ToolResult WebTools::RunSearch(const Json& args) {
  ToolResult result;
  result.meta = Json(JsonObject{});
  std::vector<std::string> queries;
  std::string parse_error;
  if (!ParseSearchArgs(args, settings_.search_max_queries, &queries, &parse_error)) {
    result.ok = false;
    result.text = parse_error;
    return result;
  }

  // search.ts:265-291 runSearchQueries：多 query 并发、任一失败则整体失败。
  const std::string original_question = original_question_;
  std::string expected_provider;
  {
    // 提供方选择（dsh-web/src/index.ts:229-239 的 other-conversation 分支）。
    expected_provider = settings_.search_provider.empty() ? std::string(kApiSearchProviderId)
                                                          : settings_.search_provider;
    const bool known = expected_provider == kApiSearchProviderId ||
                       expected_provider == kLegacySearchProviderId;
    if (!known) {
      // index.ts:309-315：已配置但未注册的 provider 就是结构化错误。
      result.text = "Error: " + ProviderSelectionError(expected_provider, false, true);
      return result;
    }
  }

  std::vector<SearchOutcome> outcomes(queries.size());
  const std::int64_t max_results = settings_.search_max_results;
  const bool legacy = expected_provider == kLegacySearchProviderId;
  if (queries.size() == 1) {
    outcomes[0] = legacy ? SearchViaLegacyMessages(settings_, queries[0])
                         : SearchViaApi(settings_, queries[0], max_results, original_question);
  } else {
    std::vector<std::thread> workers;
    workers.reserve(queries.size());
    for (std::size_t i = 0; i < queries.size(); ++i) {
      workers.emplace_back([this, &queries, &outcomes, max_results, legacy,
                            original_question, i] {
        outcomes[i] =
            legacy ? SearchViaLegacyMessages(settings_, queries[i])
                   : SearchViaApi(settings_, queries[i], max_results, original_question);
      });
    }
    for (std::thread& worker : workers) worker.join();
  }

  // search.ts:278-290：首个失败中止其余并丢弃成功结果。
  for (const SearchOutcome& outcome : outcomes) {
    if (!outcome.ok) {
      result.ok = false;
      result.text = "Error: " + outcome.message;
      return result;
    }
  }

  std::vector<WebSearchResult> results;
  results.reserve(outcomes.size());
  for (SearchOutcome& outcome : outcomes) results.push_back(std::move(outcome.result));
  // 单 query 保留提供方原样结果（search.ts:273-275），但仍要按 maxResults 截断
  // （ctx.web 的 capSources，index.ts:332-335）。
  if (results.size() == 1) {
    WebSearchResult single = std::move(results.front());
    if (max_results > 0 && static_cast<std::int64_t>(single.sources.size()) > max_results) {
      single.sources.resize(static_cast<std::size_t>(max_results));
      single.truncated = true;
    }
    results[0] = std::move(single);
  } else {
    results[0] = MergeSearchResults(queries, results, max_results);
    results.resize(1);
  }

  const WebSearchResult& final_result = results.front();
  // search.ts:411-415：execute 的**输出值**是 {content?, sources, truncated}，其中每个
  // source 已经过 modelSource（search.ts:170-177）处理——summary 折叠空白并按
  // summaryMaxChars 截断。render 收到的是这个值（search.ts:400），所以渲染文本里的
  // 摘要必须用截断后的版本。
  WebSearchResult bounded = final_result;
  for (WebSource& source : bounded.sources) {
    source.summary = BoundSummary(source.summary, settings_.search_summary_max_chars);
  }
  result.ok = true;
  result.text = FormatSearchOutput(bounded);
  {
    // presentationMeta = searchMetaFromValue(value)（search.ts:186-192），它走
    // projectSource（search.ts:146-158）：只投影 url/title/snippet/publishedAt，
    // **不投影 summary**（原版如此：卡片显示 snippet，摘要只进模型可见文本）。
    JsonArray sources;
    for (const WebSource& source : bounded.sources) {
      JsonObject entry;
      entry.emplace_back("url", Json(source.url));
      if (!source.title.empty()) entry.emplace_back("title", Json(source.title));
      if (!source.snippet.empty()) entry.emplace_back("snippet", Json(source.snippet));
      if (!source.published_at.empty()) {
        entry.emplace_back("publishedAt", Json(source.published_at));
      }
      sources.emplace_back(Json(JsonObject(std::move(entry))));
    }
    result.meta["sources"] = Json(std::move(sources));
    result.meta["truncated"] = Json(bounded.truncated);
    if (bounded.has_content && !bounded.content.empty()) {
      result.meta["answer"] = Json(bounded.content);
    }
  }
  return result;
}

ToolResult WebTools::RunImageSearch(const Json& args) {
  ToolResult result;
  result.meta = Json(JsonObject{});
  auto fail = [&result](const std::string& message) -> ToolResult {
    result.ok = false;
    result.text = "Error: " + message;
    return result;
  };

  // ---- 1. 提供方：搜图只有 deepseek-search-api 支持 ----
  const std::string provider = settings_.search_provider.empty()
                                   ? std::string(kApiSearchProviderId)
                                   : settings_.search_provider;
  if (provider != kApiSearchProviderId) {
    return fail("image search is only available through the DeepSeek Search API "
                "(deepseek-search-api); the configured search provider is \"" + provider +
                "\". Change web.searchProvider or clear it to use the Search API.");
  }

  // ---- 2. 参数校验 ----
  if (!args.is_object()) return fail("image_search requires an object argument");
  ImageSearchInput input;
  input.type = JsonString(args, "type");
  if (input.type != "text_to_image" && input.type != "image_to_image") {
    return fail("type must be \"text_to_image\" or \"image_to_image\"");
  }
  input.query = JsonString(args, "query");
  if (!input.query.empty() &&
      static_cast<std::int64_t>(Utf8Length(input.query)) > kImageSearchMaxQueryChars) {
    return fail("query exceeds " + std::to_string(kImageSearchMaxQueryChars) + " characters");
  }
  const Json* image_node = args.find("image");
  if (input.type == "text_to_image") {
    // 文搜图：query 必填，且**不得**带 image（官方文档与工具描述都这么要求）。
    if (input.query.empty()) return fail("text_to_image requires a non-empty query");
    if (image_node != nullptr && !image_node->is_null()) {
      return fail("text_to_image must not carry image; use image_to_image for image input");
    }
  } else {
    // 图搜图：必须有 image，且 url/base64/path/latest 只能选一个。
    if (image_node == nullptr || !image_node->is_object()) {
      return fail("image_to_image requires an image object (url, base64, path or latest)");
    }
    const std::string url = JsonString(*image_node, "url");
    const std::string base64 = JsonString(*image_node, "base64");
    const std::string path = JsonString(*image_node, "path");
    const Json* latest_node = image_node->find("latest");
    const bool latest = latest_node != nullptr && latest_node->is_bool() && latest_node->as_bool();
    std::size_t chosen = 0;
    if (!url.empty()) ++chosen;
    if (!base64.empty()) ++chosen;
    if (!path.empty()) ++chosen;
    if (latest) ++chosen;
    if (chosen != 1) {
      return fail("image_to_image needs exactly one of image.url, image.base64, image.path or "
                  "image.latest");
    }
    if (!url.empty()) {
      std::string error;
      if (!ValidateImageUrl(url, &error)) return fail(error);
      input.image_url = url;
    } else if (!base64.empty()) {
      std::string error;
      if (!ValidateImageBase64(base64, &error)) return fail(error);
      input.image_base64 = base64;
    } else if (!path.empty()) {
      // 本地文件：Engine 在分发前已把它读成 base64；走到这里说明没有解析。
      return fail("image.path could not be read as a local image file");
    } else {
      // latest：由 Engine 在调用前解析成 image.base64；这里没拿到说明没接上。
      return fail("image.latest could not be resolved to an attached image");
    }
    if (const Json* region = image_node->find("region"); region != nullptr && !region->is_null()) {
      std::string error;
      if (!ReadRegion(*region, &input, &error)) return fail(error);
    }
  }
  // ---- 3. 凭据 ----
  const std::string credential =
      ApiCredential(settings_.api_search_api_key_env, settings_.llm_api_key);
  if (credential.empty()) {
    return fail("DeepSeek Search API has no credential to send; configure the API key on the "
                "Models page (settings llm.api_key) or set web-deepseek-api.searchApiKeyEnv");
  }

  // ---- 4. 请求 ----
  const std::int64_t count = ImageSearchCount(settings_);
  const Json body_json =
      BuildImageSearchBody(input, count, original_question_, settings_.api_send_original_question);
  const std::string endpoint = JoinPath(ApiSearchBaseUrl(settings_), "/search");
  GlobalRateLimiter()->Wait(settings_.api_requests_per_second > 0
                                ? settings_.api_requests_per_second
                                : kDeepSeekSearchRequestsPerSecond);
  WebHttpRequest request;
  request.url = endpoint;
  request.method = "POST";
  request.headers.emplace_back("content-type", "application/json");
  request.headers.emplace_back("accept", "application/json");
  request.headers.emplace_back("user-agent", kDeepSeekLanguageUserAgent);
  request.headers.emplace_back("authorization", "Bearer " + credential);
  request.body = body_json.dump();
  request.timeout_ms =
      settings_.search_timeout_ms > 0 ? settings_.search_timeout_ms : kWebToolTimeoutMs;
  request.max_response_bytes = 8u * 1024u * 1024u;
  request.max_redirects = 0;
  WebHttpResponse response;
  WebHttpFailure failure = WebHttpFailure::kNone;
  const Status status = WebHttpDo(request, &response, &failure);
  if (!status.ok()) return fail(TransportMessage(failure, status, endpoint));
  if (response.status < 200 || response.status >= 300) {
    return fail(HttpErrorText(response.status, response.body));
  }
  Json payload;
  if (!Json::Parse(response.body, &payload).ok()) {
    return fail("DeepSeek returned an unprocessable response body");
  }
  WebSearchResult mapped;
  ParseFailure parse;
  if (!MapSearchResponse(payload, &mapped, &parse)) return fail(parse.message);
  ClampSources(&mapped, settings_.search_max_results);

  // ---- 5. 结果：模型文本 + meta{searchType, sources[image], truncated} ----
  result.ok = true;
  {
    std::vector<std::string> parts;
    parts.emplace_back(kExternalWebContentNotice);
    std::string lines;
    for (const WebSource& source : mapped.sources) {
      std::vector<std::string> meta;
      if (!source.snippet.empty()) {
        meta.push_back(source.snippet);
      } else {
        meta.push_back(source.title);
      }
      if (source.image.present) {
        const std::string image_url = !source.image.url.empty() ? source.image.url
                                    : !source.image.thumbnail_url.empty() ? source.image.thumbnail_url
                                    : source.image.origin_url;
        if (!image_url.empty()) meta.push_back("image: " + image_url);
        if (!source.image.alt.empty()) meta.push_back("alt: \"" + source.image.alt + "\"");
      }
      std::string suffix;
      if (!meta.empty()) {
        suffix = " \xE2\x80\x94 ";
        for (std::size_t i = 0; i < meta.size(); ++i) {
          if (i > 0) suffix += " ";
          suffix += meta[i];
        }
      }
      if (!lines.empty()) lines += "\n";
      std::string label = source.title.empty() ? source.url : source.title;
      lines += "- [" + label + "](" + source.url + ")" + suffix;
    }
    if (mapped.sources.empty()) {
      parts.push_back("No results found.");
    } else {
      parts.push_back("Sources:\n" + lines);
    }
    if (mapped.truncated) {
      parts.push_back("(Showing the first " + std::to_string(mapped.sources.size()) +
                      " sources. Refine the query for more.)");
    }
    parts.push_back("Cite the relevant source URLs above as markdown links in your answer.");
    std::string out;
    for (std::size_t i = 0; i < parts.size(); ++i) {
      if (i > 0) out += "\n\n";
      out += parts[i];
    }
    result.text = out;
  }
  {
    JsonArray sources;
    for (const WebSource& source : mapped.sources) {
      JsonObject entry;
      entry.emplace_back("url", Json(source.url));
      if (!source.title.empty()) entry.emplace_back("title", Json(source.title));
      if (!source.snippet.empty()) entry.emplace_back("snippet", Json(source.snippet));
      if (!source.published_at.empty()) {
        entry.emplace_back("publishedAt", Json(source.published_at));
      }
      if (source.image.present) {
        JsonObject image;
        if (!source.image.url.empty()) image.emplace_back("url", Json(source.image.url));
        if (!source.image.thumbnail_url.empty()) {
          image.emplace_back("thumbnailUrl", Json(source.image.thumbnail_url));
        }
        if (!source.image.origin_url.empty()) {
          image.emplace_back("originUrl", Json(source.image.origin_url));
        }
        if (!source.image.alt.empty()) image.emplace_back("alt", Json(source.image.alt));
        entry.emplace_back("image", Json(JsonObject(std::move(image))));
      }
      sources.emplace_back(Json(JsonObject(std::move(entry))));
    }
    result.meta["searchType"] = Json(input.type);
    result.meta["sources"] = Json(std::move(sources));
    // 截断事实必须与模型文本一致：模型文本读 mapped.truncated，meta 也读它。
    // （ClampSources 与公开的 ClampImageSearchSources 是同一口径的两个入口，
    //   前者作用于 WebSource 向量、后者作用于 Json 数组，供单测直接验证。）
    result.meta["truncated"] = Json(mapped.truncated);
  }
  return result;
}
ToolResult WebTools::RunFetch(const Json& args) {
  ToolResult result;
  result.meta = Json(JsonObject{});
  std::string url;
  std::string parse_error;
  if (!ParseFetchArgs(args, &url, &parse_error)) {
    result.ok = false;
    result.text = parse_error;
    return result;
  }

  // 抓取提供方选择（dsh-web/src/index.ts:266-272 + 本文件头的偏差 1）。
  const std::string provider = settings_.fetch_provider.empty()
                                   ? std::string(kApiFetchProviderId)
                                   : settings_.fetch_provider;
  FetchOutcome outcome;
  if (provider == kApiFetchProviderId) {
    outcome = FetchViaApi(settings_, url);
  } else if (provider == kLocalFetchProviderId) {
    outcome = FetchViaLocalHttp(settings_, url);
  } else {
    result.ok = false;
    result.text = "Error: " + ProviderSelectionError(provider, false, true);
    return result;
  }
  if (!outcome.ok) {
    result.ok = false;
    result.text = "Error: " + outcome.message;
    return result;
  }

  const RenderedFetch rendered = ComputeFetchOutput(outcome.result, settings_.fetch_max_output_chars);
  result.ok = true;
  result.text = rendered.text;
  // fetch.ts:392-394 fetchMetaFromValue：{url, statusCode, truncated}。
  result.meta["url"] = Json(outcome.result.url);
  result.meta["statusCode"] = Json(static_cast<std::int64_t>(outcome.result.status_code));
  result.meta["truncated"] = Json(rendered.truncated);
  return result;
}


// ---------------------------------------------------------------- web/listProviders

namespace {

/// 八语言 description 的 JSON 对象（原版 LocalizedText 必须是 {语言: 文本} 映射，
/// 且必须含 en）。逐条照抄原版四个 provider 的 description。
Json Localized(const char* en, const char* zh, const char* ja, const char* es, const char* fr,
               const char* de, const char* ru, const char* pt) {
  JsonObject object;
  object.emplace_back("en", Json(std::string(en)));
  object.emplace_back("zh", Json(std::string(zh)));
  object.emplace_back("ja", Json(std::string(ja)));
  object.emplace_back("es", Json(std::string(es)));
  object.emplace_back("fr", Json(std::string(fr)));
  object.emplace_back("de", Json(std::string(de)));
  object.emplace_back("ru", Json(std::string(ru)));
  object.emplace_back("pt", Json(std::string(pt)));
  return Json(JsonObject(std::move(object)));
}

Json ProviderEntry(const char* id, Json description) {
  JsonObject entry;
  entry.emplace_back("id", Json(std::string(id)));
  entry.emplace_back("description", std::move(description));
  return Json(JsonObject(std::move(entry)));
}

}  // namespace

Status WebListProviders(const Json& args, Json* value, void* user) {
  (void)args;
  (void)user;
  if (value == nullptr) {
    return Status::Error(ErrorCode::kGatewayInternal, "web/listProviders requires a value");
  }
  // 搜索侧两个提供方：deepseek-search-api（api/search.ts:75-84）与
  // deepseek-official（web-search-deepseek/provider.ts:207-216）。
  JsonArray search;
  search.push_back(ProviderEntry(
      kApiSearchProviderId,
      Localized("Incurs charges, paid by the account or API key chosen under Billing.",
                "\u4f1a\u4ea7\u751f\u8d39\u7528\uff0c\u7531\u300c\u8ba1\u8d39\u65b9\u5f0f\u300d"
                "\u9009\u5b9a\u7684\u8d26\u53f7\u6216 API Key \u652f\u4ed8\u3002",
                "\u6599\u91d1\u304c\u767a\u751f\u3057\u3001\u300c\u8ab2\u91d1\u65b9\u6cd5\u300d"
                "\u3067\u9078\u3093\u3060\u30a2\u30ab\u30a6\u30f3\u30c8\u307e\u305f\u306f API "
                "\u30ad\u30fc\u306b\u8acb\u6c42\u3055\u308c\u307e\u3059\u3002",
                "Genera cargos, que paga la cuenta o la clave de API elegida en Facturación.",
                "Entraîne des frais, payés par le compte ou la clé API choisi dans Facturation.",
                "Verursacht Kosten, die das unter Abrechnung gewählte Konto oder der "
                "API-Schlüssel trägt.",
                "Услуга платная: оплата идёт с аккаунта или ключа API, выбранного в разделе "
                "«Оплата».",
                "Gera cobranças, pagas pela conta ou chave de API escolhida em Cobrança.")));
  search.push_back(ProviderEntry(
      kLegacySearchProviderId,
      Localized("No per-search charge, but every search uses extra model tokens. Requires a "
                "DeepSeek account or API key.",
                "\u641c\u7d22\u4e0d\u6309\u6b21\u6536\u8d39\uff0c\u6bcf\u6b21\u641c\u7d22"
                "\u90fd\u4f1a\u989d\u5916\u6d88\u8017\u6a21\u578b token\u3002\u9700\u8981 "
                "DeepSeek \u8d26\u53f7\u6216 API Key\u3002",
                "\u691c\u7d22\u3054\u3068\u306e\u6599\u91d1\u306f\u304b\u304b\u308a\u307e"
                "\u305b\u3093\u304c\u3001\u691c\u7d22\u306e\u305f\u3073\u306b\u8ffd\u52a0"
                "\u306e\u30e2\u30c7\u30eb\u30c8\u30fc\u30af\u30f3\u3092\u6d88\u8cbb\u3057"
                "\u307e\u3059\u3002DeepSeek \u30a2\u30ab\u30a6\u30f3\u30c8\u307e\u305f\u306f "
                "API \u30ad\u30fc\u304c\u5fc5\u8981\u3067\u3059\u3002",
                "Sin cargo por búsqueda, pero cada búsqueda consume tokens adicionales del "
                "modelo. Requiere una cuenta de DeepSeek o una clave de API.",
                "Sans frais par recherche, mais chaque recherche consomme des jetons de modèle "
                "supplémentaires. Nécessite un compte DeepSeek ou une clé API.",
                "Keine Kosten pro Suche, aber jede Suche verbraucht zusätzliche "
                "Modell-Tokens. Erfordert ein DeepSeek-Konto oder einen API-Schlüssel.",
                "Плата за каждый поиск не взимается, но каждый поиск расходует "
                "дополнительные токены модели. Требуется учётная запись DeepSeek или ключ "
                "API.",
                "Sem cobrança por pesquisa, mas cada pesquisa consome tokens extras do modelo. "
                "Requer uma conta DeepSeek ou uma chave de API.")));
  // 抓取侧两个提供方：http（web-fetch-http/provider.ts:36-45）与
  // deepseek-fetch-api（web-deepseek-api/fetch.ts:31-40）。
  JsonArray fetch;
  fetch.push_back(ProviderEntry(
      kLocalFetchProviderId,
      Localized("Free, and can reach intranet and local addresses. Does not support pages "
                "that need JavaScript or sign-in, or PDFs.",
                "\u514d\u8d39\uff0c\u53ef\u8bbf\u95ee\u5185\u7f51\u548c\u672c\u673a\u3002"
                "\u4e0d\u652f\u6301\u9700\u8981 JavaScript \u6216\u767b\u5f55\u7684\u9875"
                "\u9762\uff0c\u4e5f\u4e0d\u652f\u6301 PDF\u3002",
                "\u7121\u6599\u3067\u3001\u30a4\u30f3\u30c8\u30e9\u30cd\u30c3\u30c8\u3084"
                "\u30ed\u30fc\u30ab\u30eb\u306e\u30a2\u30c9\u30ec\u30b9\u306b\u3082\u30a2"
                "\u30af\u30bb\u30b9\u3067\u304d\u307e\u3059\u3002JavaScript \u3084\u30ed"
                "\u30b0\u30a4\u30f3\u304c\u5fc5\u8981\u306a\u30da\u30fc\u30b8\u3001PDF "
                "\u306b\u306f\u5bfe\u5fdc\u3057\u307e\u305b\u3093\u3002",
                "Gratis y puede acceder a direcciones de la intranet y locales. No admite "
                "páginas que requieran JavaScript o inicio de sesión, ni PDF.",
                "Gratuit, et accède aux adresses intranet et locales. Ne prend pas en charge "
                "les pages nécessitant JavaScript ou une connexion, ni les PDF.",
                "Kostenlos und erreicht auch Intranet- und lokale Adressen. Keine Seiten, die "
                "JavaScript oder eine Anmeldung erfordern, und keine PDFs.",
                "Бесплатно, доступны адреса интрасети и локальные адреса. Не поддерживает "
                "страницы, требующие JavaScript или входа, а также PDF.",
                "Gratuito e acessa endereços da intranet e locais. Não oferece suporte a "
                "páginas que exigem JavaScript ou login, nem a PDFs.")));
  fetch.push_back(ProviderEntry(
      kApiFetchProviderId,
      Localized("Can't reach intranet or local addresses. Incurs charges, paid by the account "
                "or API key chosen under Billing.",
                "\u65e0\u6cd5\u8bbf\u95ee\u5185\u7f51\u548c\u672c\u673a\u3002\u4f1a\u4ea7"
                "\u751f\u8d39\u7528\uff0c\u7531\u300c\u8ba1\u8d39\u65b9\u5f0f\u300d\u9009"
                "\u5b9a\u7684\u8d26\u53f7\u6216 API Key \u652f\u4ed8\u3002",
                "\u30a4\u30f3\u30c8\u30e9\u30cd\u30c3\u30c8\u3084\u30ed\u30fc\u30ab\u30eb"
                "\u306e\u30a2\u30c9\u30ec\u30b9\u306b\u306f\u30a2\u30af\u30bb\u30b9\u3067"
                "\u304d\u307e\u305b\u3093\u3002\u6599\u91d1\u304c\u767a\u751f\u3057\u3001"
                "\u300c\u8ab2\u91d1\u65b9\u6cd5\u300d\u3067\u9078\u3093\u3060\u30a2\u30ab"
                "\u30a6\u30f3\u30c8\u307e\u305f\u306f API \u30ad\u30fc\u306b\u8acb\u6c42"
                "\u3055\u308c\u307e\u3059\u3002",
                "No puede acceder a direcciones de la intranet ni locales. Genera cargos, que "
                "paga la cuenta o la clave de API elegida en Facturación.",
                "N'accède pas aux adresses intranet ou locales. Entraîne des frais, payés par "
                "le compte ou la clé API choisi dans Facturation.",
                "Erreicht keine Intranet- oder lokalen Adressen. Verursacht Kosten, die das "
                "unter Abrechnung gewählte Konto oder der API-Schlüssel trägt.",
                "Адреса интрасети и локальные адреса недоступны. Услуга платная: оплата идёт "
                "с аккаунта или ключа API, выбранного в разделе «Оплата».",
                "Não acessa endereços da intranet nem locais. Gera cobranças, pagas pela conta "
                "ou chave de API escolhida em Cobrança.")));

  JsonObject out;
  out.emplace_back("search", Json(std::move(search)));
  out.emplace_back("fetch", Json(std::move(fetch)));
  *value = Json(JsonObject(std::move(out)));
  return Status();
}

// ---------------------------------------------------------------- 设置读取

namespace {

/// 清空/非法数字一律回默认。
///
/// 为什么要同时接受字符串与数字：本内核的 settings 注册把这类字段写成 StringField
/// （表单空值往返最稳），而客户端（Flutter 设置页）写回时按原版 schema 的类型送
/// **数字**。user 层里因此可能是 \"10\" 也可能是 10，读取侧必须两种都认。
std::int64_t IntFromJson(const Json& node, std::string_view key, std::int64_t fallback) {
  const Json* value = node.find(key);
  if (value == nullptr) return fallback;
  std::int64_t parsed = 0;
  if (value->is_number()) {
    parsed = value->as_int64(fallback);
  } else if (value->is_string()) {
    const std::string trimmed = TrimSpace(value->as_string());
    if (trimmed.empty()) return fallback;
    for (const char c : trimmed) {
      if (c < '0' || c > '9') return fallback;
    }
    parsed = std::atoll(trimmed.c_str());
  } else {
    return fallback;
  }
  return parsed > 0 ? parsed : fallback;
}

/// 取一个 namespace 的生效值（有 user 层用 user，否则 defaults 合成结果）。
/// Find() 返回内部缓存指针，调用方必须立即用完（store.h:74-76）。
const Json* NamespaceValue(const settings::SettingsStore* store, std::string_view ns) {
  if (store == nullptr) return nullptr;
  const settings::NamespaceView* view = store->Find(ns);
  return view == nullptr ? nullptr : &view->value;
}

}  // namespace

WebToolSettings ReadWebToolSettings(const settings::SettingsStore* store,
                                    const std::string& llm_base_url,
                                    const std::string& llm_api_key) {
  WebToolSettings out;
  out.llm_base_url = llm_base_url;
  out.llm_api_key = llm_api_key;

  if (const Json* node = NamespaceValue(store, "web")) {
    // 两个字段都必须是**空串默认**：原版 dsh-base/cordis.patch.yml 只设了
    // fetchProvider: http，searchProvider 自 v0.2.2-rc.4 起改为自动选择。
    out.search_provider = node->get_string("searchProvider");
    out.fetch_provider = node->get_string("fetchProvider");
  }
  if (const Json* node = NamespaceValue(store, "web-deepseek-api")) {
    out.api_count = IntFromJson(*node, "count", kDeepSeekDefaultCount);
    out.api_requests_per_second =
        IntFromJson(*node, "searchRequestsPerSecond", kDeepSeekSearchRequestsPerSecond);
    const Json* send = node->find("sendOriginalQuestion");
    out.api_send_original_question = send == nullptr ? true : send->as_bool(true);
    const std::string search_billing = node->get_string("searchBilling");
    if (!search_billing.empty()) out.api_search_billing = search_billing;
    const std::string fetch_billing = node->get_string("fetchBilling");
    if (!fetch_billing.empty()) out.api_fetch_billing = fetch_billing;
    out.api_search_base_url = node->get_string("searchBaseURL");
    out.api_search_api_key_env = node->get_string("searchApiKeyEnv");
    out.api_fetch_base_url = node->get_string("fetchBaseURL");
    out.api_fetch_api_key_env = node->get_string("fetchApiKeyEnv");
  }
  if (const Json* node = NamespaceValue(store, "web-search-deepseek")) {
    out.legacy_api_key = node->get_string("apiKey");
    const std::string api_key_env = node->get_string("apiKeyEnv");
    if (!api_key_env.empty()) out.legacy_api_key_env = api_key_env;
    out.legacy_base_url = node->get_string("baseURL");
    const std::string model = node->get_string("model");
    if (!model.empty()) out.legacy_model = model;
    const std::string api_version = node->get_string("apiVersion");
    if (!api_version.empty()) out.legacy_api_version = api_version;
    out.legacy_max_tokens = IntFromJson(*node, "maxTokens", kLegacyDefaultMaxTokens);
    out.legacy_max_uses = IntFromJson(*node, "maxUses", kLegacyDefaultMaxUses);
  }
  if (const Json* node = NamespaceValue(store, "tool-web")) {
    out.search_max_results = IntFromJson(*node, "searchMaxResults", kWebSearchMaxResults);
    out.search_max_queries = IntFromJson(*node, "searchMaxQueries", kWebSearchMaxQueries);
    out.search_summary_max_chars =
        IntFromJson(*node, "searchSummaryMaxChars", kWebSearchSummaryMaxChars);
    out.fetch_timeout_ms =
        static_cast<int>(IntFromJson(*node, "fetchTimeoutMs", kWebToolTimeoutMs));
    out.search_timeout_ms =
        static_cast<int>(IntFromJson(*node, "searchTimeoutMs", kWebToolTimeoutMs));
    out.fetch_max_output_chars =
        IntFromJson(*node, "fetchMaxOutputChars", kWebFetchMaxOutputChars);
  }
  return out;
}

}  // namespace dsh::tools
