// SPDX-License-Identifier: Apache-2.0
// tests/main.cc —— 不依赖 gtest 的最小测试框架与入口。
//
// 为什么自造：本仓库只允许 C++20 标准库，不引第三方依赖；用例靠静态对象
// 自登记，因此不需要在 main 里逐条列举，新增用例无需改这里。

#include <cstddef>
#include <cstdio>
#include <cstdlib>
#include <sstream>
#include <string>
#include <type_traits>
#include <vector>

namespace dsh_test {

namespace {

struct Case {
  const char* name;
  void (*fn)();
};

// 用例表用函数内静态量：避免跨编译单元静态初始化顺序问题。
std::vector<Case>& Cases() {
  static std::vector<Case> cases;
  return cases;
}

int g_assertions = 0;
int g_assert_failures = 0;
int g_passed_cases = 0;
int g_failed_cases = 0;

}  // namespace

/// 把断言里的值转成可读文本；bool 单独处理，避免打印成 1/0。
///
/// **必须留在匿名命名空间里**（1.9.24 回归）：每个测试 TU 都有自己的 `Str`，
/// 若放在 `namespace dsh_test` 里，链接器会把它们当作同一个 COMDAT 随机合并，
/// 于是某个 TU 的断言调用别人的实现 —— 实测表现为 `ListAgents_Declaration`
/// 访问冲突。模板在这里只被 main.cc 自己用，无需外部可见。
namespace {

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

/// 登记一个用例。返回值只用于静态初始化，没有业务含义。
bool Register(const char* name, void (*fn)());

/// 记录一次断言结果；失败时打印期望值与实际值。
void Expect(bool ok, const char* file, int line, const char* what,
            const std::string& expected, const std::string& actual);

/// 跑全部用例；返回 0 表示没有失败（供 ctest 判定）。
int RunAll();

}  // namespace dsh_test

// 宏与 foundation_tests.cc 里那份必须逐字一致：任务限定只新增两个文件，
// 不能抽公共头，只能各写一份。
#define EXPECT_TRUE(expr)                                                    \
  do {                                                                       \
    const bool dsh_ok_ = static_cast<bool>(expr);                            \
    ::dsh_test::Expect(dsh_ok_, __FILE__, __LINE__, #expr, "true",           \
                       dsh_ok_ ? "true" : "false");                          \
  } while (0)

#define EXPECT_EQ(actual, expected)                                          \
  do {                                                                       \
    const auto dsh_actual_ = (actual);                                       \
    const auto dsh_expected_ = (expected);                                   \
    ::dsh_test::Expect(static_cast<bool>(dsh_actual_ == dsh_expected_),      \
                       __FILE__, __LINE__, #actual " == " #expected,         \
                       Str(dsh_expected_),                        \
                       Str(dsh_actual_));                        \
  } while (0)

// 用法：RUN_TEST(Name) { 断言... }
// 展开成「前置声明 + 自登记 + 函数头」，所以用例体紧跟在后面即可。
#define RUN_TEST(fn)                                                         \
  static void fn();                                                          \
  [[maybe_unused]] static const bool dsh_reg_##fn =                          \
      ::dsh_test::Register(#fn, &fn);                                        \
  static void fn()

namespace dsh_test {

bool Register(const char* name, void (*fn)()) {
  if (name == nullptr || fn == nullptr) return false;
  Cases().push_back(Case{name, fn});
  return true;
}

void Expect(bool ok, const char* file, int line, const char* what,
            const std::string& expected, const std::string& actual) {
  ++g_assertions;
  if (ok) return;
  ++g_assert_failures;
  std::printf("  FAILED %s:%d\n    cond:     %s\n    expected: %s\n    actual:   %s\n",
              file, line, what, expected.c_str(), actual.c_str());
}

/// 只跑名字含该子串的用例（`DSH_TEST_FILTER`），用于在「某条既有用例会让进程退出」的
 /// 机器上单独验证一批用例；不设置时行为与以前完全一致。
bool MatchesFilter(const char* name) {
  const char* filter = std::getenv("DSH_TEST_FILTER");
  if (filter == nullptr || *filter == '\0') return true;
  return std::string(name).find(filter) != std::string::npos;
}

int RunAll() {
  const std::size_t total = Cases().size();
  std::printf("[==========] %zu test(s) registered\n", total);
  if (total == 0) {
    std::printf("PASS 0 / FAIL 0\n");
    return 1;  // 一个用例都没跑到，说明链接没接上，不能算通过
  }
  for (const Case& c : Cases()) {
    if (!MatchesFilter(c.name)) continue;
    std::printf("[ RUN      ] %s\n", c.name);
    const int before = g_assert_failures;
    c.fn();
    if (g_assert_failures == before) {
      ++g_passed_cases;
      std::printf("[       OK ] %s\n", c.name);
    } else {
      ++g_failed_cases;
      std::printf("[  FAILED  ] %s\n", c.name);
    }
  }
  std::printf("[==========] assertions: %d, failed: %d\n", g_assertions,
              g_assert_failures);
  std::printf("PASS %d / FAIL %d\n", g_passed_cases, g_failed_cases);
  return g_failed_cases == 0 ? 0 : 1;
}

}  // namespace dsh_test

int main() { return dsh_test::RunAll(); }