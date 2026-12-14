add_library(dsh_workspace STATIC
  workspace.cc
)
target_include_directories(dsh_workspace PUBLIC
  ${CMAKE_CURRENT_SOURCE_DIR}/../../include
  ${CMAKE_CURRENT_SOURCE_DIR}/include
)
target_compile_features(dsh_workspace PUBLIC cxx_std_20)
target_link_libraries(dsh_workspace PUBLIC
  dsh_foundation
)
