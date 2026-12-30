add_library(dsh_schedule STATIC
  store.cc
  endpoints.cc
  scheduler.cc
)
target_include_directories(dsh_schedule PUBLIC
  ${CMAKE_CURRENT_SOURCE_DIR}/../../include
  ${CMAKE_CURRENT_SOURCE_DIR}/include
)
target_compile_features(dsh_schedule PUBLIC cxx_std_20)
target_link_libraries(dsh_schedule PUBLIC dsh_foundation)

# target 缺省值回归测试**已迁出**到 tests/schedule_target_tests.cc（由 dsh_tests 跑）。
#
# 为什么 retire：原独立目标 dsh_schedule_target_test 在本机（Windows + MSVC）从 HEAD
# 起就以 EXIT=-1073740791 退出 —— 用 git show HEAD: 的原始源码单独编译运行同样崩，
# 即它从未在这台机器上跑过，这 12 条断言也就从未被验证。迁入 dsh_tests 后
# 与其它 200 多条用例同一框架、同一次运行、同一个通过/失败结论。
