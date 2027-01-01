// SPDX-License-Identifier: Apache-2.0
// tests/image_gen_http_tests.cc -- 原生 generate_image 的**真实 HTTP 往返**端到端验收。
//
// 与 tests/image_gen_tests.cc 的分工：
//   * 那边测 PrepareImageGenRequest（纯函数）：校验 + 请求体形状，**不发网络**；
//   * 这边测 ImageGenTool::Run 的「发出去 -> 收 -> 落盘 -> meta」整段。
//
// 做法：在本进程里用 dsh::net::Listen("127.0.0.1", 0, ...) 起一个**一次性**的
// loopback HTTP 服务（port=0 由 OS 分配，listener->Port() 取实际端口），后台线程
// 收一条连接、解析请求、回一条固定响应。这样不依赖外网、不起外部进程，也不会被
// 防火墙拦（回环口不触发 Windows 入站规则）。
//
// 收尾纪律（都做了，避免挂住测试）：
//   * 服务线程 Accept 带超时（不影响主线程）；
//   * 测试无论成功失败都会 Close listener + join 线程（RAII 析构里做）；
//   * Run 自身有 timeout_ms（这里给 10s），不会无限阻塞；
//   * 临时目录用 temp_directory_path 下的唯一子目录，析构递归删除。

#include <chrono>
#include <cstdint>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <sstream>
#include <string>
#include <string_view>
#include <thread>
#include <utility>
#include <vector>

#include "dsh/core/bytes.h"
#include "dsh/core/json.h"
#include "dsh/core/net.h"
#include "dsh/tools/image_gen.h"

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

#define EXPECT_TRUE(cond)                                         \
  dsh_test::Expect((cond), __FILE__, __LINE__, #cond, "true", "false")
#define EXPECT_EQ(actual, expected)                               \
  dsh_test::Expect((actual) == (expected), __FILE__, __LINE__,    \
                   #actual " == " #expected, Str(expected), Str(actual))
// 前置：服务端**收到过**连接（失败原因会区分「没通信」与「通信了但内容不对」）。
#define EXPECT_SAW_CONNECTION(server) \
  do { \
    if (!ExpectSawConnection((server), __FILE__, __LINE__)) return; \
  } while (0)

#define RUN_TEST(name)                                            \
  void name();                                                    \
  struct Reg_##name {                                             \
    Reg_##name() { Register(#name, &name); }                      \
  } reg_##name;                                                   \
  void name()

namespace {

namespace fs = std::filesystem;

/// 一个极小的 GIF（1x1，GIF89a）：只用来验证「b64 解出来落盘、扩展名对、字节相等」。
/// 内容不重要，重要的是**字节完全可控**，才能逐字节比对。
const char* const kTinyGif = "GIF89a\x01\x00\x01\x00\x80\x00\x00\x00\x00\x00\xff\xff\xff"
                             "\x21\xf9\x04\x01\x00\x00\x00\x00\x2c\x00\x00\x00\x00\x01\x00"
                             "\x01\x00\x00\x02\x02\x44\x01\x00\x3b";

/// 收到的请求（服务线程写、测试线程读；用 join 做同步，不加锁）。
struct CapturedRequest {
  bool got = false;
  std::string method;
  std::string target;  // 含 query 的路径
  std::string headers;
  std::string body;
};

/// 一次性 loopback HTTP 服务：收到 1 条连接、解析、回固定响应，然后线程退出。
///
/// 响应由调用方给（status_line + body）。析构里无条件 Close listener + join。
class LoopbackServer {
 public:
  /// Accept 的超时。给得比 ImageGenTool 的 timeout_ms（用例里是 10s）宽裕得多：
  /// 若将来把 Run 的超时调大，Accept 先超时会让用例报出「没收到请求」这种**看似
  /// 服务端坏了**的误导性失败，而真正原因只是等待窗口不够。30s 留足了余量。
  static constexpr int kAcceptTimeoutMs = 30000;

  /// @param status_text 形如 "200 OK" / "500 Internal Server Error"。
  LoopbackServer(std::string status_text, std::string response_body)
      : status_(std::move(status_text)), body_(std::move(response_body)) {
    std::unique_ptr<dsh::Listener> listener;
    const dsh::Status st = dsh::Listen("127.0.0.1", 0, 8, &listener);
    ok_ = st.ok() && listener != nullptr;
    if (!ok_) {
      error_ = st.message();
      return;
    }
    listener_ = std::move(listener);
    port_ = listener_->Port();
    thread_ = std::thread([this]() { Serve(); });
  }

  ~LoopbackServer() {
    if (listener_ != nullptr) listener_->Close();
    if (thread_.joinable()) thread_.join();
  }

  LoopbackServer(const LoopbackServer&) = delete;
  LoopbackServer& operator=(const LoopbackServer&) = delete;

  bool ok() const { return ok_; }
  const std::string& error() const { return error_; }
  std::uint16_t port() const { return port_; }
  std::string base_url() const {
    return "http://127.0.0.1:" + std::to_string(port_);
  }
  const CapturedRequest& request() const { return request_; }

  /// 服务线程是否**收到了**一条连接（区别于「收到连接但请求内容不对」）。
  /// 用例应先断言这个：它失败说明根本没发生通信（超时/端口不通/请求没发出），
  /// 而它通过后再失败，才是「发出来了但内容不对」。两者根因完全不同。
  bool saw_connection() const { return saw_connection_; }

  /// 没收到连接时的原因（给断言失败时看）。空串表示没有这种情况。
  const std::string& wait_note() const { return wait_note_; }

 private:
  void Serve() {
    std::unique_ptr<dsh::Connection> conn;
    const dsh::Status acc = listener_->Accept(kAcceptTimeoutMs, &conn);
    if (!acc.ok() || conn == nullptr) {
      // 没等到连接：把原因记下来，供用例区分「没通信」与「通信了但内容不对」。
      wait_note_ = "Accept 失败：" + acc.message();
      return;
    }
    saw_connection_ = true;

    // 读请求头直到 \r\n\r\n，再按 Content-Length 读满 body。
    std::string raw;
    char buf[4096];
    std::size_t head_end = std::string::npos;
    long long content_length = 0;
    while ((head_end = raw.find("\r\n\r\n")) == std::string::npos) {
      std::size_t got = 0;
      const dsh::Status st = conn->ReadSome(buf, sizeof(buf), &got);
      if (!st.ok() || got == 0) break;
      raw.append(buf, got);
      if (raw.size() > (1u << 20)) break;  // 1 MiB 请求头上限，防挂住
    }
    if (head_end == std::string::npos) {
      wait_note_ = "连上了但没读到完整的请求头";
      conn->Close();
      return;
    }
    request_.headers = raw.substr(0, head_end);
    // 首行：`METHOD TARGET HTTP/1.1`
    std::size_t first_nl = request_.headers.find("\r\n");
    if (first_nl == std::string::npos) first_nl = request_.headers.size();
    const std::string_view first_line =
        std::string_view(request_.headers).substr(0, first_nl);
    const std::size_t sp1 = first_line.find(' ');
    const std::size_t sp2 = first_line.find(' ', sp1 + 1);
    if (sp1 != std::string_view::npos) {
      request_.method = std::string(first_line.substr(0, sp1));
      if (sp2 != std::string_view::npos) {
        request_.target = std::string(first_line.substr(sp1 + 1, sp2 - sp1 - 1));
      }
    }
    // Content-Length（不区分大小写地找）。
    {
      std::string lower;
      lower.reserve(request_.headers.size());
      for (char c : request_.headers) {
        lower.push_back(c >= 'A' && c <= 'Z' ? static_cast<char>(c - 'A' + 'a') : c);
      }
      const std::size_t key = lower.find("content-length:");
      if (key != std::string::npos) {
        const std::size_t val_begin = key + std::string("content-length:").size();
        std::size_t val_end = request_.headers.find("\r\n", val_begin);
        if (val_end == std::string::npos) val_end = request_.headers.size();
        content_length = std::atoll(request_.headers.c_str() + val_begin);
      }
    }
    request_.body = raw.substr(head_end + 4);
    while (static_cast<long long>(request_.body.size()) < content_length) {
      std::size_t got = 0;
      const dsh::Status st = conn->ReadSome(buf, sizeof(buf), &got);
      if (!st.ok() || got == 0) break;
      request_.body.append(buf, got);
      if (request_.body.size() > (64u << 20)) break;
    }
    request_.got = true;

    // 回响应：Connection: close 让客户端读到 EOF 收尾。
    std::ostringstream resp;
    resp << "HTTP/1.1 " << status_ << "\r\n"
         << "Content-Type: application/json\r\n"
         << "Content-Length: " << body_.size() << "\r\n"
         << "Connection: close\r\n\r\n"
         << body_;
    const std::string wire = resp.str();
    conn->WriteAll(wire.data(), wire.size());
    conn->Close();
  }

  bool ok_ = false;
  std::string error_;
  std::uint16_t port_ = 0;
  std::string status_;
  std::string body_;
  std::unique_ptr<dsh::Listener> listener_;
  std::thread thread_;
  CapturedRequest request_;
  bool saw_connection_ = false;
  std::string wait_note_;
};

/// 唯一临时目录（析构递归删除）。
struct TempDir {
  fs::path dir;
  TempDir() {
    const auto stamp = std::chrono::steady_clock::now().time_since_epoch().count();
    dir = fs::temp_directory_path() /
          ("dsh-imggen-http-" + std::to_string(static_cast<long long>(stamp)));
    fs::create_directories(dir);
  }
  ~TempDir() {
    std::error_code ec;
    fs::remove_all(dir, ec);
  }
  std::string utf8() const {
    const std::u8string u = dir.u8string();
    return std::string(reinterpret_cast<const char*>(u.data()), u.size());
  }
  std::string Child(const char* name) const {
    const fs::path p = dir / name;
    const std::u8string u = p.u8string();
    return std::string(reinterpret_cast<const char*>(u.data()), u.size());
  }
};

std::string ReadAllBytes(const std::string& path) {
  const fs::path p = fs::path(std::u8string(
      reinterpret_cast<const char8_t*>(path.data()), path.size()));
  std::ifstream in(p, std::ios::binary);
  if (!in) return std::string();
  std::ostringstream os;
  os << in.rdbuf();
  return os.str();
}

void WriteAllBytes(const std::string& path, std::string_view bytes) {
  const fs::path p = fs::path(std::u8string(
      reinterpret_cast<const char8_t*>(path.data()), path.size()));
  std::ofstream out(p, std::ios::binary | std::ios::trunc);
  out.write(bytes.data(), static_cast<std::streamsize>(bytes.size()));
  out.close();
}

/// 造一条 {"data":[{"b64_json": <b64 of kTinyGif>}]}。
std::string DataBodyForGif() {
  const std::string raw(kTinyGif);
  const std::string b64 = dsh::Base64Encode(dsh::Bytes(
      reinterpret_cast<const std::uint8_t*>(raw.data()), raw.size()));
  dsh::JsonObject item;
  item.emplace_back("b64_json", dsh::Json(b64));
  dsh::JsonArray data;
  data.push_back(dsh::Json(dsh::JsonObject(std::move(item))));
  dsh::JsonObject root;
  root.emplace_back("data", dsh::Json(std::move(data)));
  return dsh::Json(dsh::JsonObject(std::move(root))).dump();
}


/// 断言服务端**确实收到了一条连接**，并把「是否通信」与「内容对不对」分开。
///
/// 为什么分开：如果这一步就失败，说明请求压根没到达服务端（Accept 超时 / 端口不通 /
/// Run 提前返回），此后再断言 method/target 只会给出「target 是空串」这类**误导性**
/// 信息。这里先独立判一次，失败时不往下走。
bool ExpectSawConnection(const LoopbackServer& server, const char* file, int line) {
  const bool got = server.saw_connection();
  std::string reason = "没有收到任何请求";
  if (!server.wait_note().empty()) reason += "（" + server.wait_note() + "）";
  if (!server.ok()) reason += "（监听未建立：" + server.error() + "）";
  dsh_test::Expect(got, file, line, "server.saw_connection()", "true",
                   got ? "true" : reason);
  return got;
}

dsh::Json Obj(std::initializer_list<std::pair<const char*, dsh::Json>> items) {
  dsh::JsonObject o;
  for (const auto& kv : items) o.emplace_back(kv.first, kv.second);
  return dsh::Json(std::move(o));
}
dsh::Json S(const std::string& v) { return dsh::Json(v); }

/// 解析请求体，取一个顶层字符串字段（请求体是 JSON）。
std::string BodyField(const CapturedRequest& req, const char* key) {
  dsh::Json body;
  if (!dsh::Json::Parse(req.body, &body).ok()) return std::string();
  return body.get_string(key);
}
bool BodyHasKey(const CapturedRequest& req, const char* key) {
  dsh::Json body;
  if (!dsh::Json::Parse(req.body, &body).ok()) return false;
  return body.find(key) != nullptr;
}
long long BodyInt(const CapturedRequest& req, const char* key) {
  dsh::Json body;
  if (!dsh::Json::Parse(req.body, &body).ok()) return -1;
  return body.get_int64(key, -1);
}

}  // namespace
// ---- (a) 纯文字 + GIF：真实往返 + 落盘 + meta ----

RUN_TEST(ImageGenHttp_GifGenerationRoundTrip) {
  TempDir tmp;
  LoopbackServer server("200 OK", DataBodyForGif());
  EXPECT_TRUE(server.ok());
  if (!server.ok()) return;

  dsh::tools::ImageGenTool tool(server.base_url(), "gpt-image-2.6-sunburst", "",
                                "1024x1024", tmp.utf8(), 10000);
  const dsh::tools::ToolResult r = tool.Run(
      Obj({{"prompt", S("a running cat")},
           {"output_format", S("gif")},
           {"frame_count", dsh::Json(static_cast<std::int64_t>(12))},
           {"frame_duration_ms", dsh::Json(static_cast<std::int64_t>(80))}}));
  EXPECT_TRUE(r.ok);

  // ---- 请求侧 ----
  // 先判「有没有通信」：它失败 = 请求没到达（超时/端口不通），
  // 它通过后的断言失败 = 请求到了但内容不对。两种根因不同，别混成一个。
  EXPECT_SAW_CONNECTION(server);
  const CapturedRequest& req = server.request();
  EXPECT_EQ(req.method, std::string("POST"));
  EXPECT_EQ(req.target, std::string("/images/generations"));
  // body 里的 output_format 与帧字段：这是 H1 修复的端到端确认 ——
  // 服务端必须真的收到 gif，否则它只会按默认 png 出图。
  EXPECT_EQ(BodyField(req, "output_format"), std::string("gif"));
  EXPECT_EQ(BodyInt(req, "frame_count"), static_cast<long long>(12));
  EXPECT_EQ(BodyInt(req, "frame_duration_ms"), static_cast<long long>(80));
  EXPECT_EQ(BodyField(req, "response_format"), std::string("b64_json"));
  EXPECT_EQ(BodyField(req, "model"), std::string("gpt-image-2.6-sunburst"));
  EXPECT_TRUE(!BodyHasKey(req, "images"));

  // ---- 落盘侧 ----
  const dsh::Json* files = r.meta.find("files");
  EXPECT_TRUE(files != nullptr && files->is_array());
  EXPECT_EQ(files->array().size(), static_cast<std::size_t>(1));
  const std::string path = files->array()[0].get_string("path");
  EXPECT_TRUE(!path.empty());
  // 扩展名必须是 .gif（与服务端产出的格式一致）。
  EXPECT_TRUE(path.size() > 4 && path.compare(path.size() - 4, 4, ".gif") == 0);
  // 落盘字节 == 服务端给的 b64 解码内容（逐字节）。
  EXPECT_EQ(ReadAllBytes(path), std::string(kTinyGif));
  EXPECT_EQ(r.meta.get_int64("count", -1), static_cast<std::int64_t>(1));
  EXPECT_EQ(r.meta.get_string("size"), std::string("1024x1024"));
}

// ---- (b) 图生图：images -> /images/edits，data URL 真的带原图字节 ----

RUN_TEST(ImageGenHttp_EditRoundTripWithImagesAndMask) {
  TempDir tmp;
  // 「图片内容」可以任意字节：mime 只看扩展名，本用例比的是字节往返。
  const std::string png_bytes = "PNG-BYTES-\x01\x02\x03-NOT-A-REAL-IMAGE";
  const std::string mask_bytes = "MASK-BYTES-\x04\x05";
  const std::string ref = tmp.Child("ref.png");
  const std::string msk = tmp.Child("mask.png");
  WriteAllBytes(ref, png_bytes);
  WriteAllBytes(msk, mask_bytes);

  LoopbackServer server("200 OK", DataBodyForGif());
  EXPECT_TRUE(server.ok());
  if (!server.ok()) return;

  dsh::tools::ImageGenTool tool(server.base_url(), "gpt-image-2.6-sunburst", "",
                                "1024x1024", tmp.utf8(), 10000);
  const dsh::tools::ToolResult r = tool.Run(
      Obj({{"prompt", S("turn the background into a beach")},
           {"images", dsh::Json(dsh::JsonArray{dsh::Json(ref)})},
           {"mask", dsh::Json(msk)}}));
  EXPECT_TRUE(r.ok);

  // 先判「有没有通信」：它失败 = 请求没到达（超时/端口不通），
  // 它通过后的断言失败 = 请求到了但内容不对。两种根因不同，别混成一个。
  EXPECT_SAW_CONNECTION(server);
  const CapturedRequest& req = server.request();
  EXPECT_EQ(req.target, std::string("/images/edits"));
  // editor 路径绝不该带 response_format（官方文档无此字段）。
  EXPECT_TRUE(!BodyHasKey(req, "response_format"));

  dsh::Json body;
  EXPECT_TRUE(dsh::Json::Parse(req.body, &body).ok());
  const dsh::Json* images = body.find("images");
  EXPECT_TRUE(images != nullptr && images->is_array());
  EXPECT_EQ(images->array().size(), static_cast<std::size_t>(1));
  const std::string img_url = images->array()[0].get_string("image_url");
  const std::string png_prefix = "data:image/png;base64,";
  EXPECT_TRUE(img_url.rfind(png_prefix, 0) == 0);
  // base64 解回必须等于原字节。
  std::string decoded;
  if (img_url.size() > png_prefix.size()) {
    EXPECT_TRUE(dsh::Base64Decode(img_url.substr(png_prefix.size()), &decoded));
    EXPECT_EQ(decoded, png_bytes);
  }
  // mask 同构，且解回等于 mask 原字节。
  const dsh::Json* mask = body.find("mask");
  EXPECT_TRUE(mask != nullptr && mask->is_object());
  const std::string mask_url = mask->get_string("image_url");
  EXPECT_TRUE(mask_url.rfind(png_prefix, 0) == 0);
  if (mask_url.size() > png_prefix.size()) {
    std::string mask_decoded;
    EXPECT_TRUE(dsh::Base64Decode(mask_url.substr(png_prefix.size()), &mask_decoded));
    EXPECT_EQ(mask_decoded, mask_bytes);
  }

  // 落盘（没给 output_format -> 默认 png）。
  const dsh::Json* files = r.meta.find("files");
  EXPECT_TRUE(files != nullptr && files->is_array());
  EXPECT_EQ(files->array().size(), static_cast<std::size_t>(1));
  const std::string path = files->array()[0].get_string("path");
  EXPECT_TRUE(path.size() > 4 && path.compare(path.size() - 4, 4, ".png") == 0);
}

// ---- (c) 上游 500：Run 必须回 ok=false 且带「生图失败」+ 上游正文 ----

RUN_TEST(ImageGenHttp_UpstreamErrorSurfacesAsFailureText) {
  TempDir tmp;
  LoopbackServer server("500 Internal Server Error",
                        "{\"error\":{\"message\":\"boom\"}}");
  EXPECT_TRUE(server.ok());
  if (!server.ok()) return;

  dsh::tools::ImageGenTool tool(server.base_url(), "gpt-image-2.6-sunburst", "",
                                "1024x1024", tmp.utf8(), 10000);
  const dsh::tools::ToolResult r =
      tool.Run(Obj({{"prompt", S("x")}}));
  // 工具层契约：失败也是 ok=false 的**纯文本**，绝不抛异常、绝不写非 ok 的 Status。
  EXPECT_TRUE(!r.ok);
  EXPECT_TRUE(r.text.find("生图失败") != std::string::npos);
  EXPECT_TRUE(r.text.find("boom") != std::string::npos);
  // 失败时不该落盘任何文件。
  const dsh::Json* files = r.meta.find("files");
  EXPECT_TRUE(files == nullptr || !files->is_array() || files->array().empty());
}

// ---- (d) 上游回 url 而非 b64：DownloadImage 的 GET 也走 loopback ----

RUN_TEST(ImageGenHttp_UrlFallbackDownloadsThroughLoopback) {
  // 需要第二条连接：第一条回 data[].url（指向本服务的 /file.gif），
  // 第二条（GET /file.gif）回原始 GIF 字节。
  TempDir tmp;

  // 先起图片服务，再起 API 服务（api 的 body 里要带 image 服务的端口）。
  LoopbackServer file_server("200 OK", std::string(kTinyGif));
  EXPECT_TRUE(file_server.ok());
  if (!file_server.ok()) return;

  const std::string api_body =
      "{\"data\":[{\"url\":\"http://127.0.0.1:" +
      std::to_string(file_server.port()) + "/file.gif\"}]}";
  LoopbackServer api_server("200 OK", api_body);
  EXPECT_TRUE(api_server.ok());
  if (!api_server.ok()) return;

  dsh::tools::ImageGenTool tool(api_server.base_url(), "gpt-image-2.6-sunburst", "",
                                "1024x1024", tmp.utf8(), 10000);
  const dsh::tools::ToolResult r = tool.Run(
      Obj({{"prompt", S("x")}, {"output_format", S("gif")}}));
  EXPECT_TRUE(r.ok);

  // 两个服务各自先判「有没有收到通信」，再判内容 —— 分开判是为了让失败原因可读：
  // api_server 没收到 = Run 没发出请求；file_server 没收到 = 下载那步没发生。
  EXPECT_SAW_CONNECTION(api_server);
  EXPECT_SAW_CONNECTION(file_server);
  // 第一条请求打到的是 generations。
  EXPECT_EQ(api_server.request().target, std::string("/images/generations"));
  // 第二条（下载）打到了文件服务。
  EXPECT_EQ(file_server.request().method, std::string("GET"));
  EXPECT_EQ(file_server.request().target, std::string("/file.gif"));

  const dsh::Json* files = r.meta.find("files");
  EXPECT_TRUE(files != nullptr && files->is_array());
  EXPECT_EQ(files->array().size(), static_cast<std::size_t>(1));
  const std::string path = files->array()[0].get_string("path");
  EXPECT_TRUE(path.size() > 4 && path.compare(path.size() - 4, 4, ".gif") == 0);
  EXPECT_EQ(ReadAllBytes(path), std::string(kTinyGif));
}