// SPDX-License-Identifier: Apache-2.0
// tools/attachment_probe.cc —— task-157 真机探针：图片附件数据通道。
//
// 构建：dsh-core-cpp/build-android-x64/k-attachment/build.ps1（见该脚本注释）。
//
// 验证四段（每段一行 [ok]/[FAIL]）：
//   [1] 附件库：准入 + 内容寻址落盘（<home>/attachments/v1/objects/<前2位>/<digest>）
//   [2] 引用 -> 字节：session/attachment 端点（真 Engine + 真 HTTP 信封）
//   [3] 投影：造一条带 image 块的 user/message 事件写进真会话日志，
//       经 Engine 的 RebuildHistoryFromEvents 后 attachmentId 仍在、且模型看到
//       text-only 占位文本（原版 content.ts:78-79 逐字）
//   [4] 反例：引用被改一个字节 / 文件缺失 / 格式不符 都要按原版错误码拒绝
//
// 为什么用真 Engine：session/messages、session/attachment 都是 Router 上的端点，
// 探针要按客户端的方式（POST /api/<method> + client-request 信封）真正打一遍。
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <string>
#include <vector>

#include "dsh/attachment/attachment.h"
#include "dsh/core/bytes.h"
#include "dsh/core/engine.h"
#include "dsh/core/json.h"
#include "dsh/session/store.h"

namespace dsh {
// 引擎内部派生函数（定义在 src/core/engine.cc 的 namespace dsh 里，无头文件声明；
// 与 tools/signature_probe.cc:42、tools/surface_compat_probe.cc:75 同一条做法）。
JsonArray RebuildHistoryFromEvents(const std::vector<Json>& events);
}  // namespace dsh

namespace {

namespace fs = std::filesystem;

using dsh::Json;
using dsh::JsonArray;
using dsh::JsonObject;
using dsh::Status;

int g_checks = 0;
int g_failures = 0;

void Check(bool ok, const std::string& what) {
  ++g_checks;
  std::printf("  [%s] %s\n", ok ? "ok" : "FAIL", what.c_str());
  if (!ok) ++g_failures;
}

/// 造一张 3x2 的 PNG（真实可解析的 IHDR；像素数据是一段合法的 zlib 流之外的空壳
/// —— 本内核只用**文件头**判格式与尺寸，不整幅解码，所以这份字节对探测路径有效）。
std::string MakePng(std::int64_t width, std::int64_t height, const std::string& tail) {
  std::uint8_t header[33] = {0};
  // 8 字节 PNG 签名
  const std::uint8_t sig[8] = {0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A};
  for (int i = 0; i < 8; ++i) header[i] = sig[i];
  // IHDR 长度 13（大端）
  header[8] = 0; header[9] = 0; header[10] = 0; header[11] = 13;
  // 类型 "IHDR"
  header[12] = 'I'; header[13] = 'H'; header[14] = 'D'; header[15] = 'R';
  // 宽高（大端 u32）
  const std::uint32_t w = static_cast<std::uint32_t>(width);
  const std::uint32_t h = static_cast<std::uint32_t>(height);
  for (int i = 0; i < 4; ++i) {
    header[16 + i] = static_cast<std::uint8_t>((w >> (24 - 8 * i)) & 0xFF);
    header[20 + i] = static_cast<std::uint8_t>((h >> (24 - 8 * i)) & 0xFF);
  }
  // 位深 8 / 颜色类型 6（RGBA）/ 压缩 0 / 滤波 0 / 隔行 0
  header[24] = 8;
  header[25] = 6;
  header[26] = 0;
  header[27] = 0;
  header[28] = 0;
  // 尾部把后续字节追加进来（探针只为让 digest 不同、dimensions 可读）。
  std::string out(reinterpret_cast<const char*>(header), sizeof(header));
  out += tail;
  return out;
}

std::string Base64Of(const std::string& bytes) {
  return dsh::Base64Encode(dsh::Bytes(bytes));
}

}  // namespace

int main(int argc, char** argv) {
  (void)argc;
  (void)argv;
  std::setvbuf(stdout, nullptr, _IONBF, 0);
  std::printf("attachment_e2e: 图片附件数据通道（task-157）\n");

  const std::string home = "/data/local/tmp/attachment_home";
  std::error_code ec;
  fs::remove_all(home, ec);
  fs::create_directories(home + "/workspace", ec);

  // ---------------------------------------------------------------- [1] 附件库
  std::printf("\n[1] 内容寻址落盘（原版 attachment-local store.ts:51-54 / :180）\n");
  dsh::attachment::LocalAttachmentStore store(home);
  Check(store.root() == home + "/attachments/v1", "root = <home>/attachments/v1（实测 " +
                                                     store.root() + "）");

  const std::string png = MakePng(3, 2, "probe-body-1");
  dsh::attachment::ImageAttachmentRef ref;
  std::string reason;
  const Status saved = store.SaveImage(png, "image/png", nullptr, &ref, &reason);
  Check(saved.ok(), "SaveImage 成功" + (saved.ok() ? std::string() : ("失败 " + reason)));
  if (saved.ok()) {
    const std::string digest = dsh::Sha256Hex(dsh::Bytes(png));
    Check(ref.attachment_id == "sha256:" + digest, "attachmentId 就是字节的 sha256（" +
                                                        ref.attachment_id + "）");
    Check(ref.bytes == static_cast<std::int64_t>(png.size()),
          "bytes 是精确字节长度（" + std::to_string(ref.bytes) + "）");
    Check(ref.width == 3 && ref.height == 2,
          "width/height 来自文件头（" + std::to_string(ref.width) + "x" +
              std::to_string(ref.height) + "）");
    Check(ref.media_type == "image/png", "media_type 自字节验证（" + ref.media_type + "）");
    Check(!ref.has_name, "没有传名字时段引用**没有** name 键（条件展开，types.ts:22-23）");
    // 内容寻址路径：<root>/objects/<sha[0:2]>/<sha>（store.ts:51-54）
    const std::string obj_path = store.ImageObjectPath(ref.attachment_id);
    const std::string hex = digest;
    Check(obj_path == home + "/attachments/v1/objects/" + hex.substr(0, 2) + "/" + hex,
          "对象路径 = objects/<前2位>/<digest>（" + obj_path + "）");
    Check(fs::is_regular_file(obj_path), "对象真的落在磁盘上");
    // 引用 -> wire 形状（types.ts:11-32）
    const Json wire = dsh::attachment::ImageRefToJson(ref);
    Check(wire.get_string("attachmentId") == ref.attachment_id, "wire 带 attachmentId");
    Check(wire.find("name") == nullptr, "wire 里没有 name 键");
    std::printf("  --- wire 引用 ---\n%s\n", wire.dump().c_str());
  }

  // 同名/同内容去重（同 digest 再存一次不报错、路径不变）
  {
    dsh::attachment::ImageAttachmentRef again;
    std::string why;
    const Status dup = store.SaveImage(png, "image/png", nullptr, &again, &why);
    Check(dup.ok() && again.attachment_id == ref.attachment_id,
          "同字节再存一次命中同一 digest（去重，store.ts:360-366）");
  }

  // --------------------------------------------------------- [4] 反例（先做，最省事的先排）
  std::printf("\n[4] 反例：原版错误码\n");
  {
    // 格式不符：声明 jpeg 但字节是 png -> IMAGE_TYPE_MISMATCH（store.ts:63）
    dsh::attachment::ImageAttachmentRef bad;
    std::string why;
    const Status st = store.SaveImage(png, "image/jpeg", nullptr, &bad, &why);
    Check(!st.ok() && why == "IMAGE_TYPE_MISMATCH",
          "声明格式与字节不符 -> IMAGE_TYPE_MISMATCH（实测 " + why + "）");
  }
  {
    // 不是图：随机字节 -> INVALID_IMAGE（image.ts:95-99）
    dsh::attachment::ImageAttachmentRef bad;
    std::string why;
    const Status st = store.SaveImage("not-an-image", "image/png", nullptr, &bad, &why);
    Check(!st.ok() && why == "INVALID_IMAGE", "非栅格字节 -> INVALID_IMAGE（实测 " + why + "）");
  }
  {
    // 读一个不存在的 digest -> ATTACHMENT_NOT_FOUND（store.ts:443）
    dsh::attachment::ImageAttachmentRef missing = ref;
    missing.attachment_id = "sha256:" + std::string(64, 'a');
    std::string data;
    std::string why;
    const Status st = store.ReadImage(missing, &data, &why);
    Check(!st.ok() && why == "ATTACHMENT_NOT_FOUND",
          "对象缺失 -> ATTACHMENT_NOT_FOUND（实测 " + why + "）");
  }
  {
    // 形状非法 -> INVALID_ATTACHMENT_REF（store.ts:40-42）
    dsh::attachment::ImageAttachmentRef broken = ref;
    broken.attachment_id = "sha256:XYZ";
    std::string data;
    std::string why;
    const Status st = store.ReadImage(broken, &data, &why);
    Check(!st.ok() && why == "INVALID_ATTACHMENT_REF",
          "非法 id 形状 -> INVALID_ATTACHMENT_REF（实测 " + why + "）");
  }
  {
    // digest 与内容不符 -> ATTACHMENT_CORRUPT（store.ts:447）。
    // 手法：拿一张合法图，把引用里的 id 改成另一份字节的 digest（该 id 的对象
    // 不存在会被判 NOT_FOUND），所以直接篡改**磁盘上的对象**更贴原版场景：
    // 先存一份，再把落盘字节改掉，读时 digest 校验必然失败。
    const std::string victim = MakePng(5, 5, "victim-body");
    dsh::attachment::ImageAttachmentRef victim_ref;
    std::string why;
    Check(store.SaveImage(victim, "image/png", nullptr, &victim_ref, &why).ok(),
          "造一份将被篡改的对象");
    const std::string victim_path = store.ImageObjectPath(victim_ref.attachment_id);
    std::string tampered = victim;
    tampered[tampered.size() - 1] = 'X';  // 改一个字节，字节数不变
    {
      std::FILE* f = std::fopen(victim_path.c_str(), "wb");
      if (f != nullptr) {
        std::fwrite(tampered.data(), 1, tampered.size(), f);
        std::fclose(f);
      }
    }
    std::string data;
    const Status st = store.ReadImage(victim_ref, &data, &why);
    Check(!st.ok() && why == "ATTACHMENT_CORRUPT",
          "字节被改 -> ATTACHMENT_CORRUPT（实测 " + why + "）");
  }
  {
    // 尺寸上限（image.ts:121-126）：单边 > 65535 -> IMAGE_DIMENSION_TOO_LARGE。
    const std::string huge = MakePng(70000, 10, "huge");
    dsh::attachment::ImageAttachmentRef bad;
    std::string why;
    const Status st = store.SaveImage(huge, "image/png", nullptr, &bad, &why);
    Check(!st.ok() && why == "IMAGE_DIMENSION_TOO_LARGE",
          "单边超上限 -> IMAGE_DIMENSION_TOO_LARGE（实测 " + why + "）");
  }

  // ------------------------------------------------------ [2][3] 真 Engine 端到端
  std::printf("\n[2][3] 真 Engine：session/attachment + 投影保留 attachmentId\n");
  dsh::EngineConfig cfg;
  cfg.home_dir = home;
  cfg.cwd = home + "/workspace";
  cfg.bind_host = "127.0.0.1";
  cfg.bind_port = 0;
  cfg.launch_token = "probe-token-attachment";
  cfg.default_workspace_root = home + "/workspace";
  cfg.llm_base_url = "http://127.0.0.1:9/nowhere";  // 本探针不发模型请求
  cfg.llm_api_key = "probe-key";
  cfg.llm_model = "probe-model";
  cfg.llm_provider = "probe";
  cfg.permission_mode = "danger-full-access";

  dsh::Engine engine(cfg);
  const Status started = engine.Start();
  if (!started.ok()) {
    std::printf("engine.Start failed: %s\n", started.message().c_str());
    return 1;
  }
  std::string cookie;
  {
    std::string resp;
    (void)engine.HandleHttp("GET", "/?token=probe-token-attachment", "", "", &resp);
    const std::size_t at = resp.find("dsh-auth-");
    if (at != std::string::npos) cookie = resp.substr(at, resp.find("\r\n", at) - at);
  }
  Check(!cookie.empty(), "凭据交换拿到了 cookie");
  auto rpc = [&](const std::string& method, const std::string& args) -> Json {
    std::string response;
    const Status st = engine.HandleHttp(
        "POST", "/api/" + method, cookie,
        "{\"type\":\"client-request\",\"rpcId\":\"p\",\"method\":\"" + method +
            "\",\"payload\":{\"args\":" + args + "}}",
        &response);
    if (!st.ok()) return Json();
    const std::size_t head = response.find("\r\n\r\n");
    Json out;
    if (head == std::string::npos || !Json::Parse(response.substr(head + 4), &out).ok()) return out;
    return out;
  };
  auto value_of = [](const Json& resp) -> Json {
    const Json* result = resp.find("result");
    if (result == nullptr) return Json();
    const Json* v = result->find("value");
    return v == nullptr ? Json() : *v;
  };
  auto error_of = [](const Json& resp) -> Json {
    const Json* result = resp.find("result");
    if (result == nullptr) return Json();
    const Json* e = result->find("error");
    return e == nullptr ? Json() : *e;
  };

  // ---- [2] 按 attachmentId 取字节（原版 session/attachment，commands.ts:427-440）----
  {
    // 先把上面那张图通过**端点**存一遍是不必要的：SaveImage 与端点读同一个库，
    // 端点只负责「引用 -> 字节」，所以这里直接用 [1] 的引用打端点。
    JsonObject att;
    const Json wire_ref = dsh::attachment::ImageRefToJson(ref);
    Json args(JsonObject{});
    JsonObject request;
    request.emplace_back("sessionId", Json(std::string("session-any")));
    request.emplace_back("attachment", wire_ref);
    args["request"] = Json(JsonObject(std::move(request)));
    const Json resp = rpc("session/attachment", args.dump());
    const Json v = value_of(resp);
    Check(v.find("data") != nullptr, "session/attachment 回了 data");
    if (v.find("data") != nullptr) {
      const std::string got = v.get_string("data");
      std::string decoded;
      const bool b64 = dsh::Base64Decode(got, &decoded);
      Check(b64 && decoded == png, "data 解 base64 就是原字节（" + std::to_string(decoded.size()) +
                                       " bytes）");
      const Json* rt = v.find("attachment");
      Check(rt != nullptr && rt->get_string("attachmentId") == ref.attachment_id,
            "回的是**校验后**的引用（display 字段原样保留）");
      Check(rt != nullptr && rt->get_string("mediaType") == "image/png",
            "回的引用带 mediaType");
    }
  }
  {
    // 反例走端点：引用的 digest 对不上任何对象 -> 原版 ATTACHMENT_NOT_FOUND
    Json args(JsonObject{});
    JsonObject request;
    request.emplace_back("sessionId", Json(std::string("session-any")));
    JsonObject bad_att;
    bad_att.emplace_back("attachmentId", Json(std::string("sha256:") + std::string(64, 'b')));
    bad_att.emplace_back("mediaType", Json(std::string("image/png")));
    bad_att.emplace_back("bytes", Json(static_cast<std::int64_t>(png.size())));
    bad_att.emplace_back("width", Json(static_cast<std::int64_t>(3)));
    bad_att.emplace_back("height", Json(static_cast<std::int64_t>(2)));
    request.emplace_back("attachment", Json(JsonObject(std::move(bad_att))));
    args["request"] = Json(JsonObject(std::move(request)));
    const Json err = error_of(rpc("session/attachment", args.dump()));
    const Json* details = err.find("details");
    Check(details != nullptr && details->get_string("reason") == "ATTACHMENT_NOT_FOUND",
          "端点把原版错误码放进 details.reason（实测 " +
              (details != nullptr ? details->get_string("reason") : std::string("<none>")) + "）");
  }

  // ---- [3] 投影：带 image 块的 user/message 事件 ----
  //
  // 手法：直接把一条 user/message 事件写进真会话日志（SessionStore::Append 的格式），
  // 再用 session/messages 读回来自己逐步投影 —— 与 Engine::RunPrompt 注入历史时
  // 走的是同一个 RebuildHistoryFromEvents。
  std::printf("\n[3] 投影：image 块不丢（surface.ts:120-152 + content.ts:78-79）\n");
  {
    JsonArray blocks;
    blocks.push_back(Json(JsonObject{{"type", Json(std::string("text"))},
                                     {"text", Json(std::string("这是图："))}}));
    blocks.push_back(Json(JsonObject{{"type", Json(std::string("image"))},
                                     {"attachment", dsh::attachment::ImageRefToJson(ref)}}));

    Json message(JsonObject{{"id", Json(std::string("user-probe-attachment"))},
                             {"role", Json(std::string("user"))},
                             {"content", Json(std::move(blocks))},
                             {"source", Json(JsonObject{{"kind", Json(std::string("user"))}})}});

    // user/message 的 data **本体**就是 message（surface.ts:132-134）
    Json event(JsonObject{{"type", Json(std::string("user/message"))},
                          {"seq", Json(static_cast<std::int64_t>(1))},
                          {"time", Json(static_cast<std::int64_t>(1))},
                          {"surfaceOp", Json(std::string("append"))},
                          {"data", std::move(message)}});

    dsh::SessionStore log_store(home, home + "/workspace");
    const Status appended = log_store.Append("session-probe-attachment", event);
    Check(appended.ok(), "把带 image 块的 user/message 写进真会话日志" +
                             (appended.ok() ? std::string() : ("失败 " + appended.message())));

    std::vector<Json> events;
    const Status read = log_store.ReadAll("session-probe-attachment", &events);
    Check(read.ok() && events.size() == 1, "读回 1 条事件");

    // 直接调引擎用的投影函数（sig 与 tools/signature_probe.cc:42 同一条）
    const JsonArray derived = dsh::RebuildHistoryFromEvents(events);
    Check(derived.size() == 1, "投影产出 1 条 wire 消息（带附件的 user 消息不再被丢）");
    if (derived.size() == 1) {
      const Json& m = derived[0];
      Check(m.get_string("role") == "user", "role=user");
      const std::string content = m.get_string("content");
      std::printf("  --- 投影出的 content ---\n%s\n", content.c_str());
      Check(content.find("这是图：") != std::string::npos, "正文里的 text 块保留");
      // 原版 text-only 路由的占位逐字（content.ts:78-79）
      const std::string digest8 = ref.attachment_id.substr(7, 8);
      const std::string expected =
          "[image omitted because this model accepts text only; attachment sha256:" + digest8 + "]";
      Check(content.find(expected) != std::string::npos,
            "image 块按原版 text-only 占位投影（sha256:" + digest8 + "）");
      // 「attachmentId 仍在」的两处证据：事件里的原始块、以及占位文本里的 8 位 digest
      const Json* original = events[0].find("data");
      const Json* original_blocks = original != nullptr ? original->find("content") : nullptr;
      bool found_id = false;
      if (original_blocks != nullptr && original_blocks->is_array()) {
        for (const Json& b : original_blocks->array()) {
          if (b.get_string("type") != "image") continue;
          const Json* a = b.find("attachment");
          if (a != nullptr && a->get_string("attachmentId") == ref.attachment_id) found_id = true;
        }
      }
      Check(found_id, "事件里的 image 块带着 attachmentId（日志侧不裁块）");
    }
  }

  // ---- [3b] 文件块 ----
  {
    dsh::attachment::FileAttachmentRef fref;
    std::string why;
    const std::string payload = "file-body-for-attachment";
    const Status st = store.SaveFile(payload, nullptr, &fref, &why);
    Check(st.ok() && fref.name == "file",
          "无名字的文件叶名退回 \"file\"（file-store.ts:46，实测 " + fref.name + "）");
    if (st.ok()) {
      const Json wire = dsh::attachment::FileRefToJson(fref);
      Check(wire.get_string("attachmentId") == fref.attachment_id, "文件引用带 attachmentId");
      Check(wire.get_string("name") == fref.name, "文件引用带 name");
      std::string back;
      Check(store.ReadFile(fref, &back, &why).ok() && back == payload,
            "文件逐字节读回一致");
      // 文件块的请求投影：句柄文本（content.ts:152-159）
      Json file_block(JsonObject{{"type", Json(std::string("file"))},
                                  {"attachment", wire}});
      const std::string text = dsh::attachment::BlockWireText(file_block);
      std::printf("  --- file 块的句柄文本 ---\n%s\n", text.c_str());
      Check(text.find("File \"file\" (" + std::to_string(payload.size()) + " bytes, sha256:") !=
                std::string::npos,
            "文件句柄文本带名字/字节数/digest 前缀（content.ts:154）");
      Check(text.find("cannot access a readable path") != std::string::npos,
            "本内核没有 fs provider 映射 -> 走原版「无可读路径」那一支（content.ts:155-157）");
    }
  }

  engine.Stop();
  std::printf("\nassertions=%d failures=%d\n", g_checks, g_failures);
  return g_failures == 0 ? 0 : 1;
}