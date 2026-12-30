// compaction 设置项自测：验证 settings namespace 的字段名/默认值/schema 形状，
// 以及 ResolveCompactPolicy 能直接吃设置层的 value。
//
// 为什么单独一个探针（而不是并进 compaction_probe）：那个探针只链接
// dsh_session + dsh_foundation，用「能这样链起来」证明压缩逻辑是纯函数层；
// 这个探针要链接 dsh_settings，属于设置面的事，混进去会破坏上面的论证。
#include <cstdio>
#include <string>
#include <vector>

#include "dsh/core/json.h"
#include "dsh/session/compaction.h"
#include "dsh/settings/endpoints.h"
#include "dsh/settings/store.h"

namespace {

using dsh::Json;
using dsh::JsonArray;
using dsh::JsonObject;
using dsh::Status;

int g_failures = 0;
int g_checks = 0;

void Check(bool ok, const std::string& what) {
  ++g_checks;
  std::printf("  [%s] %s\n", ok ? "ok" : "FAIL", what.c_str());
  if (!ok) ++g_failures;
}

const dsh::settings::NamespaceView* FindNs(const dsh::settings::SettingsStore& store,
                                           const std::string& ns) {
  return store.Find(ns);
}

}  // namespace

int main() {
  std::printf("[1] compaction namespace 已注册且字段名逐字照抄原版 0.4（camelCase）\n");
  dsh::settings::SettingsStore store(".");
  dsh::settings::RegisterDefaultNamespaces(&store);
  const dsh::settings::NamespaceView* view = FindNs(store, "compaction");
  Check(view != nullptr, "compaction namespace 已注册");
  if (view == nullptr) {
    std::printf("\n=== checks: %d, failures: %d ===\n", g_checks, g_failures);
    return 1;
  }
  // schema 形状：{type:'object', dict:{...}}
  Check(view->schema.get_string("type") == "object", "schema 顶层 type=object");
  const Json* dict = view->schema.find("dict");
  Check(dict != nullptr && dict->is_object(), "schema 有 dict");
  if (dict != nullptr) {
    struct Expect {
      const char* key;
      const char* type;
    };
    // config.ts:44-63 POLICY_CONFIG_KEYS + auto（modelPolicies 不暴露，见 D4）。
    const Expect expected[] = {
        {"thresholdRatio", "number"},        {"headroomTokens", "number"},
        {"retainTail", "boolean"},           {"retainRatio", "number"},
        {"retainTokens", "string"},          {"quoteRatio", "number"},
        {"quoteTokens", "number"},           {"quoteBeforeSummary", "boolean"},
        {"includeFailedToolCalls", "boolean"},
        {"summarizationProvider", "string"}, {"summarizationModel", "string"},
        {"maxTokens", "string"},             {"minSummaryTokens", "number"},
        {"maxSummaryOmissions", "number"},   {"summaryToolResultLimits", "object"},
        {"maxPressureFailures", "number"},   {"maxOverflowRetries", "number"},
        {"auto", "boolean"},
    };
    int found = 0;
    for (const Expect& e : expected) {
      const Json* field = dict->find(e.key);
      const bool ok = field != nullptr && field->get_string("type") == e.type;
      Check(ok, std::string("字段 ") + e.key + " 存在且 type=" + e.type);
      if (ok) ++found;
    }
    const int total = static_cast<int>(sizeof(expected) / sizeof(expected[0]));
    Check(found == total, std::to_string(total) + " 个字段全部就位（实测 " +
                              std::to_string(found) + "）");
    // 0.4 删除的旧键不得再注册
    Check(dict->find("compactionRetries") == nullptr,
          "compactionRetries 已删除（0.4.0-alpha.1）");
    // 未知字段名（snake_case）不得存在
    Check(dict->find("threshold_ratio") == nullptr,
          "不存在 snake_case 别名（跟原版，不跟内核自创 ns）");
    Check(dict->find("modelPolicies") == nullptr,
          "modelPolicies 不暴露（D4：单路由内核没有可对照的 target 集合）");
    // 嵌套对象 summaryToolResultLimits：三个整数子字段 + 默认值
    const Json* limits = dict->find("summaryToolResultLimits");
    const Json* limits_dict = limits != nullptr ? limits->find("dict") : nullptr;
    Check(limits_dict != nullptr && limits_dict->is_object(),
          "summaryToolResultLimits 是嵌套对象（dict）");
    if (limits_dict != nullptr) {
      struct LimitExpect {
        const char* key;
        double def;
      };
      const LimitExpect lx[] = {
          {"thresholdChars", 2048}, {"headChars", 1536}, {"tailChars", 448}};
      for (const LimitExpect& e : lx) {
        const Json* f = limits_dict->find(e.key);
        Check(f != nullptr && f->get_string("type") == "number" &&
                  f->find("default") != nullptr &&
                  f->find("default")->as_double(0) == e.def,
              std::string("summaryToolResultLimits.") + e.key +
                  " 是 number 且默认 " + std::to_string(static_cast<int>(e.def)));
      }
      Check(limits_dict->object().size() == 3,
            "summaryToolResultLimits 只有三个子字段");
    }
    // 依赖上下文的默认值留在 schema 的 default 里（不进 value，见 endpoints.cc 注释）
    const Json* rr_field = dict->find("retainRatio");
    Check(rr_field != nullptr && rr_field->find("default") != nullptr &&
              rr_field->find("default")->as_double(0) == 0.16,
          "retainRatio schema default = 0.16（config.ts:24）");
    const Json* ms_field = dict->find("minSummaryTokens");
    Check(ms_field != nullptr && ms_field->find("default") != nullptr &&
              ms_field->find("default")->as_double(0) == 16384,
          "minSummaryTokens schema default = 16384（config.ts:32）");
  }

  std::printf("\n[2] 默认值 = 原版 0.4 缺省（value 层）\n");
  Check(view->value.is_object(), "value 是对象（下面逐字段读）");
  Check(view->value.find("thresholdRatio") != nullptr &&
            view->value.find("thresholdRatio")->as_double(0) == 0.8,
        "thresholdRatio 默认 0.8（config.ts:21）");
  Check(view->value.find("headroomTokens") != nullptr &&
            view->value.find("headroomTokens")->as_int64(0) == 65536,
        "headroomTokens 默认 65536（config.ts:102）");
  Check(view->value.find("retainTail") != nullptr &&
            view->value.find("retainTail")->as_bool(true) == false,
        "retainTail 默认 false（config.ts:106，0.4 引用态）");
  Check(view->value.find("retainRatio") == nullptr,
        "retainRatio 不在 value 缺省里（未设置 -> 解析侧继承 0.16）");
  Check(view->value.find("retainTokens") != nullptr &&
            view->value.find("retainTokens")->as_string() == "",
        "retainTokens 默认空串 = 未设置（D5）");
  Check(view->value.find("quoteRatio") != nullptr &&
            view->value.find("quoteRatio")->as_double(0) == 0.16,
        "quoteRatio 默认 0.16（config.ts:27）");
  Check(view->value.find("quoteTokens") != nullptr &&
            view->value.find("quoteTokens")->as_int64(0) == 32768,
        "quoteTokens 默认 32768（config.ts:30）");
  Check(view->value.find("quoteBeforeSummary") != nullptr &&
            view->value.find("quoteBeforeSummary")->as_bool(true) == false,
        "quoteBeforeSummary 默认 false（config.ts:149）");
  Check(view->value.find("includeFailedToolCalls") != nullptr &&
            view->value.find("includeFailedToolCalls")->as_bool(true) == false,
        "includeFailedToolCalls 默认 false（config.ts:150）");
  Check(view->value.find("maxTokens") != nullptr &&
            view->value.find("maxTokens")->as_string() == "",
        "maxTokens 默认空串 = 跟随 headroomTokens（D5）");
  Check(view->value.find("minSummaryTokens") == nullptr,
        "minSummaryTokens 不在 value 缺省里（未设置 -> min(16384, maxTokens)）");
  Check(view->value.find("maxSummaryOmissions") != nullptr &&
            view->value.find("maxSummaryOmissions")->as_int64(0) == 3,
        "maxSummaryOmissions 默认 3（config.ts:155）");
  Check(view->value.find("maxPressureFailures") != nullptr &&
            view->value.find("maxPressureFailures")->as_int64(0) == 3,
        "maxPressureFailures 默认 3（config.ts:157）");
  Check(view->value.find("maxOverflowRetries") != nullptr &&
            view->value.find("maxOverflowRetries")->as_int64(0) == 1,
        "maxOverflowRetries 默认 1（config.ts:158）");
  Check(view->value.find("auto") != nullptr && view->value.find("auto")->as_bool(false),
        "auto 默认 true（config.ts:160）");
  Check(view->value.find("compactionRetries") == nullptr,
        "compactionRetries 不在 value 里");
  {
    const Json* limits = view->value.find("summaryToolResultLimits");
    Check(limits != nullptr && limits->is_object(), "summaryToolResultLimits 默认是对象");
    if (limits != nullptr && limits->is_object()) {
      Check(limits->find("thresholdChars") != nullptr &&
                limits->find("thresholdChars")->as_int64(0) == 2048 &&
                limits->find("headChars") != nullptr &&
                limits->find("headChars")->as_int64(0) == 1536 &&
                limits->find("tailChars") != nullptr &&
                limits->find("tailChars")->as_int64(0) == 448,
            "summaryToolResultLimits 默认 2048 / 1536 / 448（config.ts:33）");
    }
  }

  std::printf("\n[3] 设置层的 value 直接喂给策略解析（不需要二次映射）\n");
  dsh::CompactPolicy policy;
  const Status parsed = dsh::ResolveCompactPolicy(view->value, &policy);
  Check(parsed.ok(), "ResolveCompactPolicy(settings value) 成功");
  if (!parsed.ok()) std::printf("      msg=%s\n", parsed.message().c_str());
  Check(parsed.ok() && policy.threshold_ratio == 0.8 && policy.headroom_tokens == 65536 &&
            !policy.retain_tail && policy.retain_ratio.has_value() &&
            *policy.retain_ratio == 0.16 && !policy.retain_tokens.has_value() &&
            policy.quote_ratio == 0.16 && policy.quote_tokens == 32768 &&
            !policy.quote_before_summary && !policy.include_failed_tool_calls &&
            policy.max_tokens == 65536 && policy.min_summary_tokens == 16384 &&
            policy.max_summary_omissions == 3 &&
            policy.summary_tool_threshold_chars == 2048 &&
            policy.summary_tool_head_chars == 1536 &&
            policy.summary_tool_tail_chars == 448 &&
            policy.max_pressure_failures == 3 && policy.max_overflow_retries == 1 &&
            policy.auto_compaction,
        "解析结果 = 原版 0.4 缺省（maxTokens 回落 65536、retainRatio 继承 0.16、"
        "minSummaryTokens 16384、quote 0.16/32768、失败阈值 3）");
  // 阈值口径（task-81 决策 1：O 取 max_output 8192）
  dsh::CompactSpec spec;
  const Status resolved = dsh::ResolveCompactSpec(policy, 128000, 8192, "p/m", &spec);
  Check(resolved.ok() && spec.threshold_tokens == 54272 && spec.retain_tokens == 19169 &&
            !spec.retain_tail && spec.quote_tokens == 20480,
        "W=128000/O=8192 -> threshold 54272 / retain 19169（引用态不参与选择）/ "
        "quoteTokens=min(32768, floor(128000*0.16))=20480");

  std::printf("\n[4] 用户层覆盖生效（settings/update 的同一条路径）\n");
  {
    Json patch(JsonObject{});
    patch["thresholdRatio"] = Json(0.5);
    patch["headroomTokens"] = Json(static_cast<std::int64_t>(1024));
    dsh::settings::NamespaceView updated;
    const Status status = store.Update("compaction", patch, dsh::settings::kAnyRevision, &updated);
    Check(status.ok(), "settings/update compaction 成功");
    dsh::CompactPolicy overridden;
    const Status reparse = dsh::ResolveCompactPolicy(updated.value, &overridden);
    Check(reparse.ok() && overridden.threshold_ratio == 0.5 &&
              overridden.headroom_tokens == 1024,
          "覆盖后解析到 0.5 / 1024");
    if (!reparse.ok()) std::printf("      msg=%s\n", reparse.message().c_str());
    dsh::CompactSpec overridden_spec;
    Check(reparse.ok() &&
              dsh::ResolveCompactSpec(overridden, 128000, 8192, "p/m", &overridden_spec).ok() &&
              overridden_spec.threshold_tokens == 64000,
          "覆盖后阈值 = min(W*0.5, W-O-1024) = 64000");
    // maxTokens 未设 -> 跟随 headroomTokens 1024；minSummaryTokens 未设 -> min(16384, 1024)
    Check(reparse.ok() && overridden.max_tokens == 1024 &&
              overridden.min_summary_tokens == 1024,
          "headroomTokens=1024 时 maxTokens 跟随 1024、minSummaryTokens 默认降到 1024（原版动态默认）");
  }

  std::printf("\n[5] 0.4 retainTail：retainTokens 与 retainRatio 互斥；只有 retainTail=true 才校验\n");
  {
    Json patch(JsonObject{});
    patch["thresholdRatio"] = Json(0.8);
    patch["headroomTokens"] = Json(static_cast<std::int64_t>(65536));
    patch["retainTail"] = Json(true);
    patch["retainTokens"] = Json(std::string("4096"));
    dsh::settings::NamespaceView updated;
    Check(store.Update("compaction", patch, dsh::settings::kAnyRevision, &updated).ok(),
          "settings/update retainTail=true + retainTokens=\"4096\" 成功（retainRatio 缺省未设）");
    dsh::CompactPolicy p;
    const Status s = dsh::ResolveCompactPolicy(updated.value, &p);
    Check(s.ok() && p.retain_tail && p.retain_tokens.has_value() && *p.retain_tokens == 4096 &&
              !p.retain_ratio.has_value(),
          "retainTail=true + retainTokens 解析成功（缺省 retainRatio 不落进 value，不误报互斥）");
    if (!s.ok()) std::printf("      msg=%s\n", s.message().c_str());
    dsh::CompactSpec sp;
    Check(s.ok() && dsh::ResolveCompactSpec(p, 128000, 8192, "p/m", &sp).ok() &&
              sp.retain_tail && sp.retain_tokens == 4096 && sp.quote_tokens == 0,
          "保留态：retainTokens=4096 生效、quoteTokens 归零（resolveQuoteTokens）");
    // 同时给 retainRatio 与 retainTokens -> 互斥报错
    Json both(JsonObject{});
    both["retainRatio"] = Json(0.2);
    both["retainTokens"] = Json(std::string("4096"));
    dsh::settings::NamespaceView v2;
    Check(store.Update("compaction", both, dsh::settings::kAnyRevision, &v2).ok(),
          "settings/update 两个 retention 字段（store 不拦，解析侧拦）");
    dsh::CompactPolicy p2;
    const Status s2 = dsh::ResolveCompactPolicy(v2.value, &p2);
    Check(!s2.ok() && s2.message().find("retainRatio and retainTokens are mutually exclusive") !=
                           std::string::npos,
          "retainRatio 与 retainTokens 同时设置被拒（config.ts:292-294）");
    // 清掉 retainTokens（空串 = 未设置）只留 retainRatio=0.2 -> 成功
    Json only_ratio(JsonObject{});
    only_ratio["retainTokens"] = Json(std::string(""));
    dsh::settings::NamespaceView v3;
    Check(store.Update("compaction", only_ratio, dsh::settings::kAnyRevision, &v3).ok(),
          "settings/update retainTokens 置空（= 未设置）");
    dsh::CompactPolicy p3;
    Check(dsh::ResolveCompactPolicy(v3.value, &p3).ok() && p3.retain_tail &&
              p3.retain_ratio.has_value() && *p3.retain_ratio == 0.2 && !p3.retain_tokens.has_value(),
          "retainTokens 空串 -> 只剩 retainRatio 0.2，解析成功");
    // retainTail=true 时 retainRatio 必须 < thresholdRatio
    Json low(JsonObject{});
    low["thresholdRatio"] = Json(0.1);
    dsh::settings::NamespaceView v4;
    Check(store.Update("compaction", low, dsh::settings::kAnyRevision, &v4).ok(),
          "settings/update thresholdRatio=0.1");
    dsh::CompactPolicy p4;
    const Status s4 = dsh::ResolveCompactPolicy(v4.value, &p4);
    Check(!s4.ok() &&
              s4.message().find("must be less than the resolved thresholdRatio") !=
                  std::string::npos,
          "retainTail=true 且 retainRatio 0.2 >= thresholdRatio 0.1 被拒（config.ts:301-312）");
    // 引用态（retainTail=false）下不校验 retention（config.ts:108 / 124 的 gating）
    Json quote_only(JsonObject{});
    quote_only["retainTail"] = Json(false);
    dsh::settings::NamespaceView v5;
    Check(store.Update("compaction", quote_only, dsh::settings::kAnyRevision, &v5).ok(),
          "settings/update retainTail=false（回到引用态）");
    dsh::CompactPolicy p5;
    const Status s5 = dsh::ResolveCompactPolicy(v5.value, &p5);
    Check(s5.ok() && !p5.retain_tail,
          "引用态下 retainRatio=0.2 / thresholdRatio=0.1 不参与校验（原版只在 retainTail 时校验）");
    if (!s5.ok()) std::printf("      msg=%s\n", s5.message().c_str());
  }

  std::printf("\n[6] 0.4 新增预算校验（summaryToolResultLimits / minSummaryTokens / 摘要路由对 / 旧键）\n");
  {
    Json reset(JsonObject{});
    dsh::settings::NamespaceView v0;
    store.Replace("compaction", reset, dsh::settings::kAnyRevision, &v0);
    dsh::CompactPolicy p0;
    Check(dsh::ResolveCompactPolicy(v0.value, &p0).ok(), "清空 user 层后默认值可解析");

    // summaryToolResultLimits: head + 39 + tail <= threshold
    Json bad_limits(JsonObject{});
    {
      JsonObject l;
      l.emplace_back("thresholdChars", Json(static_cast<std::int64_t>(100)));
      l.emplace_back("headChars", Json(static_cast<std::int64_t>(100)));
      l.emplace_back("tailChars", Json(static_cast<std::int64_t>(0)));
      bad_limits["summaryToolResultLimits"] = Json(std::move(l));
    }
    dsh::settings::NamespaceView v1;
    Check(store.Update("compaction", bad_limits, dsh::settings::kAnyRevision, &v1).ok(),
          "settings/update summaryToolResultLimits{100,100,0} 成功（store 不校验）");
    dsh::CompactPolicy p1;
    const Status s1 = dsh::ResolveCompactPolicy(v1.value, &p1);
    Check(!s1.ok() && s1.message().find("thresholdChars") != std::string::npos,
          "headChars(100)+39+tailChars(0) > thresholdChars(100) 被拒（config.ts:464-472）");
    // 未知子键
    Json bad_key(JsonObject{});
    {
      JsonObject l;
      l.emplace_back("thresholdChars", Json(static_cast<std::int64_t>(2048)));
      l.emplace_back("headChars", Json(static_cast<std::int64_t>(1536)));
      l.emplace_back("tailChars", Json(static_cast<std::int64_t>(448)));
      l.emplace_back("extraChars", Json(static_cast<std::int64_t>(1)));
      bad_key["summaryToolResultLimits"] = Json(std::move(l));
    }
    dsh::settings::NamespaceView v2;
    Check(store.Update("compaction", bad_key, dsh::settings::kAnyRevision, &v2).ok(),
          "settings/update 带未知子键的 summaryToolResultLimits 成功");
    dsh::CompactPolicy p2;
    const Status s2 = dsh::ResolveCompactPolicy(v2.value, &p2);
    Check(!s2.ok() && s2.message().find("unknown key \"extraChars\"") != std::string::npos,
          "summaryToolResultLimits 未知子键报错");
    // 合法边界：head + 39 + tail == threshold 恰好通过
    Json edge(JsonObject{});
    {
      JsonObject l;
      l.emplace_back("thresholdChars", Json(static_cast<std::int64_t>(139)));
      l.emplace_back("headChars", Json(static_cast<std::int64_t>(100)));
      l.emplace_back("tailChars", Json(static_cast<std::int64_t>(0)));
      edge["summaryToolResultLimits"] = Json(std::move(l));
    }
    dsh::settings::NamespaceView v3;
    Check(store.Update("compaction", edge, dsh::settings::kAnyRevision, &v3).ok(),
          "settings/update 边界 summaryToolResultLimits{139,100,0} 成功");
    dsh::CompactPolicy p3;
    Check(dsh::ResolveCompactPolicy(v3.value, &p3).ok() &&
              p3.summary_tool_threshold_chars == 139 && p3.summary_tool_head_chars == 100 &&
              p3.summary_tool_tail_chars == 0,
          "head(100)+39+tail(0) == threshold(139) 恰好通过（must be at most）");

    // minSummaryTokens：未设时 min(16384, maxTokens)；显式值不得大于 maxTokens
    Json max_small(JsonObject{});
    max_small["maxTokens"] = Json(std::string("8192"));
    dsh::settings::NamespaceView v4;
    Check(store.Update("compaction", max_small, dsh::settings::kAnyRevision, &v4).ok(),
          "settings/update maxTokens=\"8192\" 成功");
    dsh::CompactPolicy p4;
    Check(dsh::ResolveCompactPolicy(v4.value, &p4).ok() && p4.max_tokens == 8192 &&
              p4.min_summary_tokens == 8192,
          "maxTokens=8192 且 minSummaryTokens 未设 -> 默认 min(16384, 8192)=8192（config.ts:329-337）");
    Json min_too_big(JsonObject{});
    min_too_big["minSummaryTokens"] = Json(static_cast<std::int64_t>(16384));
    dsh::settings::NamespaceView v5;
    Check(store.Update("compaction", min_too_big, dsh::settings::kAnyRevision, &v5).ok(),
          "settings/update minSummaryTokens=16384 成功");
    dsh::CompactPolicy p5;
    const Status s5 = dsh::ResolveCompactPolicy(v5.value, &p5);
    Check(!s5.ok() && s5.message().find("must not exceed maxTokens") != std::string::npos,
          "minSummaryTokens(16384) > maxTokens(8192) 被拒（config.ts:331-335）");

    // 摘要路由对：必须同空或同非空
    // 先把上一段的 maxTokens=8192 / minSummaryTokens=16384 清掉（否则解析先卡在超限上）。
    {
      Json clean(JsonObject{});
      dsh::settings::NamespaceView vc;
      store.Replace("compaction", clean, dsh::settings::kAnyRevision, &vc);
    }
    Json pair_half(JsonObject{});
    pair_half["summarizationProvider"] = Json(std::string("provider-x"));
    dsh::settings::NamespaceView v6;
    Check(store.Update("compaction", pair_half, dsh::settings::kAnyRevision, &v6).ok(),
          "settings/update 只设 summarizationProvider 成功（store 不校验）");
    dsh::CompactPolicy p6;
    const Status s6 = dsh::ResolveCompactPolicy(v6.value, &p6);
    Check(!s6.ok() && s6.message().find("must be set together") != std::string::npos,
          "只设 summarizationProvider 被拒（config.ts:307-327）");
    Json pair_full(JsonObject{});
    pair_full["summarizationProvider"] = Json(std::string("provider-x"));
    pair_full["summarizationModel"] = Json(std::string("model-y"));
    dsh::settings::NamespaceView v7;
    Check(store.Update("compaction", pair_full, dsh::settings::kAnyRevision, &v7).ok(),
          "settings/update provider/model 成对设置成功");
    dsh::CompactPolicy p7;
    Check(dsh::ResolveCompactPolicy(v7.value, &p7).ok() &&
              p7.summarization_provider == "provider-x" &&
              p7.summarization_model == "model-y",
          "provider/model 成对设置解析成功");

    // 0.4 删除的 compactionRetries：留在 user 层会被 unknown key 拒掉
    Json legacy(JsonObject{});
    legacy["compactionRetries"] = Json(static_cast<std::int64_t>(1));
    dsh::settings::NamespaceView v8;
    Check(store.Update("compaction", legacy, dsh::settings::kAnyRevision, &v8).ok(),
          "settings/update 旧 compactionRetries 成功（store 不校验）");
    dsh::CompactPolicy p8;
    const Status s8 = dsh::ResolveCompactPolicy(v8.value, &p8);
    Check(!s8.ok() && s8.message().find("unknown key \"compactionRetries\"") != std::string::npos,
          "旧 compactionRetries 留在配置里被 unknown key 拒掉（不再静默生效）");
  }

  std::printf("\n=== checks: %d, failures: %d ===\n", g_checks, g_failures);
  return g_failures == 0 ? 0 : 1;
}
