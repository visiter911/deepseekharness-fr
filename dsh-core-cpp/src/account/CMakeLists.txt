add_library(dsh_account STATIC
  endpoints.cc
)
target_include_directories(dsh_account PUBLIC
  ${CMAKE_CURRENT_SOURCE_DIR}/../../include
  ${CMAKE_CURRENT_SOURCE_DIR}/include
)
target_compile_features(dsh_account PUBLIC cxx_std_20)
target_link_libraries(dsh_account PUBLIC dsh_foundation)
