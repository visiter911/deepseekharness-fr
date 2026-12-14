add_library(dsh_questions STATIC
  waterfall.cc
  # userQuestions/attachWait 的 stream 挂接表（原版 dsh-user-questions/src/timed-wait.ts:45-69）。
  wait_attach.cc
  # userQuestions/answer（一元）：continued 提问的最小状态表 + 答复消息构造
  # （原版 dsh-user-questions/src/index.ts:169-211）。
  question_answer.cc
)
target_include_directories(dsh_questions PUBLIC
  ${CMAKE_CURRENT_SOURCE_DIR}/../../include
  ${CMAKE_CURRENT_SOURCE_DIR}/include
)
target_compile_features(dsh_questions PUBLIC cxx_std_20)
target_link_libraries(dsh_questions PUBLIC
  dsh_foundation
)
