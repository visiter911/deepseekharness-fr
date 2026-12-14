add_library(dsh_llm STATIC
  openai.cc
  anthropic.cc
  # 流式读空闲超时看门狗（原版 dsh-timeout/src/index.ts:135-195 idleWatchdog 的
  # 等价物；接线见 openai.cc / anthropic.cc 的 Stream/StreamResponses）。
  stream_idle_timeout.cc
  # 重试策略参数与退避公式（原版 dsh-llm/src/retry-policy.ts:15-25 +
  # dsh-llm-retry/src/index.ts:59-64 的纯计算部分；执行器在 engine.cc 的接线里）。
  retry_policy.cc
)
target_include_directories(dsh_llm PUBLIC
  ${CMAKE_CURRENT_SOURCE_DIR}/../../include
  ${CMAKE_CURRENT_SOURCE_DIR}/include
)
target_compile_features(dsh_llm PUBLIC cxx_std_20)
target_link_libraries(dsh_llm PUBLIC
  dsh_foundation
)
