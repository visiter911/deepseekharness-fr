add_executable(dsh_tests
  main.cc
  foundation_tests.cc
  # rc2 会话头 origin 三值校验（subagent|side|rewind）：读的是 dsh_session 的
  # SessionHeaderFromJson，所以要链上该模块。
  session_header_tests.cc
  # rc2 B2-4：origin 的**列表**语义（subagent/side 不进列表，rewind 照常）。
  # 需要 Json/SessionHeaderFromJson，链接与上面同一组库。
  session_origin_list_tests.cc
)
target_link_libraries(dsh_tests PRIVATE dsh_foundation dsh_session)
target_compile_features(dsh_tests PRIVATE cxx_std_20)
add_test(NAME dsh_tests COMMAND dsh_tests)
