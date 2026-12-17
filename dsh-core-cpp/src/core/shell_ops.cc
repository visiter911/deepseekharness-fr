// SPDX-License-Identifier: Apache-2.0
// src/core/shell_ops.cc —— 终端用的直接 shell 端点（不经过模型）。
//
// 为什么需要这几个端点：终端面板要「敲命令 → 看输出」，
// 走 `session/prompt` 让模型代跑是错的 —— 命令会进对话历史、
// 模型可能改写命令、每条命令还要烧一次模型调用。
//
// 这四个端点直接映射 ShellTool 的同步/后台接口：
//   shell/run    -> ShellTool::Run           （等结果）
//   shell/start  -> ShellTool::StartBackground（立即返回，后台跑）
//   shell/poll   -> ShellTool::PollBackground
//   shell/kill   -> ShellTool::KillBackground
//
// 安全边界：这些端点只应由本机已认证的客户端调用（HTTP 层有 cookie 门禁），
// 且和 shell 工具共用同一套审批规则（危险命令先问人）。

#include <algorithm>
#include <cctype>
#include <chrono>
#include <cstdint>
#include <filesystem>
#include <fstream>
#include <map>
#include <memory>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include "dsh/core/engine.h"
#include "dsh/core/net.h"
#include "dsh/tools/shell.h"

namespace dsh {
namespace {

Engine* Eng(void* user) { return static_cast<Engine*>(user); }

// 单个目录的最大条目数（超过就截断并置 truncated）。
constexpr std::size_t kMaxEntriesPerDir = 500;

// 递归收集目录树。所有文件系统调用都走 error_code 版本：
// 拿不到权限的子项直接跳过，不让整次列举失败。
void ListTreeInto(const std::filesystem::path& dir, int depth, int max_depth,
                  bool* truncated, JsonArray* out) {
  std::error_code ec;
  std::vector<std::filesystem::directory_entry> children;
  std::filesystem::directory_iterator it(dir, ec);
  if (ec) return;
  for (const auto& entry : it) {
    children.push_back(entry);
  }
  // 目录在前，同类按 name 升序；隐藏项与符号链接在排序前就剔除。
  std::sort(children.begin(), children.end(),
            [](const std::filesystem::directory_entry& a,
               const std::filesystem::directory_entry& b) {
              std::error_code ec_a;
              std::error_code ec_b;
              const bool a_dir = a.is_directory(ec_a);
              const bool b_dir = b.is_directory(ec_b);
              if (a_dir != b_dir) return a_dir;
              return a.path().filename().string() < b.path().filename().string();
            });
  std::size_t kept = 0;
  for (const auto& entry : children) {
    const std::string name = entry.path().filename().string();
    // 隐藏文件/目录（以 '.' 开头）不列。
    if (name.empty() || name.front() == '.') continue;
    std::error_code ec_kind;
    // 符号链接一律跳过，避免跟随到目录环或越界路径。
    if (entry.is_symlink(ec_kind)) continue;
    if (kept >= kMaxEntriesPerDir) {
      *truncated = true;
      break;
    }
    const bool is_dir = entry.is_directory(ec_kind);
    if (ec_kind) continue;
    Json item(JsonObject{});
    item["name"] = Json(name);
    item["path"] = Json(entry.path().string());
    item["kind"] = Json(is_dir ? std::string("directory") : std::string("file"));
    if (!is_dir) {
      std::error_code ec_size;
      const auto size = entry.file_size(ec_size);
      if (!ec_size) {
        item["size"] = Json(static_cast<std::int64_t>(size));
      }
    }
    out->push_back(std::move(item));
    ++kept;
    if (is_dir && depth < max_depth) {
      ListTreeInto(entry.path(), depth + 1, max_depth, truncated, out);
    }
  }
}

}  // namespace

// args 扁平 `{command, cwd?, timeout_ms?}`；回 `{stdout, stderr, exitCode, timedOut}`。
Status Engine::ShellRun(const Json& args, Json* value, void* user) {
  Engine* e = Eng(user);
  // 危险命令先过审批，和工具路径共用同一条规则。
  const std::string session_id = args.get_string("sessionId");
  const std::string command = args.get_string("command");
  if (command.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "command is required");
  }
  if (e->CommandNeedsApproval(command)) {
    bool approved = false;
    const Status asked = e->AskCommandApproval(session_id, command, &approved);
    // 审批结论**四种**（原版 types.ts:32），这里不再压缩成「用户拒绝」一句话：
    // AskCommandApproval 已经按四值给了分型的 message 与原版 APPROVAL_* 码
    // （APPROVAL_REJECTED / APPROVAL_CANCELLED / APPROVAL_UNAVAILABLE，
    // dsh-tools/src/error-codes.ts:9-21，映射见 pipeline.ts:467-478），
    // 直接原样上抛；router.cc 的 FillError 会把 details 里的 {name,code}
    // 作为 error.details 透传给客户端。
    //
    // 早先这里是 `if (!asked.ok() || !approved) return ...("用户拒绝了这条命令")`：
    // 把「等超时了 / 没有任何客户端认领」与「用户明确点了拒绝」说成同一件事，
    // 模型因此误判用户意愿，排查时也分不清是审批链路坏了还是用户不同意。
    if (!asked.ok()) return asked;
    if (!approved) {
      // 防御分支：ok() 与 allowed-once 同义（见 Engine::AskCommandApproval 的
      // 返回约定），正常走不到；万一走到了按 fail-closed 处理，且**绝不**说成
      // 「用户拒绝」——没有证据表明用户拒绝过。
      // 走 engine.h 的公开 API 拿不到 DescribeApprovalDenial，所以这里就地造一个
      // 形状与原版 ApprovalError 一致的身份（不发明字段）。
      Json details(JsonObject{});
      details["name"] = Json(std::string("ApprovalError"));
      details["code"] = Json(std::string("APPROVAL_UNAVAILABLE"));
      return Status::Error(
          ErrorCode::kForbidden,
          "tool \"shell\" requires approval, but no approval channel is available"
          "（命令需要审批，但没有可用的审批通道：没有任何客户端认领这次审批请求，"
          "命令未执行；这是审批链路不可用，与用户意愿无关）",
          details.dump());
    }
  }
  if (e->shell_ == nullptr) {
    return Status::Error(ErrorCode::kGatewayInternal, "shell tool is not attached");
  }
  const ShellResult sr = e->shell_->Run(args);
  if (!sr.status.ok()) return sr.status;
  Json out(JsonObject{});
  out["stdout"] = Json(sr.stdout_text);
  out["stderr"] = Json(sr.stderr_text);
  out["exitCode"] = Json(static_cast<std::int64_t>(sr.exit_code));
  out["timedOut"] = Json(sr.timed_out);
  *value = std::move(out);
  return Status();
}

// args 扁平 `{command, cwd?}`；回 `{jobId}`。
Status Engine::ShellStart(const Json& args, Json* value, void* user) {
  Engine* e = Eng(user);
  if (e->shell_ == nullptr) {
    return Status::Error(ErrorCode::kGatewayInternal, "shell tool is not attached");
  }
  std::string bg_id;
  const Status st = e->shell_->StartBackground(args, &bg_id);
  if (!st.ok()) return st;
  Json out(JsonObject{});
  out["jobId"] = Json(bg_id);
  *value = std::move(out);
  return Status();
}

// args 扁平 `{jobId}`；回 `{stdout, stderr, running, exitCode}`。
Status Engine::ShellPoll(const Json& args, Json* value, void* user) {
  Engine* e = Eng(user);
  if (e->shell_ == nullptr) {
    return Status::Error(ErrorCode::kGatewayInternal, "shell tool is not attached");
  }
  const std::string job_id = args.get_string("jobId");
  if (job_id.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "jobId is required");
  }
  ShellResult sr;
  bool running = false;
  const Status st = e->shell_->PollBackground(job_id, &sr, &running);
  if (!st.ok()) return st;
  Json out(JsonObject{});
  out["stdout"] = Json(sr.stdout_text);
  out["stderr"] = Json(sr.stderr_text);
  out["running"] = Json(running);
  out["exitCode"] = Json(static_cast<std::int64_t>(sr.exit_code));
  *value = std::move(out);
  return Status();
}

// args 扁平 `{jobId}`；回 `{}`。
Status Engine::ShellKill(const Json& args, Json* value, void* user) {
  Engine* e = Eng(user);
  if (e->shell_ == nullptr) {
    return Status::Error(ErrorCode::kGatewayInternal, "shell tool is not attached");
  }
  const std::string job_id = args.get_string("jobId");
  if (job_id.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "jobId is required");
  }
  const Status st = e->shell_->KillBackground(job_id);
  if (!st.ok()) return st;
  *value = Json(JsonObject{});
  return Status();
}

// ---------------------------------------------------------------- PTY 端点

// args 扁平 `{cwd?}`；回 `{ptyId}`。
Status Engine::ShellPtyOpen(const Json& args, Json* value, void* user) {
  Engine* e = Eng(user);
  if (e->shell_ == nullptr) {
    return Status::Error(ErrorCode::kGatewayInternal, "shell tool is not attached");
  }
  std::string pty_id;
  const Status st = e->shell_->OpenPty(args, &pty_id);
  if (!st.ok()) return st;
  Json out(JsonObject{});
  out["ptyId"] = Json(pty_id);
  *value = std::move(out);
  return Status();
}

// args 扁平 `{ptyId, data}`；回 `{}`。
Status Engine::ShellPtyWrite(const Json& args, Json* value, void* user) {
  Engine* e = Eng(user);
  if (e->shell_ == nullptr) {
    return Status::Error(ErrorCode::kGatewayInternal, "shell tool is not attached");
  }
  const std::string pty_id = args.get_string("ptyId");
  const std::string data = args.get_string("data");
  if (pty_id.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "ptyId is required");
  }
  const Status st = e->shell_->WritePty(pty_id, data);
  if (!st.ok()) return st;
  *value = Json(JsonObject{});
  return Status();
}

// args 扁平 `{ptyId}`；回 `{data, exited, exitCode}`。
Status Engine::ShellPtyRead(const Json& args, Json* value, void* user) {
  Engine* e = Eng(user);
  if (e->shell_ == nullptr) {
    return Status::Error(ErrorCode::kGatewayInternal, "shell tool is not attached");
  }
  const std::string pty_id = args.get_string("ptyId");
  if (pty_id.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "ptyId is required");
  }
  std::string data;
  bool exited = false;
  int exit_code = -1;
  const Status st = e->shell_->ReadPty(pty_id, &data, &exited, &exit_code);
  if (!st.ok()) return st;
  Json out(JsonObject{});
  out["data"] = Json(data);
  out["exited"] = Json(exited);
  out["exitCode"] = Json(static_cast<std::int64_t>(exit_code));
  *value = std::move(out);
  return Status();
}

// args 扁平 `{ptyId, cols, rows}`；回 `{}`。
Status Engine::ShellPtyResize(const Json& args, Json* value, void* user) {
  Engine* e = Eng(user);
  if (e->shell_ == nullptr) {
    return Status::Error(ErrorCode::kGatewayInternal, "shell tool is not attached");
  }
  const std::string pty_id = args.get_string("ptyId");
  if (pty_id.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "ptyId is required");
  }
  const Status st = e->shell_->ResizePty(
      pty_id, static_cast<int>(args.get_int64("cols", 80)),
      static_cast<int>(args.get_int64("rows", 24)));
  if (!st.ok()) return st;
  *value = Json(JsonObject{});
  return Status();
}

// args 扁平 `{ptyId}`；回 `{}`。
Status Engine::ShellPtyClose(const Json& args, Json* value, void* user) {
  Engine* e = Eng(user);
  if (e->shell_ == nullptr) {
    return Status::Error(ErrorCode::kGatewayInternal, "shell tool is not attached");
  }
  const std::string pty_id = args.get_string("ptyId");
  if (pty_id.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "ptyId is required");
  }
  const Status st = e->shell_->ClosePty(pty_id);
  if (!st.ok()) return st;
  *value = Json(JsonObject{});
  return Status();
}

// ---------------------------------------------------------------- 文件预览

// args 扁平 `{path, maxBytes?}`；回 `{content, size, truncated, binary}`。
//
// 右侧栏的文件预览与文档预览都需要「直接读一个文件」的能力。
// 不复用 `read` 工具：那个走模型语义（加行号、限 2000 行），
// 而这里要的是**原文**（预览要显示真实内容，不能带行号前缀）。
Status Engine::FsReadFile(const Json& args, Json* value, void* user) {
  (void)user;
  const std::string raw_path = args.get_string("path");
  if (raw_path.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "path is required");
  }
  const std::int64_t max_bytes = args.get_int64("maxBytes", 256 * 1024);
  std::error_code ec;
  const std::filesystem::path path(raw_path);
  if (!std::filesystem::is_regular_file(path, ec)) {
    return Status::Error(ErrorCode::kNotFound, "not a file: " + raw_path);
  }
  const auto size = std::filesystem::file_size(path, ec);
  if (ec) {
    return Status::Error(ErrorCode::kIo, "cannot stat: " + raw_path);
  }
  std::ifstream in(path, std::ios::binary);
  if (!in) {
    return Status::Error(ErrorCode::kIo, "cannot open: " + raw_path);
  }
  const std::size_t take = static_cast<std::size_t>(
      size < max_bytes ? size : max_bytes);
  std::string data(take, '\0');
  in.read(data.data(), static_cast<std::streamsize>(take));
  data.resize(static_cast<std::size_t>(in.gcount()));
  // 含 NUL 的直接判成二进制：客户端不做文本预览，改提示「无法预览」。
  const bool binary = data.find('\0') != std::string::npos;
  Json out(JsonObject{});
  out["content"] = Json(binary ? std::string() : data);
  out["size"] = Json(static_cast<std::int64_t>(size));
  out["truncated"] = Json(static_cast<std::int64_t>(size) > max_bytes);
  out["binary"] = Json(binary);
  *value = std::move(out);
  return Status();
}

// args 扁平 `{path, content}`；回 `{path, size}`。
//
// 与 FsReadFile 对称：给右侧栏/编辑器提供「直接落盘」的能力，
// 不经过 write 工具（write 会做审批与路径白名单，语义不同）。
// 父目录不存在时自动补建；写入是整文件覆盖（trunc）。
Status Engine::FsWriteFile(const Json& args, Json* value, void* user) {
  (void)user;
  const std::string raw_path = args.get_string("path");
  if (raw_path.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "path is required");
  }
  const std::string content = args.get_string("content");
  std::error_code ec;
  const std::filesystem::path path(raw_path);
  const std::filesystem::path parent = path.parent_path();
  if (!parent.empty()) {
    std::filesystem::create_directories(parent, ec);
    if (ec) {
      return Status::Error(ErrorCode::kIo, "cannot create parent dir: " + raw_path);
    }
  }
  std::ofstream out(path, std::ios::binary | std::ios::trunc);
  if (!out) {
    return Status::Error(ErrorCode::kIo, "cannot open for write: " + raw_path);
  }
  out.write(content.data(), static_cast<std::streamsize>(content.size()));
  out.flush();
  if (!out) {
    return Status::Error(ErrorCode::kIo, "write failed: " + raw_path);
  }
  out.close();
  Json result(JsonObject{});
  result["path"] = Json(raw_path);
  result["size"] = Json(static_cast<std::int64_t>(content.size()));
  *value = std::move(result);
  return Status();
}

// args 扁平 `{path, depth?}`；回 `{entries, truncated}`。
//
// 递归列举目录（depth 默认 1，最多 4 层）。entries 是**扁平**列表，
// 每项 `{name, path, kind, size?}`，kind = "directory" | "file"。
// 隐藏项（'.' 开头）与符号链接跳过；每个目录最多 500 项，
// 超出的部分丢弃并置 truncated。目录先于文件，同类按 name 升序。
// path 不是已存在的目录时返回 kNotFound。
Status Engine::FsListTree(const Json& args, Json* value, void* user) {
  (void)user;
  const std::string raw_path = args.get_string("path");
  if (raw_path.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "path is required");
  }
  std::error_code ec;
  const std::filesystem::path path(raw_path);
  if (!std::filesystem::is_directory(path, ec) || ec) {
    return Status::Error(ErrorCode::kNotFound, "not a directory: " + raw_path);
  }
  int depth = static_cast<int>(args.get_int64("depth", 1));
  if (depth < 1) depth = 1;
  if (depth > 4) depth = 4;
  bool truncated = false;
  JsonArray entries;
  ListTreeInto(path, 1, depth, &truncated, &entries);
  Json out(JsonObject{});
  out["entries"] = Json(std::move(entries));
  out["truncated"] = Json(truncated);
  *value = std::move(out);
  return Status();
}

// args 扁平 `{path}`；回 `{deleted}`。
//
// 只删**单个文件**。目录无论空不空一律拒绝（kArgumentsInvalid），
// 避免客户端一次误调用把整棵树删掉；路径不存在返回 kNotFound。
Status Engine::FsDelete(const Json& args, Json* value, void* user) {
  (void)user;
  const std::string raw_path = args.get_string("path");
  if (raw_path.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "path is required");
  }
  std::error_code ec;
  const std::filesystem::path path(raw_path);
  if (!std::filesystem::exists(path, ec) || ec) {
    return Status::Error(ErrorCode::kNotFound, "no such path: " + raw_path);
  }
  if (std::filesystem::is_directory(path, ec)) {
    return Status::Error(ErrorCode::kArgumentsInvalid,
                         "cannot delete a directory");
  }
  if (!std::filesystem::remove(path, ec) || ec) {
    return Status::Error(ErrorCode::kIo, "cannot delete: " + raw_path);
  }
  Json out(JsonObject{});
  out["deleted"] = Json(true);
  *value = std::move(out);
  return Status();
}

// ------------------------------------------------------- 上游模型列表拉取

// args 扁平 {baseUrl, apiKey, protocol}；回 {models:[{id, owned_by?}], baseUrl}。
//
// 为什么放在 core 而不是 llm：这是**设置页**的动作（「从上游拉模型列表」按钮），
// 不参与对话链路；放这里可以复用连接的装配层，又不把设置语义塞进 LLM 客户端。
//
// 语义：
//   * URL = {baseUrl}/v1/models；baseUrl 已以 /v1 结尾时不重复拼；
//     可选 appendV1:false 表示 baseUrl 已是**完整** API 基址（生图端点常见
//     .../quna-image/v1）：保留它自己的版本段，只追加 /models，否则会变成
//     /v1/v1/models；
//   * 手写 HTTP/1.1 GET（Connection: close），只解析需要的字段；
//   * TLS 直接交给 Connect：opts.tls = (scheme == "https")。若底层实现还没编入
//     TLS，Connect 会回 kUnsupported —— 原样往上抛，不在这里降级成 http。
//   * 响应体按 OpenAI /v1/models 的 {data:[{id, owned_by}]} 解析；
//     非 2xx 一律带 HTTP 状态码返回（details 里也放一份 status 供客户端判别）。
namespace {

constexpr std::size_t kModelsMaxHeadBytes = 64u * 1024u;
constexpr std::size_t kModelsMaxBodyBytes = 8u * 1024u * 1024u;
constexpr std::size_t kModelsReadChunk = 16u * 1024u;

std::string LowerAscii(std::string_view s) {
  std::string out;
  out.reserve(s.size());
  for (const char c : s) {
    out.push_back(static_cast<char>(std::tolower(static_cast<unsigned char>(c))));
  }
  return out;
}

std::string_view TrimAscii(std::string_view s) {
  while (!s.empty() && (s.front() == ' ' || s.front() == '\t')) s.remove_prefix(1);
  while (!s.empty() && (s.back() == ' ' || s.back() == '\t' || s.back() == '\r')) {
    s.remove_suffix(1);
  }
  return s;
}

// 只支持 http(s)://host[:port][/prefix]；查询串/片段一律视为配置错误。
Status ParseModelsUrl(const std::string& base_url, std::string* scheme,
                      std::string* host, std::uint16_t* port, std::string* path,
                      bool keep_version_segment = false) {
  const std::size_t sep = base_url.find("://");
  if (sep == std::string::npos) {
    return Status::Error(ErrorCode::kArgumentsInvalid,
                         "models: baseUrl 需以 http:// 或 https:// 开头: " + base_url);
  }
  const std::string sch = LowerAscii(std::string_view(base_url).substr(0, sep));
  if (sch != "http" && sch != "https") {
    return Status::Error(ErrorCode::kArgumentsInvalid, "models: 不支持的 scheme: " + sch);
  }
  std::string rest = base_url.substr(sep + 3);
  if (rest.find('?') != std::string::npos || rest.find('#') != std::string::npos) {
    return Status::Error(ErrorCode::kArgumentsInvalid,
                         "models: baseUrl 不能带查询串: " + base_url);
  }
  while (!rest.empty() && rest.back() == '/') rest.pop_back();
  if (rest.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "models: baseUrl 缺少主机名");
  }
  const std::size_t slash = rest.find('/');
  const std::string hostport = rest.substr(0, slash);
  std::string prefix = (slash == std::string::npos) ? std::string() : rest.substr(slash);
  if (hostport.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "models: baseUrl 缺少主机名");
  }

  std::string h;
  std::string port_text;
  if (hostport.front() == '[') {  // IPv6 字面量
    const std::size_t close = hostport.find(']');
    if (close == std::string::npos) {
      return Status::Error(ErrorCode::kArgumentsInvalid, "models: IPv6 地址缺少 ]");
    }
    h = hostport.substr(1, close - 1);
    if (close + 1 < hostport.size()) {
      if (hostport[close + 1] != ':') {
        return Status::Error(ErrorCode::kArgumentsInvalid, "models: baseUrl 端口格式错误");
      }
      port_text = hostport.substr(close + 2);
    }
  } else {
    const std::size_t colon = hostport.rfind(':');
    if (colon == std::string::npos) {
      h = hostport;
    } else {
      h = hostport.substr(0, colon);
      port_text = hostport.substr(colon + 1);
    }
  }
  if (h.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "models: baseUrl 缺少主机名");
  }

  const bool tls = (sch == "https");
  std::uint32_t p = tls ? 443 : 80;
  if (!port_text.empty()) {
    std::uint32_t v = 0;
    for (const char c : port_text) {
      if (c < '0' || c > '9') {
        return Status::Error(ErrorCode::kArgumentsInvalid,
                             "models: baseUrl 端口非法: " + port_text);
      }
      v = v * 10 + static_cast<std::uint32_t>(c - '0');
      if (v > 65535) {
        return Status::Error(ErrorCode::kArgumentsInvalid,
                             "models: baseUrl 端口越界: " + port_text);
      }
    }
    if (v == 0) {
      return Status::Error(ErrorCode::kArgumentsInvalid,
                           "models: baseUrl 端口非法: " + port_text);
    }
    p = v;
  }

  // 前缀已经写到 /v1（官方文档常见写法）就不要再拼一次，否则会变成 /v1/v1/models。
  // keep_version_segment（appendV1:false）时**不清**：调用方会把 baseUrl 当完整
  // API 基址，只追加 /models，`/v1` 必须留着（否则 `/v1` 会整个丢掉）。
  if (!keep_version_segment && (prefix == "/v1" || prefix == "/v1/")) prefix.clear();
  while (!prefix.empty() && prefix.back() == '/') prefix.pop_back();

  *scheme = sch;
  *host = h;
  *port = static_cast<std::uint16_t>(p);
  *path = std::move(prefix);
  return Status();
}

struct ModelsHead {
  int status = 0;
  std::string reason;
  std::map<std::string, std::string> headers;  // 头名小写

  std::string Header(std::string_view name) const {
    const auto it = headers.find(LowerAscii(name));
    return it == headers.end() ? std::string() : it->second;
  }
};

// 找响应头结束位置：返回 {头长, 分隔符长}；未完成时 first == npos。
std::pair<std::size_t, std::size_t> FindModelsHeadEnd(std::string_view buf) {
  const std::size_t crlf = buf.find("\r\n\r\n");
  if (crlf != std::string_view::npos) return {crlf, 4};
  const std::size_t lf = buf.find("\n\n");
  if (lf != std::string_view::npos) return {lf, 2};
  return {std::string_view::npos, 0};
}

Status ParseModelsHead(std::string_view text, ModelsHead* out) {
  ModelsHead head;
  std::size_t pos = 0;
  bool first = true;
  while (pos <= text.size()) {
    std::size_t nl = text.find('\n', pos);
    if (nl == std::string_view::npos) nl = text.size();
    std::string_view line = text.substr(pos, nl - pos);
    pos = nl + 1;
    if (!line.empty() && line.back() == '\r') line.remove_suffix(1);
    if (first) {
      first = false;
      if (line.substr(0, 5) != "HTTP/") {
        return Status::Error(ErrorCode::kParse, "models: 响应状态行非法");
      }
      const std::size_t sp1 = line.find(' ');
      if (sp1 == std::string_view::npos) {
        return Status::Error(ErrorCode::kParse, "models: 响应状态行缺少状态码");
      }
      std::string_view rest = line.substr(sp1 + 1);
      const std::size_t sp2 = rest.find(' ');
      std::string_view code = (sp2 == std::string_view::npos) ? rest : rest.substr(0, sp2);
      if (code.empty() || code.size() > 3) {
        return Status::Error(ErrorCode::kParse, "models: 响应状态码非法");
      }
      int status = 0;
      for (const char c : code) {
        if (c < '0' || c > '9') {
          return Status::Error(ErrorCode::kParse, "models: 响应状态码非法");
        }
        status = status * 10 + (c - '0');
      }
      head.status = status;
      if (sp2 != std::string_view::npos) {
        head.reason = std::string(TrimAscii(rest.substr(sp2 + 1)));
      }
      continue;
    }
    if (line.empty()) continue;
    const std::size_t colon = line.find(':');
    if (colon == std::string_view::npos) continue;
    const std::string name = LowerAscii(TrimAscii(line.substr(0, colon)));
    const std::string value = std::string(TrimAscii(line.substr(colon + 1)));
    if (name.empty()) continue;
    auto it = head.headers.find(name);
    if (it == head.headers.end()) {
      head.headers.emplace(name, value);
    } else {
      it->second += ", ";
      it->second += value;
    }
  }
  if (head.status == 0) {
    return Status::Error(ErrorCode::kParse, "models: 响应头缺少状态行");
  }
  *out = std::move(head);
  return Status();
}

// chunked 解码：只需要「把整包还原出来」，不必流式，所以直接攒完再切。
Status DecodeChunked(const std::string& raw, std::string* out) {
  std::size_t pos = 0;
  std::string body;
  for (;;) {
    const std::size_t nl = raw.find('\n', pos);
    if (nl == std::string::npos) {
      return Status::Error(ErrorCode::kParse, "models: chunk 长度行不完整");
    }
    std::string_view line(raw.data() + pos, nl - pos);
    pos = nl + 1;
    if (!line.empty() && line.back() == '\r') line.remove_suffix(1);
    std::size_t size = 0;
    std::size_t digits = 0;
    for (const char c : line) {
      if (c == ';') break;
      int v = -1;
      if (c >= '0' && c <= '9') v = c - '0';
      else if (c >= 'a' && c <= 'f') v = c - 'a' + 10;
      else if (c >= 'A' && c <= 'F') v = c - 'A' + 10;
      if (v < 0) break;
      size = size * 16 + static_cast<std::size_t>(v);
      ++digits;
      if (size > kModelsMaxBodyBytes) {
        return Status::Error(ErrorCode::kParse, "models: chunk 长度过大");
      }
    }
    if (digits == 0) return Status::Error(ErrorCode::kParse, "models: chunk 长度行非法");
    if (size == 0) break;  // 终止块
    if (pos + size > raw.size()) {
      return Status::Error(ErrorCode::kParse, "models: chunk 数据不完整");
    }
    body.append(raw, pos, size);
    pos += size;
    if (pos < raw.size() && raw[pos] == '\r') ++pos;
    if (pos < raw.size() && raw[pos] == '\n') ++pos;
  }
  *out = std::move(body);
  return Status();
}

// 非 2xx：message 必带 HTTP 状态码，details 里再放一份机器可读的 status。
Status ModelsHttpError(const ModelsHead& head, const std::string& body) {
  const std::string reason = head.reason.empty() ? std::string() : " " + head.reason;
  std::string detail;
  if (!body.empty()) {
    detail = ": " + body.substr(0, std::min<std::size_t>(body.size(), 512));
  }
  ErrorCode code = ErrorCode::kGatewayInternal;
  if (head.status == 401) {
    code = ErrorCode::kUnauthenticated;
  } else if (head.status == 403) {
    code = ErrorCode::kForbidden;
  } else if (head.status == 404) {
    code = ErrorCode::kNotFound;
  } else if (head.status == 408 || head.status == 429) {
    code = ErrorCode::kTransport;
  }
  return Status::Error(code,
                       "models: HTTP " + std::to_string(head.status) + reason + detail,
                       "{\"status\":" + std::to_string(head.status) + "}");
}

}  // namespace

Status Engine::ModelsFetch(const Json& args, Json* value, void* user) {
  (void)user;
  if (value == nullptr) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "models/fetch requires an output value");
  }
  // 客户端两种命名都认：camelCase 是 wire 约定，snake_case 是设置面板的直觉。
  std::string base_url = args.get_string("baseUrl");
  if (base_url.empty()) base_url = args.get_string("base_url");
  if (base_url.empty()) {
    return Status::Error(ErrorCode::kArgumentsInvalid, "baseUrl is required");
  }
  std::string api_key = args.get_string("apiKey");
  if (api_key.empty()) api_key = args.get_string("api_key");
  std::string protocol = args.get_string("protocol");
  if (protocol.empty()) protocol = "openai";

  std::string scheme;
  std::string host;
  std::uint16_t port = 0;
  std::string prefix;
  // appendV1 默认 true：与旧行为逐字一致（普通模型页走这条）。
  // 为 false 时 base_url 已是完整 API 基址（自带 /v1 之类版本段），只追加 /models。
  const bool append_v1 = args.get_bool("appendV1", true);
  Status st = ParseModelsUrl(base_url, &scheme, &host, &port, &prefix, !append_v1);
  if (!st) return st;

  const bool tls = (scheme == "https");
  // appendV1=true: prefix + /v1/models（旧行为，prefix 里的 /v1 已被清）
  // appendV1=false: prefix + /models（prefix 保留调用方自己的版本段）
  const std::string path = append_v1 ? (prefix + "/v1/models") : (prefix + "/models");
  const std::uint16_t default_port = tls ? 443 : 80;

  // Host 头：IPv6 字面量要方括号，非默认端口才带端口号。
  const bool ipv6 = host.find(':') != std::string::npos;
  std::string host_header = ipv6 ? ("[" + host + "]") : host;
  if (port != default_port) host_header += ":" + std::to_string(port);

  std::string head;
  head.reserve(256);
  head += "GET " + path + " HTTP/1.1\r\n";
  head += "Host: " + host_header + "\r\n";
  head += "Accept: application/json\r\n";
  if (!api_key.empty()) {
    // anthropic 用 x-api-key，其余（openai 兼容）用 Bearer。
    if (protocol == "anthropic") {
      head += "x-api-key: " + api_key + "\r\n";
      head += "anthropic-version: 2023-06-01\r\n";
    } else {
      head += "Authorization: Bearer " + api_key + "\r\n";
    }
  }
  head += "User-Agent: dsh-core-cpp/0.1\r\n";
  head += "Connection: close\r\n";
  head += "\r\n";

  ConnectOptions opts;
  opts.host = host;
  opts.port = port;
  // TLS 由 net 层负责：还没编入 TLS 时 Connect 回 kUnsupported，原样上抛。
  opts.tls = tls;
  opts.tls_server_name = host;
  opts.timeout_ms = 15000;

  std::unique_ptr<Connection> conn;
  st = Connect(opts, &conn);
  if (!st) {
    if (st.code() == ErrorCode::kUnsupported) return st;
    return Status::Error(ErrorCode::kTransport,
                         "models: 连接失败 " + host + ":" + std::to_string(port) + ": " +
                             st.message());
  }
  if (!conn) {
    return Status::Error(ErrorCode::kTransport, "models: Connect 返回空连接");
  }
  // 无论从哪条路径返回都要关连接；析构器比在每个 return 前手写 Close 可靠。
  struct ModelsCloser {
    Connection* c;
    ~ModelsCloser() { c->Close(); }
  } closer{conn.get()};

  st = conn->WriteAll(head.data(), head.size());
  if (!st) {
    return Status::Error(ErrorCode::kTransport, "models: 写请求失败: " + st.message());
  }

  std::vector<char> buf(kModelsReadChunk);

  // ---- 1. 读响应头 ----
  std::string head_buf;
  std::size_t head_len = 0;
  std::size_t sep_len = 0;
  for (;;) {
    const auto found = FindModelsHeadEnd(head_buf);
    if (found.first != std::string_view::npos) {
      head_len = found.first;
      sep_len = found.second;
      break;
    }
    if (head_buf.size() > kModelsMaxHeadBytes) {
      return Status::Error(ErrorCode::kParse, "models: 响应头超过上限");
    }
    std::size_t got = 0;
    st = conn->ReadSome(buf.data(), buf.size(), &got);
    if (!st) {
      return Status::Error(ErrorCode::kTransport, "models: 读响应头失败: " + st.message());
    }
    if (got == 0) {
      return Status::Error(ErrorCode::kTransport, "models: 服务端在响应头完成前关闭了连接");
    }
    head_buf.append(buf.data(), got);
  }

  ModelsHead resp;
  st = ParseModelsHead(std::string_view(head_buf).substr(0, head_len), &resp);
  if (!st) return st;

  std::string body(std::string_view(head_buf).substr(head_len + sep_len));
  const bool chunked =
      LowerAscii(resp.Header("transfer-encoding")).find("chunked") != std::string::npos;
  bool has_length = false;
  std::size_t content_length = 0;
  if (!chunked) {
    const std::string len_text = resp.Header("content-length");
    if (!len_text.empty()) {
      std::size_t v = 0;
      bool ok = true;
      for (const char c : len_text) {
        if (c < '0' || c > '9') {
          ok = false;
          break;
        }
        v = v * 10 + static_cast<std::size_t>(c - '0');
        if (v > kModelsMaxBodyBytes) {
          ok = false;
          break;
        }
      }
      if (!ok) {
        return Status::Error(ErrorCode::kParse, "models: Content-Length 非法: " + len_text);
      }
      has_length = true;
      content_length = v;
    }
  }

  // ---- 2. 读响应体（有 Content-Length 就按长度收，否则读到 EOF） ----
  for (;;) {
    if (has_length && body.size() >= content_length) break;
    std::size_t got = 0;
    st = conn->ReadSome(buf.data(), buf.size(), &got);
    if (!st) {
      return Status::Error(ErrorCode::kTransport, "models: 读响应体失败: " + st.message());
    }
    if (got == 0) break;  // EOF
    if (body.size() + got > kModelsMaxBodyBytes) {
      return Status::Error(ErrorCode::kParse, "models: 响应体超过上限");
    }
    body.append(buf.data(), got);
  }

  if (has_length && body.size() > content_length) body.resize(content_length);
  if (chunked) {
    std::string decoded;
    st = DecodeChunked(body, &decoded);
    if (!st) return st;
    body = std::move(decoded);
  }

  if (resp.status < 200 || resp.status >= 300) {
    return ModelsHttpError(resp, body);
  }

  // ---- 3. 解析 {data:[{id, owned_by}]} ----
  Json root;
  st = Json::Parse(body, &root);
  if (!st) {
    return Status::Error(ErrorCode::kParse, "models: 响应体不是合法 JSON: " + st.message());
  }
  if (!root.is_object()) {
    return Status::Error(ErrorCode::kParse, "models: 响应体不是 JSON 对象");
  }
  const Json* data = root.find("data");
  if (data == nullptr || !data->is_array()) {
    return Status::Error(ErrorCode::kParse, "models: 响应缺少 data 数组");
  }

  JsonArray models;
  models.reserve(data->array().size());
  for (const Json& entry : data->array()) {
    if (!entry.is_object()) continue;
    const std::string id = entry.get_string("id");
    if (id.empty()) continue;  // 没有 id 的条目对设置面板没用
    JsonObject model;
    model.reserve(2);
    model.emplace_back("id", Json(id));
    const std::string owned_by = entry.get_string("owned_by");
    if (!owned_by.empty()) model.emplace_back("owned_by", Json(owned_by));
    models.emplace_back(Json(std::move(model)));
  }

  JsonObject out;
  out.reserve(2);
  out.emplace_back("models", Json(std::move(models)));
  out.emplace_back("baseUrl", Json(base_url));
  *value = Json(std::move(out));
  return Status();
}

}  // namespace dsh
