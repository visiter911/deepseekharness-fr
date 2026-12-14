// SPDX-License-Identifier: Apache-2.0
// tools/spec_url_probe.cc —— 验证「用户直接粘贴网址」能被 ParseSpec 归一化。
//
// 为什么单独一个探针：ParseSpec 是 fetch.cc 内部的纯字符串函数，
// 不依赖 Engine、不依赖网络。用真站点的 URL 形态逐个喂进去，断言它被
// 归一成 github: / npm: 的写法，而不是被当成 npm 包名报「含非法字符」。
//
// 只读 + 本地：除一个真下载用例外，其余不发起任何网络请求。
#include <cstdio>
#include <string>
#include <vector>

#include "fetch_internal.h"

namespace {

int g_failures = 0;

void Check(bool ok, const std::string& what) {
  if (!ok) {
    ++g_failures;
    std::printf("[FAIL] %s\n", what.c_str());
  } else {
    std::printf("[ok] %s\n", what.c_str());
  }
}

/// 归一化的期望结果。
struct Case {
  const char* input;
  const char* expect;   ///< 归一后的 spec 文本（空串表示应报错而不是归一）
  const char* why;      ///< 断言描述
};

}  // namespace

int main() {
  std::setvbuf(stdout, nullptr, _IONBF, 0);
  std::printf("[0] 网址归一化：用户从安装页粘贴的一整条网址\n");

  const std::vector<Case> cases = {
      {"https://github.com/jonschlinkert/is-number",
       "github:jonschlinkert/is-number", "GitHub 仓库地址"},
      {"https://github.com/jonschlinkert/is-number.git",
       "github:jonschlinkert/is-number", "带 .git 后缀"},
      {"https://github.com/jonschlinkert/is-number/",
       "github:jonschlinkert/is-number", "尾斜杠"},
      {"https://github.com/jonschlinkert/is-number/tree/master",
       "github:jonschlinkert/is-number#master", "tree 页面带分支"},
      {"https://github.com/jonschlinkert/is-number/releases/tag/v7.0.0",
       "github:jonschlinkert/is-number#v7.0.0", "releases/tag 页面带标签"},
      {"https://github.com/jonschlinkert/is-number/commit/abc123",
       "github:jonschlinkert/is-number#abc123", "commit 页面带 sha"},
      {"https://github.com/jonschlinkert/is-number?tab=readme",
       "github:jonschlinkert/is-number", "带 query 的页面地址"},
      {"https://www.github.com/jonschlinkert/is-number",
       "github:jonschlinkert/is-number", "www. 前缀"},
      {"github.com/jonschlinkert/is-number",
       "github:jonschlinkert/is-number", "不带协议"},
      {"https://www.npmjs.com/package/is-number",
       "npm:is-number", "npm 包页面"},
      {"https://www.npmjs.com/package/is-number/v/7.0.0",
       "npm:is-number@7.0.0", "npm 包页面带版本"},
      {"https://www.npmjs.com/package/@types/node",
       "npm:@types/node", "scope 包"},
      // 非 URL 的普通输入必须原样走既有分支，不能被归一化误伤。
      {"is-number", "npm:is-number", "裸包名（既有行为不变）"},
      {"@types/node", "npm:@types/node", "裸 scope 包名"},
      {"is-number@7.0.0", "npm:is-number@7.0.0", "裸包名带版本"},
      {"github:jonschlinkert/is-number",
       "github:jonschlinkert/is-number", "既有 github: 写法不变"},
  };

  for (const Case& c : cases) {
    dsh::pluginhost::archive::Spec spec;
    const dsh::Status st = dsh::pluginhost::archive::ParseSpec(c.input, &spec);
    // 把解析结果还原成 spec 文本，与期望比对。
    std::string actual;
    switch (spec.kind) {
      case dsh::pluginhost::archive::Spec::Kind::kLocal:
        actual = "local:" + spec.path;
        break;
      case dsh::pluginhost::archive::Spec::Kind::kZip:
        actual = "zip:" + spec.path;
        break;
      case dsh::pluginhost::archive::Spec::Kind::kGithub:
        actual = "github:" + spec.name +
                 (spec.ref == "HEAD" ? std::string() : "#" + spec.ref);
        break;
      case dsh::pluginhost::archive::Spec::Kind::kNpm:
        actual = "npm:" + spec.name +
                 (spec.version.empty() ? std::string() : "@" + spec.version);
        break;
    }
    const std::string expected = c.expect;
    Check(st.ok() && actual == expected,
          std::string(c.why) + " -> " + actual +
              (st.ok() ? std::string() : "（解析失败: " + st.message() + "）"));
  }

  // 明确的「不能归一」的输入：必须报可读错误，而不是悄悄当成 npm 包名。
  {
    const std::vector<std::pair<const char*, const char*>> bad = {
        {"https://example.com/foo/bar", "非 GitHub/npm 站点"},
        {"https://github.com/onlyowner", "GitHub 地址缺 repo 段"},
        {"ftp://github.com/a/b", "不支持的协议"},
    };
    for (const auto& b : bad) {
      dsh::pluginhost::archive::Spec spec;
      const dsh::Status st = dsh::pluginhost::archive::ParseSpec(b.first, &spec);
      Check(!st.ok() && st.message().find("npm spec 含非法字符") == std::string::npos,
            std::string("应给出可读原因而不是『含非法字符』: ") + b.second +
                " -> " + (st.ok() ? std::string("(意外成功)") : st.message()));
    }
  }

  std::printf("\n=== failures: %d ===\n", g_failures);
  return g_failures;
}
