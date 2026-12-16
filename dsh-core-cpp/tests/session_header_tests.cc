// SPDX-License-Identifier: Apache-2.0
// tests/session_header_tests.cc —— 会话头解析的协议一致性测试（rc2 口径）。
//
// 测 SessionHeaderFromJson 的取值校验；与 foundation_tests.cc 同一套迷你框架
// （main.cc 提供 Register/Expect，两份测试文件逐字声明同一组宏）。

#include <cstddef>
#include <cstdint>
#include <sstream>
#include <string>
#include <string_view>
#include <type_traits>
#include <vector>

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

/// 一条形状完整的最小 header（含 rc2 的全部 required 键）。
dsh::Json HeaderWith(const char* origin) {
  dsh::Json header(dsh::JsonObject{});
  header["type"] = dsh::Json(std::string("session"));
  header["version"] = dsh::Json(static_cast<std::int64_t>(1));
  header["id"] = dsh::Json(std::string("s-1"));
  header["createdAt"] = dsh::Json(static_cast<std::int64_t>(1000));
  header["isSeeded"] = dsh::Json(false);
  header["delegationDepth"] = dsh::Json(static_cast<std::int64_t>(0));
  if (origin != nullptr) header["origin"] = dsh::Json(std::string(origin));
  return header;
}

}  // namespace

// rc2 dsh-session/src/validation.ts:46-48：origin 存在时只能是
// subagent / side / rewind（0.2.2 时代只认 subagent）。
RUN_TEST(SessionHeader_OriginAcceptsThreeRc2Values) {
  const char* const accepted[] = {"subagent", "side", "rewind"};
  for (const char* value : accepted) {
    dsh::SessionHeader header;
    EXPECT_TRUE(dsh::SessionHeaderFromJson(HeaderWith(value), &header));
    EXPECT_EQ(header.origin, std::string(value));
  }
}

RUN_TEST(SessionHeader_OriginAbsentIsOrdinarySession) {
  dsh::SessionHeader header;
  EXPECT_TRUE(dsh::SessionHeaderFromJson(HeaderWith(nullptr), &header));
  EXPECT_EQ(header.origin, std::string());
}

RUN_TEST(SessionHeader_OriginRejectsOtherValues) {
  const char* const rejected[] = {"fork", "Subagent", "sub-agent", ""};
  for (const char* value : rejected) {
    dsh::SessionHeader header;
    EXPECT_TRUE(!dsh::SessionHeaderFromJson(HeaderWith(value), &header));
  }
}