add_library(dsh_plugins STATIC
  inventory.cc
)
target_include_directories(dsh_plugins PUBLIC
  ${CMAKE_CURRENT_SOURCE_DIR}/../../include
  ${CMAKE_CURRENT_SOURCE_DIR}/include
)
target_compile_features(dsh_plugins PUBLIC cxx_std_20)
target_link_libraries(dsh_plugins PUBLIC dsh_foundation)
