# smoke：链接 dsh_core_engine，所以继承 Engine 的 QuickJS 依赖（MSVC 下不构建）。
if(MSVC)
  message(STATUS "MSVC: skipping tools/dsh_smoke (Android/Linux only)")
else()
  add_executable(dsh_smoke smoke.cc)
  target_include_directories(dsh_smoke PRIVATE
    ${CMAKE_CURRENT_SOURCE_DIR}/../include
    ${CMAKE_CURRENT_SOURCE_DIR}/../src/core/include
  )
  target_compile_features(dsh_smoke PRIVATE cxx_std_20)
  target_link_libraries(dsh_smoke PRIVATE dsh_core_engine)
  target_link_libraries(dsh_smoke PRIVATE ws2_32 bcrypt)
endif()

# render_probe：验证 React 元素树序列化 + 记录型 hooks + 回调表。
#
# 只在非 MSVC 的桌面工具链上声明目标：quickjs 是 C99 + GNU 扩展（复合字面量、
# __attribute__((packed))、sys/time.h），MSVC 既编不过也不需要编（Windows 上
# 真正的产物来自 NDK）。MSVC 下用下面的手工命令交叉编译到安卓跑：
#
#   clang++ --target=x86_64-linux-android24 #     --sysroot=<ndk>/toolchains/llvm/prebuilt/windows-x86_64/sysroot #     -O2 -fPIE -pie -static-libstdc++ -w #     -I include -I src/pluginhost/include -I third_party/quickjs #     tools/render_probe.cc src/pluginhost/serialize.cc src/foundation/json.cc #     third_party/quickjs/{quickjs,libregexp,libunicode,cutils,dtoa}.c #     -lm -o render_probe
#
# 实测（NDK 27.2.12479018 / x86_64 模拟器）：输出见 tools/render_probe.cc 顶部。
if(NOT MSVC)
  add_executable(dsh_render_probe render_probe.cc)
  target_include_directories(dsh_render_probe PRIVATE
    ${CMAKE_CURRENT_SOURCE_DIR}/../include
    ${CMAKE_CURRENT_SOURCE_DIR}/../src/pluginhost/include
  )
  target_compile_features(dsh_render_probe PRIVATE cxx_std_20)
  target_link_libraries(dsh_render_probe PRIVATE dsh_pluginhost quickjs)
endif()
# install_rpc_probe：plugin/install、plugin/list、plugin/uninstall 的端到端探针。
# 链接 dsh_core_engine（三个 handler 是 Engine 的静态成员），因此也把
# quickjs 拖进来；Android 上没有问题，桌面 MSVC 上目标可能因 quickjs.h 的
# C99 复合字面量编不过——探针只在 Android 构建里定义。
# 注意：根 CMakeLists 只在非 ANDROID 构建里 add_subdirectory(tools)，所以本文件
# 里的探针目标只在桌面构建里生成；Android 上跑探针沿用仓库既有做法（dns_probe /
# tls_probe 同款）：用 NDK clang 手工编，命令行写在 tools/fetch_probe.cc 顶部。
# MSVC 跳过：链接 dsh_core_engine（QuickJS 依赖），Windows 下不构建。
if(MSVC)
  message(STATUS "MSVC: skipping tools/dsh_install_rpc_probe (Android/Linux only)")
else()
  add_executable(dsh_install_rpc_probe install_rpc_probe.cc)
  target_include_directories(dsh_install_rpc_probe PRIVATE
    ${CMAKE_CURRENT_SOURCE_DIR}/../include
    ${CMAKE_CURRENT_SOURCE_DIR}/../src/core/include
  )
  target_compile_features(dsh_install_rpc_probe PRIVATE cxx_std_20)
  target_link_libraries(dsh_install_rpc_probe PRIVATE dsh_core_engine)
  if(WIN32)
    target_link_libraries(dsh_install_rpc_probe PRIVATE ws2_32 bcrypt)
  endif()
endif()

# idle_timeout_probe：LLM 流式读空闲超时 + 错误码分类的真跑探针
# （tools/idle_timeout_probe.cc）。只链 dsh_llm + dsh_foundation，不需要 Engine。
# 四个用例：分片间隔 8s vs 上限 5s 必判 TIMEOUT、健康流不误报、静默半开必判
# TIMEOUT、429 必报 RATE_LIMIT。
add_executable(dsh_idle_timeout_probe idle_timeout_probe.cc)
target_include_directories(dsh_idle_timeout_probe PRIVATE
  ${CMAKE_CURRENT_SOURCE_DIR}/../include
  ${CMAKE_CURRENT_SOURCE_DIR}/../src/llm/include
)
target_compile_features(dsh_idle_timeout_probe PRIVATE cxx_std_20)
target_link_libraries(dsh_idle_timeout_probe PRIVATE dsh_llm)
if(WIN32)
  target_link_libraries(dsh_idle_timeout_probe PRIVATE ws2_32 bcrypt)
endif()

# latest_reminder_probe：rc2 latest-reminder 行的渲染与消息形状（tools/r2d_latest_reminder_probe.cc）。
# 纯函数探针：只链 dsh_loop（不需要 Engine、不需要 quickjs），MSVC/Android 都能编。
add_executable(dsh_latest_reminder_probe r2d_latest_reminder_probe.cc)
target_include_directories(dsh_latest_reminder_probe PRIVATE
  ${CMAKE_CURRENT_SOURCE_DIR}/../include
  ${CMAKE_CURRENT_SOURCE_DIR}/../src/loop/include
)
target_compile_features(dsh_latest_reminder_probe PRIVATE cxx_std_20)
target_link_libraries(dsh_latest_reminder_probe PRIVATE dsh_loop)

# r2h_auto_resume_probe：批次3 会话自动续跑的纯逻辑对拍（src/autoresume/）。
# 只链 dsh_autoresume（不碰 Engine、不需要 quickjs），MSVC/Android 都能编。
add_executable(dsh_r2h_auto_resume_probe r2h_auto_resume_probe.cc)
target_include_directories(dsh_r2h_auto_resume_probe PRIVATE
  ${CMAKE_CURRENT_SOURCE_DIR}/../include
  ${CMAKE_CURRENT_SOURCE_DIR}/../src/autoresume/include
)
target_compile_features(dsh_r2h_auto_resume_probe PRIVATE cxx_std_20)
target_link_libraries(dsh_r2h_auto_resume_probe PRIVATE dsh_autoresume)

# r2s_session_list_probe：1.9.13 回归 —— Engine::SessionList 自死锁。
# 真的起一个 Engine 并走 HTTP session/list（只链 dsh_core_engine）。
# 安卓上直接跑：adb push 到 /data/local/tmp 再执行；桌面 MSVC 编不了 core（quickjs）。
# MSVC 跳过：链接 dsh_core_engine（QuickJS 依赖），Windows 下不构建。
if(MSVC)
  message(STATUS "MSVC: skipping tools/dsh_r2s_session_list_probe (Android/Linux only)")
else()
  add_executable(dsh_r2s_session_list_probe r2s_session_list_probe.cc)
  target_include_directories(dsh_r2s_session_list_probe PRIVATE
    ${CMAKE_CURRENT_SOURCE_DIR}/../include
    ${CMAKE_CURRENT_SOURCE_DIR}/../src/core/include)
  target_compile_features(dsh_r2s_session_list_probe PRIVATE cxx_std_20)
  target_link_libraries(dsh_r2s_session_list_probe PRIVATE dsh_core_engine)
endif()

# r3x_forcekill_probe：1.9.15 强杀回归复现（真 Engine + 预置强杀现场）。
# 与 t77_engine_probe 同款：只在非 MSVC 的桌面/Android 构建里声明（Engine 依赖 quickjs）。
if(NOT MSVC)
  add_executable(dsh_r3x_forcekill_probe r3x_forcekill_probe.cc)
  target_include_directories(dsh_r3x_forcekill_probe PRIVATE
    ${CMAKE_CURRENT_SOURCE_DIR}/../include
    ${CMAKE_CURRENT_SOURCE_DIR}/../src/core/include
  )
  target_compile_features(dsh_r3x_forcekill_probe PRIVATE cxx_std_20)
  target_link_libraries(dsh_r3x_forcekill_probe PRIVATE dsh_core_engine ws2_32 bcrypt)
endif()

# r3y_attachment_probe：附件上传 + prompt 带块 + 读回的端到端（真 Engine，非 MSVC）。
if(NOT MSVC)
  add_executable(dsh_r3y_attachment_probe r3y_attachment_probe.cc)
  target_include_directories(dsh_r3y_attachment_probe PRIVATE
    ${CMAKE_CURRENT_SOURCE_DIR}/../include
    ${CMAKE_CURRENT_SOURCE_DIR}/../src/core/include
  )
  target_compile_features(dsh_r3y_attachment_probe PRIVATE cxx_std_20)
  target_link_libraries(dsh_r3y_attachment_probe PRIVATE dsh_core_engine ws2_32 bcrypt)
endif()

# r5s_subagent_probe：子代理 S1-a 的无模型依赖部分（血缘重载 / header 落盘 /
# list 过滤 / Stop 收尾）。需要真 Engine，所以同样只在非 MSVC 上声明。
if(NOT MSVC)
  add_executable(dsh_r5s_subagent_probe r5s_subagent_probe.cc)
  target_include_directories(dsh_r5s_subagent_probe PRIVATE
    ${CMAKE_CURRENT_SOURCE_DIR}/../include
    ${CMAKE_CURRENT_SOURCE_DIR}/../src/core/include
  )
  target_compile_features(dsh_r5s_subagent_probe PRIVATE cxx_std_20)
  target_link_libraries(dsh_r5s_subagent_probe PRIVATE dsh_core_engine ws2_32 bcrypt)
endif()

# shell_group_probe：1.9.21 审查中 #10 的真跑探针（tools/shell_group_probe.cc）。
#
# 只链 dsh_tools（不需要 Engine / quickjs），MSVC 也能编；但探针验的是 POSIX
# 的进程组语义（setpgid / kill(-pgid) / 1 MiB 截断），Windows 上 ShellTool 走的是
# Job Object 分支，所以目标只在非 WIN32 构建里产生；Android 侧用 NDK clang
# 手工编（命令行见文件头）。
if(NOT WIN32)
  add_executable(dsh_shell_group_probe shell_group_probe.cc)
  target_include_directories(dsh_shell_group_probe PRIVATE
    ${CMAKE_CURRENT_SOURCE_DIR}/../include
    ${CMAKE_CURRENT_SOURCE_DIR}/../src/tools/include
  )
  target_compile_features(dsh_shell_group_probe PRIVATE cxx_std_20)
  target_link_libraries(dsh_shell_group_probe PRIVATE dsh_tools)
endif()

# regex_space_probe：1.9.21 审查低 #15 的探针（tools/regex_space_probe.cc）。
# 走真实的 FsTools::Grep，断言 \s/\S 在字符类内外一致；纯数据，MSVC 也能编。
add_executable(dsh_regex_space_probe regex_space_probe.cc)
target_include_directories(dsh_regex_space_probe PRIVATE
  ${CMAKE_CURRENT_SOURCE_DIR}/../include
  ${CMAKE_CURRENT_SOURCE_DIR}/../src/tools/include
)
target_compile_features(dsh_regex_space_probe PRIVATE cxx_std_20)
target_link_libraries(dsh_regex_space_probe PRIVATE dsh_tools)
