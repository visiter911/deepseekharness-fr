add_executable(dsh_tests
  main.cc
  foundation_tests.cc
  # rc2 会话头 origin 三值校验（subagent|side|rewind）：读的是 dsh_session 的
  # SessionHeaderFromJson，所以要链上该模块。
  session_header_tests.cc
  # rc2 B2-4：origin 的**列表**语义（subagent/side 不进列表，rewind 照常）。
  # 需要 Json/SessionHeaderFromJson，链接与上面同一组库。
  session_origin_list_tests.cc
  # rc2 S1-a：subagent 工具声明面（纯数据，只 include subagent_ops.h + Json）。
  subagent_tool_tests.cc
)
# dsh_llm 只为 include 其公开头（openai.h 的 EndpointPathFor 是 inline，不需要链接实现）。
target_link_libraries(dsh_tests PRIVATE dsh_foundation dsh_session dsh_llm)
# subagent_ops.cc 单独编进测试目标：**不能**链 dsh_core_engine —— 那会把 quickjs
# 拖进来，而 quickjs 是 C99 + GNU 扩展（见 tools/CMakeLists.txt 的说明），MSVC 编不过。
# 本文件只有纯数据（工具声明与文案），不依赖 Engine，所以单编完全够用。
add_library(dsh_subagent_ops_test STATIC ${CMAKE_CURRENT_SOURCE_DIR}/../src/core/subagent_ops.cc)
target_include_directories(dsh_subagent_ops_test PRIVATE
  ${CMAKE_CURRENT_SOURCE_DIR}/../include
  ${CMAKE_CURRENT_SOURCE_DIR}/../src/core
)
target_compile_features(dsh_subagent_ops_test PRIVATE cxx_std_20)
target_link_libraries(dsh_subagent_ops_test PUBLIC dsh_foundation)
target_link_libraries(dsh_tests PRIVATE dsh_subagent_ops_test)
target_compile_features(dsh_tests PRIVATE cxx_std_20)
# subagent_ops.h 住在 src/core（不在公开 include 里），测试直接按相对路径取。
target_include_directories(dsh_tests PRIVATE ${CMAKE_CURRENT_SOURCE_DIR}/../src/core)
add_test(NAME dsh_tests COMMAND dsh_tests)
