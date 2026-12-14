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
  std::printf("[1] compaction namespace 已注册且字段名逐字照抄原版（camelCase）\n");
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
    const Expect expected[] = {
        {"thresholdRatio", "number"},      {"headroomTokens", "number"},
        {"retainRatio", "number"},         {"retainTokens", "string"},
        {"maxTokens", "string"},           {"compactionRetries", "number"},
        {"maxOverflowRetries", "number"},  {"auto", "boolean"},
        {"summarizationProvider", "string"},
        {"summarizationModel", "string"},
    };
    int found = 0;
    for (const Expect& e : expected) {
      const Json* field = dict->find(e.key);
      const bool ok = field != nullptr && field->get_string("type") == e.type;
      Check(ok, std::string("字段 ") + e.key + " 存在且 type=" + e.type);
      if (ok) ++found;
    }
    Check(found == 10, "10 个字段全部就位（实测 " + std::to_string(found) + "）");
    // 未知字段名（snake_case）不得存在
    Check(dict->find("threshold_ratio") == nullptr,
          "不存在 snake_case 别名（跟原版，不跟内核自创 ns）");
    Check(dict->find("modelPolicies") == nullptr,
          "modelPolicies 不暴露（D4：单路由内核没有可对照的 target 集合）");
  }

  std::printf("\n[2] 默认值 = 原版缺省（0.8 / 65536 / 0.16 / 65536 / 1 / 1 / true）\n");
  Check(view->value.is_object(), "value 是对象（下面逐字段读）");
  Check(view->value.find("thresholdRatio") != nullptr &&
            view->value.find("thresholdRatio")->as_double(0) == 0.8,
        "thresholdRatio 默认 0.8（config.ts:20）");
  Check(view->value.find("headroomTokens") != nullptr &&
            view->value.find("headroomTokens")->as_int64(0) == 65536,
        "headroomTokens 默认 65536（config.ts:75）");
  Check(view->value.find("retainRatio") != nullptr &&
            view->value.find("retainRatio")->as_double(0) == 0.16,
        "retainRatio 默认 0.16（config.ts:23）");
  Check(view->value.find("retainTokens") != nullptr &&
            view->value.find("retainTokens")->as_string() == "",
        "retainTokens 默认空串 = 未设置（D5）");
  Check(view->value.find("maxTokens") != nullptr &&
            view->value.find("maxTokens")->as_string() == "",
        "maxTokens 默认空串 = 跟随 headroomTokens（D5）");
  Check(view->value.find("compactionRetries") != nullptr &&
            view->value.find("compactionRetries")->as_int64(0) == 1,
        "compactionRetries 默认 1（config.ts:105）");
  Check(view->value.find("maxOverflowRetries") != nullptr &&
            view->value.find("maxOverflowRetries")->as_int64(0) == 1,
        "maxOverflowRetries 默认 1（config.ts:106）");
  Check(view->value.find("auto") != nullptr && view->value.find("auto")->as_bool(false),
        "auto 默认 true（config.ts:108）");

  std::printf("\n[3] 设置层的 value 直接喂给策略解析（不需要二次映射）\n");
  dsh::CompactPolicy policy;
  const Status parsed = dsh::ResolveCompactPolicy(view->value, &policy);
  Check(parsed.ok(), "ResolveCompactPolicy(settings value) 成功");
  if (!parsed.ok()) std::printf("      msg=%s\n", parsed.message().c_str());
  Check(parsed.ok() && policy.threshold_ratio == 0.8 && policy.headroom_tokens == 65536 &&
            policy.retain_ratio.has_value() && *policy.retain_ratio == 0.16 &&
            !policy.retain_tokens.has_value() && policy.max_tokens == 65536 &&
            policy.auto_compaction,
        "解析结果 = 原版缺省（含 maxTokens 回落到 headroom 65536）");
  // 阈值口径（task-81 决策 1：O 取 max_output 8192）
  dsh::CompactSpec spec;
  const Status resolved = dsh::ResolveCompactSpec(policy, 128000, 8192, "p/m", &spec);
  Check(resolved.ok() && spec.threshold_tokens == 54272 && spec.retain_tokens == 19169,
        "W=128000/O=8192 -> threshold 54272 / retain 19169");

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
    dsh::CompactSpec overridden_spec;
    Check(reparse.ok() &&
              dsh::ResolveCompactSpec(overridden, 128000, 8192, "p/m", &overridden_spec).ok() &&
              overridden_spec.threshold_tokens ==
                  static_cast<std::int64_t>(std::floor(128000 * 0.5)) &&
              overridden_spec.threshold_tokens == 64000,
          "覆盖后阈值 = min(W*0.5, W-O-1024) = 64000");
  }

  std::printf("\n=== checks: %d, failures: %d ===\n", g_checks, g_failures);
  return g_failures == 0 ? 0 : 1;
}
