cmake_minimum_required(VERSION 3.22)
# 需要 C：third_party/quickjs 是 C 代码。写成 LANGUAGES C CXX 后
# C 编译器才会被启用，否则 CMake 在 quickjs 目标上报
# "can not determine linker language"。
project(dsh_core_cpp VERSION 0.1.0 LANGUAGES C CXX)

set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)
set(CMAKE_POSITION_INDEPENDENT_CODE ON)

if(NOT CMAKE_BUILD_TYPE)
  set(CMAKE_BUILD_TYPE Release CACHE STRING "" FORCE)
endif()

option(DSH_BUILD_TESTS "Build unit tests" ON)
option(DSH_WERROR "Treat warnings as errors" OFF)

# macOS/MSVC 之外的桌面构建才是本内核的产物目标：Android(Linux) 是主产物，
# 桌面 Linux 用于开发调试。**Windows/MSVC 从来不是目标平台**——内核里有多处
# Android/Linux 专用实现（dlopen libcrypto、setpgid、CLOCK_REALTIME、
# sys/time.h 等），QuickJS 也只在 C99+GNU 扩展下能编。
#
# 因此 MSVC 构建走「明确跳过 Android/Linux 专用目标」的路线：能编的照常编
# （foundation/session/llm/loop/tools/werkflow/... 与 dsh_tests），编不了的
# 在 configure 期打印 STATUS 明示跳过，而不是让默认构建在编译中途炸掉。
# 条件**只按 MSVC** 判断：Linux/Android 下这份跳过逻辑完全不生效，行为与之前一致。
if(MSVC)
  set(DSH_POSIX_ONLY_REASON "Android/Linux only")
  message(STATUS "MSVC: desktop MSVC is not a product target; skipping Android/Linux-only targets (see DSH_POSIX_ONLY_REASON)")
endif()

if(MSVC)
  add_compile_options(/W4 /utf-8 /permissive- /Zc:__cplusplus /EHsc)
  if(DSH_WERROR)
    add_compile_options(/WX)
  endif()
else()
  add_compile_options(-Wall -Wextra -Wpedantic)
  if(DSH_WERROR)
    add_compile_options(-Werror)
  endif()
endif()

# 第三方：QuickJS 插件宿主引擎（静态库，只有 plugins 模块用到）。
# MSVC 跳过：QuickJS 是 C99 + GNU 扩展（__attribute__((packed))、sys/time.h），
# MSVC 编不过，也没有 Windows 产物需要它（Windows 侧真正的内核来自 NDK）。
if(MSVC)
  message(STATUS "MSVC: skipping third_party/quickjs (Android/Linux only)")
elseif(EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/third_party/quickjs/CMakeLists.txt")
  add_subdirectory("third_party/quickjs")
endif()

# 每个模块一个静态库，最终由 dsh_core 汇总；FFI 层再包一层共享库。
set(DSH_MODULES
  foundation
  # attachment：图片/文件附件的数据通道（src/attachment/）。只依赖 foundation，
  # 由 core 在 RegisterEndpoints 里注册 session/attachment、并在派生历史投影里
  # 调 BlockWireText（原版 dsh-attachment + dsh-attachment-local）。
  attachment
  # account：account/* 的占位端点组（src/account/）。只依赖 foundation，
  # 由 core 在 RegisterEndpoints 里注册；排在 core 之前编译。
  account
  # actioncards：原版 dsh-action-cards（propose_action 工具 + actionCards 投影 +
  # actionCards/act 端点）。只依赖 foundation；会话事件的读写走 runtime.h 的端口，
  # 由 core 在 Engine 成员函数体内安装（engine_glue.h 的宏）。
  actioncards
  wire
  # net：出站客户端（WS 客户端 / 桥接一元转发）。不参与服务端监听，
  # 只做「主动连出去」，所以单独成模块，避免和 foundation 的 IO 基元混住。
  net
  session
  llm
  loop
  # autoresume：rc2 会话自动续跑（SessionAutoResume）的内核等价物。只依赖
  # foundation；存储/恢复/推帧由 core 注入（见 src/autoresume/scheduler.h）。
  autoresume
  tools
  # workflow：原版 dsh-tool-workflow / dsh-workflow 的内核等价物（工具声明 + 四条
  # tool-workflow/* durable 事件 + 记录器）。执行引擎缺口见 src/workflow/tool.h。
  workflow

  # ToolResult 定义，不依赖 core（装配层只 include 它的头并转发一行）。
  workspace
  questions
  settings
  schedule
  plugins
  # recommend：插件市场索引服务（pluginMarket/*）+ 推荐空态。
  # 原版 dsh-plugin-market 的索引校验/抓取是纯离线逻辑，手机内核直接实现。
  recommend
  # skills：原版 dsh-skill / dsh-skill-filesystem / dsh-tool-skill 的内核等价物
  # （技能目录发现 + skills/list 端点 + 模型工具 skill）。只依赖 foundation；
  # 会话定位由 core 在 Engine::Start 里通过 skills::Attach 交回调。
  skills
  # team：原版 dsh-agent-team + dsh-tool-agent-team（任务板四工具 + agentTeam 投影）。
  # 只依赖 foundation + tools（ToolResult 信封）。
  team
  pluginhost
  # auxiliary：0.4 辅助模型 + 会话标题 LLM 的**纯逻辑层**（路线解析/推理等级/
  # 提示词/输出解析）。单独成库是因为 dsh_core_engine 依赖 quickjs，MSVC 下编不了，
  # 而 dsh_tests 要能单测这部分。必须排在 core 之前（core 链接它）。
  auxiliary
  # subagent：P3 fork 继承切点的纯函数（目录名必须与模块名一致；理由同上：
  # core 编不了，测试要能链接到 dsh_subagentfork）。
  subagent
  core
)

# MSVC 下必须跳过的模块（实测编译失败，错误码见右侧注释）：
#   net        —— src/net/ed25519.cc 用 dlfcn.h / fcntl.h（dlopen 系统 libcrypto）
#   team       —— src/team/team_board.cc 用 CLOCK_REALTIME / clock_gettime
#   pluginhost —— PUBLIC 链接 quickjs，且 host.cc 依赖 JSRuntime
#   recommend  —— PUBLIC 链接 dsh_net（被 net 连带）
#   core       —— engine.cc 直接 include pluginhost/{host,event_bus,data_bridge,serialize}.h
# 其余模块（foundation/session/llm/loop/tools/workspace/... 共 17 个）在 MSVC 下照常构建。
if(MSVC)
  set(DSH_MSVC_SKIPPED_MODULES net team pluginhost recommend core)
endif()

foreach(mod ${DSH_MODULES})
  if(MSVC AND mod IN_LIST DSH_MSVC_SKIPPED_MODULES)
    message(STATUS "MSVC: skipping src/${mod} (Android/Linux only)")
  elseif(EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/src/${mod}/CMakeLists.txt")
    add_subdirectory("src/${mod}")
  endif()
endforeach()

# FFI 层（共享库）只把 dsh_core_engine 包一层，MSVC 下 engine 不构建，故一并跳过。
if(MSVC)
  message(STATUS "MSVC: skipping src/ffi (Android/Linux only)")
elseif(EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/src/ffi/CMakeLists.txt")
  add_subdirectory("src/ffi")
endif()

# tools/ 里的 smoke 是可执行文件：Android 上不需要（也用不起来），只在桌面构建。
# MSVC 仍进入 tools/（其中多数探针只链 dsh_llm/dsh_loop/dsh_autoresume/dsh_tools 等可编库），
# 但链接 dsh_core_engine / quickjs 的探针逐个在 tools/CMakeLists.txt 里按 MSVC 跳过。
if(NOT ANDROID AND EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/tools/CMakeLists.txt")
  add_subdirectory(tools)
endif()

if(DSH_BUILD_TESTS AND EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/tests/CMakeLists.txt")
  enable_testing()
  add_subdirectory(tests)
endif()