# 出站网络客户端：WebSocket 客户端与桥接一元转发。
# 只依赖 foundation（IO 基元）与 wire（HTTP/WS 协议），不反向依赖任何模块。
# MSVC 跳过：ed25519.cc #include <dlfcn.h> / <fcntl.h> / <unistd.h>，靠 dlopen 系统
# libcrypto 取 ED25519_*（Android/Linux 专属）；Windows 无同名实现且不是产物目标。
if(MSVC)
  message(STATUS "MSVC: skipping src/net (Android/Linux only)")
  return()
endif()

add_library(dsh_net STATIC
  ws_client.cc
  bridge_forward.cc
  # 通用出站 HTTP/1.1 一元请求（插件 fetch 的后端：plugin/http -> Engine::PluginHttp）。
  # 与 image_gen 里的那段收发代码同源（见 src/net/http_request.cc 头注释）。
  http_request.cc
  # 设备身份：dlopen 系统 libcrypto 上的 ed25519（bridge/pair 与 bridge/auth 用）。
  ed25519.cc
)
target_include_directories(dsh_net PUBLIC
  ${CMAKE_CURRENT_SOURCE_DIR}/../../include
)
target_compile_features(dsh_net PUBLIC cxx_std_20)
target_link_libraries(dsh_net PUBLIC
  dsh_foundation
  dsh_wire
)
