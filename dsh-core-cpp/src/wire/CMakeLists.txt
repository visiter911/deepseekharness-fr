add_library(dsh_wire STATIC
  http.cc
  ws.cc
  router.cc
)
target_include_directories(dsh_wire PUBLIC
  ${CMAKE_CURRENT_SOURCE_DIR}/../../include
  ${CMAKE_CURRENT_SOURCE_DIR}/include
)
target_compile_features(dsh_wire PUBLIC cxx_std_20)
target_link_libraries(dsh_wire PUBLIC
  dsh_foundation
)
