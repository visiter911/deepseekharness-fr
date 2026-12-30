# 0.4 辅助模型 + 会话标题 LLM 的**纯逻辑层**，单独成库。
#
# 为什么不放进 core：dsh_core_engine 编 engine.cc，而 engine.cc 依赖 quickjs
# （GNU 扩展），MSVC 下编不过 —— 于是 dsh_tests 链接不到这里的符号。抽成独立库
# 后，路线解析/推理等级/提示词/输出解析都能在 dsh_tests 里单测；engine.cc 通过
# target_link_libraries 使用它。这是本仓库既有的「可单测就拆库」做法（workspace 同款）。
add_library(dsh_auxiliary STATIC
  auxiliary_title.cc
)
target_include_directories(dsh_auxiliary PUBLIC
  ${CMAKE_CURRENT_SOURCE_DIR}/../../include
  ${CMAKE_CURRENT_SOURCE_DIR}/include
  # auxiliary_title.cc 复用会话标题的规范化（dsh::NormalizeSessionTitle）。
  ${CMAKE_CURRENT_SOURCE_DIR}/../session/include
)
target_compile_features(dsh_auxiliary PUBLIC cxx_std_20)
target_link_libraries(dsh_auxiliary PUBLIC
  dsh_foundation
  dsh_session
)
