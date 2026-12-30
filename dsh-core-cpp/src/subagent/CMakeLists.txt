# 0.4.0-rc.1 P3：fork 继承切点的**纯函数**层，单独成库。
#
# 为什么不放在 core：dsh_core_engine 依赖 quickjs，MSVC 下编不了，dsh_tests
# 链接不到它的符号。切点规则（父在 step 内 -> 到 step/start 之前；否则继承到最新
# 事件）是纯算术 + 三个输入，抽成独立库即可单测（与 workspace/auxiliary 同一做法）。
add_library(dsh_subagentfork STATIC
  fork_cut.cc
)
target_include_directories(dsh_subagentfork PUBLIC
  ${CMAKE_CURRENT_SOURCE_DIR}/../../include
  ${CMAKE_CURRENT_SOURCE_DIR}/include
)
target_compile_features(dsh_subagentfork PUBLIC cxx_std_20)
target_link_libraries(dsh_subagentfork PUBLIC dsh_foundation)
