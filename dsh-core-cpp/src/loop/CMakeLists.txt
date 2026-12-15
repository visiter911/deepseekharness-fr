add_library(dsh_loop STATIC
  agent_loop.cc
  assistant_stream.cc
  latest_reminder.cc
  runtime_context.cc
)
target_include_directories(dsh_loop PUBLIC
  ${CMAKE_CURRENT_SOURCE_DIR}/../../include
  ${CMAKE_CURRENT_SOURCE_DIR}/include
)
target_compile_features(dsh_loop PUBLIC cxx_std_20)
target_link_libraries(dsh_loop PUBLIC
  dsh_foundation
)
