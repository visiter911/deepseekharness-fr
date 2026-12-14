// SPDX-License-Identifier: Apache-2.0
// src/actioncards/types.cc —— 四个数据型的 wire 序列化与 status 词表。
//
// 逐字段对拍原版：
//   * ActionCardProposal ...... types.ts:12-24
//   * ActionCardDecision ...... types.ts:31-37
//   * ActionCardView .......... types.ts:40-43
//   * ActionCardResult ........ types.ts:51-55
//                              + lib/typert.remote-client.js:15-31 的 result oneOf
//
// 键序与原版对象字面量一致（协议里键序无关，但便于对拍）。
#include "dsh/actioncards/types.h"

namespace dsh {
namespace actioncards {

const char* ResultStatusName(ResultStatus status) {
  switch (status) {
    case ResultStatus::kAccepted: return "accepted";
    case ResultStatus::kSettled: return "settled";
    case ResultStatus::kRefused: return "refused";
    case ResultStatus::kUnconfirmed: return "unconfirmed";
  }
  return "refused";
}

Json DecisionToJson(const Decision& decision) {
  JsonObject obj;
  obj.emplace_back("callId", Json(decision.call_id));
  obj.emplace_back("action", Json(decision.action));
  obj.emplace_back("phase", Json(decision.phase));
  // types.ts:36 `readonly data?: ActionCardFields | undefined`：有值才展开。
  if (decision.data.has_value()) {
    obj.emplace_back("data", decision.data.value());
  }
  return Json(JsonObject(std::move(obj)));
}

Json ProposalToJson(const Proposal& proposal) {
  JsonObject obj;
  obj.emplace_back("callId", Json(proposal.call_id));
  obj.emplace_back("turn", Json(proposal.turn));
  obj.emplace_back("action", Json(proposal.action));
  obj.emplace_back("title", Json(proposal.title));
  obj.emplace_back("brief", Json(proposal.brief));
  obj.emplace_back("details", proposal.details);
  return Json(JsonObject(std::move(obj)));
}

Json ViewToJson(const View& view) {
  JsonObject proposals;
  for (const auto& kv : view.proposals) {
    proposals.emplace_back(kv.first, ProposalToJson(kv.second));
  }
  JsonObject decisions;
  for (const auto& kv : view.decisions) {
    decisions.emplace_back(kv.first, DecisionToJson(kv.second));
  }
  JsonObject obj;
  obj.emplace_back("proposals", Json(JsonObject(std::move(proposals))));
  obj.emplace_back("decisions", Json(JsonObject(std::move(decisions))));
  return Json(JsonObject(std::move(obj)));
}

Json ResultToJson(const Result& result) {
  JsonObject obj;
  obj.emplace_back("status", Json(std::string(ResultStatusName(result.status))));
  switch (result.status) {
    case ResultStatus::kAccepted:
      break;
    case ResultStatus::kSettled:
      // 原版 {status:'settled', decision}：decision 是必填键（schema 里非 optional）。
      obj.emplace_back("decision", result.decision.has_value()
                                      ? DecisionToJson(result.decision.value())
                                      : Json(JsonObject{}));
      break;
    case ResultStatus::kRefused:
    case ResultStatus::kUnconfirmed:
      obj.emplace_back("reason", Json(result.reason));
      break;
  }
  return Json(JsonObject(std::move(obj)));
}

}  // namespace actioncards
}  // namespace dsh
