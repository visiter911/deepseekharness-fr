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
  # 会话标题的规范化/截断（原版 dsh-session-title/src/normalize.ts）。
  # 首条消息 fallback、session/rename、schedule 命名会话三处共用同一套清理。
  title.cc
  # 0.4 rc.1 agent inbox 的纯函数层（原版 core/agent-loop/src/inbox.ts）：
  # agent/inbox/spliced 折叠、wire 视图、splice 归一化。
  inbox.cc
  # 会话全文搜索的纯函数层（原版 session-search / session-search-sqlite 的
  # extract.ts + match.ts 简化版）：事件 → 字段文本、匹配、片段 + UTF-16 高亮、排序键。
  # 由 core/session_ops.cc 的 session/search 调用；纯函数，dsh_tests 直接单测。
  session_search_index.cc
)
target_include_directories(dsh_session PUBLIC
  ${CMAKE_CURRENT_SOURCE_DIR}/../../include
  ${CMAKE_CURRENT_SOURCE_DIR}/include
)
target_compile_features(dsh_session PUBLIC cxx_std_20)
target_link_libraries(dsh_session PUBLIC
  dsh_foundation
  # compaction.cc 的检查点引用块要渲染 file 句柄文本（FileHandleText），
  # 因此 dsh_session 需要 attachment 的 include 路径与实现。
  # attachment 只依赖 dsh_foundation，无循环。
  dsh_attachment
)
