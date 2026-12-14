// SPDX-License-Identifier: Apache-2.0
// tools/fetch_local_probe.cc —— 本地插件包安装（local: 目录 / zip: 文件）探针。
//
// 真跑，不 mock：直接调 pluginhost::Install，验证
//   1) local:<dir>   —— 目录被**复制**（源目录原样保留）、跳过 node_modules/.git、
//                      入口按 dsh.client / exports["./client"] 选中 lib/client.js；
//   2) zip:<file>    —— 真 zip（Windows 上可用 PowerShell 的 Compress-Archive 造）
//                      解包后同样得到 lib/client.js；
//   3) 安全边界      —— 自己拼几个**恶意 zip**（stored 条目）："../escape.txt"、
//                      "a/../../escape.txt"、绝对路径、盘符，全部必须被拒绝，
//                      且目标目录之外不得出现任何文件。
//
// 为什么恶意 zip 自己拼而不是找现成样本：确定性。任何一天跑出来的结论都一样。
//
// 编译（NDK clang++，x86_64 模拟器；tools/CMakeLists.txt 只在桌面构建里，
// 所以这里沿用仓库既有探针的做法手工编）：
//   clang++ --target=x86_64-linux-android24 --sysroot=$NDK/.../sysroot \
//     -O2 -std=c++20 -fPIE -pie -static-libstdc++ -w \
//     -I include -I src/pluginhost/include -I src/pluginhost \
//     -c tools/fetch_local_probe.cc -o fetch_local_probe.o
//   clang++ ... fetch_local_probe.o \
//     "-Wl,--start-group" src/core/libdsh_core_engine.a \
//     src/pluginhost/libdsh_pluginhost.a ... src/foundation/libdsh_foundation.a \
//     third_party/quickjs/libquickjs.a "-Wl,--end-group" -lz -lm -o fetch_local_probe
//   （不带 -DDSH_PROBE_NO_ENGINE 时需要链 core engine；只验证 fetch 层时可以
//     加 -DDSH_PROBE_NO_ENGINE 只链 libdsh_pluginhost.a + libdsh_foundation.a）
//
// 用法：
//   adb push fetch_local_probe /data/local/tmp/
//   adb shell chmod 755 /data/local/tmp/fetch_local_probe
//   adb shell /data/local/tmp/fetch_local_probe --work /data/local/tmp/flp \
//       --local /data/local/tmp/plugin-dir /data/local/tmp/plugin.zip --engine
//   --work <dir>    工作目录（默认 /data/local/tmp/fetch-local-probe）
//   --local <dir>   额外验证一个真实的本地插件目录（真机用例）
//   --engine        额外走一遍 Engine::PluginInstall，断言 compiled/loaded
//   第一个位置参数：真实 zip 的路径（可省略）
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <string>
#include <system_error>
#include <utility>
#include <vector>

#if !defined(DSH_PROBE_NO_ENGINE)
#include "dsh/core/engine.h"
#include "dsh/core/json.h"
#endif
#include "dsh/pluginhost/fetch.h"

namespace fs = std::filesystem;

namespace {

int g_failures = 0;

void Check(bool ok, const std::string& what) {
  std::printf("  [%s] %s\n", ok ? "ok" : "FAIL", what.c_str());
  if (!ok) ++g_failures;
}

bool WriteFile(const fs::path& path, const std::string& text) {
  std::error_code ec;
  if (path.has_parent_path()) fs::create_directories(path.parent_path(), ec);
  std::FILE* file = std::fopen(path.string().c_str(), "wb");
  if (file == nullptr) return false;
  const bool ok = std::fwrite(text.data(), 1, text.size(), file) == text.size();
  std::fclose(file);
  return ok;
}

std::uint32_t Crc32(const std::string& data) {
  static std::uint32_t table[256] = {0};
  static bool init = false;
  if (!init) {
    init = true;
    for (std::uint32_t i = 0; i < 256; ++i) {
      std::uint32_t c = i;
      for (int k = 0; k < 8; ++k) c = (c & 1u) ? (0xEDB88320u ^ (c >> 1)) : (c >> 1);
      table[i] = c;
    }
  }
  std::uint32_t crc = 0xFFFFFFFFu;
  for (const char ch : data) crc = table[(crc ^ static_cast<unsigned char>(ch)) & 0xffu] ^ (crc >> 8);
  return crc ^ 0xFFFFFFFFu;
}

void Put16(std::string* out, std::uint32_t v) {
  out->push_back(static_cast<char>(v & 0xff));
  out->push_back(static_cast<char>((v >> 8) & 0xff));
}

void Put32(std::string* out, std::uint32_t v) {
  Put16(out, v & 0xffff);
  Put16(out, (v >> 16) & 0xffff);
}

/// 造一个 stored（method=0）的 zip；名字原样写进去，好构造恶意路径。
std::string BuildZip(const std::vector<std::pair<std::string, std::string>>& entries) {
  std::string out;
  std::string central;
  for (const auto& entry : entries) {
    const std::string& name = entry.first;
    const std::string& body = entry.second;
    const std::uint32_t crc = Crc32(body);
    const std::uint32_t offset = static_cast<std::uint32_t>(out.size());
    Put32(&out, 0x04034b50u);              // local header
    Put16(&out, 20);                       // version needed
    Put16(&out, 0);                        // flags
    Put16(&out, 0);                        // method = stored
    Put16(&out, 0);                        // mod time
    Put16(&out, 0);                        // mod date
    Put32(&out, crc);
    Put32(&out, static_cast<std::uint32_t>(body.size()));  // compressed
    Put32(&out, static_cast<std::uint32_t>(body.size()));  // uncompressed
    Put16(&out, static_cast<std::uint32_t>(name.size()));
    Put16(&out, 0);                        // extra len
    out += name;
    out += body;

    Put32(&central, 0x02014b50u);
    Put16(&central, 20);                   // version made by
    Put16(&central, 20);                   // version needed
    Put16(&central, 0);                    // flags
    Put16(&central, 0);                    // method
    Put16(&central, 0);                    // time
    Put16(&central, 0);                    // date
    Put32(&central, crc);
    Put32(&central, static_cast<std::uint32_t>(body.size()));
    Put32(&central, static_cast<std::uint32_t>(body.size()));
    Put16(&central, static_cast<std::uint32_t>(name.size()));
    Put16(&central, 0);                    // extra
    Put16(&central, 0);                    // comment
    Put16(&central, 0);                    // disk
    Put16(&central, 0);                    // internal attr
    Put32(&central, 0100644u << 16);       // external attr（普通文件）
    Put32(&central, offset);
    central += name;
  }
  const std::uint32_t cd_offset = static_cast<std::uint32_t>(out.size());
  out += central;
  Put32(&out, 0x06054b50u);
  Put16(&out, 0);
  Put16(&out, 0);
  Put16(&out, static_cast<std::uint32_t>(entries.size()));
  Put16(&out, static_cast<std::uint32_t>(entries.size()));
  Put32(&out, static_cast<std::uint32_t>(central.size()));
  Put32(&out, cd_offset);
  Put16(&out, 0);
  return out;
}

/// 造一个带 dsh.client 的最小原版客户端插件目录。
/// 入口必须能验证「选的是 exports['./client'] 而不是 main」：main 指向一个
/// 只有空壳的 lib/index.js，真正的客户端代码在 lib/client.js。
void MakeClientPlugin(const fs::path& dir) {
  WriteFile(dir / "package.json", R"({
  "name": "@probe/dsh-client-local-check",
  "version": "0.2.0",
  "type": "module",
  "main": "lib/index.js",
  "exports": {
    ".": {"default": "./lib/index.js"},
    "./client": {"default": "./lib/client.js"}
  },
  "dsh": {"client": {"platform": "web", "inject": ["@probe/runtime"]}}
})");
  WriteFile(dir / "lib" / "index.js", "export function apply() {}\n");
  WriteFile(dir / "lib" / "client.js",
            "window.__ModuleLoader__.load({ id: '@probe/dsh-client-local-check',"
            " factory: (require) => ({ apply(ctx) { ctx.log('local probe'); } }) });\n");
  // 应该被跳过的两棵子树
  WriteFile(dir / "node_modules" / "dep" / "index.js", "module.exports = 1;\n");
  WriteFile(dir / ".git" / "config", "[core]\n");
}

/// 打印一条安装结果的诊断行。
void DumpResult(const char* label, const dsh::Status& st,
                const dsh::pluginhost::FetchResult& result) {
  std::printf("  %s: ok=%d code=%s message=%s\n", label, st.ok() ? 1 : 0,
              dsh::ErrorCodeName(st.code()), st.message().c_str());
  std::printf("    id=%s version=%s entry=%s error=%s\n", result.id.c_str(),
              result.version.c_str(), result.entry.c_str(), result.error.c_str());
  std::printf("    platform=%s inject=%s dir=%s\n", result.platform.c_str(),
              result.inject.c_str(), result.dir.c_str());
}

/// 安全用例：恶意 zip 的条目必须被拒绝，且目标之外不能出现文件。
void RunZipSecurityCases(const fs::path& work) {
  std::printf("\n== 3. zip 路径逃逸（自造恶意 zip）==\n");
  struct Case {
    const char* label;
    std::string entry_name;
    bool expect_forbidden;
  };
  const Case cases[] = {
      {"../ 逃逸", "../escape.txt", true},
      {"深层 ../ 逃逸", "a/../../escape.txt", true},
      {"绝对路径", "/tmp/escape.txt", true},
      {"Windows 盘符", "C:/escape.txt", true},
      {"反斜杠 .. 逃逸", "..\\escape.txt", true},
      {"正常文件（对照组）", "package/index.js", false},
  };
  for (std::size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); ++i) {
    const Case& c = cases[i];
    const fs::path sandbox = work / ("zipseccase-" + std::to_string(i));
    std::error_code ec;
    fs::remove_all(sandbox, ec);
    const fs::path src = sandbox / "src";
    fs::create_directories(src, ec);
    const fs::path zip = sandbox / "evil.zip";
    fs::create_directories(sandbox / "plugins", ec);
    const std::string bytes = BuildZip({{c.entry_name, "payload"}});
    WriteFile(zip, bytes);
    const fs::path outside = sandbox / "escape.txt";

    dsh::pluginhost::FetchResult result;
    const dsh::Status st = dsh::pluginhost::Install("zip:" + zip.string(),
                                                   (sandbox / "plugins").string(),
                                                   std::string(), &result);
    if (c.expect_forbidden) {
      Check(!st.ok() && st.code() == dsh::ErrorCode::kForbidden,
            std::string(c.label) + " 被拒绝（" + dsh::ErrorCodeName(st.code()) + ": " +
                st.message().substr(0, 80) + "）");
      Check(!fs::exists(outside, ec), std::string(c.label) + " 没有在 plugins 之外落文件");
    } else {
      // 对照组：名字合法但没有 package.json，所以 Install 会以 kParse/kNotFound
      // 报「没有 package.json」——**不是** kForbidden，说明路径本身放行了。
      Check(st.code() != dsh::ErrorCode::kForbidden,
            std::string(c.label) + " 路径放行（失败原因是缺 package.json: " +
                st.message().substr(0, 60) + "）");
    }
    fs::remove_all(sandbox, ec);
  }
}

}  // namespace

int main(int argc, char** argv) {
  std::string zip_arg;
  std::string local_arg;
  std::string work_dir = "/data/local/tmp/fetch-local-probe";
  bool engine_mode = false;
  int positional = 0;
  for (int i = 1; i < argc; ++i) {
    const std::string arg = argv[i];
    if (arg == "--work" && i + 1 < argc) {
      work_dir = argv[++i];
    } else if (arg == "--local" && i + 1 < argc) {
      local_arg = argv[++i];
    } else if (arg == "--engine") {
      engine_mode = true;
    } else if (positional++ == 0) {
      zip_arg = arg;
    }
  }
  const fs::path work(work_dir);
  std::error_code ec;
  fs::remove_all(work, ec);
  fs::create_directories(work, ec);
  const fs::path plugins = work / "plugins";
  std::printf("fetch_local_probe: work=%s zip=%s\n", work_dir.c_str(),
              zip_arg.empty() ? "(none)" : zip_arg.c_str());

  // ---------------------------------------------------------------- 1. local:
  std::printf("\n== 1. local: 目录形态 ==\n");
  const fs::path src = work / "src" / "dsh-client-local-check";
  MakeClientPlugin(src);
  const std::string source_count_before = std::to_string(
      static_cast<unsigned long long>(fs::file_size(src / "lib" / "client.js", ec)));
  {
    dsh::pluginhost::FetchResult result;
    const dsh::Status st =
        dsh::pluginhost::Install("local:" + src.string(), plugins.string(), std::string(),
                                 &result);
    DumpResult("local:install", st, result);
    Check(st.ok(), "local: 安装成功");
    if (st.ok()) {
      Check(result.entry == "lib/client.js",
            "入口选的是 exports['./client']（实际 " + result.entry + "）");
      Check(result.platform == "web", "platform 来自 dsh.client（" + result.platform + "）");
      Check(result.inject.find("@probe/runtime") != std::string::npos,
            "inject 被带进结果（" + result.inject + "）");
      Check(result.id == "@probe_dsh-client-local-check",
            "id 由包名派生（实际 " + result.id + "）");
      Check(fs::is_regular_file(fs::path(result.dir) / "lib" / "client.js", ec),
            "插件目录里有 lib/client.js");
      Check(fs::is_regular_file(fs::path(result.dir) / "manifest.json", ec),
            "manifest.json 已写出");
      Check(!fs::exists(fs::path(result.dir) / "node_modules", ec),
            "node_modules 被跳过");
      Check(!fs::exists(fs::path(result.dir) / ".git", ec), ".git 被跳过");
      Check(fs::is_regular_file(src / "package.json", ec),
            "源目录仍然完整（是复制而非移动）");
      Check(std::to_string(static_cast<unsigned long long>(
                fs::file_size(src / "lib" / "client.js", ec))) == source_count_before,
            "源文件大小未变");
      // 重装幂等：同一个 spec 再装一次应当成功且不留下 .staging-*。
      dsh::pluginhost::FetchResult again;
      const dsh::Status rest =
          dsh::pluginhost::Install("local:" + src.string(), plugins.string(), std::string(),
                                   &again);
      Check(rest.ok() && again.id == result.id, "重复安装同一个本地目录成功（覆盖）");
      int staging = 0;
      for (const fs::directory_entry& e : fs::directory_iterator(plugins, ec)) {
        const std::string name = e.path().filename().string();
        if (!name.empty() && name.front() == '.') ++staging;
      }
      Check(staging == 0, "没有残留的暂存目录（实际 " + std::to_string(staging) + "）");
    }
  }

  // 不存在的目录 -> kNotFound；没有 package.json -> kNotFound。
  {
    dsh::pluginhost::FetchResult missing;
    const dsh::Status st = dsh::pluginhost::Install(
        "local:" + (work / "nope").string(), plugins.string(), std::string(), &missing);
    Check(st.code() == dsh::ErrorCode::kNotFound,
          std::string("不存在的本地目录报 kNotFound（实际 ") +
              dsh::ErrorCodeName(st.code()) + "）: " + st.message().substr(0, 60));
    const fs::path empty_dir = work / "empty-dir";
    fs::create_directories(empty_dir, ec);
    dsh::pluginhost::FetchResult no_pkg;
    const dsh::Status st2 = dsh::pluginhost::Install("local:" + empty_dir.string(),
                                                    plugins.string(), std::string(), &no_pkg);
    Check(st2.code() == dsh::ErrorCode::kNotFound,
          std::string("缺 package.json 的目录报 kNotFound（实际 ") +
              dsh::ErrorCodeName(st2.code()) + "）");
  }

  // ---------------------------------------------------------------- 2. zip:
  std::printf("\n== 2. zip: 本地 zip 形态 ==\n");
  {
    // 先自己拼一个包（method=stored），保证不依赖外部工具也能跑；
    // 如果命令行给了真实 zip（PowerShell Compress-Archive 造的，method=deflate），
    // 再额外验证一遍。
    const fs::path built = work / "built.zip";
    std::string package_json;
    {
      std::FILE* f = std::fopen((src / "package.json").string().c_str(), "rb");
      if (f != nullptr) {
        char buf[8192];
        const std::size_t n = std::fread(buf, 1, sizeof(buf), f);
        package_json.assign(buf, n);
        std::fclose(f);
      }
    }
    std::string client_js;
    {
      std::FILE* f = std::fopen((src / "lib" / "client.js").string().c_str(), "rb");
      if (f != nullptr) {
        char buf[8192];
        const std::size_t n = std::fread(buf, 1, sizeof(buf), f);
        client_js.assign(buf, n);
        std::fclose(f);
      }
    }
    WriteFile(built, BuildZip({{"package.json", package_json},
                               {"lib/index.js", "export function apply() {}\n"},
                               {"lib/client.js", client_js}}));
    dsh::pluginhost::FetchResult result;
    const dsh::Status st =
        dsh::pluginhost::Install("zip:" + built.string(), (work / "zip-plugins").string(),
                                 std::string(), &result);
    DumpResult("zip:built", st, result);
    Check(st.ok(), "zip: 安装自造 zip 成功");
    if (st.ok()) {
      Check(result.entry == "lib/client.js", "zip 包入口是 lib/client.js（" + result.entry + "）");
      Check(fs::is_regular_file(fs::path(result.dir) / "lib" / "client.js", ec),
            "zip 解出 lib/client.js");
    }
  }
  if (!zip_arg.empty()) {
    const fs::path zip_path(zip_arg);
    Check(fs::is_regular_file(zip_path, ec), "命令行给的 zip 存在: " + zip_arg);
    dsh::pluginhost::FetchResult result;
    const dsh::Status st = dsh::pluginhost::Install(
        "zip:" + zip_arg, (work / "zip-real-plugins").string(), std::string(), &result);
    DumpResult("zip:real", st, result);
    Check(st.ok(), "zip: 安装真实 zip 成功（deflate 路径）");
    if (st.ok()) {
      Check(result.entry == "lib/client.js",
            "真实 zip 入口是 lib/client.js（" + result.entry + "）");
      Check(fs::is_regular_file(fs::path(result.dir) / "manifest.json", ec),
            "manifest.json 已写出");
      // zip 形态**不做** node_modules/.git 过滤（那是 local: 目录复制专属的规则：
      // zip 是插件作者/用户已经打好的包，里面有什么就装什么）。这里只确认
      // 造包时塞进去的 node_modules 确实被完整解出来，说明嵌套目录没问题。
      Check(fs::is_regular_file(fs::path(result.dir) / "node_modules" / "dep" / "index.js",
                                ec),
            "zip 里的 node_modules/dep/index.js 完整解出（zip 不过滤）");
    }
  }

  // ------------------------------------------------- 1b. local: 真实插件目录
  //
  // 真机验证用：--local /data/local/tmp/dsh-client-ui-goal/package
  // 这就是用户手上有原版插件编译产物（lib/client.js + package.json）的场景。
  if (!local_arg.empty()) {
    std::printf("\n== 1b. local: 真实插件目录 %s ==\n", local_arg.c_str());
    Check(fs::is_directory(fs::path(local_arg), ec), "给定目录存在");
    dsh::pluginhost::FetchResult result;
    const dsh::Status st = dsh::pluginhost::Install(
        "local:" + local_arg, (work / "real-plugins").string(), std::string(), &result);
    DumpResult("local:real", st, result);
    Check(st.ok(), "真实本地目录安装成功");
    if (st.ok()) {
      Check(result.entry == "lib/client.js",
            "入口是 lib/client.js（实际 " + result.entry + "）");
      Check(result.platform == "web", "platform=web（实际 " + result.platform + "）");
      Check(fs::is_regular_file(fs::path(result.dir) / "lib" / "client.js", ec),
            "插件目录里有 lib/client.js");
      Check(fs::is_regular_file(fs::path(result.dir) / "manifest.json", ec),
            "manifest.json 已写出");
      Check(fs::is_directory(fs::path(local_arg), ec), "源目录仍然存在（复制而非移动）");
    }

    // 同一条链路走一遍 RPC：plugin/install 会顺手编译 + 热载入，
    // compiled=true 才说明「装进来就能跑」，而不只是文件落盘。
    // DSH_PROBE_NO_ENGINE 用于「不链 QuickJS/Engine」的窄构建（例如验证
    // 没有 zlib 时走的自带 inflate 回退路径），编译期就把它整段裁掉。
#if !defined(DSH_PROBE_NO_ENGINE)
    if (engine_mode) {
      std::printf("\n== 1c. 端到端：Engine::PluginInstall(spec=local:...) ==\n");
      const fs::path home = work / "engine-home";
      fs::create_directories(home, ec);
      dsh::EngineConfig config;
      config.home_dir = home.string();
      config.cwd = home.string();
      config.bind_host = "127.0.0.1";
      config.bind_port = 6557;
      config.default_workspace_root = (home / "workspace").string();
      dsh::Engine engine(config);
      const dsh::Status started = engine.Start();
      Check(started.ok(), "engine.Start()（" + started.message() + "）");
      dsh::Json args(dsh::JsonObject{});
      args["spec"] = dsh::Json("local:" + local_arg);
      dsh::Json value(dsh::JsonObject{});
      const dsh::Status st2 = dsh::Engine::PluginInstall(args, &value, &engine);
      std::printf("  plugin/install: ok=%d code=%s message=%s\n", st2.ok() ? 1 : 0,
                  dsh::ErrorCodeName(st2.code()), st2.message().c_str());
      std::printf("  value=%s\n", value.dump().c_str());
      Check(st2.ok(), "plugin/install 成功");
      Check(value.get_string("entry") == "lib/client.js",
            "回包 entry=lib/client.js（" + value.get_string("entry") + "）");
      Check(value.get_bool("compiled", false), "compiled=true（字节码编译成功）");
      Check(value.get_bool("loaded", false), "loaded=true（apply 跑通）");
    }
#endif  // DSH_PROBE_NO_ENGINE
  }

  // ---------------------------------------------------------------- 3. 安全
  RunZipSecurityCases(work);

  std::printf("\n== 结果 ==\n");
  if (g_failures == 0) {
    std::printf("全部通过\n");
  } else {
    std::printf("失败 %d 项\n", g_failures);
  }
  return g_failures == 0 ? 0 : 1;
}
