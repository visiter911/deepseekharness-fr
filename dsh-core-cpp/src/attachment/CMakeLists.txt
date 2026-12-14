add_library(dsh_attachment STATIC
  attachment.cc
)

target_include_directories(dsh_attachment PUBLIC
  ${CMAKE_CURRENT_SOURCE_DIR}/../../include
  ${CMAKE_CURRENT_SOURCE_DIR}/include
)

target_compile_features(dsh_attachment PUBLIC cxx_std_20)
target_link_libraries(dsh_attachment PUBLIC dsh_foundation)
