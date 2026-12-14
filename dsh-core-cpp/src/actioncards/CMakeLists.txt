add_library(dsh_actioncards STATIC
  types.cc
  projection.cc
  runtime.cc
  kind.cc
  tool.cc
  endpoints.cc
)
target_include_directories(dsh_actioncards PUBLIC
  ${CMAKE_CURRENT_SOURCE_DIR}/../../include
  ${CMAKE_CURRENT_SOURCE_DIR}/include
)
target_compile_features(dsh_actioncards PUBLIC cxx_std_20)
# 只依赖 foundation（json/status）：本模块不碰 store / loop / pluginhost。
# 会话事件的读写走 actioncards::Runtime 端口（装配层在 engine.cc 里装），
# 所以这一层可以被探针单独链接、单独验证。
target_link_libraries(dsh_actioncards PUBLIC
  dsh_foundation
)
