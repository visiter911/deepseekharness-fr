add_library(dsh_tools STATIC
  fs_tools.cc
  shell.cc
  # 进程内托管 PowerShell 7（Android 专用路线：fork + dlopen(libhostfxr)
  # + hostfxr_main_startupinfo）。桌面构建也编进来（只有一片空壳，见 .cc
  # 里的 #ifdef），这样 engine.cc 不用按平台分叉。
  pwsh_hosted.cc
  # pwsh 输出的截断/落盘纯逻辑（与 shell 的 64,000 B + 64 MiB spill 同口径）。
  # 与 pwsh_hosted.cc 分开：这一段任何平台（含 MSVC）都能编、能单测。
  pwsh_output_spill.cc
  # 原生生图工具：桌面插件 dsh-image-gen 的等价实现（手机插件宿主没有 tools 服务，
  # 也不支持 async handler，所以生图必须在内核里做）。
  image_gen.cc
  # 原生 web 工具：桌面插件 dsh-tool-web 的 web_search / web_fetch 等价实现
  # （理由同上：插件宿主没有 ctx.web / ctx.tools 服务，也没有 turndown 的依赖链）。
  # 三个翻译单元分别是：工具面 + 三个 provider（web_tools.cc）、出站 HTTP 客户端
  # （web_http.cc）、HTML→Markdown 复刻（web_markdown.cc）。
  web_tools.cc
  web_http.cc
  web_markdown.cc
  # 原版 dsh-tool-jobs 的三个面向模型工具（job_output / job_list / job_kill）。
  # 与 web/生图同一条理由：手机插件宿主没有 ctx.jobs 服务，工具层必须在内核里；
  # 只依赖 foundation 的 json/status，端口实现（作业表适配器）在 core/agent_ops.cc。
  jobs_tool.cc
)
target_include_directories(dsh_tools PUBLIC
  ${CMAKE_CURRENT_SOURCE_DIR}/../../include
  ${CMAKE_CURRENT_SOURCE_DIR}/include
)
target_compile_features(dsh_tools PUBLIC cxx_std_20)
target_link_libraries(dsh_tools PUBLIC
  dsh_foundation
  # settings：web 工具的端点/上限参数直接读设置层的 namespace 快照
  # （web_tools.h 的 ReadWebToolSettings），与 image_gen/pwsh 同一条「每轮现读」路线。
  dsh_settings
)
