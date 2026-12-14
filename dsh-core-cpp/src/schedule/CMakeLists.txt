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

# target 缺省值回归测试（原版 dsh-schedule/src/index.ts:389 是 new_once）。
# 独立可执行文件：断言失败返回非零，可直接 ctest 或在桌面上手跑。
if(DSH_BUILD_TESTS AND NOT ANDROID)
  add_executable(dsh_schedule_target_test schedule_target_test.cc)
  target_link_libraries(dsh_schedule_target_test PRIVATE dsh_schedule)
  target_compile_features(dsh_schedule_target_test PRIVATE cxx_std_20)
  add_test(NAME dsh_schedule_target_test COMMAND dsh_schedule_target_test)
endif()
