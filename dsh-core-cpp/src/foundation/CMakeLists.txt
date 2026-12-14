add_library(dsh_foundation STATIC
  status.cc
  json.cc
  bytes.cc
)

if(WIN32 AND EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/net_win.cc")
  target_sources(dsh_foundation PRIVATE net_win.cc)
  target_link_libraries(dsh_foundation PUBLIC ws2_32 bcrypt)
elseif(EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/net_posix.cc")
  target_sources(dsh_foundation PRIVATE net_posix.cc)
endif()

target_include_directories(dsh_foundation PUBLIC
  ${CMAKE_CURRENT_SOURCE_DIR}/../../include
)
target_compile_features(dsh_foundation PUBLIC cxx_std_20)
