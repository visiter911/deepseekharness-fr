// SPDX-License-Identifier: Apache-2.0
// tools/prompt_accuracy_probe.cc —— 系统提示「说得准」的验收探针（task-118）。
//
// 验的是什么（全部从**真实 AgentLoop 组装出来的 system 文本**读，不读源码字符串）：
//   [1] 全量工具表：提示里点名的每个工具都真在本次声明表里；
//       job 工作流那句已改成「shell_background 回 bg- 句柄，不是 job id，
//       要 job_list 拿 job- id 再用 job_output/job_kill」，且**不承诺**完成通知。
//   [2] minimal 工具表（只有 shell）：提示里不得出现任何未声明的工具名 ——
//       旧实现照抄整段，minimal 下等于在教模型调 4 个不存在的工具。
//   [3] 半套声明（只有 shell_background + job_list）：job 那句整句不出现，
//       不描述「走一半就断」的路。
//   [4] 无工具表：不插 system 消息（与改动前一致）。
//   [5] 模型请求体里的 tools 数组 == 声明表；提示里出现的工具名 ⊆ 该数组。
//
// 「提示里出现的工具名」怎么判：用内核真实声明表里的工具名做**宇宙**
// （engine.cc 的 list_tools 声明：shell/pwsh/read/write/edit/glob/grep/
//  shell_background/job_output/job_list/job_kill/ask_question/todo_write/
//  generate_image/web_search/web_fetch），在提示文本里按标识符边界找出现，
// 再逐条检查是否在本次声明表里。宇宙外的词不判（提示里本来就有英文散文）。
//
// 编译：见 tools/build_prompt_accuracy_probe.ps1（MSVC，直编源文件，不碰共享库）。
#include <cstdio>
#include <cstring>
#include <string>
#include <vector>

#include "dsh/loop/agent_loop.h"

namespace {

using dsh::AgentLoop;
using dsh::Json;
using dsh::JsonArray;
using dsh::JsonObject;
using dsh::LoopCallbacks;
using dsh::Status;

int g_failures = 0;
int g_checks = 0;

void Check(bool ok, const std::string& what) {
  ++g_checks;
  std::printf("  [%s] %s\n", ok ? "ok" : "FAIL", what.c_str());
  if (!ok) ++g_failures;
}

/// 内核真实声明表里的工具名（engine.cc 的 list_tools 全部 spec + 三个
/// JobsTool::*Declaration + 两个 Web*ToolDeclaration）。顺序即声明顺序。
const char* const kUniverse[] = {
    "shell",  "pwsh",   "read",   "write",    "edit",    "glob",
    "grep",   "shell_background", "job_output", "job_list", "job_kill",
    "ask_question", "todo_write", "generate_image", "web_search", "web_fetch",
};

bool IsIdentChar(char c) {
  return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
         (c >= '0' && c <= '9') || c == '_';
}

/// 在 text 里按标识符边界找 name（前后都不能是 [A-Za-z0-9_]）。
bool MentionsIdent(const std::string& text, const std::string& name) {
  if (name.empty()) return false;
  std::size_t at = text.find(name);
  while (at != std::string::npos) {
    const bool left_ok = at == 0 || !IsIdentChar(text[at - 1]);
    const std::size_t end = at + name.size();
    const bool right_ok = end >= text.size() || !IsIdentChar(text[end]);
    if (left_ok && right_ok) return true;
    at = text.find(name, at + 1);
  }
  return false;
}

/// 组装一条 OpenAI function 声明（形状与 engine.cc 的 spec() 一致）。
Json Decl(const char* name) {
  Json fn(JsonObject{});
  fn["name"] = Json(std::string(name));
  fn["description"] = Json(std::string("probe"));
  Json params(JsonObject{});
  params["type"] = Json(std::string("object"));
  params["properties"] = Json(JsonObject{});
  fn["parameters"] = std::move(params);
  Json entry(JsonObject{});
  entry["type"] = Json(std::string("function"));
  entry["function"] = std::move(fn);
  return entry;
}

std::vector<std::string> DeclaredNames(const std::vector<Json>& tools) {
  std::vector<std::string> out;
  for (const Json& t : tools) {
    const Json* fn = t.find("function");
    if (fn != nullptr) out.push_back(fn->get_string("name"));
  }
  return out;
}

bool Contains(const std::vector<std::string>& v, const std::string& s) {
  for (const std::string& x : v) {
    if (x == s) return true;
  }
  return false;
}

std::string TextOf(const Json& message) {
  const Json* content = message.find("content");
  if (content == nullptr) return std::string();
  if (content->is_string()) return content->as_string();
  std::string text;
  if (content->is_array()) {
    for (const Json& block : content->array()) {
      if (block.get_string("type") == "text") text += block.get_string("text");
    }
  }
  return text;
}

struct Outcome {
  std::string system_text;      // 本轮提交的 system 正文（空 = 没提交）
  Json request_tools;           // 模型请求体里的 tools 数组
  bool had_system = false;
  int model_calls = 0;
};

/// 用一组声明跑一轮，抓 system 文本与请求体 tools。
Outcome RunOnce(const std::vector<Json>& decls, const char* user_text) {
  Outcome out;
  LoopCallbacks cb;
  cb.list_tools = [decls]() -> std::vector<Json> { return decls; };
  // 0.4：cb.emit 返回落盘 seq（std::int64_t(const Json&)）；探针只观察 system/message，
  // 不关心回填 —— 原样回传信封里的 seq。
  cb.emit = [&out](const Json& e) -> std::int64_t {
    const std::int64_t seq = e.get_int64("seq", 0);
    if (e.get_string("type") != "system/message") return seq;
    const Json* data = e.find("data");
    if (data == nullptr) return seq;
    const Json* message = data->find("message");
    if (message == nullptr) return seq;
    out.system_text = TextOf(*message);
    out.had_system = true;
    return seq;
  };
  cb.call_model = [&out](const Json& request,
                         std::function<Status(const Json&)> on_chunk) -> Status {
    ++out.model_calls;
    const Json* tools = request.find("tools");
    if (tools != nullptr) out.request_tools = *tools;
    Json chunk(JsonObject{});
    chunk["type"] = Json(std::string("text-delta"));
    chunk["text"] = Json(std::string("done"));
    on_chunk(chunk);
    return Status();
  };
  cb.call_tool = [](const std::string&, const Json&, Json* result) -> Status {
    *result = Json(std::string("ok"));
    return Status();
  };
  AgentLoop loop(std::move(cb));
  const Status st = loop.RunTurn(user_text, "m", "p");
  Check(st.ok(), "本轮跑通（RunTurn 成功）");
  return out;
}

/// 提示里出现的工具名里，返回**不在声明表**的那些。
std::vector<std::string> UndeclaredMentions(const std::string& prompt,
                                            const std::vector<std::string>& declared) {
  std::vector<std::string> bad;
  for (const char* name : kUniverse) {
    if (!MentionsIdent(prompt, name)) continue;
    if (!Contains(declared, name)) bad.push_back(name);
  }
  return bad;
}

std::string Join(const std::vector<std::string>& v) {
  std::string s;
  for (const std::string& x : v) {
    if (!s.empty()) s += ", ";
    s += x;
  }
  return s;
}

void DumpPrompt(const char* tag, const std::string& text) {
  std::printf("  --- %s system 正文（BEGIN）---\n%s\n  --- END（%zu 字节）---\n",
              tag, text.c_str(), text.size());
}

}  // namespace

int main() {
  std::setvbuf(stdout, nullptr, _IONBF, 0);
  std::printf("prompt_accuracy_probe：系统提示工具名/工作流准确性（task-118）\n");

  // ============================================================ [1] 全量声明
  std::printf("\n[1] 全量工具表（16 个原生工具）\n");
  {
    std::vector<Json> decls;
    for (const char* name : kUniverse) decls.push_back(Decl(name));
    const Outcome a = RunOnce(decls, "全量一轮");
    Check(a.had_system, "首轮提交了 system/message");
    DumpPrompt("全量", a.system_text);
    const std::vector<std::string> declared = DeclaredNames(decls);

    // 1a：提示里点名的工具名全部在声明表里。
    const std::vector<std::string> bad = UndeclaredMentions(a.system_text, declared);
    Check(bad.empty(), "提示里出现的工具名都在声明表里（越界=" +
                           (bad.empty() ? std::string("无") : Join(bad)) + "）");

    // 1b：工具清单那一行点满全部 16 个。
    bool all_listed = true;
    for (const std::string& name : declared) {
      if (!MentionsIdent(a.system_text, name)) all_listed = false;
    }
    Check(all_listed, "「real tools available」清单含全部 16 个声明名");

    // 1c：job 工作流描述的是真能走通的那条路（先 job_list 拿 job- id）。
    Check(a.system_text.find("It returns a shell handle id (bg-...), which is NOT the job id") !=
              std::string::npos,
          "明确写出 shell_background 回的是 bg- 句柄、不是 job id");
    Check(a.system_text.find("call job_list first and use the job-... id it returns with") !=
              std::string::npos,
          "工作流是「先 job_list 拿 job- id，再 job_output/job_kill」");
    Check(a.system_text.find("You are not notified when a job finishes") != std::string::npos,
          "明确写出没有完成通知（只能自己 poll）");

    // 1d：不许出现原版那句本内核兑现不了的承诺。
    Check(a.system_text.find("You are notified in-session") == std::string::npos,
          "不含原版承诺句 You are notified in-session（本内核无此能力）");
    Check(a.system_text.find("notified in-session") == std::string::npos,
          "不含 notified in-session 的任何变体");

    // 1e：旧文案（拿 shell_background 的 id 直接 job/kill）必须消失。
    Check(a.system_text.find("then poll job/list") == std::string::npos,
          "旧文案 then poll job/list 已消失");
    Check(a.system_text.find("job/list") == std::string::npos,
          "不再出现 job/list 这种斜杠名（工具名是 job_list）");
    Check(a.system_text.find("job/kill") == std::string::npos,
          "不再出现 job/kill 这种斜杠名（工具名是 job_kill）");

    // 1f：请求体里的 tools 数组就是声明表（提示讲的工具真被广告给模型）。
    const Json* tools_arr = a.request_tools.is_array() ? &a.request_tools : nullptr;
    const std::size_t n = tools_arr == nullptr ? 0 : tools_arr->array().size();
    Check(n == decls.size(), "模型请求体 tools 数量 == 声明数量（实测 " +
                                 std::to_string(n) + " vs " +
                                 std::to_string(decls.size()) + "）");
    std::vector<std::string> advertised;
    if (tools_arr != nullptr) {
      for (const Json& t : tools_arr->array()) {
        const Json* fn = t.find("function");
        if (fn != nullptr) advertised.push_back(fn->get_string("name"));
      }
    }
    bool every_advertised = true;
    for (const char* name : kUniverse) {
      if (MentionsIdent(a.system_text, name) && !Contains(advertised, name)) {
        every_advertised = false;
      }
    }
    Check(every_advertised, "提示点名的每个工具都真的在请求体 tools 里");
  }

  // ============================================================ [2] minimal
  std::printf("\n[2] minimal 预设的声明表（只有 shell）\n");
  {
    std::vector<Json> decls{Decl("shell")};
    const Outcome a = RunOnce(decls, "minimal 一轮");
    Check(a.had_system, "提交了 system/message");
    DumpPrompt("minimal", a.system_text);
    const std::vector<std::string> declared = DeclaredNames(decls);
    const std::vector<std::string> bad = UndeclaredMentions(a.system_text, declared);
    Check(bad.empty(), "minimal 下提示里没有任何未声明工具名（越界=" +
                           (bad.empty() ? std::string("无") : Join(bad)) + "）");
    Check(MentionsIdent(a.system_text, "shell"), "保留了 shell 那句（它确实声明了）");
    Check(a.system_text.find("Prefer glob/grep to explore") == std::string::npos,
          "省掉了 Prefer glob/grep 那句（glob/grep 没声明）");
    Check(a.system_text.find("shell_background") == std::string::npos,
          "省掉了 shell_background 那句");
    Check(a.system_text.find("ask_question") == std::string::npos,
          "省掉了 ask_question 那句");
  }

  // ============================================================ [3] 半套声明
  std::printf("\n[3] 半套声明（shell_background + job_list，缺 job_output/job_kill）\n");
  {
    std::vector<Json> decls{Decl("shell"), Decl("shell_background"), Decl("job_list")};
    const Outcome a = RunOnce(decls, "半套一轮");
    const std::vector<std::string> declared = DeclaredNames(decls);
    const std::vector<std::string> bad = UndeclaredMentions(a.system_text, declared);
    Check(bad.empty(), "半套声明下提示里没有未声明工具名（越界=" +
                           (bad.empty() ? std::string("无") : Join(bad)) + "）");
    Check(a.system_text.find("It returns a shell handle id") == std::string::npos,
          "job 工作流整句不出现（不描述走一半就断的路）");
  }

  // ============================================================ [4] 无工具
  std::printf("\n[4] 没有工具声明（list_tools 空）\n");
  {
    const Outcome a = RunOnce({}, "无工具一轮");
    Check(!a.had_system, "没有工具表时不提交 system/message（与改动前一致）");
  }

  std::printf("\n断言总数=%d 失败=%d\n", g_checks, g_failures);
  return g_failures == 0 ? 0 : 1;
}
