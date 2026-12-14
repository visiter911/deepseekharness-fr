// SPDX-License-Identifier: Apache-2.0
// src/session/surface_fold.cc —— surface 折叠：nodes 数组 + replace 遮蔽（splice）。
//
// 原版逐条对照（dsh-session/src/surface.ts）：
//   :413-434 replacementRange       -> ReplacementRange()
//   :329-365 assertSourceEventReferences -> CheckSourceCites()
//   :454-483 assertToolResultRewrite     -> CheckToolResultRewrite()
//   :485-504 assertSystemHeadRewrite     -> CheckSystemHeadRewrite()
//   :568-591 applySurfacePlan            -> append push_back / replace splice
//   :600-615 foldSurface                 -> FoldSurface()
//
// 错误文本照抄原版（严格模式），这样与桌面端的诊断信息可逐字对照。
#include "dsh/session/surface_fold.h"

#include <algorithm>
#include <cmath>
#include <map>
#include <string>
#include <utility>

namespace dsh {
namespace {

/// 原版 isEventSeq（surface.ts:282-287）：非负、有限、整数、非 -0。
bool IsEventSeqValue(const Json* value) {
  if (value == nullptr || !value->is_number()) return false;
  const double v = value->as_double(-1);
  if (!(v >= 0)) return false;                       // NaN 也走这里
  if (v != std::floor(v)) return false;
  if (v > 9007199254740991.0) return false;          // Number.MAX_SAFE_INTEGER
  return true;
}

std::string SeqList(const std::vector<std::int64_t>& seqs) {
  std::string out;
  for (const std::int64_t seq : seqs) {
    if (!out.empty()) out += ", ";
    out += std::to_string(seq);
  }
  return out;
}

/// 原版 isDeepEqualJson（surface.ts:441-452）：JSON 值域的深比较。
bool JsonDeepEqual(const Json& a, const Json& b) {
  if (a.type() != b.type()) return false;
  switch (a.type()) {
    case Json::Type::kNull:
      return true;
    case Json::Type::kBool:
      return a.as_bool() == b.as_bool();
    case Json::Type::kNumber:
      return a.as_double() == b.as_double();
    case Json::Type::kString:
      return a.as_string() == b.as_string();
    case Json::Type::kArray: {
      const JsonArray& x = a.array();
      const JsonArray& y = b.array();
      if (x.size() != y.size()) return false;
      for (std::size_t i = 0; i < x.size(); ++i) {
        if (!JsonDeepEqual(x[i], y[i])) return false;
      }
      return true;
    }
    case Json::Type::kObject: {
      const JsonObject& x = a.object();
      const JsonObject& y = b.object();
      if (x.size() != y.size()) return false;
      for (const auto& kv : x) {
        const Json* other = b.find(kv.first);
        if (other == nullptr || !JsonDeepEqual(kv.second, *other)) return false;
      }
      return true;
    }
  }
  return false;
}

/// surfaceOp 的解析结果。形状问题与「区间对不上 nodes」分开：
/// 前者在兼容模式下按 append 处理，后者按「无法确定遮蔽范围」降级为 append。
enum class SurfaceOpKind { kMissing, kAppend, kReplace, kInvalidShape };

struct ParsedSurfaceOp {
  SurfaceOpKind kind = SurfaceOpKind::kMissing;
  std::int64_t start_seq = 0;
  std::int64_t end_seq = 0;
  std::string reason;  ///< kInvalidShape 时的原版错误文本
};

/// 原版 isReplaceOp（surface.ts:290-299）：恰好三个键且 startSeq/endSeq 合法。
ParsedSurfaceOp ParseSurfaceOp(const Json* raw) {
  ParsedSurfaceOp out;
  if (raw == nullptr) return out;                       // 缺失（旧日志）
  if (raw->is_string()) {
    // 原版：字符串只认 "append"；其它字符串落到下面的 invalid surfaceOp。
    if (raw->as_string() == "append") {
      out.kind = SurfaceOpKind::kAppend;
      return out;
    }
    out.kind = SurfaceOpKind::kInvalidShape;
    out.reason = "carries an invalid surfaceOp";
    return out;
  }
  if (!raw->is_object()) {                              // null / bool / number / array
    out.kind = SurfaceOpKind::kInvalidShape;
    out.reason = "carries an invalid surfaceOp";
    return out;
  }
  const JsonObject& obj = raw->object();
  const Json* op = raw->find("op");
  const Json* start = raw->find("startSeq");
  const Json* end = raw->find("endSeq");
  const bool exact_three = obj.size() == 3 && op != nullptr && start != nullptr && end != nullptr;
  if (!exact_three || !op->is_string() || op->as_string() != "replace" ||
      !IsEventSeqValue(start) || !IsEventSeqValue(end)) {
    out.kind = SurfaceOpKind::kInvalidShape;
    out.reason = "carries an invalid replace surfaceOp";
    return out;
  }
  out.kind = SurfaceOpKind::kReplace;
  out.start_seq = start->as_int64(-1);
  out.end_seq = end->as_int64(-1);
  return out;
}

/// 原版 assertSourceEventReferences 的软校验（只影响审计，不改变遮蔽范围）。
/// @returns 空串表示合规；否则返回原版错误文本。
std::string CheckSourceCites(const Json& env, const std::string& type, std::int64_t seq,
                             const std::vector<std::int64_t>& shadowed) {
  const Json* raw = env.find("sourceEventSeqs");
  if (type == "assistant/message" && raw != nullptr) {
    return "assistant/message embeds its source stream and cannot carry sourceEventSeqs";
  }
  std::vector<std::int64_t> cites;
  if (raw != nullptr) {
    if (!raw->is_array()) {
      return "sourceEventSeqs on event at seq " + std::to_string(seq) +
             " must be an array when present";
    }
    if (raw->array().empty()) return "sourceEventSeqs must not be empty";
    for (const Json& item : raw->array()) {
      if (item.is_number()) {
        const double v = item.as_double(-1);
        if (!(v >= 0) || v != std::floor(v) || v > 9007199254740991.0) {
          return "session event \"" + type +
                 "\" sourceEventSeqs must densely contain non-negative safe integers";
        }
      } else {
        return "session event \"" + type +
               "\" sourceEventSeqs must densely contain non-negative safe integers";
      }
      const std::int64_t cited = item.as_int64(-1);
      if (std::find(cites.begin(), cites.end(), cited) != cites.end()) {
        return "sourceEventSeqs must not contain duplicates";
      }
      cites.push_back(cited);
      if (cited >= seq) {
        return "sourceEventSeqs must reference earlier events: " + std::to_string(cited) +
               " >= current seq " + std::to_string(seq);
      }
    }
  }
  std::vector<std::int64_t> missing;
  for (const std::int64_t shadowed_seq : shadowed) {
    if (std::find(cites.begin(), cites.end(), shadowed_seq) == cites.end()) {
      missing.push_back(shadowed_seq);
    }
  }
  if (!missing.empty()) {
    return "surface replace: sourceEventSeqs must include every shadowed surface node; missing " +
           SeqList(missing);
  }
  return std::string();
}

/// 原版 assertToolResultRewrite（surface.ts:454-483）：tool/result 的替换只能改 content。
/// @returns 空串表示合规。
std::string CheckToolResultRewrite(const std::string& type, const Json& env,
                                  const std::vector<std::int64_t>& shadowed,
                                  const std::map<std::int64_t, std::size_t>& seq_index,
                                  const std::vector<Json>& events) {
  if (type != "tool/result") return std::string();
  if (shadowed.size() != 1) {
    return "tool/result surface replacement must rewrite exactly one current node";
  }
  const auto it = seq_index.find(shadowed[0]);
  if (it == seq_index.end()) {
    return "tool/result surface replacement must target a current tool/result";
  }
  const Json& original = events[it->second];
  if (original.get_string("type") != "tool/result") {
    return "tool/result surface replacement must target a current tool/result";
  }
  // 原版：originalRest = {...original.data}、replacementRest = {...event.data}，
  // 两份 message 的 content 都换成 null 后做深比较（只比 data，不比信封）。
  const Json* original_data = original.find("data");
  const Json* replacement_data = env.find("data");
  if (original_data == nullptr || !original_data->is_object() || replacement_data == nullptr ||
      !replacement_data->is_object()) {
    return "tool/result surface replacement may change only content";
  }
  Json original_rest = *original_data;
  Json replacement_rest = *replacement_data;
  Json& original_message = original_rest["message"];
  Json& replacement_message = replacement_rest["message"];
  if (!original_message.is_object() || !replacement_message.is_object()) {
    return "tool/result surface replacement may change only content";
  }
  original_message["content"] = Json();
  replacement_message["content"] = Json();
  if (!JsonDeepEqual(original_rest, replacement_rest)) {
    return "tool/result surface replacement may change only content";
  }
  return std::string();
}

/// 原版 assertSystemHeadRewrite（surface.ts:485-504）：
/// 节点 0 是系统提示时，只允许被「恰好覆盖该节点的 system/message」重写。
bool CheckSystemHeadRewrite(const std::string& type, const std::vector<std::int64_t>& shadowed,
                            std::size_t start_idx, const std::vector<std::int64_t>& nodes,
                            const std::map<std::int64_t, std::size_t>& seq_index,
                            const std::vector<Json>& events) {
  if (start_idx != 0 || nodes.empty()) return true;
  const auto it = seq_index.find(nodes[0]);
  if (it == seq_index.end()) return true;
  if (events[it->second].get_string("type") != "system/message") return true;
  return type == "system/message" && shadowed.size() == 1;
}

/// 该事件信封的有效 seq：信封里是合法事件 seq 就用它，否则退回日志下标。
std::int64_t EffectiveSeq(const Json& env, std::size_t index) {
  const Json* seq = env.find("seq");
  if (IsEventSeqValue(seq)) return seq->as_int64(static_cast<std::int64_t>(index));
  return static_cast<std::int64_t>(index);
}

}  // namespace

bool IsSurfaceEventType(const std::string& type) {
  return type == "system/message" || type == "developer/message" || type == "user/message" ||
         type == "assistant/message" || type == "tool/result";
}

Status FoldSurface(const std::vector<Json>& events, const SurfaceFoldOptions& options,
                   SurfaceFoldResult* out) {
  if (out == nullptr) return Status::Error(ErrorCode::kArgumentsInvalid, "out is null");
  // 整体失败（严格模式才会发生）时不改动 *out：先折到临时对象。
  SurfaceFoldResult result;
  result.seqs.reserve(events.size());
  std::map<std::int64_t, std::size_t> seq_index;
  for (std::size_t i = 0; i < events.size(); ++i) {
    const std::int64_t seq = EffectiveSeq(events[i], i);
    result.seqs.push_back(seq);
    seq_index.emplace(seq, i);  // 重复 seq 只认第一条（日志损坏时的保守选择）
  }

  // ---- 严格模式（两个开关都关）才做的日志连续性检查（surface.ts:516-518）----
  if (!options.allow_missing_surface_op && !options.degrade_invalid_replace) {
    for (std::size_t i = 0; i < events.size(); ++i) {
      const std::int64_t expected = static_cast<std::int64_t>(i);
      if (result.seqs[i] != expected) {
        return Status::Error(ErrorCode::kArgumentsInvalid,
                             "session event seq " + std::to_string(result.seqs[i]) +
                                 " is not contiguous; expected " + std::to_string(expected));
      }
    }
  }

  for (std::size_t index = 0; index < events.size(); ++index) {
    const Json& env = events[index];
    const std::string type = env.get_string("type");
    const std::int64_t seq = result.seqs[index];
    const bool surface_type = IsSurfaceEventType(type);
    const Json* raw_op = env.find("surfaceOp");

    // ---- 非表面事件（surface.ts:302-314）----
    if (!surface_type) {
      // 未知 ignorable 记录可以带不透明元数据，原版放行；已知非表面事件带元数据则报错。
      if (!env.get_bool("ignorable", false)) {
        if (raw_op != nullptr && !options.degrade_invalid_replace) {
          return Status::Error(ErrorCode::kArgumentsInvalid,
                               "session event \"" + type +
                                   "\" is not surface-eligible and cannot carry surfaceOp");
        }
        if (env.find("sourceEventSeqs") != nullptr && !options.degrade_invalid_replace) {
          return Status::Error(
              ErrorCode::kArgumentsInvalid,
              "session event \"" + type +
                  "\" is not surface-eligible and cannot carry sourceEventSeqs");
        }
      }
      continue;  // 不改变表面
    }

    const ParsedSurfaceOp op = ParseSurfaceOp(raw_op);

    // ---- 旧日志兼容：表面事件没有 surfaceOp -> 视同 append（task-57 的底线）----
    if (op.kind == SurfaceOpKind::kMissing) {
      if (options.allow_missing_surface_op) {
        result.nodes.push_back(seq);
        result.node_indices.push_back(index);
        continue;
      }
      return Status::Error(ErrorCode::kArgumentsInvalid,
                           "session event \"" + type +
                               "\" is surface-eligible and requires a surfaceOp marker");
    }

    // ---- surfaceOp 形状不合法：原版抛错；兼容模式按 append 收下，不丢节点 ----
    if (op.kind == SurfaceOpKind::kInvalidShape) {
      if (!options.degrade_invalid_replace) {
        return Status::Error(ErrorCode::kArgumentsInvalid,
                             "session event \"" + type + "\" " + op.reason);
      }
      SurfaceFoldDegraded note;
      note.seq = seq;
      note.reason = "session event \"" + type + "\" " + op.reason;
      note.shadow_applied = false;
      result.degraded.push_back(std::move(note));
      result.nodes.push_back(seq);
      result.node_indices.push_back(index);
      continue;
    }

    // ---- append（surface.ts:539-541 / :573-575）----
    if (op.kind == SurfaceOpKind::kAppend) {
      const std::string cite_error = CheckSourceCites(env, type, seq, {});
      if (!cite_error.empty()) {
        if (!options.degrade_invalid_replace) {
          return Status::Error(ErrorCode::kArgumentsInvalid, cite_error);
        }
        SurfaceFoldDegraded note;
        note.seq = seq;
        note.reason = cite_error;
        note.shadow_applied = false;
        result.degraded.push_back(std::move(note));
      }
      result.nodes.push_back(seq);
      result.node_indices.push_back(index);
      continue;
    }

    // ---- replace：定位区间（surface.ts:413-434）----
    auto degrade = [&](const std::string& reason) {
      SurfaceFoldDegraded note;
      note.seq = seq;
      note.reason = reason;
      note.shadow_applied = false;
      result.degraded.push_back(std::move(note));
      result.nodes.push_back(seq);
      result.node_indices.push_back(index);
    };

    // 区间必须引用**更早**的事件（surface.ts:403-408）。
    if (op.start_seq >= seq || op.end_seq >= seq) {
      const std::string reason = "surface replace at seq " + std::to_string(seq) +
                                 ": startSeq and endSeq must reference earlier events";
      if (!options.degrade_invalid_replace) {
        return Status::Error(ErrorCode::kArgumentsInvalid, reason);
      }
      degrade(reason);
      continue;
    }
    const auto start_it = std::find(result.nodes.begin(), result.nodes.end(), op.start_seq);
    if (start_it == result.nodes.end()) {
      const std::string reason =
          "surface replace: start seq " + std::to_string(op.start_seq) + " not found in surface";
      if (!options.degrade_invalid_replace) {
        return Status::Error(ErrorCode::kArgumentsInvalid, reason);
      }
      degrade(reason);
      continue;
    }
    const auto end_it = std::find(result.nodes.begin(), result.nodes.end(), op.end_seq);
    if (end_it == result.nodes.end()) {
      const std::string reason =
          "surface replace: end seq " + std::to_string(op.end_seq) + " not found in surface";
      if (!options.degrade_invalid_replace) {
        return Status::Error(ErrorCode::kArgumentsInvalid, reason);
      }
      degrade(reason);
      continue;
    }
    const std::size_t start_idx = static_cast<std::size_t>(start_it - result.nodes.begin());
    const std::size_t end_idx = static_cast<std::size_t>(end_it - result.nodes.begin());
    if (start_idx > end_idx) {
      const std::string reason = "surface replace: start seq " + std::to_string(op.start_seq) +
                                 " (index " + std::to_string(start_idx) + ") is after end seq " +
                                 std::to_string(op.end_seq) + " (index " +
                                 std::to_string(end_idx) + ")";
      if (!options.degrade_invalid_replace) {
        return Status::Error(ErrorCode::kArgumentsInvalid, reason);
      }
      degrade(reason);
      continue;
    }
    const std::vector<std::int64_t> shadowed(result.nodes.begin() + static_cast<std::ptrdiff_t>(start_idx),
                                             result.nodes.begin() + static_cast<std::ptrdiff_t>(end_idx) + 1);

    // ---- 引用校验（surface.ts:543）：不合法时**不改变**遮蔽范围，只记一条告警 ----
    //
    // 与「区间对不上 nodes」不同：sourceEventSeqs 是审计用的引用清单，遮蔽范围由
    // startSeq/endSeq 唯一确定，所以兼容模式下执行遮蔽、把违规记进 degraded。
    // 原版这里是抛错；严格模式（degrade_invalid_replace=false）照样抛。
    {
      const std::string cite_error = CheckSourceCites(env, type, seq, shadowed);
      if (!cite_error.empty()) {
        if (!options.degrade_invalid_replace) {
          return Status::Error(ErrorCode::kArgumentsInvalid, cite_error);
        }
        SurfaceFoldDegraded note;
        note.seq = seq;
        note.reason = cite_error;
        note.shadow_applied = true;  // 遮蔽仍然生效
        result.degraded.push_back(std::move(note));
      }
    }

    // ---- 工具结果改写限制（surface.ts:544）：违反时不遮蔽，降级 append ----
    {
      const std::string rewrite_error =
          CheckToolResultRewrite(type, env, shadowed, seq_index, events);
      if (!rewrite_error.empty()) {
        if (!options.degrade_invalid_replace) {
          return Status::Error(ErrorCode::kArgumentsInvalid, rewrite_error);
        }
        degrade(rewrite_error);
        continue;
      }
    }

    // ---- 系统头保护（surface.ts:545）：违反时不遮蔽，降级 append ----
    if (!CheckSystemHeadRewrite(type, shadowed, start_idx, result.nodes, seq_index, events)) {
      const std::string reason =
          "surface replace: node 0 holds the system prompt and may be rewritten only by a "
          "system/message over exactly that node";
      if (!options.degrade_invalid_replace) {
        return Status::Error(ErrorCode::kArgumentsInvalid, reason);
      }
      degrade(reason);
      continue;
    }

    // ---- 落地：splice(startIdx, endIdx-startIdx+1, seq)（surface.ts:576）----
    //
    // 这一行就是「遮蔽」的全部实现：被遮蔽节点从 nodes 里消失，新节点占据
    // 区间起点；后续 replace 的 startSeq/endSeq 只能命中**仍在表面上**的节点。
    result.nodes.erase(result.nodes.begin() + static_cast<std::ptrdiff_t>(start_idx),
                       result.nodes.begin() + static_cast<std::ptrdiff_t>(end_idx) + 1);
    result.node_indices.erase(result.node_indices.begin() + static_cast<std::ptrdiff_t>(start_idx),
                              result.node_indices.begin() + static_cast<std::ptrdiff_t>(end_idx) + 1);
    result.nodes.insert(result.nodes.begin() + static_cast<std::ptrdiff_t>(start_idx), seq);
    result.node_indices.insert(result.node_indices.begin() + static_cast<std::ptrdiff_t>(start_idx),
                               index);
    SurfaceReplace replacement;
    replacement.seq = seq;
    replacement.start = op.start_seq;
    replacement.end = op.end_seq;
    replacement.shadowed_seqs = shadowed;
    result.replacements.push_back(std::move(replacement));
  }

  *out = std::move(result);
  return Status();
}

Status FoldSurface(const std::vector<Json>& events, SurfaceFoldResult* out) {
  return FoldSurface(events, SurfaceFoldOptions{}, out);
}

}  // namespace dsh