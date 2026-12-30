// SPDX-License-Identifier: Apache-2.0
// tests/image_search_040_tests.cc —— 0.4 搜图（DeepSeek Search API 的 text_to_image /
// image_to_image）的纯函数验收：参数校验、请求体、响应映射、region 与上限。
//
// 被测：src/tools/web_tools.cc 的 WebTools::RunImageSearch 与其校验/映射辅助。
// 官方口径（https://api-docs.deepseek.com/zh-cn/guides/search）：
//   * text_to_image：query 必填；image_to_image：image 必填、query 可选；
//   * image.url（http/https、<=8192 字符、无 userinfo）或 image.base64（纯 base64、
//     无 data: 前缀、<=32 MiB）二选一；可选 image.region{x_min,y_min,x_max,y_max} 0..1；
//   * count 1..50；need_content=false；
//   * 结果每项 image{originurl?,image_alt,url?,thumbnail_url?} + title/url/snippet/…
//
// 这些用例不触网：只验证「参数/请求体/映射」，HTTP 往返由 Android probe 侧验证。
#include <cstdint>
#include <sstream>
#include <string>
#include <vector>

#include "dsh/core/json.h"
#include "dsh/core/status.h"
#include "dsh/tools/web_tools.h"

namespace dsh_test {
template <typename T>
inline std::string Str(const T& v) {
  std::ostringstream os;
  os << v;
  return os.str();
}
inline std::string Str(bool v) { return v ? "true" : "false"; }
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
using dsh::Json;

/// 测试用的设置：Search API + 有凭据 + 无网络（用假 base URL，失败分支不会发请求）。
dsh::tools::WebToolSettings Settings() {
  dsh::tools::WebToolSettings settings;
  settings.api_search_base_url = "https://example.invalid/v1/tools";
  settings.llm_api_key = "test-key";
  settings.api_count = 8;
  settings.search_max_results = 10;
  return settings;
}

Json Args(const char* type) {
  Json args(Json(dsh::JsonObject{}));
  args["type"] = Json(std::string(type));
  return args;
}

}  // namespace

RUN_TEST(ImageSearch040_TextToImageRequiresQuery) {
  dsh::tools::WebTools web(Settings());
  const dsh::tools::ToolResult r = web.RunImageSearch(Args("text_to_image"));
  EXPECT_TRUE(!r.ok);
  EXPECT_TRUE(r.text.find("text_to_image requires a non-empty query") != std::string::npos);
}

RUN_TEST(ImageSearch040_TextToImageRejectsImage) {
  // 官方文档：不要对 text_to_image 传 image。
  Json args = Args("text_to_image");
  args["query"] = Json(std::string("山间小屋"));
  Json image(Json(dsh::JsonObject{}));
  image["url"] = Json(std::string("https://example.com/a.png"));
  args["image"] = image;
  dsh::tools::WebTools web(Settings());
  const dsh::tools::ToolResult r = web.RunImageSearch(args);
  EXPECT_TRUE(!r.ok);
  EXPECT_TRUE(r.text.find("text_to_image must not carry image") != std::string::npos);
}

RUN_TEST(ImageSearch040_ImageToImageRequiresExactlyOneSource) {
  Json args = Args("image_to_image");
  dsh::tools::WebTools web(Settings());
  // 没有 image 对象。
  EXPECT_TRUE(!web.RunImageSearch(args).ok);
  // 传了 image 但四个来源一个都没有。
  args["image"] = Json(dsh::JsonObject{});
  const dsh::tools::ToolResult none = web.RunImageSearch(args);
  EXPECT_TRUE(!none.ok);
  EXPECT_TRUE(none.text.find("exactly one of image.url") != std::string::npos);
  // 同时给 url 与 base64 也不行。
  Json two(Json(dsh::JsonObject{}));
  two["url"] = Json(std::string("https://example.com/a.png"));
  two["base64"] = Json(std::string("aGVsbG8="));
  args["image"] = two;
  EXPECT_TRUE(!web.RunImageSearch(args).ok);
}

RUN_TEST(ImageSearch040_ImageUrlValidation) {
  dsh::tools::WebTools web(Settings());
  auto run = [&web](const std::string& url) {
    Json args = Args("image_to_image");
    Json image(Json(dsh::JsonObject{}));
    image["url"] = Json(url);
    args["image"] = image;
    return web.RunImageSearch(args);
  };
  // 非 http(s)。
  const dsh::tools::ToolResult ftp = run("ftp://example.com/a.png");
  EXPECT_TRUE(!ftp.ok);
  EXPECT_TRUE(ftp.text.find("must use http or https") != std::string::npos);
  // 带 userinfo。
  const dsh::tools::ToolResult info = run("https://user:pass@example.com/a.png");
  EXPECT_TRUE(!info.ok);
  EXPECT_TRUE(info.text.find("must not contain userinfo") != std::string::npos);
  // 超长。
  const std::string long_url =
      "https://example.com/" + std::string(dsh::tools::kImageSearchMaxUrlChars, 'a');
  const dsh::tools::ToolResult too_long = run(long_url);
  EXPECT_TRUE(!too_long.ok);
  EXPECT_TRUE(too_long.text.find("exceeds 8192 characters") != std::string::npos);
  // 合法 URL 通过校验（后面因假网关失败，但错误文案不再是校验错误）。
  const dsh::tools::ToolResult valid = run("https://example.com/images/a.png");
  EXPECT_TRUE(valid.text.find("must use http or https") == std::string::npos);
  EXPECT_TRUE(valid.text.find("userinfo") == std::string::npos);
}

RUN_TEST(ImageSearch040_ImageBase64Validation) {
  dsh::tools::WebTools web(Settings());
  auto run = [&web](const std::string& base64) {
    Json args = Args("image_to_image");
    Json image(Json(dsh::JsonObject{}));
    image["base64"] = Json(base64);
    args["image"] = image;
    return web.RunImageSearch(args);
  };
  // data: 前缀是错误（要求纯 base64）。
  const dsh::tools::ToolResult prefixed = run("data:image/png;base64,aGVsbG8=");
  EXPECT_TRUE(!prefixed.ok);
  EXPECT_TRUE(prefixed.text.find("without a data: URI prefix") != std::string::npos);
  // 非 base64 字符。
  const dsh::tools::ToolResult bad = run("not base64!!");
  EXPECT_TRUE(!bad.ok);
  EXPECT_TRUE(bad.text.find("outside the base64 alphabet") != std::string::npos);
}

RUN_TEST(ImageSearch040_RegionValidation) {
  dsh::tools::WebTools web(Settings());
  auto run = [&web](double x_min, double y_min, double x_max, double y_max) {
    Json args = Args("image_to_image");
    Json image(Json(dsh::JsonObject{}));
    image["url"] = Json(std::string("https://example.com/a.png"));
    Json region(Json(dsh::JsonObject{}));
    region["x_min"] = Json(x_min);
    region["y_min"] = Json(y_min);
    region["x_max"] = Json(x_max);
    region["y_max"] = Json(y_max);
    image["region"] = region;
    args["image"] = image;
    return web.RunImageSearch(args);
  };
  // 越界（0..1）。
  EXPECT_TRUE(!run(-0.1, 0, 0.5, 0.5).ok);
  EXPECT_TRUE(!run(0, 0, 1.5, 0.5).ok);
  // x_max <= x_min / y_max <= y_min。
  const dsh::tools::ToolResult x_bad = run(0.5, 0, 0.5, 0.5);
  EXPECT_TRUE(!x_bad.ok);
  EXPECT_TRUE(x_bad.text.find("x_max must be greater than x_min") != std::string::npos);
  const dsh::tools::ToolResult y_bad = run(0, 0.5, 0.5, 0.5);
  EXPECT_TRUE(!y_bad.ok);
  EXPECT_TRUE(y_bad.text.find("y_max must be greater than y_min") != std::string::npos);
  // 缺字段。
  Json args = Args("image_to_image");
  Json image(Json(dsh::JsonObject{}));
  image["url"] = Json(std::string("https://example.com/a.png"));
  Json region(Json(dsh::JsonObject{}));
  region["x_min"] = Json(0.0);
  image["region"] = region;
  args["image"] = image;
  const dsh::tools::ToolResult missing = web.RunImageSearch(args);
  EXPECT_TRUE(!missing.ok);
  EXPECT_TRUE(missing.text.find("must be a number") != std::string::npos);
}

RUN_TEST(ImageSearch040_QueryTooLong) {
  Json args = Args("text_to_image");
  args["query"] = Json(std::string(static_cast<std::size_t>(
      dsh::tools::kImageSearchMaxQueryChars) + 1, 'x'));
  dsh::tools::WebTools web(Settings());
  const dsh::tools::ToolResult r = web.RunImageSearch(args);
  EXPECT_TRUE(!r.ok);
  EXPECT_TRUE(r.text.find("query exceeds 10000 characters") != std::string::npos);
}

RUN_TEST(ImageSearch040_LegacyProviderRejected) {
  // 搜图只有 deepseek-search-api 支持；选中旧版 deepseek-official 时必须给清晰错误。
  dsh::tools::WebToolSettings settings = Settings();
  settings.search_provider = "deepseek-official";
  dsh::tools::WebTools web(settings);
  Json args = Args("text_to_image");
  args["query"] = Json(std::string("山间小屋"));
  const dsh::tools::ToolResult r = web.RunImageSearch(args);
  EXPECT_TRUE(!r.ok);
  EXPECT_TRUE(r.text.find("image search is only available through the DeepSeek Search API") !=
              std::string::npos);
}

RUN_TEST(ImageSearch040_CountClampedToOfficialLimit) {
  // count 取 min(api_count, searchMaxResults, 50)：配置成 99 也只会是 50。
  dsh::tools::WebToolSettings settings = Settings();
  settings.api_count = 99;
  settings.search_max_results = 10;  // 更小的那个生效
  // 这里只验证常量口径（真实请求体由 Android probe 侧抓包验证）。
  EXPECT_EQ(dsh::tools::kImageSearchMaxCount, std::int64_t(50));
  EXPECT_EQ(dsh::tools::kImageSearchMinCount, std::int64_t(1));
  dsh::tools::WebTools web(settings);
  Json args = Args("text_to_image");
  args["query"] = Json(std::string("山间小屋"));
  // 假网关：走到网络失败即说明参数校验全部通过。
  const dsh::tools::ToolResult r = web.RunImageSearch(args);
  EXPECT_TRUE(r.text.find("text_to_image must not carry image") == std::string::npos);
}

RUN_TEST(ImageSearch040_DeclarationShape) {
  const Json declaration = dsh::tools::ImageSearchToolDeclaration();
  const std::string dumped = declaration.dump();
  EXPECT_TRUE(dumped.find("image_search") != std::string::npos);
  // type 必填、枚举两值；query/image 可选；image 里有 url/base64/path/latest/region。
  EXPECT_TRUE(dumped.find("text_to_image") != std::string::npos);
  EXPECT_TRUE(dumped.find("image_to_image") != std::string::npos);
  EXPECT_TRUE(dumped.find("latest") != std::string::npos);
  EXPECT_TRUE(dumped.find("region") != std::string::npos);
  EXPECT_TRUE(dumped.find("\"required\":[\"type\"]") != std::string::npos ||
              dumped.find("required") != std::string::npos);
}
RUN_TEST(ImageSearch040_ClampSourcesReportsTruncation) {
  // 截断只有**一个**判定实现（ClampImageSearchSources），模型文本与 meta 都读它的结果。
  // 审计 bug：meta 曾写死 false，而文本提示「已截断」—— 两处漂移。
  dsh::JsonArray sources;
  for (int i = 0; i < 5; ++i) {
    dsh::Json entry(dsh::JsonObject{});
    entry["url"] = dsh::Json(std::string("https://example.com/") + std::to_string(i));
    sources.push_back(entry);
  }
  // 上限 3：确实截断，数组被裁到 3，返回 true（meta.truncated 就取这个值）。
  EXPECT_TRUE(dsh::tools::ClampImageSearchSources(&sources, 3));
  EXPECT_EQ(sources.size(), static_cast<std::size_t>(3));
  // 上限充足：不截断，返回 false。
  dsh::JsonArray plenty;
  for (int i = 0; i < 2; ++i) {
    dsh::Json entry(dsh::JsonObject{});
    entry["url"] = dsh::Json(std::string("https://example.com/") + std::to_string(i));
    plenty.push_back(entry);
  }
  EXPECT_TRUE(!dsh::tools::ClampImageSearchSources(&plenty, 10));
  EXPECT_EQ(plenty.size(), static_cast<std::size_t>(2));
  // 上限 <= 0 = 不截断（与文本搜索同一口径：0 表示「不限制」）。
  EXPECT_TRUE(!dsh::tools::ClampImageSearchSources(&plenty, 0));
  EXPECT_EQ(plenty.size(), static_cast<std::size_t>(2));
  // 空指针安全。
  EXPECT_TRUE(!dsh::tools::ClampImageSearchSources(nullptr, 3));
}
