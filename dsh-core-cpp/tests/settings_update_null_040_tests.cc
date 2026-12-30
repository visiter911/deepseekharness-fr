// SPDX-License-Identifier: Apache-2.0
// tests/settings_update_null_040_tests.cc -- settings 三种写法的契约（update / mutate）。
//
// 上游契约（packages/api/settings-controller/README.zh.md）：
//   "settings.update、settings.replace 与 settings.mutate 暴露 settings 服务的三种写入操作"
//   * settings.update  = 浅合并（merge 一层）—— 它**不负责** unset；
//   * settings.mutate  = op 数组（{op:'set'|'unset', path, value?}），unset 才是删键；
//
// 本文件钉住这两条：
//   1) update 写值生效、且 update 传 null 只把 null 留在 user 层（不是 unset）；
//   2) mutate 的 {op:'unset'} 真的把键删掉，value 回到 defaults。
//
// 为什么重要：Flutter 的 SettingsData.saveMany 曾用 update+null 做 unset（w10 复审发现的 bug），
// 现在改成 mutate 的 op 数组。这两条契约必须在内核侧钉死，否则同样的错会再犯。

#include <cstdint>
#include <sstream>
#include <string>
#include <type_traits>

#include "dsh/core/json.h"
#include "dsh/core/status.h"
#include "dsh/settings/store.h"

namespace dsh_test {
bool Register(const char* name, void (*fn)());
void Expect(bool ok, const char* file, int line, const char* what,
            const std::string& expected, const std::string& actual);
}

namespace {
template <typename T>
std::string Str(const T& v) {
  if constexpr (std::is_same_v<T, bool>) {
    return v ? "true" : "false";
  } else if constexpr (std::is_enum_v<T>) {
    return std::to_string(static_cast<long long>(
        static_cast<std::underlying_type_t<T>>(v)));
  } else {
    std::ostringstream os;
    os << v;
    return os.str();
  }
}
}

#define RUN_TEST(name)                                            \
  void name();                                                    \
  struct Reg_##name {                                             \
    Reg_##name() { ::dsh_test::Register(#name, &name); }           \
  } reg_##name;                                                   \
  void name()
#define EXPECT_TRUE(cond)                                         \
  ::dsh_test::Expect((cond), __FILE__, __LINE__, #cond, "true", "false")
#define EXPECT_EQ(actual, expected)                               \
  ::dsh_test::Expect((actual) == (expected), __FILE__, __LINE__, \
                   #actual " == " #expected, Str(expected),       \
                   Str(actual))

namespace {

/// 一个已注册的最小 namespace：默认 reasoningEffort='' / model='automatic'。
void RegisterMinimal(dsh::settings::SettingsStore* store) {
  dsh::JsonObject dict;
  {
    dsh::JsonObject f;
    f.emplace_back("type", dsh::Json(std::string("string")));
    dict.emplace_back("reasoningEffort", dsh::Json(std::move(f)));
  }
  {
    dsh::JsonObject f;
    f.emplace_back("type", dsh::Json(std::string("string")));
    dict.emplace_back("model", dsh::Json(std::move(f)));
  }
  dsh::JsonObject defaults;
  defaults.emplace_back("reasoningEffort", dsh::Json(std::string("")));
  defaults.emplace_back("model", dsh::Json(std::string("automatic")));
  store->Register("probe-ns", dsh::Json(std::move(dict)), dsh::Json(std::move(defaults)));
}

dsh::Json OneOp(const std::string& op, const std::string& key) {
  dsh::JsonObject path;
  dsh::JsonArray list;
  list.push_back(dsh::Json(key));
  dsh::JsonObject result;
  result.emplace_back("op", dsh::Json(op));
  result.emplace_back("path", dsh::Json(std::move(list)));
  return dsh::Json(std::move(result));
}

}  // namespace

// ---------------------------------------------------------------- update = merge

RUN_TEST(SettingsUpdate040_SetThenReadBack) {
  dsh::settings::SettingsStore store("");
  RegisterMinimal(&store);
  dsh::Json patch(dsh::JsonObject{});
  patch["reasoningEffort"] = dsh::Json(std::string("high"));
  dsh::settings::NamespaceView view;
  EXPECT_TRUE(store.Update("probe-ns", patch, -1, &view).ok());
  const dsh::Json* v = view.value.find("reasoningEffort");
  EXPECT_TRUE(v != nullptr);
  if (v != nullptr) EXPECT_EQ(v->as_string(), std::string("high"));
}

RUN_TEST(SettingsUpdate040_IsMergeAndDoesNotUnset) {
  // 上游 update 就是 merge 一层：它**不负责** unset。传 null 只是把 null 写进 user 层，
  // 不会删键、也不会恢复默认 —— 这正是不能用 update 做 unset 的原因（去 mutate）。
  dsh::settings::SettingsStore store("");
  RegisterMinimal(&store);
  {
    dsh::Json patch(dsh::JsonObject{});
    patch["reasoningEffort"] = dsh::Json(std::string("high"));
    dsh::settings::NamespaceView view;
    EXPECT_TRUE(store.Update("probe-ns", patch, -1, &view).ok());
  }
  {
    dsh::Json patch(dsh::JsonObject{});
    patch["reasoningEffort"] = dsh::Json();  // JSON null
    dsh::settings::NamespaceView view;
    EXPECT_TRUE(store.Update("probe-ns", patch, -1, &view).ok());
    const dsh::Json* v = view.value.find("reasoningEffort");
    EXPECT_TRUE(v != nullptr);
    // 契约：merge 把 null 原样留下 —— **不是**空串、也没回到默认。
    if (v != nullptr) EXPECT_TRUE(!v->is_string());
  }
}

// ---------------------------------------------------------------- mutate = unset

RUN_TEST(SettingsMutate040_UnsetRestoresDefault) {
  // 真正的 unset：先 update 写 high，再用 mutate 的 {op:'unset'} 删掉，value 回到默认空串。
  dsh::settings::SettingsStore store("");
  RegisterMinimal(&store);
  {
    dsh::Json patch(dsh::JsonObject{});
    patch["reasoningEffort"] = dsh::Json(std::string("high"));
    dsh::settings::NamespaceView view;
    EXPECT_TRUE(store.Update("probe-ns", patch, -1, &view).ok());
    const dsh::Json* v = view.value.find("reasoningEffort");
    if (v != nullptr) EXPECT_EQ(v->as_string(), std::string("high"));
  }
  {
    dsh::JsonArray ops;
    ops.push_back(OneOp("unset", "reasoningEffort"));
    dsh::settings::NamespaceView view;
    const dsh::Status st = store.Mutate("probe-ns", dsh::Json(std::move(ops)), -1, &view);
    EXPECT_TRUE(st.ok());
    const dsh::Json* v = view.value.find("reasoningEffort");
    // 回到默认：字符串且为空串（defaults 里的值）。
    EXPECT_TRUE(v != nullptr);
    if (v != nullptr) {
      EXPECT_TRUE(v->is_string());
      EXPECT_EQ(v->as_string(), std::string(""));
    }
    // user 层不再有这个键（mutate 的 unset 是**删键**，不是写 null）。
    const dsh::Json* user_value = view.user.find("reasoningEffort");
    EXPECT_TRUE(user_value == nullptr);
  }
}

RUN_TEST(SettingsMutate040_SetAndUnsetInOneCall) {
  // 一次 mutate 里混合 set + unset：这就是 Flutter saveMany 改成 mutate 后的真实形状。
  dsh::settings::SettingsStore store("");
  RegisterMinimal(&store);
  {
    dsh::Json patch(dsh::JsonObject{});
    patch["reasoningEffort"] = dsh::Json(std::string("low"));
    dsh::settings::NamespaceView view;
    EXPECT_TRUE(store.Update("probe-ns", patch, -1, &view).ok());
  }
  dsh::JsonArray ops;
  {
    dsh::JsonObject set_op;
    dsh::JsonArray path;
    path.push_back(dsh::Json(std::string("model")));
    set_op.emplace_back("op", dsh::Json(std::string("set")));
    set_op.emplace_back("path", dsh::Json(std::move(path)));
    set_op.emplace_back("value", dsh::Json(std::string("fixed")));
    ops.push_back(dsh::Json(std::move(set_op)));
  }
  ops.push_back(OneOp("unset", "reasoningEffort"));
  dsh::settings::NamespaceView view;
  EXPECT_TRUE(store.Mutate("probe-ns", dsh::Json(std::move(ops)), -1, &view).ok());
  // set 生效。
  const dsh::Json* m = view.value.find("model");
  EXPECT_TRUE(m != nullptr);
  if (m != nullptr) EXPECT_EQ(m->as_string(), std::string("fixed"));
  // unset 生效：回到默认空串，且 user 层无此键。
  const dsh::Json* e = view.value.find("reasoningEffort");
  EXPECT_TRUE(e != nullptr);
  if (e != nullptr) EXPECT_EQ(e->as_string(), std::string(""));
  EXPECT_TRUE(view.user.find("reasoningEffort") == nullptr);
}

RUN_TEST(SettingsMutate040_UnknownOpIsRejected) {
  dsh::settings::SettingsStore store("");
  RegisterMinimal(&store);
  dsh::JsonArray ops;
  ops.push_back(OneOp("bogus", "reasoningEffort"));
  dsh::settings::NamespaceView view;
  EXPECT_TRUE(!store.Mutate("probe-ns", dsh::Json(std::move(ops)), -1, &view).ok());
}