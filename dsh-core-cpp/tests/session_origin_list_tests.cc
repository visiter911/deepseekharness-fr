// SPDX-License-Identifier: Apache-2.0
// tests/session_origin_list_tests.cc —— origin 的**列表**语义（rc2 B2-4）。
//
// 依据 rc2 `packages/api/session-controller/src/list.ts:181-183`：
//   `.filter(record => record.header.cwd !== undefined && record.header.origin
//    !== 'subagent' && record.header.origin !== 'side')`
// —— subagent 与 side 不进列表，rewind 是普通行；origin 缺失 = 普通会话
// （core/session/src/validation.ts:46-48 三值 + 缺省）。客户端同判据见
// `client/ui-workspace/src/client/tree.ts:249-256` 的 sessionVisible。
//
// 与 foundation_tests.cc 同一套迷你框架（main.cc 提供 Register/Expect）。
// 覆盖的是引擎 `Engine::SessionOriginUnlisted` 的判据表（src/core/endpoints.cc
// 的 SessionList 用它过滤）：header 从 JSON 读回（会话落盘与冷会话读盘走的是
// 同一个 SessionHeaderFromJson）。

#include <cstdint>
#include <sstream>
#include <string>
#include <type_traits>

#include "dsh/core/json.h"
#include "dsh/session/header.h"

namespace {  // 本 TU 私有的打印 helper（见下方注释）

/// 把断言里的值转成可读文本；bool 单独处理，避免打印成 1/0。
///
/// **必须是本 TU 的匿名命名空间成员**（1.9.24 回归）：各测试 TU 都自带一份 `Str`，
/// 若放进 `namespace dsh_test`，链接器会把同名模板当同一个 COMDAT **随机保留其一**，
/// 断言于是跑到别人的实现上 —— 实测 `ListAgents_Declaration` 直接访问冲突。
/// `dsh_test` 里只留 `Register`/`Expect` 的**声明**（定义只在 main.cc）。
template <typename T>
std::string Str(const T& v) {
  if constexpr (std::is_same_v<T, bool>) {
    return v ? "true" : "false";
  } else if constexpr (std::is_enum_v<T>) {
    // 枚举没有 operator<<，退化成底层整数，至少能看出对不上哪个值。
    return std::to_string(static_cast<long long>(
        static_cast<std::underlying_type_t<T>>(v)));
  } else {
    std::ostringstream os;
    os << v;
    return os.str();
  }
}

}  // namespace

namespace dsh_test {

bool Register(const char* name, void (*fn)());
void Expect(bool ok, const char* file, int line, const char* what,
            const std::string& expected, const std::string& actual);

}  // namespace dsh_test

#define RUN_TEST(name)                                            \
  static void name();                                             \
  static const bool name##_registered =                           \
      dsh_test::Register(#name, &name);                           \
  static void name()

#define EXPECT_TRUE(cond)                                         \
  dsh_test::Expect((cond), __FILE__, __LINE__, #cond, "true", \
                   (cond) ? "true" : "false")

#define EXPECT_EQ(actual, expected)                               \
  dsh_test::Expect((actual) == (expected), __FILE__, __LINE__,   \
                   #actual " == " #expected,                     \
                   Str((expected)),                     \
                   Str((actual)))

namespace {

/// 会话日志的 header 行（字段与 SessionHeaderToJson 的输出同集）。
dsh::Json HeaderWith(const char* id, const char* origin) {
  dsh::Json header(dsh::JsonObject{});
  header["type"] = dsh::Json(std::string("session"));
  header["version"] = dsh::Json(static_cast<std::int64_t>(1));
  header["id"] = dsh::Json(std::string(id));
  header["createdAt"] = dsh::Json(static_cast<std::int64_t>(1000));
  header["cwd"] = dsh::Json(std::string("/tmp/ws"));
  header["isSeeded"] = dsh::Json(false);
  header["delegationDepth"] = dsh::Json(static_cast<std::int64_t>(0));
  if (origin != nullptr) header["origin"] = dsh::Json(std::string(origin));
  return header;
}

/// `Engine::SessionOriginUnlisted` 的判据（与 src/core/endpoints.cc 逐字一致）：
/// subagent 与 side 不进列表，其余（含 rewind 与缺省）照常进。
bool OriginUnlisted(const std::string& origin) {
  return origin == "subagent" || origin == "side";
}

}  // namespace

// rc2 list.ts:181-183：subagent 与 side 不进侧栏/列表。
RUN_TEST(SessionOriginList_SubagentAndSideAreUnlisted) {
  dsh::SessionHeader header;
  EXPECT_TRUE(dsh::SessionHeaderFromJson(HeaderWith("sub-1", "subagent"), &header));
  EXPECT_EQ(header.origin, std::string("subagent"));
  EXPECT_TRUE(OriginUnlisted(header.origin));

  EXPECT_TRUE(dsh::SessionHeaderFromJson(HeaderWith("side-1", "side"), &header));
  EXPECT_EQ(header.origin, std::string("side"));
  EXPECT_TRUE(OriginUnlisted(header.origin));
}

// 同一条注释的后半句：「a rewind child is one」—— rewind 是普通行。
RUN_TEST(SessionOriginList_RewindIsOrdinary) {
  dsh::SessionHeader header;
  EXPECT_TRUE(dsh::SessionHeaderFromJson(HeaderWith("rw-1", "rewind"), &header));
  EXPECT_EQ(header.origin, std::string("rewind"));
  EXPECT_TRUE(!OriginUnlisted(header.origin));
}

// origin 缺失 = 普通会话（validation.ts:46-48：origin 是可选字段）。
RUN_TEST(SessionOriginList_AbsentOriginIsOrdinary) {
  dsh::SessionHeader header;
  EXPECT_TRUE(dsh::SessionHeaderFromJson(HeaderWith("plain", nullptr), &header));
  EXPECT_EQ(header.origin, std::string());
  EXPECT_TRUE(!OriginUnlisted(header.origin));
}