# src/recommend/CMakeLists.txt —— 插件市场索引服务 + 推荐空态。
#
# 只依赖 foundation（json/status）与 settings（读索引来源）+ net（抓索引文档）。
# 不依赖 core / pluginhost：它要能被探针单编（tools/ 里的 probe 直接编这几个 TU）。
add_library(dsh_recommend STATIC
  # format-1 索引校验 / URL 规范化 / SemVer（原版 dsh-plugin-market-index）。
  market_index.cc
  # pluginMarket 四个 @Remote + pluginRecommendations/describe 空态。
  plugin_market.cc
)
target_include_directories(dsh_recommend PUBLIC
  ${CMAKE_CURRENT_SOURCE_DIR}/../../include
  ${CMAKE_CURRENT_SOURCE_DIR}/include
)
target_compile_features(dsh_recommend PUBLIC cxx_std_20)
target_link_libraries(dsh_recommend PUBLIC
  dsh_foundation
  dsh_settings
  dsh_net
)
