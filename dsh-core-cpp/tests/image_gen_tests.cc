// SPDX-License-Identifier: Apache-2.0
// tests/image_gen_tests.cc -- 原生 generate_image 的 GIF 与图生图（img-gif / img-edits）。
//
// 被测：dsh::tools::PrepareImageGenRequest（include/dsh/tools/image_gen.h）。
//
// 为什么测这个函数而不是 ImageGenTool::Run：Run 会真的发一次 HTTP POST，端到端
// 单测要么依赖外部服务、要么起本地 server。而「GIF 参数是否合法」「edits 的 body
// 长什么样」「data URL 前缀对不对」正是最需要回归的部分。校验与请求构造已经整段
// 抽成这个纯函数，Run 调的就是它 —— 这里断言的就是生产路径上真实跑的那段逻辑。
//
// 未覆盖：真实 HTTP 往返（target/头/上游 JSON 解析/落盘成 .gif）。那部分只能靠
// 编译 + 人工核对，报告里已如实标注。

#include <cstdint>
#include <filesystem>
#include <fstream>
#include <initializer_list>
#include <sstream>
#include <string>
#include <string_view>
#include <type_traits>
#include <utility>
#include <vector>

#include "dsh/core/bytes.h"
#include "dsh/core/json.h"
#include "dsh/tools/image_gen.h"

#define EXPECT_TRUE(expr)                                                    \
  do {                                                                       \
    const bool dsh_ok_ = static_cast<bool>(expr);                            \
    ::dsh_test::Expect(dsh_ok_, __FILE__, __LINE__, #expr, "true",           \
                       std::string(dsh_ok_ ? "true" : "false"));             \
  } while (0)

// 与 session_search_tests.cc 同款：main.cc 提供 Register/Expect 的**定义**，
// 这里只前置声明（它同时在 main.cc 里也有声明，两处签名必须逐字一致）。
namespace dsh_test {
bool Register(const char* name, void (*fn)());
void Expect(bool ok, const char* file, int line, const char* what,
            const std::string& expected, const std::string& actual);
}  // namespace dsh_test

namespace {  // 本 TU 私有（放进 dsh_test 会被链接器跨 TU 合并）
template <typename T>
std::string Str(const T& v) { return std::to_string(v); }
std::string Str(const std::string& v) { return v; }
}  // namespace

using dsh_test::Register;

#define EXPECT_EQ(actual, expected)                                          \
  do {                                                                       \
    const auto dsh_actual_ = (actual);                                       \
    const auto dsh_expected_ = (expected);                                   \
    ::dsh_test::Expect(static_cast<bool>(dsh_actual_ == dsh_expected_),      \
                       __FILE__, __LINE__, #actual " == " #expected,         \
                       Str(dsh_expected_),                                    \
                       Str(dsh_actual_));                                     \
  } while (0)

#define RUN_TEST(fn)                                                         \
  static void fn();                                                          \
  [[maybe_unused]] static const bool dsh_reg_##fn =                          \
      ::dsh_test::Register(#fn, &fn);                                        \
  static void fn()

namespace {

namespace fs = std::filesystem;

/// 造一个独立临时目录（用例之间互不干扰，析构时删掉）。
struct TempDir {
  fs::path dir;
  TempDir() {
    dir = fs::temp_directory_path() /
          ("dsh-imggen-" + std::to_string(static_cast<long long>(::rand())));
    fs::create_directories(dir);
  }
  ~TempDir() {
    std::error_code ec;
    fs::remove_all(dir, ec);
  }
  std::string Join(const char* name) const {
    const fs::path p = dir / name;
    const std::u8string u = p.u8string();
    return std::string(reinterpret_cast<const char*>(u.data()), u.size());
  }
};

/// 写一个内容已知的小文件，返回它的 UTF-8 路径。
std::string WriteFile(const TempDir& tmp, const char* name, std::string_view content) {
  const std::string path = tmp.Join(name);
  const fs::path p = fs::path(std::u8string(
      reinterpret_cast<const char8_t*>(path.data()), path.size()));
  std::ofstream out(p, std::ios::binary | std::ios::trunc);
  out.write(content.data(), static_cast<std::streamsize>(content.size()));
  out.close();
  return path;
}

/// 构造一次调用：返回是否成功，并带出请求与错误文本。
struct Prepared {
  bool ok = false;
  dsh::tools::ImageGenRequest req;
  std::string error;
};

Prepared Prepare(const dsh::Json& args) {
  Prepared out;
  out.ok = dsh::tools::PrepareImageGenRequest(args, "gpt-image-test", "1024x1024", 1,
                                              &out.req, &out.error);
  return out;
}

dsh::Json Args(std::initializer_list<std::pair<const char*, dsh::Json>> items) {
  dsh::JsonObject o;
  for (const auto& kv : items) o.emplace_back(kv.first, kv.second);
  return dsh::Json(std::move(o));
}

/// `dsh::Json` 没有从 const char* 的隐式构造，所以字符串值统一走这个包装。
dsh::Json S(const std::string& v) { return dsh::Json(v); }

dsh::Json Str(const char* s) { return dsh::Json(std::string(s)); }

}  // namespace

// ---- 纯文字路径：既有行为必须完全不变 ----

RUN_TEST(ImageGen_GenerationsBodyStaysUnchanged) {
  // 未给 output_format 时，纯文字 body **逐字不变**（服务端默认 png）。
  TempDir tmp;
  const Prepared p = Prepare(Args({{"prompt", S("一只猫")}}));
  EXPECT_TRUE(p.ok);
  EXPECT_EQ(p.req.path, std::string("/images/generations"));
  EXPECT_TRUE(p.req.kind == dsh::tools::ImageGenRequest::Kind::kGenerations);
  EXPECT_EQ(p.req.ext, std::string("png"));
  dsh::Json body;
  EXPECT_TRUE(dsh::Json::Parse(p.req.body, &body).ok());
  EXPECT_EQ(Str(body.get_string("model")), std::string("gpt-image-test"));
  EXPECT_EQ(Str(body.get_string("prompt")), std::string("一只猫"));
  EXPECT_EQ(body.get_int64("n", 0), static_cast<std::int64_t>(1));
  EXPECT_EQ(Str(body.get_string("size")), std::string("1024x1024"));
  // 既有 payload 的关键：response_format 仍然发 b64_json。
  EXPECT_EQ(Str(body.get_string("response_format")), std::string("b64_json"));
  // 未给格式 -> 不发 output_format（服务端默认 png）。
  EXPECT_TRUE(body.find("output_format") == nullptr);
  // 纯文字不带图生图字段。
  EXPECT_TRUE(body.find("images") == nullptr);
  EXPECT_TRUE(body.find("mask") == nullptr);
  EXPECT_TRUE(body.find("frame_count") == nullptr);
}

RUN_TEST(ImageGen_GenerationsSendsOutputFormatWhenGiven) {
  // ★ v1 复审 H1 的回归：纯文字路径的 output_format 必须**真的发出去**。
  // 不发的话服务端按默认 png 出图，而落盘扩展名按 args 决定 ——
  // webp/jpeg/gif 全部「名实不符」，GIF 等于没生效。
  for (const char* format : {"webp", "jpeg", "png", "gif"}) {
    TempDir tmp;
    const Prepared p = Prepare(Args({{"prompt", S("x")}, {"output_format", S(format)}}));
    EXPECT_TRUE(p.ok);
    dsh::Json body;
    EXPECT_TRUE(dsh::Json::Parse(p.req.body, &body).ok());
    const dsh::Json* sent = body.find("output_format");
    EXPECT_TRUE(sent != nullptr);
    if (sent != nullptr) EXPECT_EQ(Str(sent->as_string()), std::string(format));
    // 扩展名与发出的格式必须一致（名实相符）。
    const std::string expected_ext = !std::string(format).compare("jpeg") ? "jpg" : format;
    EXPECT_EQ(p.req.ext, expected_ext);
    // response_format 仍然在（既有行为不变）。
    EXPECT_EQ(Str(body.get_string("response_format")), std::string("b64_json"));
  }
}

RUN_TEST(ImageGen_GifGenerationsCarriesFormatAndFrames) {
  // H1 的 GIF 半边：纯文字出 GIF 必须同时发 output_format=gif 与帧字段，
  // 否则服务端根本不知道要出 gif，帧参数发了也没用。
  TempDir tmp;
  const Prepared p = Prepare(Args({{"prompt", S("跑动的猫")},
                                   {"output_format", S("gif")},
                                   {"frame_count", dsh::Json(static_cast<std::int64_t>(12))},
                                   {"frame_duration_ms", dsh::Json(static_cast<std::int64_t>(80))}}));
  EXPECT_TRUE(p.ok);
  EXPECT_EQ(p.req.ext, std::string("gif"));
  dsh::Json body;
  EXPECT_TRUE(dsh::Json::Parse(p.req.body, &body).ok());
  EXPECT_EQ(Str(body.get_string("output_format")), std::string("gif"));
  EXPECT_EQ(body.get_int64("frame_count", -1), static_cast<std::int64_t>(12));
  EXPECT_EQ(body.get_int64("frame_duration_ms", -1), static_cast<std::int64_t>(80));
  EXPECT_EQ(Str(body.get_string("response_format")), std::string("b64_json"));
}

// ---- GIF 参数 ----

RUN_TEST(ImageGen_GifCarriesFrameParams) {
  TempDir tmp;
  const Prepared p = Prepare(Args({{"prompt", S("跑动的猫")},
                                   {"output_format", S("gif")},
                                   {"frame_count", dsh::Json(static_cast<std::int64_t>(12))},
                                   {"frame_duration_ms", dsh::Json(static_cast<std::int64_t>(80))}}));
  EXPECT_TRUE(p.ok);
  EXPECT_EQ(p.req.ext, std::string("gif"));
  dsh::Json body;
  EXPECT_TRUE(dsh::Json::Parse(p.req.body, &body).ok());
  EXPECT_EQ(body.get_int64("frame_count", -1), static_cast<std::int64_t>(12));
  EXPECT_EQ(body.get_int64("frame_duration_ms", -1), static_cast<std::int64_t>(80));
  EXPECT_EQ(Str(body.get_string("response_format")), std::string("b64_json"));
}

RUN_TEST(ImageGen_GifWithoutFrameParamsOmitsThem) {
  // 未给就走服务端默认（9 帧 / 200ms）：body 里不该出现这两个键。
  TempDir tmp;
  const Prepared p = Prepare(Args({{"prompt", S("x")}, {"output_format", S("gif")}}));
  EXPECT_TRUE(p.ok);
  dsh::Json body;
  EXPECT_TRUE(dsh::Json::Parse(p.req.body, &body).ok());
  EXPECT_TRUE(body.find("frame_count") == nullptr);
  EXPECT_TRUE(body.find("frame_duration_ms") == nullptr);
}

RUN_TEST(ImageGen_FrameParamsRequireGif) {
  // 给了帧参数却不是 gif -> 明确报错（不能静默丢掉）。
  const Prepared a = Prepare(Args({{"prompt", S("x")},
                                   {"frame_count", dsh::Json(static_cast<std::int64_t>(5))}}));
  EXPECT_TRUE(!a.ok);
  EXPECT_TRUE(a.error.find("frame_count") != std::string::npos);
  const Prepared b = Prepare(Args({{"prompt", S("x")},
                                   {"output_format", S("png")},
                                   {"frame_duration_ms", dsh::Json(static_cast<std::int64_t>(50))}}));
  EXPECT_TRUE(!b.ok);
  EXPECT_TRUE(b.error.find("frame_duration_ms") != std::string::npos);
}

RUN_TEST(ImageGen_GifFrameRangesAreEnforced) {
  // frame_count 2..16，frame_duration_ms >= 20。
  for (const std::int64_t bad : {std::int64_t(1), std::int64_t(0), std::int64_t(17),
                                 std::int64_t(-3)}) {
    const Prepared p = Prepare(Args({{"prompt", S("x")},
                                     {"output_format", S("gif")},
                                     {"frame_count", dsh::Json(bad)}}));
    EXPECT_TRUE(!p.ok);
    EXPECT_TRUE(p.error.find("2-16") != std::string::npos ||
               p.error.find("2–16") != std::string::npos);
  }
  for (const std::int64_t bad : {std::int64_t(19), std::int64_t(0), std::int64_t(-1)}) {
    const Prepared p = Prepare(Args({{"prompt", S("x")},
                                     {"output_format", S("gif")},
                                     {"frame_duration_ms", dsh::Json(bad)}}));
    EXPECT_TRUE(!p.ok);
  }
  // 边界内的合法值必须通过。
  const Prepared lo = Prepare(Args({{"prompt", S("x")},
                                     {"output_format", S("gif")},
                                     {"frame_count", dsh::Json(static_cast<std::int64_t>(2))},
                                     {"frame_duration_ms", dsh::Json(static_cast<std::int64_t>(20))}}));
  EXPECT_TRUE(lo.ok);
  const Prepared hi = Prepare(Args({{"prompt", S("x")},
                                    {"output_format", S("gif")},
                                    {"frame_count", dsh::Json(static_cast<std::int64_t>(16))}}));
  EXPECT_TRUE(hi.ok);
}

RUN_TEST(ImageGen_GifRejectsMask) {
  // **图生图 + gif + mask**：官方 GIF 不支持 mask。文案要点明是图生图场景
  // （提示改用 png/webp/jpeg），而不是笼统的「GIF 不支持 mask」。
  TempDir tmp;
  const std::string png = WriteFile(tmp, "in.png", "PNG");
  const Prepared p = Prepare(Args({{"prompt", S("x")},
                                   {"output_format", S("gif")},
                                   {"images", dsh::Json(dsh::JsonArray{dsh::Json(png)})},
                                   {"mask", dsh::Json(png)}}));
  EXPECT_TRUE(!p.ok);
  EXPECT_TRUE(p.error.find("GIF") != std::string::npos);
  EXPECT_TRUE(p.error.find("mask") != std::string::npos);
  EXPECT_TRUE(p.error.find("图生图") != std::string::npos);
}

RUN_TEST(ImageGen_GifMaskWithoutImagesReportsMaskNeedsImages) {
  // **纯文字 + gif + mask**（没有 images）：应命中「mask 只能与 images 一起用」，
  // 而不是 GIF 那条 —— 因为这时 mask 根本没意义，先说清用法才对。
  // 这条钉住 H2 的检查顺序：gif+mask 的拒绝必须发生在 is_edit 确定之后。
  TempDir tmp;
  const std::string mask = WriteFile(tmp, "m.png", "M");
  const Prepared p = Prepare(Args({{"prompt", S("x")},
                                   {"output_format", S("gif")},
                                   {"mask", dsh::Json(mask)}}));
  EXPECT_TRUE(!p.ok);
  EXPECT_TRUE(p.error.find("images") != std::string::npos);
  // 文案不该走图生图那条（那条才提「图生图带蒙版请改用 …」）。
  EXPECT_TRUE(p.error.find("图生图带蒙版") == std::string::npos);
}

RUN_TEST(ImageGen_UnknownFormatRejected) {
  const Prepared p = Prepare(Args({{"prompt", S("x")}, {"output_format", S("bmp")}}));
  EXPECT_TRUE(!p.ok);
  EXPECT_TRUE(p.error.find("output_format") != std::string::npos);
}

// ---- 图生图（edits）----

RUN_TEST(ImageGen_EditsBodyShape) {
  TempDir tmp;
  const std::string png = WriteFile(tmp, "ref.png", "PNGDATA");
  const Prepared p = Prepare(Args({{"prompt", S("把背景换成海边")},
                                   {"images", dsh::Json(dsh::JsonArray{dsh::Json(png)})}}));
  EXPECT_TRUE(p.ok);
  EXPECT_EQ(p.req.path, std::string("/images/edits"));
  EXPECT_TRUE(p.req.kind == dsh::tools::ImageGenRequest::Kind::kEdits);
  dsh::Json body;
  EXPECT_TRUE(dsh::Json::Parse(p.req.body, &body).ok());
  // 官方 edits 文档没有 response_format —— 绝不能发。
  EXPECT_TRUE(body.find("response_format") == nullptr);
  EXPECT_TRUE(body.find("mask") == nullptr);
  const dsh::Json* images = body.find("images");
  EXPECT_TRUE(images != nullptr && images->is_array());
  EXPECT_EQ(images->array().size(), static_cast<std::size_t>(1));
  const std::string url = images->array()[0].get_string("image_url");
  EXPECT_TRUE(url.rfind("data:image/png;base64,", 0) == 0);
  EXPECT_TRUE(url.size() > std::string("data:image/png;base64,").size());
  EXPECT_EQ(Str(body.get_string("model")), std::string("gpt-image-test"));
}

RUN_TEST(ImageGen_EditsDataUrlIsRealBase64) {
  // 不能只断言前缀：base64 段必须能解回原始字节。
  TempDir tmp;
  const std::string raw = "hello-image-bytes";
  const std::string png = WriteFile(tmp, "r.png", raw);
  const Prepared p = Prepare(Args({{"prompt", S("x")},
                                   {"images", dsh::Json(dsh::JsonArray{dsh::Json(png)})}}));
  EXPECT_TRUE(p.ok);
  dsh::Json body;
  EXPECT_TRUE(dsh::Json::Parse(p.req.body, &body).ok());
  const std::string url = body.find("images")->array()[0].get_string("image_url");
  const std::size_t comma = url.find(',');
  EXPECT_TRUE(comma != std::string::npos);
  std::string decoded;
  EXPECT_TRUE(dsh::Base64Decode(url.substr(comma + 1), &decoded));
  EXPECT_EQ(decoded, raw);
}

RUN_TEST(ImageGen_EditsMimeFollowsExtension) {
  TempDir tmp;
  struct Case {
    const char* name;
    const char* mime;
  };
  for (const Case& c : {Case{"a.jpg", "image/jpeg"}, Case{"b.jpeg", "image/jpeg"},
                        Case{"c.webp", "image/webp"}, Case{"d.gif", "image/gif"}}) {
    const std::string path = WriteFile(tmp, c.name, "X");
    const Prepared p = Prepare(Args({{"prompt", S("x")},
                                     {"images", dsh::Json(dsh::JsonArray{dsh::Json(path)})}}));
    EXPECT_TRUE(p.ok);
    dsh::Json body;
    EXPECT_TRUE(dsh::Json::Parse(p.req.body, &body).ok());
    const std::string url = body.find("images")->array()[0].get_string("image_url");
    EXPECT_TRUE(url.rfind(std::string("data:") + c.mime + ";base64,", 0) == 0);
  }
}

RUN_TEST(ImageGen_EditsWithMask) {
  TempDir tmp;
  const std::string png = WriteFile(tmp, "in.png", "A");
  const std::string mask = WriteFile(tmp, "m.png", "B");
  const Prepared p = Prepare(Args({{"prompt", S("x")},
                                   {"images", dsh::Json(dsh::JsonArray{dsh::Json(png)})},
                                   {"mask", dsh::Json(mask)}}));
  EXPECT_TRUE(p.ok);
  EXPECT_TRUE(p.req.has_mask);
  dsh::Json body;
  EXPECT_TRUE(dsh::Json::Parse(p.req.body, &body).ok());
  const dsh::Json* m = body.find("mask");
  EXPECT_TRUE(m != nullptr && m->is_object());
  EXPECT_TRUE(m->get_string("image_url").rfind("data:image/png;base64,", 0) == 0);
}

RUN_TEST(ImageGen_MaskWithoutImagesRejected) {
  TempDir tmp;
  const std::string png = WriteFile(tmp, "m.png", "B");
  const Prepared p = Prepare(Args({{"prompt", S("x")}, {"mask", dsh::Json(png)}}));
  EXPECT_TRUE(!p.ok);
  EXPECT_TRUE(p.error.find("mask") != std::string::npos);
  EXPECT_TRUE(p.error.find("images") != std::string::npos);
}

RUN_TEST(ImageGen_EditsGifCarriesFrames) {
  TempDir tmp;
  const std::string png = WriteFile(tmp, "in.png", "A");
  const Prepared p = Prepare(Args({{"prompt", S("x")},
                                   {"images", dsh::Json(dsh::JsonArray{dsh::Json(png)})},
                                   {"output_format", S("gif")},
                                   {"frame_count", dsh::Json(static_cast<std::int64_t>(6))}}));
  EXPECT_TRUE(p.ok);
  EXPECT_EQ(p.req.ext, std::string("gif"));
  dsh::Json body;
  EXPECT_TRUE(dsh::Json::Parse(p.req.body, &body).ok());
  EXPECT_EQ(body.get_int64("frame_count", -1), static_cast<std::int64_t>(6));
  EXPECT_EQ(Str(body.get_string("output_format")), std::string("gif"));
  EXPECT_TRUE(body.find("response_format") == nullptr);
}

// ---- images 的边界 ----

RUN_TEST(ImageGen_EmptyImagesFallsBackToGenerations) {
  // 空数组 / 全空串 == 没传图 -> 仍走 generations。
  const Prepared a = Prepare(Args({{"prompt", S("x")},
                                   {"images", dsh::Json(dsh::JsonArray{})}}));
  EXPECT_TRUE(a.ok);
  EXPECT_EQ(a.req.path, std::string("/images/generations"));
  const Prepared b = Prepare(Args({{"prompt", S("x")},
                                   {"images", dsh::Json(dsh::JsonArray{dsh::Json(std::string())})}}));
  EXPECT_TRUE(b.ok);
  EXPECT_EQ(b.req.path, std::string("/images/generations"));
}

RUN_TEST(ImageGen_TooManyImagesRejected) {
  TempDir tmp;
  const std::string png = WriteFile(tmp, "in.png", "A");
  dsh::JsonArray many;
  for (int i = 0; i < 17; ++i) many.push_back(dsh::Json(png));
  const Prepared p = Prepare(Args({{"prompt", S("x")}, {"images", dsh::Json(std::move(many))}}));
  EXPECT_TRUE(!p.ok);
  EXPECT_TRUE(p.error.find("16") != std::string::npos);
}

RUN_TEST(ImageGen_SixteenImagesAccepted) {
  TempDir tmp;
  const std::string png = WriteFile(tmp, "in.png", "A");
  dsh::JsonArray many;
  for (int i = 0; i < 16; ++i) many.push_back(dsh::Json(png));
  const Prepared p = Prepare(Args({{"prompt", S("x")}, {"images", dsh::Json(std::move(many))}}));
  EXPECT_TRUE(p.ok);
  EXPECT_EQ(p.req.images.size(), static_cast<std::size_t>(16));
}

RUN_TEST(ImageGen_MissingImageFileRejected) {
  const Prepared p = Prepare(Args({{"prompt", S("x")},
                                   {"images", dsh::Json(dsh::JsonArray{
                                                dsh::Json(std::string("/no/such/file.png"))})}}));
  EXPECT_TRUE(!p.ok);
  EXPECT_TRUE(p.error.find("生图失败") == 0);
  EXPECT_TRUE(p.error.find("不存在") != std::string::npos);
}

RUN_TEST(ImageGen_UnsupportedExtensionRejected) {
  TempDir tmp;
  const std::string bmp = WriteFile(tmp, "in.bmp", "A");
  const Prepared p = Prepare(Args({{"prompt", S("x")},
                                   {"images", dsh::Json(dsh::JsonArray{dsh::Json(bmp)})}}));
  EXPECT_TRUE(!p.ok);
  EXPECT_TRUE(p.error.find(".bmp") != std::string::npos ||
             p.error.find("扩展名") != std::string::npos);
}

RUN_TEST(ImageGen_ImagesMustBeStringArray) {
  const Prepared a = Prepare(Args({{"prompt", S("x")}, {"images", dsh::Json(std::string("nope"))}}));
  EXPECT_TRUE(!a.ok);
  const Prepared b = Prepare(Args({{"prompt", S("x")},
                                   {"images", dsh::Json(dsh::JsonArray{dsh::Json(static_cast<std::int64_t>(3))})}}));
  EXPECT_TRUE(!b.ok);
}

RUN_TEST(ImageGen_PromptRequired) {
  const Prepared p = Prepare(Args({{"images", dsh::Json(dsh::JsonArray{})}}));
  EXPECT_TRUE(!p.ok);
  EXPECT_TRUE(p.error.find("prompt") != std::string::npos);
}