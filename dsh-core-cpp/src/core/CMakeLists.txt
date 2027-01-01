# MSVC 跳过：engine.cc 直接 include pluginhost/{host,event_bus,data_bridge,serialize}.h
# 并 new pluginhost::PluginHost（51 处引用），在无 quickjs 的平台上无法成立。
# 根 CMakeLists 已把 core 从 DSH_MODULES 里剔除；这段 guard 用于单独引用本目录时明确报错。
if(MSVC)
  message(STATUS "MSVC: skipping src/core (Android/Linux only)")
  return()
endif()

add_library(dsh_core_engine STATIC
  engine.cc
  endpoints.cc
  server.cc
  commands.cc
  # 权限判定（沙箱模式）：/权限 命令、设置页 permission.mode、工具派发前门禁共用
  # 同一个实现，避免「命令回话说切了、判定却用别的值」。
  permission.cc
  # 浏览器会话凭据：cookie 值 = v1.<b64url(payload)>.<b64url(HMAC-SHA256)>，
  # 按原版 @deepseek-ai/dsh-client-connection/src/browser-auth.ts:142-180 实现
  # （审计 A4 #99，P0）。engine.cc 的凭据交换与认证两处都走它。
  browser_auth.cc
  session_ops.cc
  agent_ops.cc
  # 会话自动续跑（rc2 session-auto-resume 的装配层：存储/恢复/端点/推帧）。
  auto_resume_ops.cc
  # 子代理（原版 dsh-subagent / dsh-tool-subagent）S1-a：工具声明面与文案。
  # 派发/结算那半边在 engine.cc 的成员函数体里（要用 Engine 私有成员）。
  subagent_ops.cc
  feedback_ops.cc
  shell_ops.cc
  # plugin/render 与 plugin/invoke 的实现住在 src/pluginhost/render_rpc.cc
  # （与序列化同模块）；它实现的是 Engine 的静态成员，所以由本目标编译，
  # 并用 DSH_RENDER_RPC_CORE 与 pluginhost 目标里的空翻译单元区分开。
  ${CMAKE_CURRENT_SOURCE_DIR}/../pluginhost/render_rpc.cc
  # plugin/install、plugin/uninstall、plugin/list 的实现住在
  # src/pluginhost/install_rpc.cc；同样只在 core 目标里编，用
  # DSH_INSTALL_RPC_CORE 与 pluginhost 目标里的空翻译单元区分开。
  ${CMAKE_CURRENT_SOURCE_DIR}/../pluginhost/install_rpc.cc
)
set_source_files_properties(
  ${CMAKE_CURRENT_SOURCE_DIR}/../pluginhost/render_rpc.cc
  PROPERTIES COMPILE_DEFINITIONS DSH_RENDER_RPC_CORE
)
set_source_files_properties(
  ${CMAKE_CURRENT_SOURCE_DIR}/../pluginhost/install_rpc.cc
  PROPERTIES COMPILE_DEFINITIONS DSH_INSTALL_RPC_CORE
)
# engine.cc 的会话标题提供方用 dsh::auxiliary（路线解析/提示词/输出解析）。
target_link_libraries(dsh_core_engine PUBLIC dsh_auxiliary)
# P3：fork 继承切点（subagent::ComputeForkCut 的实现住在 src/subagent）。
target_link_libraries(dsh_core_engine PUBLIC dsh_subagentfork)

target_include_directories(dsh_core_engine PUBLIC
  ${CMAKE_CURRENT_SOURCE_DIR}/../../include
  ${CMAKE_CURRENT_SOURCE_DIR}/include
  ${CMAKE_CURRENT_SOURCE_DIR}/../session/include
  ${CMAKE_CURRENT_SOURCE_DIR}/../wire/include
  ${CMAKE_CURRENT_SOURCE_DIR}/../llm/include
  ${CMAKE_CURRENT_SOURCE_DIR}/../loop/include
  ${CMAKE_CURRENT_SOURCE_DIR}/../tools/include
  # attachment：engine.cc 的派生历史投影调 BlockWireText、endpoints.cc 注册
  # session/attachment（两处都只 include dsh/attachment/attachment.h）。
  ${CMAKE_CURRENT_SOURCE_DIR}/../attachment/include
  # workflow：engine.cc 只 include dsh/workflow/tool.h 并各转发一行
  # （工具声明在 list_tools、执行在 call_tool）。
  ${CMAKE_CURRENT_SOURCE_DIR}/../workflow/include
  ${CMAKE_CURRENT_SOURCE_DIR}/../workspace/include
  ${CMAKE_CURRENT_SOURCE_DIR}/../questions/include
  ${CMAKE_CURRENT_SOURCE_DIR}/../settings/include
  ${CMAKE_CURRENT_SOURCE_DIR}/../schedule/include
  ${CMAKE_CURRENT_SOURCE_DIR}/../plugins/include
  ${CMAKE_CURRENT_SOURCE_DIR}/../recommend/include
  ${CMAKE_CURRENT_SOURCE_DIR}/../account/include
  # actioncards：engine.cc 只 include dsh/actioncards/engine_glue.h（两个宏：
  # 装 Runtime 端口 + propose_action 分发），endpoints.cc 注册 actionCards/act。
  ${CMAKE_CURRENT_SOURCE_DIR}/../actioncards/include
  # skills：engine.cc 只 include dsh/skills/skills.h（Attach 一行 + 工具声明一行 +
  # 分发一行），endpoints.cc 注册 skills/list 一行。
  ${CMAKE_CURRENT_SOURCE_DIR}/../skills/include
  ${CMAKE_CURRENT_SOURCE_DIR}/../pluginhost/include
  # autoresume：engine.h 持有 Scheduler/Storage 的 unique_ptr（需完整类型）。
  ${CMAKE_CURRENT_SOURCE_DIR}/../autoresume/include
)
target_compile_features(dsh_core_engine PUBLIC cxx_std_20)
target_link_libraries(dsh_core_engine PUBLIC
  dsh_foundation
  dsh_wire
  # 出站客户端（WS 客户端 / 桥接一元转发）：bridge/probe 与 WsClient 都住在
  # src/net，core 只在 engine.cc 里调 BridgeInvoke。
  dsh_net
  dsh_session
  dsh_llm
  dsh_loop
  dsh_tools
  dsh_attachment
  dsh_workflow
  dsh_workspace
  dsh_questions
  dsh_settings
  dsh_schedule
  dsh_plugins
  # pluginMarket/* 端点的实现住在 src/recommend（独立模块，可单编）。
  dsh_recommend
  dsh_pluginhost
  # account/* 占位端点组（src/account/endpoints.cc 的五个一元端点）。
  dsh_account
  # action cards（src/actioncards/：projection / kind / tool / act 端点）。
  dsh_actioncards
  # 技能目录（src/skills/：发现 / 解析 / 渲染 / skills/list / skill 工具）。
  dsh_skills
  dsh_team
  dsh_autoresume
)