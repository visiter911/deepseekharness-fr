# QuickJS —— 插件宿主的 JS 引擎。
#
# 只编解释器核心 + 正则 + unicode + dtoa，**不含 quickjs-libc**：
#   * libc 那层提供 fs/os/stdio 的 JS 绑定，插件不该直接拿到这些；
#   * 去掉它能省掉约 400 KB 静态体积，也省掉「插件偷偷读文件」的通道。
#
# 关掉不需要的特性把体积压到最小：
#   CONFIG_BIGNUM 关 —— BigInt/BigFloat 需要 libbf.c（多 200+ KB），
#                       插件用不到；关掉后 JS 语义里 BigInt 会报错。
#   CONFIG_ATOMICS 关 —— 单线程宿主，SharedArrayBuffer 无意义。
add_library(quickjs STATIC
  quickjs.c
  libregexp.c
  libunicode.c
  cutils.c
  dtoa.c
)

target_include_directories(quickjs PUBLIC ${CMAKE_CURRENT_SOURCE_DIR})

# CONFIG_VERSION 必须定义：quickjs.c 里有一处 `"..." CONFIG_VERSION "..."`
# 的字符串拼接，不定义会直接编译失败（踩过）。
target_compile_definitions(quickjs PRIVATE
  CONFIG_VERSION="dsh-quickjs"
  CONFIG_BIGNUM=0
)

target_compile_features(quickjs PRIVATE c_std_11)

if(MSVC)
  target_compile_options(quickjs PRIVATE /W1 /utf-8)
else()
  # 第三方代码：只保留致命告警，别让它的 warning 淹没我们自己的。
  # -g0：NDK 的 Release 默认带调试信息，quickjs.c 一个文件就能膨胀到
  # 5.4 MB（实测），strip 之前看不出问题、strip 之后才会掉。直接不产。
  # -fvisibility=hidden：不让 quickjs 的符号污染 libdsh_core.so 的动态符号表。
  target_compile_options(quickjs PRIVATE -w -Os -g0 -fvisibility=hidden)
endif()

# 位置无关：Android 上最终要并进 libdsh_core.so。
set_target_properties(quickjs PROPERTIES POSITION_INDEPENDENT_CODE ON)
