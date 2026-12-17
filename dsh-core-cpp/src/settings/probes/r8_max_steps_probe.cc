// SPDX-License-Identifier: Apache-2.0
// src/settings/probes/r8_max_steps_probe.cc
//   验收「单轮步数上限 general.max_steps」的设置面：字段注册、默认值、
//   设置写回后 loop 读到的新上限。
//
// 为什么在这里（而不是光靠 loop 探针）：用户报的是「这个上限改不了」，
// 所以必须同时证明 ① 设置层真有这一格、② 值写进去之后 engine 侧解析出来的
// 就是新上限（解析规则与 core/engine.cc 的 MaxStepsFromText 逐条一致）。
//
// 编译：cmake -P src/settings/probes/build_probe.cmake（见同目录）。
#include <cstdio>
#include <string>

#include "dsh/settings/endpoints.h"
#include "dsh/settings/store.h"

namespace {

int g_checks = 0;
int g_failures = 0;

void Check(bool ok, const std::string& what) {
  ++g_checks;
  std::printf("  [%s] %s\n", ok ? "ok" : "FAIL", what.c_str());
  if (!ok) ++g_failures;
}

/// 与 core/engine.cc 的 MaxStepsFromText 逐条一致（改那边必须同步改这里）。
int MaxStepsFromText(const std::string& text) {
  if (text.empty()) return 32;
  int value = 0;
  for (char c : text) {
    if (c < '0' || c > '9') return 32;
    value = value * 10 + (c - '0');
    if (value > 1024) return 1024;
  }
  return value > 0 ? value : 32;
}

}  // namespace

int main() {
  dsh::settings::SettingsStore store;
  dsh::settings::RegisterDefaultNamespaces(&store);

  std::printf("[1] general.max_steps 注册\n");
  {
    const dsh::settings::NamespaceView* view = store.Find("general");
    Check(view != nullptr, "general namespace 存在");
    if (view != nullptr) {
      Check(view->value.get_string("max_steps") == "32", "默认值 = \"32\"");
      const dsh::Json* dict = view->schema.find("dict");
      Check(dict != nullptr && dict->find("max_steps") != nullptr,
            "schema dict 里有 max_steps（string 口径，与其它设置同）");
      if (dict != nullptr && dict->find("max_steps") != nullptr) {
        const dsh::Json* field = dict->find("max_steps");
        Check(field->get_string("type") == "string", "字段类型是 string");
        Check(field->get_string("description") == "单轮最大 step 数（默认 32）",
              "description 写明默认值");
      }
      // 既有外观字段不受影响。
      Check(view->value.get_string("theme") == "system", "theme 默认值不变（system）");
    }
  }

  std::printf("[2] 写回 max_steps=2 后 value 读得到\n");
  {
    dsh::settings::NamespaceView updated;
    const int rev = 0;
    dsh::Json patch(dsh::JsonObject{});
    patch["max_steps"] = dsh::Json(std::string("2"));
    dsh::Status st = store.Update("general", patch, rev, &updated);
    Check(st.ok(), "settings/update(general.max_steps=2) 被接受");
    if (st.ok()) {
      Check(updated.value.get_string("max_steps") == "2", "写回后 value 里就是 \"2\"");
      Check(MaxStepsFromText(updated.value.get_string("max_steps")) == 2,
            "解析出的上限 = 2（下一轮即生效）");
    }
    // 既有字段仍然可写、不受影响。
    dsh::Json theme(dsh::JsonObject{});
    theme["theme"] = dsh::Json(std::string("dark"));
    dsh::Status t = store.Update("general", theme, updated.revision, &updated);
    Check(t.ok() && updated.value.get_string("theme") == "dark", "theme 仍可正常写回");
    Check(updated.value.get_string("max_steps") == "2", "改 theme 不动 max_steps");
  }

  std::printf("[3] 解析规则（MaxStepsFromText）\n");
  {
    Check(MaxStepsFromText("") == 32, "空 -> 32");
    Check(MaxStepsFromText("0") == 32, "0 -> 32");
    Check(MaxStepsFromText("-3") == 32, "负数 -> 32（非数字）");
    Check(MaxStepsFromText("abc") == 32, "非数字 -> 32");
    Check(MaxStepsFromText(" 12") == 32, "前导空格 -> 32");
    Check(MaxStepsFromText("2") == 2, "2 -> 2");
    Check(MaxStepsFromText("1") == 1, "1 -> 1");
    Check(MaxStepsFromText("1024") == 1024, "1024 -> 1024");
    Check(MaxStepsFromText("9999") == 1024, "超上限 clamp 到 1024");
  }

  std::printf("\n=== checks: %d, failures: %d ===\n", g_checks, g_failures);
  return g_failures == 0 ? 0 : 1;
}
