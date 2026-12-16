# SPDX-License-Identifier: Apache-2.0
# src/pluginhost/shims/embed_shims.cmake —— 把 shims/*.js 内嵌成 C++ 头文件。
#
# 用法（CMake 构建期调用）：
#   cmake -DSHIM_DIR=<shims 目录> -DSHIM_OUT=<生成的头文件> -P embed_shims.cmake
#
# 编码方式：C++11 原始字符串字面量 R"DSHSHIM( ... )DSHSHIM"。
#   为什么不用转义字符串：shim 里有中文注释（UTF-8 多字节）、引号、反斜杠，
#   逐个转义既啰嗦又容易在 MSVC/Clang 之间踩编码差异。
#   为什么不用字节数组：60 KB 源码会膨胀成 450 KB 的 0x2f,0x3b,... 头文件，
#   编译期常量和可读性都更差（实测过：448151 字节）。
#   安全性：生成前用正则检查源码里没有 ")DSHSHIM"，命中就直接 FATAL_ERROR
#   并提示换分隔符——宁可配置期报错，也不要产出一个截断的字符串。
#
# 生成内容：
#   struct ShimSource { const char* name; const char* code; unsigned int size; };
#   kShimSources[]  —— 按依赖顺序排列（_internal 最先，loader 其次）。
# 顺序 = 求值顺序，不能乱：
#   loader.js      定义 __dshRegister / require / __ModuleLoader__；
#   _internal.js   共享内核（元素标记、浅比较、currentFiber、调度槽）；
#   jsx-runtime.js 自动 JSX 运行时；
#   react.js       元素工厂 + hooks；
#   reconciler.js  协调器（把 scheduleUpdate 装回 _internal）；
#   react-dom.js   portal / flushSync；
#   clsx.js        className 拼接；
#   以下两个只在 -DSHIM_INCLUDE_TEST_ASSETS=ON 时内嵌（探针用，生产产物要裁掉）：
#   test/cases.js  Node 与 QuickJS 共用的语义用例集；
#   test/fixtures/layout-bottom.client.js  原版真实插件 bundle（一字未改）。
set(SHIM_FILES
  "${SHIM_DIR}/loader.js"
  # 无头 DOM 替身：原版 bundle 直接用 document.createElement / window.setTimeout /
  # localStorage / URL.createObjectURL。必须在 _internal 之前装好，且早于任何插件。
  "${SHIM_DIR}/dom.js"
  "${SHIM_DIR}/_internal.js"
  "${SHIM_DIR}/jsx-runtime.js"
  "${SHIM_DIR}/react.js"
  "${SHIM_DIR}/reconciler.js"
  "${SHIM_DIR}/react-dom.js"
  "${SHIM_DIR}/clsx.js"
  # 客户端插件的运行期依赖替身（原版 require('@deepseek-ai/cordis') 等）：
  # 顺序在 React 之后、ui-primitives 之前，因为它们只依赖 loader/_internal。
  "${SHIM_DIR}/cordis.js"
  "${SHIM_DIR}/client-store.js"
  "${SHIM_DIR}/ui-slots.js"
  # @deepseek-ai/dsh-client-runtime/client 的纯函数替身（会话事件判别、消息分块、
  # 路径显示、设置绑定…）。8 个原版插件在 apply 第一句就 require 它，缺了就
  # "createSnapshotStore is not a function"。依赖 client-store，必须排在后面。
  "${SHIM_DIR}/runtime-client.js"
  # 客户端插件缺的三个运行期依赖（原版 npm 包逐个 grep 出的 require 面）：
  #   schema-form.js  @deepseek-ai/dsh-client-schema-form（纯函数，无 React）
  #   web-react.js    @deepseek-ai/dsh-client-web-react（依赖 react / jsx-runtime /
  #                   ui-slots，所以排在 ui-slots 之后）
  #   virtual.js      @tanstack/react-virtual + @tanstack/virtual-core（退化全量）
  # runtime-client.js 由上面的块登记；它在运行期按需读 schema-form 与 ui-slots，
  # 所以本块必须排在它前面。
  "${SHIM_DIR}/schema-form.js"
  "${SHIM_DIR}/web-react.js"
  "${SHIM_DIR}/virtual.js"
  # ctx 扩展：把 C++ 注入的四个方法（log/endpoint/settings/on）补成原版
  # cordis ctx 的形态（effect/slots/locale/sessions/remote/uiConversation）。
  "${SHIM_DIR}/ctx-compat.js"
  # 真实数据接线：把 ctx.sessions / ctx.remote 换成读内核数据的实现
  # （global.__dshHostBridge -> Router）。必须排在 ctx-compat 之后：
  # 它靠包装 __dshExtendContext 接管 sessions/remote 两个门面。
  "${SHIM_DIR}/ctx-data.js"
  # 槽位组件的全局标准 kit：把 ctx.slots.provideRoot 的贡献真的收集起来，
  # 并给缺省域插件兜底「恒空/恒允许」的稳定观测源。必须排在 ctx-compat 之后
  # （ctx.slots 由它创建），也必须在 ctx-data 之后（后者也要包 __dshExtendContext，
  # 顺序决定包装链：本文件在最外圈，于是它拿到的 ctx 已经带真实数据面）。
  "${SHIM_DIR}/slot-props.js"
  # 插件运行所需的 Node 内置模块（node:buffer / node:fs[.promises] / node:os /
  # node:crypto）与明确缺席的 fetch。它们的 IO 全部经 global.__dshHostBridge
  # 转发到内核的 plugin/fs 端点（src/core/engine.cc 的 Engine::PluginFs），
  # JS 侧不自己造文件访问。必须排在 loader.js 之后（要用 __dshRegister），
  # 与其它 shim 没有依赖关系，所以放最后。
  "${SHIM_DIR}/node-builtins.js"
)

# ui-primitives 的 shim（54/69 个原版插件依赖）。它们体积大（blocks.js 190 KB、
# controls.js 110 KB、data.js 280 KB），所以单独列。
# 顺序要求：
#   data.js         生成的数据表（类名映射 / CSS 文本 / 图标元数据），controls 与
#                   index 都要读它，必须最先；
#   controls.js     基础控件 + 图标 + 纯函数（读 data + clsx + jsx-runtime）；
#   blocks.js       内容块 / 设置表单（同上）；
#   blocks-index.js 两半的聚合入口（先注册，作为兜底）；
#   index.js        最终聚合入口（后注册、覆盖，带上完整的 CSS 注册表）。
foreach(extra
  "ui-primitives/data.js"
  "ui-primitives/controls.js"
  "ui-primitives/blocks.js"
  "ui-primitives/blocks-index.js"
  "ui-primitives/index.js"
)
  if(EXISTS "${SHIM_DIR}/${extra}")
    list(APPEND SHIM_FILES "${SHIM_DIR}/${extra}")
  endif()
endforeach()
if(SHIM_INCLUDE_TEST_ASSETS)
  list(APPEND SHIM_FILES
    "${SHIM_DIR}/test/cases.js"
    "${SHIM_DIR}/test/fixtures/layout-bottom.client.js"
  )
endif()

set(DELIM "DSHSHIM")
set(OUT "")
string(APPEND OUT "// SPDX-License-Identifier: Apache-2.0\n")
string(APPEND OUT "// 生成文件，勿手改：由 src/pluginhost/shims/embed_shims.cmake 从 .js 源码生成。\n")
string(APPEND OUT "// 重新生成：cmake -DSHIM_DIR=... -DSHIM_OUT=... -P embed_shims.cmake\n")
string(APPEND OUT "#pragma once\n\n")
string(APPEND OUT "namespace dsh::pluginhost::shims::embedded {\n\n")
string(APPEND OUT "struct ShimSource {\n")
string(APPEND OUT "  const char* name;   // 相对 shims/ 的路径，例如 \"react/jsx-runtime\"\n")
string(APPEND OUT "  const char* code;   // ES2020 源码（UTF-8，不含结尾 NUL）\n")
string(APPEND OUT "  unsigned int size;  // 字节数\n")
string(APPEND OUT "};\n\n")

set(TABLE "")
set(COUNT 0)
foreach(SRC IN LISTS SHIM_FILES)
  # 清单里的每个文件都是**必需**的：缺一个就 FATAL_ERROR，绝不 continue()。
  # 原先这里静默跳过，于是 .gitignore 误伤 _internal.js 时构建照样「成功」，
  # 产物却在运行期 __dshRequire('_internal') 抛错，插件 UI 整条链路不可用
  # （1.9.21 审计高 #1）。宁可配置期失败，也不要产出残包。
  if(NOT EXISTS "${SRC}")
    message(FATAL_ERROR "missing shim: ${SRC}（清单里的 shim 必须存在；若文件确实不该入库，请从 SHIM_FILES 里删掉）")
  endif()
  file(RELATIVE_PATH REL "${SHIM_DIR}" "${SRC}")
  string(REGEX REPLACE "[^A-Za-z0-9]" "_" SYM "${REL}")
  file(READ "${SRC}" CONTENT)

  # 可选：剥掉整行注释与空行再内嵌（默认开）。
  #   规则只有两条：trim 后以 "//" 开头的整行、以及纯空行。
  #   安全前提：shim 里没有块注释，也没有"模板字符串里出现 // 开头行"；
  #   tools/strip_shims_check.cjs 用同一条规则在 Node 里跑一遍全部用例证明语义不变。
  #   效果：61 KB -> 40 KB（体积目标 < 40 KB），注释仍留在源文件里可 review。
  if(SHIM_STRIP_COMMENTS)
    # 文件开头的 license/说明块（没有前导换行，单独处理）。
    string(REGEX REPLACE "^([ \t]*//[^\n]*\n)+" "" CONTENT "${CONTENT}")
    string(REGEX REPLACE "\n[ \t]*//[^\n]*" "" CONTENT "${CONTENT}")
    string(REGEX REPLACE "\n[ \t]*\n" "\n" CONTENT "${CONTENT}")
  endif()

  string(FIND "${CONTENT}" ")${DELIM}\"" CLASH)
  if(NOT CLASH EQUAL -1)
    message(FATAL_ERROR "shim ${REL} 含有原始字符串分隔符 )${DELIM}\"，请换一个分隔符")
  endif()
  string(LENGTH "${CONTENT}" BYTE_LEN)
  set(RAW_OPEN "R\"${DELIM}(")
  set(RAW_CLOSE ")${DELIM}\"")
  string(APPEND OUT "inline constexpr const char ${SYM}[] = ${RAW_OPEN}${CONTENT}${RAW_CLOSE};\n")
  string(APPEND OUT "inline constexpr unsigned int ${SYM}_len = ${BYTE_LEN};\n\n")
  string(APPEND TABLE "  {\"${REL}\", ${SYM}, ${SYM}_len},\n")
  math(EXPR COUNT "${COUNT} + 1")
endforeach()

string(APPEND OUT "inline constexpr ShimSource kShimSources[] = {\n${TABLE}};\n")
string(APPEND OUT "inline constexpr unsigned int kShimSourceCount = ${COUNT};\n\n")
string(APPEND OUT "}  // namespace dsh::pluginhost::shims::embedded\n")

file(WRITE "${SHIM_OUT}" "${OUT}")
message(STATUS "embedded ${COUNT} shim(s) -> ${SHIM_OUT}")