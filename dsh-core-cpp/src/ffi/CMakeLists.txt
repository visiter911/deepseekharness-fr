# FFI 层对外是共享库：Dart 侧通过 dlopen 加载。
add_library(dsh_ffi SHARED api.cc)
target_include_directories(dsh_ffi PUBLIC
  ${CMAKE_CURRENT_SOURCE_DIR}/../../include
  ${CMAKE_CURRENT_SOURCE_DIR}/include
  ${CMAKE_CURRENT_SOURCE_DIR}/../core/include
)
target_compile_features(dsh_ffi PUBLIC cxx_std_20)
target_link_libraries(dsh_ffi PRIVATE dsh_core_engine)
set_target_properties(dsh_ffi PROPERTIES
  OUTPUT_NAME "dsh_core"
  CXX_VISIBILITY_PRESET hidden
  VISIBILITY_INLINES_HIDDEN ON
)
