add_library(dsh_settings STATIC
  store.cc
  endpoints.cc
)
target_include_directories(dsh_settings PUBLIC
  ${CMAKE_CURRENT_SOURCE_DIR}/../../include
  ${CMAKE_CURRENT_SOURCE_DIR}/include
)
target_compile_features(dsh_settings PUBLIC cxx_std_20)
target_link_libraries(dsh_settings PUBLIC dsh_foundation)
