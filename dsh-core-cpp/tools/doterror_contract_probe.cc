// SPDX-License-Identifier: Apache-2.0
// tools/doterror_contract_probe.cc —— 钉住 tool/result.data.error 的**结构化契约**。
//
// 为什么需要这个探针（task-108）：
//   data.error 曾经靠 agent_loop.cc 的 InferToolErrorIdentity 匹配中文文案
//   （Contains(message, "用户拒绝了这条命令")）反推。这是一条隐式契约：
//   改一句文案 -> 编译通过 -> 探针也通过（只断言 code==ABORTED_BEFORE_DISPATCH）
//   -> 真机跑才发现 data.error 没了。
//
// 现在的机制：call_tool 返回的 Status 自带 details 通道，产错方把原版
//   error.info 的形状 {name, code} 放进去（engine.cc 的 ApprovalDeniedStatus
//   就是这么做的）。loop 优先读 details，不再看文案。
//
// 本探针验证的是**这个机制本身**，所以它不经过 engine.cc：
//   直接给 AgentLoop 注入一个 call_tool，让它返回带 details 的 Status，
//   然后断言 tool/result.data.error 等于 details 里那一对。
// 关键断言是第 1 段：把文案改成**面目全非**的一段话（完全不含旧的中文关键词），
//   data.error 仍然正确 —— 若有人回退到文案匹配，这一段必红。
//
// 编译（MSVC，与 build_loop.bat 同一套）：
//   cl /nologo /std:c++20 /EHsc /O2 /W4 /utf-8 /permissive- /MD
//      /I..\include /I..\src\loop\include
//      ..\tools\doterror_contract_probe.cc /Fe:doterror_contract_probe.exe
//      /link /LIBPATH:src\loop dsh_loop.lib /LIBPATH:src\foundation dsh_foundation.lib
// 注意：dsh_loop 只链 dsh_foundation，所以本探针只覆盖 loop 层（正是契约所在地）。
//
// 退出码 0 = 全绿；1 = 有断言失败。

#include <cstdio>
#include <string>
#include <vector>

#include "dsh/loop/agent_loop.h"

namespace {

int g_failures = 0;
int g_checks = 0;

void Check(bool ok, const std::string& what) {
  ++g_checks;
  if (ok) {
    std::printf("  [ok] %s\n", what.c_str());
    return;
  }
  ++g_failures;
  std::printf("  [FAIL] %s\n", what.c_str());
}

bool Contains(const std::string& text, const std::string& needle) {
  return text.find(needle) != std::string::npos;
}

/// 一次「模型发一个工具调用、拿到失败结果」的完整事件抽取。
struct RunOutput {
  bool ok = false;
  bool got_result = false;
  bool is_error = false;
  std::string text;   ///< message.content 里的文本（模型可见）
  std::string error;  ///< data.error 的 dump；缺席为空
  bool has_error = false;
};

/// 跑一轮：模型先发一个 noop 工具调用，第二步给纯文本收尾。
/// call_tool 返回 return_status（由调用方给定），并把模型可见文本塞进 result。
RunOutput RunOnce(const dsh::Status& return_status) {
  using namespace dsh;
  std::vector<Json> emitted;
  int model_calls = 0;

  LoopCallbacks cb;
  // 0.4：cb.emit 返回落盘 seq（std::int64_t(const Json&)）；探针不关心回填，原样回传。
  cb.emit = [&emitted](const Json& e) -> std::int64_t {
    emitted.push_back(e);
    return e.get_int64("seq", 0);
  };
  cb.list_tools = []() -> std::vector<Json> { return {}; };
  cb.call_model = [&](const Json&, std::function<Status(const Json&)> on_chunk) -> Status {
    ++model_calls;
    if (model_calls == 1) {
      Json chunk(JsonObject{});
      chunk["type"] = Json(std::string("tool-calls"));
      JsonArray calls;
      JsonObject call;
      call.emplace_back("id", Json(std::string("call_1")));
      call.emplace_back("name", Json(std::string("noop")));
      call.emplace_back("arguments", Json(std::string("{}")));
      calls.push_back(Json(JsonObject(std::move(call))));
      chunk["tool_calls"] = Json(std::move(calls));
      on_chunk(chunk);
    } else {
      Json chunk(JsonObject{});
      chunk["type"] = Json(std::string("text-delta"));
      chunk["text"] = Json(std::string("done"));
      on_chunk(chunk);
    }
    return Status();
  };
  cb.call_tool = [&return_status](const std::string&, const Json&, Json* result) -> Status {
    *result = Json(JsonObject{{"text", Json(std::string("tool body"))}});
    return return_status;
  };

  AgentLoop loop(std::move(cb));
  loop.SetRuntimeContextFromEvents(std::vector<Json>{});
  RunOutput out;
  out.ok = loop.RunTurn("hi", "m", "p").ok();

  for (const Json& ev : emitted) {
    if (ev.get_string("type") != "tool/result") continue;
    const Json* data = ev.find("data");
    if (data == nullptr) continue;
    out.got_result = true;
    const Json* msg = data->find("message");
    if (msg != nullptr) {
      out.is_error = msg->get_bool("isError", false);
      const Json* content = msg->find("content");
      if (content != nullptr && content->is_array()) {
        for (const Json& b : content->array()) {
          if (b.get_string("type") == "text") out.text += b.get_string("text");
        }
      }
    }
    const Json* error = data->find("error");
    if (error != nullptr) {
      out.has_error = true;
      out.error = error->dump();
    }
  }
  return out;
}

/// 造一个「产错方给了结构化身份」的 Status（engine.cc 的审批拒绝就是这个形状）。
dsh::Status ErrorWithIdentity(dsh::ErrorCode code, const std::string& message,
                              const std::string& name, const std::string& code_value) {
  dsh::Json details(dsh::JsonObject{});
  details["name"] = dsh::Json(name);
  details["code"] = dsh::Json(code_value);
  return dsh::Status::Error(code, message, details.dump());
}

}  // namespace
int main() {
  std::printf("=== data.error 结构化契约探针（task-108）===\n");

  // ================================================================
  // [1] 审批三档：文案被**任意改写**后，data.error 仍由 details 决定
  // ================================================================
  //
  // 这是本探针的核心：文案是任意字符串（不含任何旧关键词），身份来自 details。
  // 若有人把机制退回「按文案反推」，这三段全都会红。
  std::printf("\n[1] 文案被任意改写后，data.error 仍由 details 决定\n");
  {
    const struct {
      const char* label;
      const char* message;
      const char* want_code;
    } cases[] = {
        {"rejected（中文被换掉）",
         "CMD-BLOCKED-REJECTED:: 这段文案里没有旧关键词，也没有任何中文说明",
         "APPROVAL_REJECTED"},
        {"cancelled", "approval request withdrawn: nobody answered within the deadline",
         "APPROVAL_CANCELLED"},
        {"unavailable", "this deployment has no approval channel wired at all",
         "APPROVAL_UNAVAILABLE"},
    };
    for (const auto& c : cases) {
      const RunOutput out = RunOnce(ErrorWithIdentity(
          dsh::ErrorCode::kForbidden, c.message, "ApprovalError", c.want_code));
      Check(out.got_result, std::string(c.label) + "：拿到 tool/result");
      Check(out.is_error, std::string(c.label) + "：isError=true");
      Check(out.has_error, std::string(c.label) + "：data.error 存在（实测 " +
                               (out.has_error ? out.error : std::string("（缺席）")) + "）");
      Check(Contains(out.error, "\"ApprovalError\""),
            std::string(c.label) + "：name=ApprovalError（实测 " +
                (out.has_error ? out.error : std::string("（缺席）")) + "）");
      Check(Contains(out.error, std::string("\"") + c.want_code + "\""),
            std::string(c.label) + "：code=" + c.want_code);
      // 失败文本仍然在模型可见的 content 里（原版 pipeline.ts:719-726）。
      Check(Contains(out.text, c.message),
            std::string(c.label) + "：失败文本在 message.content（模型可见）");
    }
  }

  // ================================================================
  // [2] 三个码都能表达 —— cancelled / unavailable 不再被迫缺席
  // ================================================================
  //
  // 旧机制只有 rejected 一个码（ErrorCode 只有 kForbidden），另两档只能缺席。
  // 现在 details 带什么码就是什么码。
  std::printf("\n[2] 三个审批码都能落到 data.error（不再只有 rejected）\n");
  {
    std::string seen;
    for (const char* code_value :
         {"APPROVAL_REJECTED", "APPROVAL_CANCELLED", "APPROVAL_UNAVAILABLE"}) {
      const RunOutput out =
          RunOnce(ErrorWithIdentity(dsh::ErrorCode::kForbidden, "denied",
                                    "ApprovalError", code_value));
      const bool hit = Contains(out.error, std::string("\"") + code_value + "\"");
      Check(hit, std::string(code_value) + " 能表达（实测 " +
                     (out.has_error ? out.error : std::string("（缺席）")) + "）");
      if (hit) seen += out.error;
    }
    Check(!seen.empty(), "三档身份都真实出现");
  }

  // ================================================================
  // [3] 没有 details 的失败：身份缺席（宁可缺席也不编）
  // ================================================================
  //
  // 原版 pipeline.ts:689-696 只在 instanceof HarnessError 时给 info；
  // 本内核对应「没有结构化身份就不写 data.error」。这条是安全方向，
  // 不能被本改动弄成「随便猜一个码」。
  std::printf("\n[3] 无结构化身份时不写 data.error（不编码）\n");
  {
    const RunOutput out =
        RunOnce(dsh::Status::Error(dsh::ErrorCode::kIo, "fs: cannot read /nope"));
    Check(out.got_result, "kIo 失败：拿到 tool/result");
    Check(out.is_error, "kIo 失败：isError=true");
    Check(!out.has_error, "kIo 失败：data.error 缺席（实测 " +
                              (out.has_error ? out.error : std::string("（缺席）")) + "）");
    Check(Contains(out.text, "cannot read"), "kIo 失败：文本仍在 message.content");
  }

  // ================================================================
  // [4] details 不是身份时不能被误认
  // ================================================================
  //
  // details 是通用结构化载荷（settings 放 {code}、waterfall 放 {code,message,error}、
  // bridge 放上游原始响应体）。这里模拟「上游响应体恰好带 name/code」与
  // 「键数不对」的形状，必须**全部拒绝** —— 认错会给模型一个假身份。
  std::printf("\n[4] details 不是身份时不误认（键集/词法双重闸门）\n");
  {
    const struct {
      const char* label;
      const char* details;
    } negatives[] = {
        {"只有 code（settings 形状）", "{\"code\":\"gateway/forbidden\"}"},
        {"code 不是 SCREAMING_SNAKE",
         "{\"name\":\"ApprovalError\",\"code\":\"gateway/forbidden\"}"},
        {"多一个键（上游响应体形状）",
         "{\"name\":\"ApprovalError\",\"code\":\"APPROVAL_REJECTED\","
         "\"requestId\":\"x\"}"},
        {"name 小写开头（不是类名）",
         "{\"name\":\"approvalError\",\"code\":\"APPROVAL_REJECTED\"}"},
        {"空字符串", "{\"name\":\"\",\"code\":\"\"}"},
        {"不是 JSON", "not json at all"},
        {"JSON 但不是对象", "[1,2,3]"},
    };
    for (const auto& n : negatives) {
      const RunOutput out =
          RunOnce(dsh::Status::Error(dsh::ErrorCode::kForbidden, "denied", n.details));
      Check(!out.has_error, std::string(n.label) + "：不写 data.error（实测 " +
                                (out.has_error ? out.error : std::string("（缺席）")) + "）");
    }
  }

  // ================================================================
  // [5] 兜底通道仍然可用（没有 details 的历史产错方）
  // ================================================================
  //
  // 结构化通道是首选，但旧产错方（unknown tool / 参数校验 / 沙箱 marker /
  // 缺服务 / 缺作业）仍靠文本特征。这条断言它们没被本改动破坏。
  std::printf("\n[5] 兜底通道：文本特征仍能给出原版身份\n");
  {
    const struct {
      const char* label;
      dsh::ErrorCode code;
      const char* message;
      const char* want;
    } positives[] = {
        {"unknown tool", dsh::ErrorCode::kUnsupported, "unknown tool: nope",
         "UNKNOWN_TOOL"},
        {"INVALID_ARGS", dsh::ErrorCode::kArgumentsInvalid, "bad args", "INVALID_ARGS"},
        {"沙箱 marker", dsh::ErrorCode::kForbidden,
         "[sandbox: file access denied under read-only mode] 越界",
         "FS_SANDBOX_DENIED"},
        {"缺注入服务", dsh::ErrorCode::kGatewayInternal, "shell tool is not attached",
         "TOOL_CONTEXT_UNAVAILABLE"},
        {"缺作业", dsh::ErrorCode::kNotFound, "no such background job: bg-1",
         "JOB_NOT_FOUND"},
    };
    for (const auto& c : positives) {
      const RunOutput out = RunOnce(dsh::Status::Error(c.code, c.message));
      Check(Contains(out.error, std::string("\"") + c.want + "\""),
            std::string(c.label) + " -> " + c.want + "（实测 " +
                (out.has_error ? out.error : std::string("（缺席）")) + "）");
    }
  }

  // ================================================================
  // [6] 结构化通道优先于文本特征（两者冲突时以 details 为准）
  // ================================================================
  //
  // 这条钉住优先级：如果哪天有人把「文本反推」放到 details 前面，
  // 沙箱 marker + 审批 details 的混合形状就会给出错误的 FS_* 身份。
  std::printf("\n[6] details 优先于文本特征\n");
  {
    const RunOutput out = RunOnce(ErrorWithIdentity(
        dsh::ErrorCode::kForbidden, "[sandbox: file access denied under read-only mode]",
        "ApprovalError", "APPROVAL_CANCELLED"));
    Check(Contains(out.error, "\"APPROVAL_CANCELLED\""),
          "details 里的码胜出（实测 " +
              (out.has_error ? out.error : std::string("（缺席）")) + "）");
    Check(!Contains(out.error, "FS_SANDBOX_DENIED"),
          "没有被文本 marker 抢走成 FS_SANDBOX_DENIED");
  }

  std::printf("\n=== checks: %d, failures: %d ===\n", g_checks, g_failures);
  return g_failures == 0 ? 0 : 1;
}