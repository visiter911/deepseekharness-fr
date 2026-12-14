add_library(dsh_workflow STATIC
  # seam 词表 + 四条 tool-workflow/* 事件的 data 编解码（原版 dsh-workflow/src/types.ts、
  # dsh-tool-workflow/src/types.ts 逐字）。
  types.cc
  events.cc
  # meta 形状校验（原版 dsh-workflow-ptc/src/meta.ts:13-82）与记录器
  # （原版 dsh-tool-workflow/src/index.ts:93-151）。
  meta.cc
  recorder.cc
  # 模型侧 workflow 工具的 schema / 参数校验 / 渲染 / 执行时序
  # （原版 dsh-tool-workflow/src/index.ts:158-483）。
  tool.cc
)
target_include_directories(dsh_workflow PUBLIC
  ${CMAKE_CURRENT_SOURCE_DIR}/../../include
  ${CMAKE_CURRENT_SOURCE_DIR}/include
  # tool.h 的 tools::ToolResult 复用 dsh_tools 的既有信封类型（不新造一个）。
  ${CMAKE_CURRENT_SOURCE_DIR}/../tools/include
)
target_compile_features(dsh_workflow PUBLIC cxx_std_20)
target_link_libraries(dsh_workflow PUBLIC
  dsh_foundation
  dsh_tools
)
