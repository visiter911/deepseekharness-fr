# src/pluginhost —— QuickJS 插件宿主。
#
# 本目标把 host.cc / context.cc / store.cc 编成一个静态库，PUBLIC 链接 quickjs：
#   * PUBLIC 是因为 host.h 暴露了 JSContext* / JSRuntime*（context() / runtime()），
#     用它的模块也得看见 quickjs.h；
#   * 不链接 dsh_wire：路由接线由装配层做（Router 在 src/wire），本模块只提供
#     InvokeEndpoint/Endpoints，反过来依赖 Router 会形成环。
#
# MSVC 跳过：本目录 PUBLIC 链接 quickjs，host.cc/context.cc 又直接持有
# JSRuntime / JSContext；QuickJS 在 MSVC 下编不过（见根 CMakeLists 的说明）。
# 根 CMakeLists 已把 pluginhost 从 DSH_MODULES 里剔除，正常不会走到这里；
# 这段 guard 是为了「有人单独 add_subdirectory 本目录」时给出明确报错而不是诡秘失败。
if(MSVC)
  message(STATUS "MSVC: skipping src/pluginhost (Android/Linux only)")
  return()
endif()

add_library(dsh_pluginhost STATIC
  host.cc
  context.cc
  store.cc
  # 插件 JS 侧的数据桥（global.__dshHostBridge）：把 ctx.sessions / ctx.remote
  # 的调用转发到内核 Router。Provider 由装配层（install_rpc.cc）注册。
  data_bridge.cc
  # 宿主事件 -> 插件 ctx.on 订阅者的异步派发通道（AppendEvent / goals 端点用）。
  # 为什么是异步：调用点都持锁，而插件 handler 会回调内核，同步派发会自锁。
  event_bus.cc
)

# 同目录的其它 agent 会加 serialize.cc / render_rpc.cc：存在就一并编，
# 不存在就跳过——避免「文件还没落地，configure 直接失败」。
foreach(extra serialize.cc render_rpc.cc)
  if(EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/${extra}")
    target_sources(dsh_pluginhost PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}/${extra}")
  endif()
endforeach()

# React JS 运行时 shim（src/pluginhost/shims/*.js）：构建期生成内嵌头文件，
# 再编 shims.cc。同样走「存在才编」，避免文件还没落地时 configure 失败。
#
# 为什么在 configure 期生成而不是 add_custom_command：
#   shims.cc / install_shims.h 都要 #include "shims_embedded.h"，用自定义命令
#   还要额外声明 OBJECT_DEPENDS 才能让依赖图正确；configure 期生成一次即可，
#   改了 .js 就重新 configure（成本可忽略，CMake 在 build 时也会重跑）。
if(EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/shims/embed_shims.cmake")
  # 让 CMake 在任一 .js / 生成脚本变化时自动重新 configure：
  # 内嵌头文件是 configure 期产物，不加这条依赖，改了 shim 源码会悄悄用旧的。
  # 递归：shims/ui-primitives/ 下也有 .js（其它 agent 的成果），改了同样要重配。
  file(GLOB_RECURSE DSH_SHIM_SOURCES CONFIGURE_DEPENDS
    "${CMAKE_CURRENT_SOURCE_DIR}/shims/*.js"
    "${CMAKE_CURRENT_SOURCE_DIR}/shims/*.mjs"
    "${CMAKE_CURRENT_SOURCE_DIR}/shims/*.cmake"
  )
  set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS ${DSH_SHIM_SOURCES})

  set(DSH_SHIM_GEN_DIR "${CMAKE_CURRENT_BINARY_DIR}/shims_generated")
  # 生产产物不带测试用例与 fixture（省约 16 KB 常量）；探针自己传 ON。
  option(DSH_SHIM_TEST_ASSETS "Embed shim test cases and fixtures" OFF)
  execute_process(
    COMMAND ${CMAKE_COMMAND}
      -DSHIM_DIR=${CMAKE_CURRENT_SOURCE_DIR}/shims
      -DSHIM_OUT=${DSH_SHIM_GEN_DIR}/shims_embedded.h
      -DSHIM_INCLUDE_TEST_ASSETS=${DSH_SHIM_TEST_ASSETS}
      -P ${CMAKE_CURRENT_SOURCE_DIR}/shims/embed_shims.cmake
    RESULT_VARIABLE DSH_SHIM_GEN_RESULT
    OUTPUT_VARIABLE DSH_SHIM_GEN_OUTPUT
    ERROR_VARIABLE DSH_SHIM_GEN_OUTPUT
  )
  if(NOT DSH_SHIM_GEN_RESULT EQUAL 0)
    message(FATAL_ERROR "生成 React shim 头文件失败: ${DSH_SHIM_GEN_OUTPUT}")
  endif()
  message(STATUS "${DSH_SHIM_GEN_OUTPUT}")
  target_sources(dsh_pluginhost PRIVATE shims.cc)
  target_include_directories(dsh_pluginhost PUBLIC "${DSH_SHIM_GEN_DIR}")
endif()

# 插件安装链路（下载 + 解包）。同样走「存在才编」。
# zlib：NDK 的 sysroot 自带 zlib.h 与 libz.a，找到就定义 DSH_HAVE_ZLIB，
# fetch.cc 走 inflateInit2；找不到（例如桌面 MSVC 没装 zlib 开发包）就退回
# 文件里自带的最小 inflate —— 两条路径产出相同，只是前者更快更稳。
if(EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/fetch.cc")
  target_sources(dsh_pluginhost PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}/fetch.cc")
  find_path(DSH_ZLIB_INCLUDE_DIR zlib.h)
  find_library(DSH_ZLIB_LIBRARY NAMES z zlib zlibstatic)
  if(DSH_ZLIB_INCLUDE_DIR AND DSH_ZLIB_LIBRARY)
    message(STATUS "pluginhost: zlib found at ${DSH_ZLIB_LIBRARY}")
    target_include_directories(dsh_pluginhost PRIVATE "${DSH_ZLIB_INCLUDE_DIR}")
    target_link_libraries(dsh_pluginhost PRIVATE "${DSH_ZLIB_LIBRARY}")
    target_compile_definitions(dsh_pluginhost PRIVATE DSH_HAVE_ZLIB=1)
  else()
    message(STATUS "pluginhost: zlib not found, using built-in inflate")
  endif()
endif()

target_include_directories(dsh_pluginhost PUBLIC
  ${CMAKE_CURRENT_SOURCE_DIR}/../../include
  ${CMAKE_CURRENT_SOURCE_DIR}/include
  ${CMAKE_CURRENT_SOURCE_DIR}
)
target_compile_features(dsh_pluginhost PUBLIC cxx_std_20)
target_link_libraries(dsh_pluginhost PUBLIC quickjs dsh_foundation)