add_library(dsh_skills STATIC
  discovery.cc
  skill_tool.cc
)
target_include_directories(dsh_skills PUBLIC
  ${CMAKE_CURRENT_SOURCE_DIR}/../../include
  ${CMAKE_CURRENT_SOURCE_DIR}/include
)
target_compile_features(dsh_skills PUBLIC cxx_std_20)
target_link_libraries(dsh_skills PUBLIC dsh_foundation)
