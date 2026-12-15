add_library(dsh_autoresume STATIC
  log_scan.cc
  scheduler.cc
  storage.cc
  watch_frame.cc
)
target_include_directories(dsh_autoresume PUBLIC
  ${CMAKE_CURRENT_SOURCE_DIR}/../../include
  ${CMAKE_CURRENT_SOURCE_DIR}/include
)
target_compile_features(dsh_autoresume PUBLIC cxx_std_20)
target_link_libraries(dsh_autoresume PUBLIC
  dsh_foundation
)