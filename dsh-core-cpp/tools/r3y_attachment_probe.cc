// SPDX-License-Identifier: Apache-2.0
// tools/r3y_attachment_probe.cc —— 「+ 选图片/文件并发送」的后端链路探针。
//
// 跑真 Engine（与 t77_engine_probe 同款限制：依赖 quickjs，只在非 MSVC 目标注册）。
// 链路：fileUploads/uploadImage + fileUploads/uploadFile -> session/prompt 带
//      {type:'image'|'file', attachment:{...}} 块 -> 落盘 user/message -> 块保留
//      -> session/attachment 能读回图片字节。
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <filesystem>
#include <string>
#include <thread>
#include <vector>

#include "dsh/attachment/attachment.h"
#include "dsh/core/bytes.h"
#include "dsh/core/engine.h"
#include "dsh/core/json.h"

namespace {
namespace fs = std::filesystem;
using dsh::Json;
using dsh::JsonArray;
using dsh::JsonObject;
using dsh::Status;

int g_failures = 0;
void Check(bool ok, const std::string& what) {
  std::printf("  [%s] %s\n", ok ? "ok" : "FAIL", what.c_str());
  if (!ok) ++g_failures;
}

/// 1x1 的合法 PNG（67 字节），避免依赖任何测试夹具。
std::string SmallPng() {
  static const unsigned char kPng[] = {
      0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49,
      0x48, 0x44, 0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x06,
      0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4, 0x89, 0x00, 0x00, 0x00, 0x0A, 0x49, 0x44,
      0x41, 0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00, 0x05, 0x00, 0x01, 0x0D,
      0x0A, 0x2D, 0xB4, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE, 0x42,
      0x60, 0x82};
  return std::string(reinterpret_cast<const char*>(kPng), sizeof(kPng));
}

}  // namespace

int main() {
  std::setvbuf(stdout, nullptr, _IONBF, 0);
  const std::string home = "/data/local/tmp/r3y_attachment_probe_home";
  const std::string workspace = home + "/workspace";
  std::error_code ec;
  fs::remove_all(home, ec);
  fs::create_directories(workspace, ec);

  dsh::EngineConfig cfg;
  cfg.home_dir = home;
  cfg.cwd = workspace;
  cfg.bind_host = "127.0.0.1";
  cfg.bind_port = 0;
  cfg.launch_token = "probe-token-r3y";
  cfg.default_workspace_root = workspace;
  cfg.llm_base_url = "http://127.0.0.1:1";  // 不联网：只要 user/message 落盘
  cfg.llm_api_key = "probe-key";
  cfg.llm_model = "probe-model";
  cfg.llm_provider = "probe";
  cfg.permission_mode = "workspace-write";

  dsh::Engine engine(cfg);
  Check(engine.Start().ok(), "engine.Start");

  std::string cookie;
  {
    std::string resp;
    (void)engine.HandleHttp("GET", "/?token=probe-token-r3y", "", "", &resp);
    const std::size_t at = resp.find("dsh-auth-");
    if (at != std::string::npos) cookie = resp.substr(at, resp.find("\r\n", at) - at);
  }
  Check(!cookie.empty(), "凭据交换");

  auto rpc = [&](const std::string& method, const std::string& args_json) -> Json {
    std::string response;
    const Status st = engine.HandleHttp("POST", "/api/" + method, cookie,
                                        "{\"type\":\"client-request\",\"rpcId\":\"p\",\"method\":\"" +
                                            method + "\",\"payload\":{\"args\":" + args_json + "}}",
                                        &response);
    if (!st.ok()) return Json();
    const std::size_t head = response.find("\r\n\r\n");
    Json out;
    if (head == std::string::npos) return out;
    (void)Json::Parse(response.substr(head + 4), &out);
    return out;
  };
  auto ok_of = [](const Json& resp) {
    const Json* r = resp.find("result");
    return r != nullptr && r->get_bool("ok", false);
  };
  // **按值返回**：调用方若写 `value_of(x).find(...)` 再保存指针，指针会指向这个
  // 返回值（完整表达式结束即析构）—— 那是悬垂指针（1.9.16 探针 SIGSEGV 的真因）。
  // 规矩：必须先把返回值落到一个 const Json 变量，再从它取子对象指针。
  auto value_of = [](const Json& resp) -> Json {
    const Json* r = resp.find("result");
    const Json* v = (r != nullptr) ? r->find("value") : nullptr;
    return v == nullptr ? Json() : *v;
  };

  // 会话
  const Json created = rpc("session/create", "{\"request\":{\"cwd\":" +
                                              Json(std::string(workspace)).dump() + "}}");
  const std::string sid = value_of(created).get_string("sessionId");
  Check(!sid.empty(), "session/create 拿到 sessionId");
  if (sid.empty()) return 1;

  // ---- 上传图片 ----
  const std::string png_b64 = dsh::Base64Encode(dsh::Bytes(SmallPng()));
  const Json up_img = rpc("fileUploads/uploadImage",
                          "{\"request\":{\"sessionId\":" + Json(sid).dump() +
                              ",\"mediaType\":\"image/png\",\"name\":\"pixel.png\",\"data\":" +
                              Json(png_b64).dump() + "}}");
  Check(ok_of(up_img), "uploadImage 成功");
  const Json image_value = value_of(up_img);  // 必须先落变量，否则 image_ref 悬垂
  const Json* image_ref = image_value.find("image");
  Check(image_ref != nullptr && !image_ref->get_string("attachmentId").empty(),
        "回 {image:{attachmentId,...}}");
  Check(image_ref != nullptr && image_ref->get_string("mediaType") == "image/png",
        "mediaType 原样为 image/png");
  Check(image_ref != nullptr && image_ref->get_int64("width", 0) == 1,
        "width=1（真的解析了 PNG 头）");

  // ---- 上传文件 ----
  const std::string file_b64 = dsh::Base64Encode(dsh::Bytes(std::string("hello\n")));
  const Json up_file = rpc("fileUploads/uploadFile",
                          "{\"request\":{\"sessionId\":" + Json(sid).dump() +
                              ",\"name\":\"greeting.txt\",\"data\":" +
                              Json(file_b64).dump() + "}}");
  Check(ok_of(up_file), "uploadFile 成功");
  const Json file_value = value_of(up_file);  // 先落变量，见 value_of 的注释
  const Json* file_ref = file_value.find("file");
  Check(file_ref != nullptr && file_ref->get_string("name") == "greeting.txt",
        "回 {file:{attachmentId,name,bytes}}");
  Check(file_ref != nullptr && file_ref->get_int64("bytes", 0) == 6, "bytes=6");

  // ---- 非法 base64 被拒 ----
  const Json bad = rpc("fileUploads/uploadFile",
                       "{\"request\":{\"sessionId\":" + Json(sid).dump() +
                           ",\"data\":\"!!!not-base64!!!\"}}");
  Check(!ok_of(bad), "非法 base64 被拒");

  // ---- session/prompt 带 image + file 块 ----
  {
    JsonArray content;
    Json text_block(JsonObject{});
    text_block["type"] = Json(std::string("text"));
    text_block["text"] = Json(std::string("看看这两样"));
    content.push_back(std::move(text_block));
    if (image_ref != nullptr) {
      content.push_back(Json(JsonObject{{std::string("type"), Json(std::string("image"))},
                                         {std::string("attachment"), *image_ref}}));
    }
    if (file_ref != nullptr) {
      content.push_back(Json(JsonObject{{std::string("type"), Json(std::string("file"))},
                                         {std::string("attachment"), *file_ref}}));
    }
    Json args(JsonObject{});
    args["request"] = Json(JsonObject{{std::string("sessionId"), Json(sid)},
                                       {std::string("content"), Json(std::move(content))}});
    const Json resp = rpc("session/prompt", args.dump());
    Check(ok_of(resp), "session/prompt 带附件块被接受");
  }

  // ---- user/message 落盘且块保留 ----
  {
    Json found_user(JsonObject{});
    bool has_user = false;
    for (int waited = 0; waited < 20000; waited += 50) {
      Json msgs_args(JsonObject{});
      msgs_args["request"] = Json(JsonObject{{std::string("sessionId"), Json(sid)},
                                             {std::string("maxMessages"),
                                              Json(static_cast<std::int64_t>(0))}});
      const Json resp = rpc("session/messages", msgs_args.dump());
      const Json messages_value = value_of(resp);  // 先落变量（见 value_of 的注释）
      const Json* records = messages_value.find("records");
      if (records != nullptr && records->is_array()) {
        for (const Json& rec : records->array()) {
          const Json* ev = rec.find("event");
          if (ev == nullptr || ev->get_string("type") != "user/message") continue;
          // **必须按 source.kind=='user' 过滤**：同一会话里还有 runtime-context、
          // latest-reminder 等 role=user 的**注入**消息，它们也带 user/message 类型。
          // 早先不过滤且不 break，found_user 会被最后一条注入覆盖 -> 断言看到的是
          // 注入消息的 content（没有 image/file 块）而误报 FAIL（1.9.16 探针假失败）。
          const Json* data = ev->find("data");
          const Json* source = (data != nullptr) ? data->find("source") : nullptr;
          if (source == nullptr || source->get_string("kind") != "user") continue;
          found_user = *ev;
          has_user = true;
          break;  // 命中即停：后面还有注入消息，不能让它覆盖
        }
      }
      if (has_user) break;
      std::this_thread::sleep_for(std::chrono::milliseconds(50));
    }
    Check(has_user, "user/message 已落盘");
    const Json* data = found_user.find("data");
    const Json* content = (data != nullptr) ? data->find("content") : nullptr;
    int images = 0;
    int files = 0;
    if (content != nullptr && content->is_array()) {
      for (const Json& block : content->array()) {
        const std::string t = block.get_string("type");
        if (t == "image") ++images;
        if (t == "file") ++files;
      }
    }
    Check(images == 1 && files == 1, "落盘 content 保留了 image 与 file 块");
  }

  // ---- session/attachment 读回图片 ----
  if (image_ref != nullptr) {
    Json args(JsonObject{});
    args["request"] = Json(JsonObject{{std::string("sessionId"), Json(sid)},
                                       {std::string("attachment"), *image_ref}});
    const Json resp = rpc("session/attachment", args.dump());
    Check(ok_of(resp), "session/attachment 读回成功");
    const std::string back = value_of(resp).get_string("data");
    Check(back == png_b64, "读回的 base64 与原图逐字一致");
  }

  engine.Stop();
  std::printf("\n%s (failures=%d)\n", g_failures == 0 ? "PASS" : "FAIL", g_failures);
  return g_failures == 0 ? 0 : 1;
}
