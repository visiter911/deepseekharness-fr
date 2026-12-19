add_library(dsh_session STATIC
  store.cc
  events.cc
  projections.cc
  goal_fold.cc
  # surface 折叠：nodes 数组 + replace 遮蔽（splice）。原版 dsh-session/src/surface.ts
  # 的 foldSurface/replacementRange/applySurfacePlan；派生历史先折叠出当前表面再
  # 按表面顺序投影，被 replace 遮蔽的节点不再进上下文（compaction 的前置）。
  surface_fold.cc
  # compaction（上下文压缩）：计价 / 阈值 / 选段 / 摘要框架 / 事务。
  # 原版 dsh-compaction-basic 的 config.ts + region.ts + summarizer.ts，
  # 计价对齐 dsh-token-meter/src/estimate.ts。纯函数层，探针见 probes/。
  compaction.cc
  tool_result_prune.cc
  tool_result_prune_plan.cc
)
target_include_directories(dsh_session PUBLIC
  ${CMAKE_CURRENT_SOURCE_DIR}/../../include
  ${CMAKE_CURRENT_SOURCE_DIR}/include
)
target_compile_features(dsh_session PUBLIC cxx_std_20)
target_link_libraries(dsh_session PUBLIC
  dsh_foundation
)
