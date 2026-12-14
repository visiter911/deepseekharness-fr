add_library(dsh_team STATIC
  team_board.cc
  # 原版 dsh-tool-agent-team 的四个工具（team_task_create/list/get/update）。
  team_tools.cc
)
target_include_directories(dsh_team PUBLIC
  ${CMAKE_CURRENT_SOURCE_DIR}/../../include
  ${CMAKE_CURRENT_SOURCE_DIR}/include
  # team_tools.h 取 dsh/tools/fs_tools.h 的 ToolResult（工具层统一信封），
  # 与 jobs/web/生图四处工具层走同一条引用路径。
  ${CMAKE_CURRENT_SOURCE_DIR}/../tools/include
)
target_compile_features(dsh_team PUBLIC cxx_std_20)
target_link_libraries(dsh_team PUBLIC
  dsh_foundation
)
