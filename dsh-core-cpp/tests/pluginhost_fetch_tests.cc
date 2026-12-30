// SPDX-License-Identifier: Apache-2.0
// tests/pluginhost_fetch_tests.cc —— 插件安装链路的解包单元测试。
//
// 覆盖 1.9.21 审计高 #4：tar 解包时 `size` 是攻击者可控的 64 位读数，原先用
// `data_off + size > tar.size()` 判越界，size 取大值会回绕通过检查，接着 'L'/'x'
// 就以这个长度构造字符串（length_error / bad_alloc / 越界读）。这里构造各种
// 「越界 size」的 tar 头，要求解包返回 kParse 而不是崩溃或 OOM。
//
// 链接的是 src/pluginhost/fetch_tar.cc（纯 tar，不链 quickjs / net），所以 Windows
// 与 NDK 都能直接跑。

#include <algorithm>
#include <sstream>
#include <type_traits>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <filesystem>
#include <string>
#include <system_error>

#include "../src/pluginhost/fetch_internal.h"
#include "dsh/core/status.h"

// 直接包含 fetch.cc：它的 tar 段是 `namespace {}` 匿名命名空间里的 Untar，
// 链接视图取不到，所以只能把它们编进同一个翻译单元。仓库只允许 C++20 标准库，
// 不为一个用例再造新文件，这样也是最小的改动面。
#include "../src/pluginhost/fetch.cc"

// 与 main.cc / foundation_tests.cc 里那份逐字一致：仓库只允许 C++20 标准库，
// 不抽公共头，各测试文件自带一份。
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

#define RUN_TEST(fn)                                                         \
  static void fn();                                                          \
  [[maybe_unused]] static const bool dsh_reg_##fn =                          \
      ::dsh_test::Register(#fn, &fn);                                        \
  static void fn()


// main.cc 的测试设施。测试文件按仓库惯例自带一份 EXPECT 宏（与 main.cc 逐字
// 一致），因此这里只声明接口；模板 Str 在**本 TU 内联实现**，避免 main.cc 的模板
// 实例化名与这里不同而链接不上。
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

int RunAll();

}  // namespace dsh_test

// main.cc 的测试设施：与其它测试文件一样只声明接口，定义取自 main.cc；
// 这样才能把这个目标登记进 ctest，同时不给 main.cc 增加任何语句。

namespace {

namespace fs = std::filesystem;

/// 八进制 size 字段（11 位数字 + NUL），与 GNU tar 一致。
std::string OctalField(std::uint64_t value) {
  std::string digits(11, '0');
  for (int i = 10; i >= 0; --i) {
    digits[static_cast<std::size_t>(i)] = static_cast<char>('0' + (value & 7));
    value >>= 3;
  }
  return digits + std::string(1, '\0');
}

/// GNU base-256 编码的 size 字段：首字节最高位置 1，后 11 字节是大端数值。
std::string Base256Field(std::uint64_t value) {
  std::string field(12, '\0');
  for (int i = 11; i >= 1; --i) {
    field[static_cast<std::size_t>(i)] = static_cast<char>(value & 0xffu);
    value >>= 8;
  }
  field[0] = '\x80';
  return field;
}

/// 一个 ustar 头（512 字节）；size 字段取 [size_raw] 的原样内容。
std::string TarHeader(const std::string& name, char type,
                      const std::string& size_raw) {
  std::string block(512, '\0');
  std::memcpy(&block[0], name.data(), std::min<std::size_t>(name.size(), 100));
  block[156] = type;
  std::memcpy(&block[257], "ustar", 5);
  std::memcpy(&block[263], "00", 2);
  std::memcpy(&block[124], size_raw.data(), std::min<std::size_t>(size_raw.size(), 12));
  std::memset(&block[148], ' ', 8);
  std::uint32_t sum = 0;
  for (const char c : block) sum += static_cast<unsigned char>(c);
  char chk[8] = {'\0'};
  std::snprintf(chk, sizeof(chk), "%06o", sum);
  std::memcpy(&block[148], chk, 6);
  block[154] = '\0';
  block[155] = ' ';
  return block;
}

/// 每个用例独占一个临时目录；用例结束自己删。
class TempDest {
 public:
  explicit TempDest(const char* tag) {
    static int counter = 0;
    std::error_code ec;
    dir_ = fs::temp_directory_path() /
           (std::string("dsh_untar_") + tag + "_" + std::to_string(++counter));
    fs::remove_all(dir_, ec);
    fs::create_directories(dir_, ec);
  }
  ~TempDest() {
    std::error_code ec;
    fs::remove_all(dir_, ec);
  }
  std::string path() const { return dir_.string(); }

 private:
  fs::path dir_;
};

/// 解包并断言「被拒绝」：错误码必须是 kParse（而不是崩溃 / 写出文件）。
void ExpectRejected(const std::string& tar, const TempDest& dest,
                    const char* what) {
  dsh::pluginhost::archive::Stats stats;
  const dsh::Status st = dsh::pluginhost::archive::Untar(
      tar, dest.path(), 20ull * 1024 * 1024, /*strip_single_root=*/false, &stats);
  std::printf("    [%s] ok=%d code=%d msg=%s\n", what, st.ok() ? 1 : 0,
              static_cast<int>(st.code()), st.message().c_str());
  EXPECT_TRUE(!st.ok());
  EXPECT_EQ(st.code(), dsh::ErrorCode::kParse);
  EXPECT_EQ(stats.files, static_cast<std::size_t>(0));
}

}  // namespace

// ---- 对照组：正常 tar 仍然能解（证明改动没有误伤正常路径）----
RUN_TEST(Untar_NormalFileStillWorks) {
  TempDest dest("normal");
  std::string tar;
  tar += TarHeader("pkg/index.js", '0', OctalField(2));
  tar += "ok";
  tar.append(512 - 2, '\0');
  tar.append(1024, '\0');
  dsh::pluginhost::archive::Stats stats;
  const dsh::Status st = dsh::pluginhost::archive::Untar(
      tar, dest.path(), 20ull * 1024 * 1024, /*strip_single_root=*/false, &stats);
  EXPECT_TRUE(st.ok());
  EXPECT_EQ(stats.files, static_cast<std::size_t>(1));
  EXPECT_TRUE(fs::exists(fs::path(dest.path()) / "pkg" / "index.js"));
}

// ---- 高 #4：size 字段造成「加法回绕」的几种写法都必须被拒 ----
RUN_TEST(Untar_HugeOctalSizeRejected) {
  TempDest dest("octal");
  std::string tar;
  tar += TarHeader("a.txt", '0', OctalField(077777777777ull));  // 约 8 GiB
  tar.append(1024, '\0');
  ExpectRejected(tar, dest, "八进制 8 GiB size");
}

RUN_TEST(Untar_HugeBase256SizeRejected) {
  TempDest dest("b256");
  std::string tar;
  // 老代码会算 data_off + size，size 取 UINT64_MAX - 512 附近即回绕通过。
  tar += TarHeader("a.txt", '0', Base256Field(static_cast<std::uint64_t>(-512ull)));
  tar.append(1024, '\0');
  ExpectRejected(tar, dest, "base-256 回绕 size");
}

RUN_TEST(Untar_LongNameHugeSizeRejected) {
  TempDest dest("longname");
  std::string tar;
  // 'L' 数据集直接按 size 构造 std::string：不拦就是 length_error / bad_alloc。
  tar += TarHeader("././@LongLink", 'L', Base256Field(static_cast<std::uint64_t>(-1ull)));
  tar.append(1024, '\0');
  ExpectRejected(tar, dest, "GNU 长名 size=-1");
}

RUN_TEST(Untar_PaxHugeSizeRejected) {
  TempDest dest("pax");
  std::string tar;
  tar += TarHeader("pax", 'x', OctalField(077777777777ull));
  tar.append(1024, '\0');
  ExpectRejected(tar, dest, "PAX size=8GiB");
}

// ---- 未被上限拦下、但越过缓冲末尾的 size 也要拒（内层减法那一半）----
RUN_TEST(Untar_SizePastEndRejected) {
  TempDest dest("pastend");
  std::string tar;
  // size = 1 MB（远小于 20 MB 上限），但缓冲里只有 1 KB。
  tar += TarHeader("a.txt", '0', OctalField(1024ull * 1024));
  tar.append(1024 - 512, '\0');
  ExpectRejected(tar, dest, "数据越过缓冲末尾");
}

RUN_TEST(Untar_DataPresentButNoTrailerAccepted) {
  TempDest dest("tight");
  std::string tar;
  // size = 100，数据正好在缓冲里，补齐与结束块也齐 —— 应当成功。
  tar += TarHeader("b.txt", '0', OctalField(100));
  tar.append(100, 'x');
  tar.append(512 - 100, '\0');
  tar.append(512, '\0');
  dsh::pluginhost::archive::Stats stats;
  const dsh::Status st = dsh::pluginhost::archive::Untar(
      tar, dest.path(), 20ull * 1024 * 1024, false, &stats);
  EXPECT_TRUE(st.ok());
  EXPECT_TRUE(fs::exists(fs::path(dest.path()) / "b.txt"));
}

RUN_TEST(Untar_AlignmentPadMissingRejected) {
  TempDest dest("pad");
  std::string tar;
  // size = 700：数据够，但补齐块被截掉 —— 对齐步进必须发现而不是越界。
  tar += TarHeader("c.txt", '0', OctalField(700));
  tar.append(700, 'y');
  tar.append(12, '\0');  // 只补 12 字节，不足 512 - 188。
  ExpectRejected(tar, dest, "对齐补齐块缺失");
}

// ---------------------------------------------------------------------------
// 审计 round2 #73：package.json 的 main / exports 入口不得逃出插件目录。
//
// 早先 NormalizeEntryPath 只剥 `./` 与开头 `/`，`"main": "../../../x.js"` 会被原样
// 保留，随后拼 `plugin_root/` 再 is_regular_file / 读源码编译 —— 插件目录外的任意 .js
// 都能当入口加载。现在入口过 SafeRelativePath（拒绝绝对路径/盘符/NUL/`..`/反斜杠），
// 越界一律 kParse。
namespace {

/// 解析 package.json 文本；返回 Status（失败时 message 可直接断言）。
dsh::Status ParseEntry(const std::string& text, std::string* entry) {
  std::string name;
  std::string version;
  std::string platform;
  std::string inject;
  return dsh::pluginhost::ParsePackageJson(text, &name, &version, entry,
                                                    &platform, &inject);
}

}  // namespace

RUN_TEST(PackageJson_MainEscapeRejected) {
  for (const char* bad : {"../../../DCIM/x.js", "../sibling/x.js", "/abs/x.js",
                          "C:\\escape\\x.js", "lib/../../x.js", "lib\\x.js"}) {
    std::string entry;
    const dsh::Status st = ParseEntry(
        std::string("{\"name\":\"pkg\",\"version\":\"1.0.0\",\"main\":\"") + bad +
            "\"}",
        &entry);
    EXPECT_TRUE(!st);
    EXPECT_TRUE(st.code() == dsh::ErrorCode::kParse);
  }
}

RUN_TEST(PackageJson_ExportsClientEscapeRejected) {
  // exports 里的客户端入口同样要过校验：越界时当作「没有客户端入口」。
  for (const char* bad : {"../../../evil.js", "/tmp/evil.js", "lib/../evil.js"}) {
    std::string entry;
    const dsh::Status st = ParseEntry(
        std::string("{\"name\":\"pkg\",\"version\":\"1.0.0\",\"dsh\":{\"client\":"
                   "{\"platform\":\"web\"}},\"exports\":{\"./client\":\"") +
            bad + "\"}}",
        &entry);
    // 越界 exports 被丢弃，退回约定入口 lib/client.js（两者都是安全的相对路径）。
    EXPECT_TRUE(st);
    EXPECT_EQ(entry, std::string("lib/client.js"));
  }
}

RUN_TEST(PackageJson_LegitEntriesStillWork) {
  // 正常写法必须不受影响：`./`、`/` 前导会被折叠，深层相对路径照旧接受。
  for (const std::pair<const char*, const char*> c :
       {std::make_pair("./dist/index.js", "dist/index.js"),
        std::make_pair("./lib/deep/b.js", "lib/deep/b.js"),
        std::make_pair("dist///index.js", "dist/index.js")}) {
    std::string entry;
    const dsh::Status st = ParseEntry(
        std::string("{\"name\":\"pkg\",\"version\":\"1.0.0\",\"main\":\"") +
            c.first + "\"}",
        &entry);
    EXPECT_TRUE(st);
    EXPECT_EQ(entry, std::string(c.second));
  }
}
