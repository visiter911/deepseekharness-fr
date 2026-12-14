// SPDX-License-Identifier: Apache-2.0
// tools/fetch_probe.cc —— 插件安装链路探针。
//
// 验证三件事（全部真跑，不 mock）：
//   1) 从 npm 真下载一个小包（is-number）并解包，打印 id/version/entry 与文件列表；
//   2) 卸载后目录确实消失；
//   3) 安全边界：手工构造的 tar 里带 "../evil.txt"、绝对路径、"a/../../b"、
//      以及一个指向 /etc/passwd 的符号链接，全部必须被拦截/跳过，不得写出
//      dest 目录之外。
//
// 为什么用手工 tar 而不是「找一个真实恶意包」：真实恶意包不可控、会变；
// 手工构造的 tar 是确定性的，任何一天跑出来的结论都一样。
//
// 用法：
//   fetch_probe                 # 默认装到 ./fetch-probe-plugins
//   fetch_probe <pluginsDir>    # 指定目标目录
//   fetch_probe --offline       # 跳过下载，只跑安全用例（没网时也用得上）
#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <filesystem>
#include <string>
#include <system_error>
#include <vector>

#include "../src/pluginhost/fetch_internal.h"
#include "dsh/pluginhost/fetch.h"

namespace fs = std::filesystem;

namespace {

int g_failures = 0;

void Check(bool ok, const std::string& what) {
  std::printf("  [%s] %s\n", ok ? "ok" : "FAIL", what.c_str());
  if (!ok) ++g_failures;
}

/// 一间 tar 头（ustar，512 字节），返回拼好的 512 字节块。
std::string TarHeader(const std::string& name, char type, std::size_t size,
                     const std::string& linkname = std::string()) {
  std::string block(512, '\0');
  std::memcpy(&block[0], name.data(), std::min<std::size_t>(name.size(), 100));
  auto put_octal = [&](std::size_t off, std::size_t len, std::uint64_t value) {
    // len 含结尾的 NUL（与 GNU tar 一致：len-1 位八进制 + NUL）。
    std::string digits(len - 1, '0');
    for (std::size_t i = len - 1; i > 0; --i) {
      digits[i - 1] = static_cast<char>('0' + (value & 7));
      value >>= 3;
    }
    std::memcpy(&block[off], digits.data(), digits.size());
  };
  put_octal(100, 8, 0644);   // mode
  put_octal(108, 8, 0);      // uid
  put_octal(116, 8, 0);      // gid
  put_octal(124, 12, size);  // size
  put_octal(136, 12, 0);     // mtime
  block[156] = type;
  std::memcpy(&block[257], "ustar", 5);
  std::memcpy(&block[263], "00", 2);
  // linkname 必须在算 checksum 之前写进去，否则 sum 与实际内容不一致。
  if (!linkname.empty()) {
    std::memcpy(&block[157], linkname.data(), std::min<std::size_t>(linkname.size(), 100));
  }
  // checksum 先按全空格算，再写回八进制（6 位 + NUL + 空格）。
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

/// 往 tar 里追加一个普通文件（内容 + 补零到 512）。
void AppendFile(std::string* tar, const std::string& name, const std::string& body) {
  *tar += TarHeader(name, '0', body.size());
  *tar += body;
  const std::size_t pad = (512 - (body.size() % 512)) % 512;
  tar->append(pad, '\0');
}

/// 往 tar 里追加一个符号链接（linkname 指向 target，不写文件内容）。
void AppendSymlink(std::string* tar, const std::string& name, const std::string& target) {
  *tar += TarHeader(name, '2', 0, target);
}

/// 递归列目录（只打相对路径与大小）。
void ListTree(const fs::path& root, const fs::path& base, int depth) {
  std::error_code ec;
  if (depth > 6) return;
  fs::directory_iterator it(root, ec);
  if (ec) return;
  for (const fs::directory_entry& e : it) {
    std::error_code ec2;
    const fs::path rel = fs::relative(e.path(), base, ec2);
    const std::string rel_text = rel.empty() ? e.path().filename().string() : rel.string();
    if (e.is_directory(ec2)) {
      std::printf("    d %s/\n", rel_text.c_str());
      ListTree(e.path(), base, depth + 1);
    } else if (e.is_regular_file(ec2)) {
      std::printf("    f %-40s %8llu\n", rel_text.c_str(),
                  static_cast<unsigned long long>(e.file_size(ec2)));
    }
  }
}

/// 安全用例：各种逃逸条目都必须被拒绝，而且不得在 dest 之外留下文件。
void RunSecurityCases(const std::string& work_dir) {
  std::printf("\n== 安全边界：手动构造的 tar ==\n");
  const fs::path sandbox = fs::path(work_dir) / "security";
  const fs::path dest = sandbox / "plugins" / "pkg";
  const fs::path outside = sandbox / "escaped.txt";
  std::error_code ec;
  fs::remove_all(sandbox, ec);
  fs::create_directories(dest, ec);

  struct Case {
    std::string label;
    std::string entry_name;
    bool expect_forbidden;
  };
  const Case cases[] = {
      {"../ 逃逸", "../escaped.txt", true},
      {"深层 ../ 逃逸", "a/../../escaped.txt", true},
      {"绝对路径", "/tmp/escaped.txt", true},
      {"Windows 盘符", "C:/tmp/escaped.txt", true},
      {"正常文件（对照组）", "package/index.js", false},
  };

  for (std::size_t ci = 0; ci < sizeof(cases) / sizeof(cases[0]); ++ci) {
    const Case& c = cases[ci];
    const fs::path case_dest = sandbox / ("case-" + std::to_string(ci));
    fs::create_directories(case_dest, ec);
    std::string tar;
    AppendFile(&tar, c.entry_name, "payload");
    tar.append(1024, '\0');  // 结束块
    dsh::pluginhost::archive::Stats stats;
    const dsh::Status st = dsh::pluginhost::archive::Untar(
        tar, case_dest.string(), 20u * 1024 * 1024, /*strip_single_root=*/false, &stats);
    const bool forbidden = (st.code() == dsh::ErrorCode::kForbidden);
    if (c.expect_forbidden) {
      Check(!st.ok() && forbidden, c.label + " 被拒绝（" + st.message() + "）");
      // 关键断言：dest 之外没有落到 escaped.txt。
      Check(!fs::exists(outside, ec), c.label + " 没有写出 dest 之外的文件");
    } else {
      Check(st.ok() && fs::exists(case_dest / "package" / "index.js", ec),
            c.label + " 正常写出");
    }
  }

  // 符号链接：必须跳过，且不得在 dest 之外创建任何东西。
  {
    const fs::path case_dest = sandbox / "case-symlink";
    fs::create_directories(case_dest, ec);
    std::string tar;
    AppendSymlink(&tar, "package/link", "../../../etc/passwd");
    AppendFile(&tar, "package/index.js", "ok");
    tar.append(1024, '\0');
    dsh::pluginhost::archive::Stats stats;
    const dsh::Status st = dsh::pluginhost::archive::Untar(
        tar, case_dest.string(), 20u * 1024 * 1024, false, &stats);
    Check(st.ok(), "含符号链接的 tar 整体解包成功（链接本身跳过）");
    Check(stats.skipped == 1, "符号链接被计入 skipped（实际 " +
                                  std::to_string(stats.skipped) + "）");
    Check(!fs::exists(case_dest / "package" / "link", ec), "符号链接没有被创建");
  }

  // SafeJoin：直接对根目录本身与越界路径做校验。
  {
    std::string out;
    const dsh::Status ok = dsh::pluginhost::archive::SafeJoin(dest.string(), "sub/a.js", &out);
    Check(ok.ok(), "SafeJoin 正常相对路径放行");
    const dsh::Status bad = dsh::pluginhost::archive::SafeJoin(dest.string(), "../x", &out);
    Check(bad.code() == dsh::ErrorCode::kForbidden, "SafeJoin 拦截 ../x");
    const dsh::Status abs = dsh::pluginhost::archive::SafeJoin(dest.string(), "/etc/passwd", &out);
    Check(abs.code() == dsh::ErrorCode::kForbidden, "SafeJoin 拦截绝对路径");
  }

  // 插件 id：不能用作目录名的必须被拒。
  {
    Check(!dsh::pluginhost::archive::IsSafePluginId("../evil"), "id \"../evil\" 非法");
    Check(!dsh::pluginhost::archive::IsSafePluginId("a/b"), "id \"a/b\" 非法");
    Check(!dsh::pluginhost::archive::IsSafePluginId(".hidden"), "id \".hidden\" 非法");
    Check(dsh::pluginhost::archive::IsSafePluginId("@scope_name"), "id \"@scope_name\" 合法");
  }

  fs::remove_all(sandbox, ec);
}

}  // namespace

int main(int argc, char** argv) {
  std::string plugins_dir = "fetch-probe-plugins";
  bool offline = false;
  for (int i = 1; i < argc; ++i) {
    const std::string arg = argv[i];
    if (arg == "--offline") {
      offline = true;
    } else {
      plugins_dir = arg;
    }
  }
  std::printf("fetch_probe: pluginsDir=%s offline=%d\n", plugins_dir.c_str(),
              offline ? 1 : 0);

  std::error_code ec;
  fs::remove_all(plugins_dir, ec);

  if (!offline) {
    std::printf("\n== 1. 真下载 npm 包 is-number ==\n");
    dsh::pluginhost::FetchResult result;
    const dsh::Status st =
        dsh::pluginhost::Install("is-number", plugins_dir, std::string(), &result);
    std::printf("  Status: ok=%d code=%d message=%s\n", st.ok() ? 1 : 0,
                static_cast<int>(st.code()), st.message().c_str());
    std::printf("  id=%s version=%s entry=%s\n", result.id.c_str(), result.version.c_str(),
                result.entry.c_str());
    std::printf("  dir=%s\n", result.dir.c_str());
    if (st.ok()) {
      std::printf("  解包后的文件列表：\n");
      ListTree(fs::path(result.dir), fs::path(result.dir), 0);
      std::string manifest;
      const dsh::Status read =
          dsh::pluginhost::ListInstalled(plugins_dir, nullptr);  // 只验证参数校验
      (void)read;
      std::vector<dsh::pluginhost::InstalledPlugin> installed;
      const dsh::Status list = dsh::pluginhost::ListInstalled(plugins_dir, &installed);
      Check(list.ok() && installed.size() == 1, "ListInstalled 读到 1 个插件");
      if (!installed.empty()) {
        Check(installed[0].id == "is-number", "id 是 is-number（实际 " + installed[0].id + "）");
        Check(installed[0].source == "npm", "source 是 npm（实际 " + installed[0].source + "）");
        Check(!installed[0].version.empty(), "版本非空（" + installed[0].version + "）");
      }
      const fs::path manifest_path = fs::path(result.dir) / "manifest.json";
      Check(fs::exists(manifest_path, ec), "manifest.json 已写出");
      {
        std::FILE* mf = std::fopen(manifest_path.string().c_str(), "rb");
        if (mf != nullptr) {
          char line[512] = {0};
          const std::size_t n = std::fread(line, 1, sizeof(line) - 1, mf);
          line[n] = '\0';
          std::printf("  manifest.json: %s", line);
          std::fclose(mf);
        }
      }
      if (dsh::pluginhost::archive::IsSafePluginId(result.id)) {
        const dsh::Status removed = dsh::pluginhost::Uninstall(result.id, plugins_dir);
        Check(removed.ok(), "Uninstall 成功");
        Check(!fs::exists(fs::path(result.dir), ec), "卸载后目录消失");
      }
    } else {
      ++g_failures;
      std::printf("  [FAIL] 安装失败（见上面的 message）\n");
    }

    std::printf("\n== 1b. 真下载 github 归档 github:jonschlinkert/is-number ==\n");
    dsh::pluginhost::FetchResult gh;
    const dsh::Status gh_st = dsh::pluginhost::Install("github:jonschlinkert/is-number",
                                                      plugins_dir, std::string(), &gh);
    std::printf("  Status: ok=%d message=%s\n", gh_st.ok() ? 1 : 0, gh_st.message().c_str());
    if (gh_st.ok()) {
      std::printf("  id=%s version=%s entry=%s dir=%s\n", gh.id.c_str(), gh.version.c_str(),
                  gh.entry.c_str(), gh.dir.c_str());
      Check(fs::exists(fs::path(gh.dir) / "package.json", ec), "github 包解出 package.json");
      Check(fs::exists(fs::path(gh.dir) / "manifest.json", ec), "github 包写出 manifest.json");
      Check(!fs::exists(fs::path(gh.dir) / "is-number-HEAD", ec),
            "github 归档的顶层目录被剥掉（没有 is-number-HEAD/ 套壳）");
      const dsh::Status removed = dsh::pluginhost::Uninstall(gh.id, plugins_dir);
      Check(removed.ok(), "github 包卸载成功");
    } else {
      ++g_failures;
      std::printf("  [FAIL] github 安装失败\n");
    }

    std::printf("\n== 2. 不存在的包必须报「包不存在」 ==\n");
    dsh::pluginhost::FetchResult missing;
    const dsh::Status miss =
        dsh::pluginhost::Install("dsh-probe-package-that-does-not-exist-zzz", plugins_dir,
                                 std::string(), &missing);
    Check(miss.code() == dsh::ErrorCode::kNotFound,
          std::string("错误码是 kNotFound（实际 ") +
              dsh::ErrorCodeName(miss.code()) + "）: " + miss.message());
  }

  RunSecurityCases(plugins_dir);

  std::printf("\n== 结果 ==\n");
  if (g_failures == 0) {
    std::printf("全部通过\n");
  } else {
    std::printf("失败 %d 项\n", g_failures);
  }
  return g_failures == 0 ? 0 : 1;
}
