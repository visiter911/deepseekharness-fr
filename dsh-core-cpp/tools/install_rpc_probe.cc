// tools/install_rpc_probe.cc —— plugin/install、plugin/list、plugin/uninstall 的
// 端到端探针：真建一个 Engine（home_dir 指到临时目录），直接调三个静态
// RPC handler，验证「wire 层 args 形状 -> fetch -> manifest -> 列表 -> 删除」
// 这一整条链，而不是只测 fetch.cc。
//
// 与 fetch_probe 的分工：fetch_probe 测下载/解包/安全边界（不依赖 Engine）；
// 本探针测装配（pluginsDir 从 EngineConfig.home_dir 派生、错误分类前缀、
// JSON 返回值形状）。
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <string>
#include <system_error>

#include "dsh/core/engine.h"
#include "dsh/core/json.h"

namespace fs = std::filesystem;

namespace {

int g_failures = 0;

void Check(bool ok, const std::string& what) {
  std::printf("  [%s] %s\n", ok ? "ok" : "FAIL", what.c_str());
  if (!ok) ++g_failures;
}

std::string Spec_Get(const dsh::Json& v, const char* key) { return v.get_string(key); }

}  // namespace

int main(int argc, char** argv) {
  std::string home = "/data/local/tmp/install-rpc-probe";
  std::string spec = "is-number";
  bool offline = false;
  bool spec_given = false;
  for (int i = 1; i < argc; ++i) {
    const std::string arg = argv[i];
    if (arg == "--offline") {
      offline = true;
    } else if (arg == "--spec" && i + 1 < argc) {
      spec = argv[++i];
      spec_given = true;
    } else {
      home = arg;
    }
  }
  std::error_code ec;
  fs::remove_all(home, ec);
  fs::create_directories(home, ec);
  std::printf("install_rpc_probe: home=%s offline=%d\n", home.c_str(), offline ? 1 : 0);

  dsh::EngineConfig config;
  config.home_dir = home;
  config.cwd = home;
  dsh::Engine engine(config);
  // 装成功的 id：卸载用例要用它，而不是硬编码 "is-number"
  // （--spec 可以指向别的包）。
  std::string installed_id;
  const std::string want_source =
      spec.rfind("github:", 0) == 0 ? "github" : "npm";

  if (!offline) {
    std::printf("\n== plugin/install（wire 扁平 args） ==\n");
    dsh::Json args(dsh::JsonObject{});
    args["spec"] = dsh::Json(spec);
    dsh::Json value(dsh::JsonObject{});
    const dsh::Status st = dsh::Engine::PluginInstall(args, &value, &engine);
    std::printf("  status ok=%d code=%s message=%s\n", st.ok() ? 1 : 0,
                dsh::ErrorCodeName(st.code()), st.message().c_str());
    Check(st.ok(), "plugin/install 成功");
    if (st.ok()) {
      std::printf("  value=%s\n", value.dump().c_str());
      // id 由 package.json 的 name 派生（scope 里的 '/' 换成 '_'）。
      Check(!Spec_Get(value, "id").empty(), "回包 id 非空：" + Spec_Get(value, "id"));
      Check(!Spec_Get(value, "version").empty(), "回包 version 非空");
      // entry 取自 package.json 的 main，缺省才是 index.js；
      // 所以要断言的是「入口文件确实解出来了」，而不是硬编码文件名。
      const std::string entry = Spec_Get(value, "entry");
      Check(!entry.empty(), "回包 entry 非空：" + entry);
      Check(fs::is_regular_file(fs::path(Spec_Get(value, "dir")) / entry, ec),
            "入口文件确实存在：" + entry);
      // 目录必须在 <home>/plugins 下，说明 pluginsDir 是从 EngineConfig 派生的。
      const std::string dir = Spec_Get(value, "dir");
      Check(dir.find(home + "/plugins/") != std::string::npos,
            "dir 位于 <home>/plugins 下（" + dir + "）");
      installed_id = Spec_Get(value, "id");
    }
  }

  std::printf("\n== plugin/list ==\n");
  {
    dsh::Json args(dsh::JsonObject{});
    dsh::Json value(dsh::JsonObject{});
    const dsh::Status st = dsh::Engine::PluginList(args, &value, &engine);
    Check(st.ok(), "plugin/list 成功");
    const dsh::Json* plugins = value.find("plugins");
    Check(plugins != nullptr && plugins->is_array(), "回包有 plugins 数组");
    if (plugins != nullptr && plugins->is_array()) {
      const std::size_t want = offline ? 0 : 1;
      Check(plugins->array().size() == want,
            "插件数量 " + std::to_string(plugins->array().size()) + "（期望 " +
                std::to_string(want) + "）");
      if (!plugins->array().empty()) {
        const dsh::Json& row = plugins->array().front();
        Check(!row.get_string("id").empty(), "列表首行 id 非空");
        Check(row.get_string("source") == want_source,
              "列表首行 source=" + want_source);
      }
    }
  }

  std::printf("\n== plugin/uninstall ==\n");
  {
    dsh::Json args(dsh::JsonObject{});
    args["id"] = dsh::Json(installed_id.empty() ? std::string("is-number") : installed_id);
    dsh::Json value(dsh::JsonObject{});
    const dsh::Status st = dsh::Engine::PluginUninstall(args, &value, &engine);
    if (offline) {
      Check(st.code() == dsh::ErrorCode::kNotFound, "离线时空清单 -> 卸载报「不存在」");
    } else {
      Check(st.ok(), "plugin/uninstall 成功");
      Check(!fs::exists(fs::path(home) / "plugins" / installed_id, ec),
            "插件目录已删除");
    }
  }

  std::printf("\n== 错误分类 ==\n");
  {
    // 空 spec -> 参数错误（不是网络错误）。
    dsh::Json args(dsh::JsonObject{});
    dsh::Json value(dsh::JsonObject{});
    const dsh::Status st = dsh::Engine::PluginInstall(args, &value, &engine);
    Check(st.code() == dsh::ErrorCode::kArgumentsInvalid, "空 spec 报参数错误");
  }
  {
    // 非法 id -> 路径逃逸（不是落盘失败）。
    dsh::Json args(dsh::JsonObject{});
    args["id"] = dsh::Json(std::string("../etc"));
    dsh::Json value(dsh::JsonObject{});
    const dsh::Status st = dsh::Engine::PluginUninstall(args, &value, &engine);
    Check(st.code() == dsh::ErrorCode::kForbidden, "非法 id 报路径逃逸");
  }
  if (!offline) {
    dsh::Json args(dsh::JsonObject{});
    args["spec"] = dsh::Json(std::string("dsh-probe-package-that-does-not-exist-zzz"));
    dsh::Json value(dsh::JsonObject{});
    const dsh::Status st = dsh::Engine::PluginInstall(args, &value, &engine);
    Check(st.code() == dsh::ErrorCode::kNotFound, "不存在的包报 kNotFound");
    Check(st.message().find("包不存在") != std::string::npos,
          "message 带「包不存在」前缀：" + st.message().substr(0, 48));
  }

  fs::remove_all(home, ec);
  std::printf("\n== 结果 ==\n");
  if (g_failures == 0) {
    std::printf("全部通过\n");
  } else {
    std::printf("失败 %d 项\n", g_failures);
  }
  return g_failures == 0 ? 0 : 1;
}
