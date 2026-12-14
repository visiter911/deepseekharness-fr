# SPDX-License-Identifier: Apache-2.0
# src/pluginhost/shims/build_probe.cmake —— 交叉编译两个 QuickJS 探针（手工调用）。
#
# 产线构建（PluginHost 自己）用 pluginhost/CMakeLists.txt 的 configure 钩子，
# 不内嵌测试资产；探针需要 cases.js 与 fixture，所以它单独生成一份头文件再编。
#
# 用法（在仓库根执行）：
#   cmake -DSHIM_DIR=src/pluginhost/shims \
#         -DSHIM_OUT=build-shims/shims_embedded.h \
#         -DSHIM_INCLUDE_TEST_ASSETS=ON \
#         -P src/pluginhost/shims/embed_shims.cmake
#   <NDK clang++> --target=x86_64-linux-android24 --sysroot=<sysroot> \
#     -std=c++20 -O2 -fPIE -pie -static-libstdc++ -w \
#     -I third_party/quickjs -I build-shims \
#     -o build-shims/qjs_shim_probe tools/qjs_shim_probe.cc \
#     build-android-x64/third_party/quickjs/libquickjs.a -lm
#
# 宿主演进：tools/qjs_shims_host_probe.cc 走 PluginHost（Compile/Load/apply），
# 链接 build-android-x64/src/pluginhost/libdsh_pluginhost.a。
#
# 两个探针都只在桌面手工构建，不进 CMake 目标：quickjs 是 C99 + GNU 扩展，
# MSVC 编不过（cutils.h 的 packed 结构、sys/time.h），Windows 上真正的产物来自
# NDK。这与 tools/render_probe.cc 的处理一致。
message(STATUS "本文件是手工构建说明，不参与 CMake 配置；见文件内注释。")
