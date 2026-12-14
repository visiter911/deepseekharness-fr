add_executable(dsh_tests
  main.cc
  foundation_tests.cc
)
target_link_libraries(dsh_tests PRIVATE dsh_foundation)
target_compile_features(dsh_tests PRIVATE cxx_std_20)
add_test(NAME dsh_tests COMMAND dsh_tests)
