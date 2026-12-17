// SPDX-License-Identifier: Apache-2.0
// tools/pwsh-android/host/Program.cs —— 打进 Android App 的 PowerShell 宿主。
//
// 契约（内核 src/tools/pwsh_hosted.cc 与这里逐条对应，改一边必须改另一边）：
//
// 1) 单发模式（人类调试 / 老工具链用，一条命令一个进程）：
//   _pwsh_host --script-file <脚本文件> --out-file <结果 JSON 文件> [--cwd <目录>]
//   _pwsh_host --command <脚本正文>                 （只打 stdout/stderr，便于人肉验证）
//   环境变量：DSH_PWSH_SCRIPT_FILE / DSH_PWSH_RESULT_FILE（与参数同义）
//
// 2) 常驻服务模式（内核实际用的那条路，CoreCLR 冷启动只付一次）：
//   _pwsh_host --serve --run-dir <目录>
//   开**一次** runspace（之后所有请求复用），然后轮询文件邮箱：
//     请求 <run-dir>/req.json  {"id":"1","script":"...","cwd":"..."}
//     响应 <run-dir>/resp.json {"id":"1","exitCode":0,"stdout":"","stderr":"","timedOut":false,"error":""}
//     关闭 <run-dir>/req.json  {"id":"N","script":null,"shutdown":true}
//   就绪标志 <run-dir>/ready（runspace Open 成功后写，内核等它出现才发第一条请求）。
//   响应先写 resp.json.tmp 再 rename，读方永远看不到写了一半的文件。
//
//   语义变化（相对单发模式）：runspace 常驻 => 函数定义、变量、$PSVersionTable、
//   当前位置跨命令保留。要清掉用 Remove-Variable / Remove-Item function:xxx。
//   另见 tools/pwsh-android/README.md 第 5 节。
//
// 结果 JSON（--out-file 写出，UTF-8）：
//   {"exitCode":N,"stdout":"...","stderr":"...","timedOut":false,"error":""}
// 内核读这个文件而不是抓进程 stdout/stderr，原因见
// tools/pwsh-android/README.md「为什么不重定向 fd」一节。
//
// 为什么脚本走「文件」而不是命令行参数：PowerShell 脚本里有引号、换行、
// 反斜杠、非 ASCII，跨 hostfxr -> argv -> 托管侧要经过两层转义（Android 上
// 没有 argv 环境可借），任何一层漏掉都会把命令改形。走文件只有一次编码。
using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Management.Automation;
using System.Management.Automation.Host;
using System.Management.Automation.Runspaces;
using System.Text;
using System.Text.Json;
using System.Threading;

namespace DshPwshHost
{
    /// <summary>
    /// 最小 PSHost：**只为拿到 exit 的退出码**。
    ///
    /// 1.9.28 实测 `exit 5` 的 exitCode 恒为 0，本地用 PowerShell SDK 7.4.6 复现后确认：
    /// 脚本里的 exit 只会调 host.SetShouldExit(N)，然后 pipeline 静默结束 ——
    ///   * InvocationStateInfo.Reason 恒为 null（不会抛 ExitException），
    ///   * $LASTEXITCODE 只记原生进程退出码，exit 不写它，
    ///   * catch [ExitException] 也抓不到（它不进 error stream）。
    /// 所以退出码的唯一可靠来源是 SetShouldExit：runspace 必须用这个 host 建，
    /// 每次执行前后清空/读取它（见 RunScriptOnRunspace）。
    /// </summary>
    public sealed class ExitTrackingHost : PSHost
    {
        private readonly Guid instanceId_ = Guid.NewGuid();

        /// <summary>本进程内唯一实例（runspace 是单例的，host 也只需要一个）。</summary>
        public static ExitTrackingHost Instance { get; } = new ExitTrackingHost();

        /// <summary>最近一次脚本里 exit 的退出码；null 表示这一轮没有 exit。</summary>
        public int? ExitCode { get; set; }

        public override Guid InstanceId { get { return instanceId_; } }
        public override string Name { get { return "dsh-pwsh-host"; } }
        public override Version Version { get { return new Version(3, 0); } }
        public override PSHostUserInterface UI { get { return null; } }
        public override CultureInfo CurrentCulture { get { return CultureInfo.InvariantCulture; } }
        public override CultureInfo CurrentUICulture { get { return CultureInfo.InvariantCulture; } }

        /// <summary>pwsh 的 exit 在这里被调用：把整数值记下来，其实不退出进程。</summary>
        public override void SetShouldExit(int exitCode) { ExitCode = exitCode; }

        public override void EnterNestedPrompt() { throw new NotImplementedException(); }
        public override void ExitNestedPrompt() { throw new NotImplementedException(); }
        public override void NotifyBeginApplication() { }
        public override void NotifyEndApplication() { }
    }
    public static class Program
    {
        // 退出码约定：
        //   0 脚本跑完且没有错误；
        //   1 脚本有错误（非终止错误或终止错误）；
        //   2 宿主自身启动失败（参数缺失、runspace 打不开）。
        private const int kExitOk = 0;
        private const int kExitScriptError = 1;
        private const int kExitHostError = 2;

        public static int Main(string[] args)
        {
            var options = ParseArgs(args);
            if (options == null)
            {
                Console.Error.WriteLine(
                    "pwsh-host: bad arguments (need --script-file, --command, or --serve --run-dir)");
                return kExitHostError;
            }
            if (!String.IsNullOrEmpty(options.RunDir)) return Serve(options.RunDir);

            string script;
            try
            {
                script = options.ScriptText ?? File.ReadAllText(options.ScriptFile, new UTF8Encoding(false));
            }
            catch (Exception ex)
            {
                Console.Error.WriteLine("pwsh-host: cannot read script: " + ex.Message);
                return kExitHostError;
            }

            var result = RunScript(script, options.Cwd);
            if (!String.IsNullOrEmpty(options.OutFile))
            {
                try
                {
                    WriteResultFile(options.OutFile, result);
                }
                catch (Exception ex)
                {
                    Console.Error.WriteLine("pwsh-host: cannot write result: " + ex.Message);
                    return kExitHostError;
                }
            }
            else
            {
                // 人肉运行：把结果直接摊到终端。
                Console.Out.Write(result.Stdout);
                Console.Error.Write(result.Stderr);
            }
            return result.ExitCode;
        }

        /// <summary>
        /// 进程内 hosting 的入口（fcntl hostfxr_get_runtime_delegate 拿到的函数指针
        /// 指向这里）。参数全是 string，符合托管委托签名，不需要 JSON 解析器。
        /// </summary>
        public static int RunScriptEntry(string scriptFile, string outFile, string cwd)
        {
            string script;
            try
            {
                script = File.ReadAllText(scriptFile, new UTF8Encoding(false));
            }
            catch (Exception ex)
            {
                Console.Error.WriteLine("pwsh-host: cannot read script: " + ex.Message);
                return kExitHostError;
            }
            var result = RunScript(script, cwd);
            try
            {
                WriteResultFile(outFile, result);
            }
            catch (Exception ex)
            {
                Console.Error.WriteLine("pwsh-host: cannot write result: " + ex.Message);
                return kExitHostError;
            }
            return result.ExitCode;
        }

        private sealed class Options
        {
            public string ScriptFile;
            public string ScriptText;
            public string OutFile;
            public string Cwd;
            /// <summary>非空表示走常驻服务模式，值是文件邮箱所在的目录。</summary>
            public string RunDir;
        }

        private static Options ParseArgs(string[] args)
        {
            var options = new Options
            {
                ScriptFile = Environment.GetEnvironmentVariable("DSH_PWSH_SCRIPT_FILE"),
                OutFile = Environment.GetEnvironmentVariable("DSH_PWSH_RESULT_FILE"),
            };
            bool serve = false;
            for (int i = 0; i < args.Length; i++)
            {
                switch (args[i])
                {
                    case "--script-file":
                        if (i + 1 >= args.Length) return null;
                        options.ScriptFile = args[++i];
                        break;
                    case "--out-file":
                        if (i + 1 >= args.Length) return null;
                        options.OutFile = args[++i];
                        break;
                    case "--cwd":
                        if (i + 1 >= args.Length) return null;
                        options.Cwd = args[++i];
                        break;
                    case "--command":
                        if (i + 1 >= args.Length) return null;
                        options.ScriptText = args[++i];
                        break;
                    case "--serve":
                        serve = true;
                        break;
                    case "--run-dir":
                        if (i + 1 >= args.Length) return null;
                        options.RunDir = args[++i];
                        break;
                    default:
                        // 裸参数按「脚本正文」处理，方便 adb shell 手工验证。
                        if (options.ScriptText == null) options.ScriptText = args[i];
                        break;
                }
            }
            if (serve)
            {
                // --serve 必须有 --run-dir：没有文件邮箱就无从收发请求。
                return String.IsNullOrEmpty(options.RunDir) ? null : options;
            }
            if (options.ScriptText == null && String.IsNullOrEmpty(options.ScriptFile)) return null;
            return options;
        }

        private sealed class RunOutcome
        {
            public int ExitCode = kExitOk;
            public string Stdout = "";
            public string Stderr = "";
            public string Error = "";
            public bool TimedOut;
            /// <summary>哨兵对象带来的 $LASTEXITCODE（脚本完整跑完时才有）；null 表示 exit 提前结束了脚本。</summary>
            public string NativeExitCode;
        }

        /// <summary>
        /// 脚本块里 exit 的退出码（PowerShell 的 exit 不会写 $LASTEXITCODE，只能从异常里读）。
        ///
        /// 1.9.28 实测 `exit 5` 的结构化 exitCode 仍是 0。根因两条：
        ///   (1) 脚本与哨兵被 AddScript 到**同一个**脚本块，exit 只跳出那一块，哨兵照常跑；
        ///   (2) $LASTEXITCODE 只记原生进程退出码，exit 5 不写它（恒空）。
        /// 修法：脚本单独一个块，调用后用 InvocationStateInfo 读出口；exit 以
        /// FlowControlException 的形式冒出来时，从 ErrorRecord.TargetObject / payload 取参数。
        /// </summary>
        private const string ScriptExitSentinel =
            "Write-Output ([pscustomobject]@{ __DshNativeExit = [string]$script:LASTEXITCODE })";
        /// <summary>
        /// 跑一段脚本。与 pwsh -Command 的观感对齐：管道输出按默认格式渲染成文本
        /// 进 stdout，错误流进 stderr，有错误时退出码 1。
        /// </summary>
        private static RunOutcome RunScript(string script, string cwd)
        {
            Runspace runspace = null;
            try
            {
                runspace = OpenRunspace();
                return RunScriptOnRunspace(runspace, script, cwd);
            }
            catch (Exception ex)
            {
                var outcome = new RunOutcome();
                outcome.ExitCode = kExitScriptError;
                outcome.Stderr = ex.Message + "\n";
                outcome.Error = ex.GetType().FullName + ": " + ex.Message;
                return outcome;
            }
            finally
            {
                if (runspace != null)
                {
                    try { runspace.Close(); } catch (Exception) { }
                }
            }
        }

        /// <summary>
        /// 常用系统命令清单（只用于「探测是否存在」，不是白名单：存在的才建 shim）。
        /// 名字取 Android 上实际存在且 agent 常用的那批；PowerShell 自带 alias（ls/cat/ps/kill 等）不受影响，
        /// 因为 alias 优先于 PATH 查找，只有 alias 未覆盖的名字才会落到这里的 shim。
        /// </summary>
        private static readonly string[] kSystemCommands =
        {
            "sh", "id", "date", "sleep", "uname", "cat",
            "grep", "sed", "awk", "find", "xargs", "head",
            "tail", "wc", "cp", "mv", "rm", "mkdir",
            "chmod", "ln", "stat", "du", "df", "ps",
            "kill", "pidof", "getprop", "logcat", "dumpsys", "pm",
            "am", "input", "screencap", "tar", "gzip", "base64",
            "md5sum", "sha256sum", "curl", "wget",
        };

        /// <summary>
        /// App 内 PATH shim：为 /system/bin 下**确实存在**的命令在 <pwsh>/home/bin 建同名 shim，
        /// 并把该目录前置到 $env:PATH。
        ///
        /// 为什么不用目录枚举：1.9.27/28 实测 App 域（untrusted_app）下 Directory.GetFiles("/system/bin")
        /// 拿不到内容（旧 EnsureSearchablePath 因此恒为空 —— 已是死代码，本版删除）。
        /// 但 File.Exists("/system/bin/sh") 是可通的（Test-Path 已证实），所以改成**按已知名单逐个探测**：
        /// 存在的就建一个 shim。
        ///
        /// shim 的形态：优先建**符号链接**（PowerShell 侧 exec 会跟随链接）；链接失败（部分 Android 上
        /// symlink 被 SELinux 或文件系统拒绝）时退回**自包含 wrapper 脚本**（#!/system/bin/sh exec "<abs>" "$@"），
        /// 由 /system/bin/sh 解释执行，路径写死不依赖 PATH。
        ///
        /// 幂等：已存在同名 shim 就跳过（不覆盖用户改过的文件）。
        /// @param homeDir 本宿主 HOME（<pwsh>/home），shim 目录是 <homeDir>/bin。
        /// @returns 已就绪的 shim 目录；不可用（HOME 为空 / 建不出任何 shim）时返回 null。
        /// </summary>
        private static string InstallSystemPathShims(string homeDir)
        {
            if (String.IsNullOrEmpty(homeDir)) return null;
            var binDir = Path.Combine(homeDir, "bin");
            try { Directory.CreateDirectory(binDir); } catch (Exception) { return null; }

            foreach (var name in kSystemCommands)
            {
                var target = "/system/bin/" + name;
                // 只探测**存在性**（File.Exists 走 stat，不枚举目录，App 域可通）。
                if (!File.Exists(target)) continue;
                var shimPath = Path.Combine(binDir, name);
                if (File.Exists(shimPath)) continue;  // 幂等：已有就不动
                try
                {
                    // 1) 符号链接：PowerShell 执行时按目标路径 exec，最省事。
                    File.CreateSymbolicLink(shimPath, target);
                    continue;
                }
                catch (Exception)
                {
                    // 2) 退路：自包含 wrapper，由 /system/bin/sh 解释执行。
                    try
                    {
                        File.WriteAllText(shimPath, "#!/system/bin/sh" + Environment.NewLine +
                            "exec " + target + " \"$@\"" + Environment.NewLine);
                    }
                    catch (Exception)
                    {
                        // 单个 shim 失败不致命：其它命令照旧能建。
                    }
                }
            }

            // 至少有一个 shim 才前置 PATH：空目录前置没有意义，还会误导诊断。
            try
            {
                if (Directory.GetFileSystemEntries(binDir).Length == 0) return null;
            }
            catch (Exception) { return null; }
            return binDir;
        }

        /// <summary>shim 目录前置到 PATH（用户原有条目保持在后）。</summary>
        private static void PrependToPath(string binDir)
        {
            if (String.IsNullOrEmpty(binDir)) return;
            var current = Environment.GetEnvironmentVariable("PATH") ?? "";
            var parts = current.Split(':');
            foreach (var p in parts) if (p == binDir) return;  // 已在 PATH 里：不重复前置
            Environment.SetEnvironmentVariable("PATH", binDir + ":" + current);
        }

        /// <summary>
        /// 开一个 FullLanguage 的 runspace。常驻模式（--serve）只在启动时调一次，
        /// 之后所有请求复用它 —— 这就是「热路径不再付 CoreCLR 冷启动」的全部秘密。
        /// </summary>
        private static Runspace OpenRunspace()
        {
            // PATH shim（新方案，替换了原先无效的目录枚举探测）：App 域（untrusted_app）下
            // PowerShell 解析 PATH 时对 /system/bin 的**目录枚举**拿不到内容，但
            // File.Exists("/system/bin/<name>") 可通。所以按已知命令名逐个探测，把存在的建 shim
            // （symlink 优先、失败退回 sh wrapper），再把 <pwsh>/home/bin 前置进 PATH。
            // 关键外部命令（sh/id/date…）因此能被 Get-Command 找到并可调用；PowerShell 自带的
            // alias（ls/cat/ps/kill…）仍优先，行为不变。绝对路径调用不受影响。
            var shimDir = InstallSystemPathShims(Environment.GetEnvironmentVariable("HOME"));
            PrependToPath(shimDir);
            var iss = InitialSessionState.CreateDefault2();
            // 3 = FullLanguage。不显式设的话 Android 上的默认可能是受限模式，
            // 会让 Test-Path / 类型转换这类脚本静默变成不同的语义。
            iss.LanguageMode = PSLanguageMode.FullLanguage;
            // 必须带 ExitTrackingHost：exit 的退出码只能从 SetShouldExit 拿到（见 ExitTrackingHost 注释）。
            var runspace = RunspaceFactory.CreateRunspace(ExitTrackingHost.Instance, iss);
            runspace.Open();
            RegisterAppBinFunctions(runspace);
            return runspace;
        }

        /// <summary>
        /// 在 runspace 里注册 `python3` / `python` 两个函数。
        ///
        /// 为什么不能用 PATH shim：Android untrusted_app 禁止 execve App 私有目录里的文件
        /// （logcat 实测 `avc: denied { execute_no_trans } path=".../dsh/bin/python3"`）。
        /// PowerShell 解析裸 `python3` 时按 Application 去 execve 那个 shim，必然被拒；
        /// 改名成别的也不行 —— 问题在 exec 私有 ELF，不在名字。
        ///
        /// 可行的做法是把调用改写成 `/system/bin/sh <shim> @[args]`（sh 本身在系统目录，允许 exec），
        /// 而 shim 里再经 `/system/bin/linker64 <python>/bin/python3` 加载真正的解释器（同样允许）。
        /// 函数优先于 PATH 查找，所以 Get-Command python3 变成 Function，其它系统命令的 PATH shim 不受影响。
        ///
        /// 稳定 bin 目录 = `<dsh>/bin`，即 <pwsh>/home 的上两级 + bin（由 PythonInstaller 写入）。
        /// 没有 python3 shim 时什么都不做（没装 Python 的用户无感）。
        /// </summary>
        private static void RegisterAppBinFunctions(Runspace runspace)
        {
            var shimDir = StableBinDir();
            if (shimDir == null) return;
            foreach (var name in new[] { "python3", "python" })
            {
                var shim = Path.Combine(shimDir, name);
                if (!File.Exists(shim)) continue;
                // 函数体：/system/bin/sh '<shim>' @args。@args 会把调用者参数按 PowerShell 规则传进去。
                var body = "/system/bin/sh '" + shim.Replace("'", "''") + "' @args";
                try
                {
                    using (var ps = PowerShell.Create())
                    {
                        ps.Runspace = runspace;
                        ps.AddCommand("Set-Item")
                          .AddParameter("Path", "function:" + name)
                          .AddParameter("Value", body);
                        ps.Invoke();
                    }
                }
                catch (Exception)
                {
                    // 注册失败不致命：裸 python3 不可用，其它命令不受影响。
                }
            }
        }

        /// <summary>稳定 bin 目录 `<dsh>/bin`（HOME=<dsh>/pwsh/home 时取上两级的 bin）。</summary>
        private static string StableBinDir()
        {
            var home = Environment.GetEnvironmentVariable("HOME");
            if (String.IsNullOrEmpty(home)) return null;
            var dsh = Path.GetDirectoryName(Path.GetDirectoryName(home.TrimEnd('/')));
            return dsh == null ? null : Path.Combine(dsh, "bin");
        }

        /// <summary>
        /// 脚本里是否存在整行形式的「exit 整数」语句（PowerShell 里 exit 会立刻结束脚本）。
        /// 只在 bionic/Mono 不回 SetShouldExit 时作为兜底；取第一次出现的那条（后面不会执行）。
        /// </summary>
        private static int? ScriptDeclaredExitCode(string script)
        {
            if (String.IsNullOrEmpty(script)) return null;
            var lines = script.Replace("\r\n", "\n").Replace('\r', '\n').Split('\n');
            foreach (var raw in lines)
            {
                var line = raw.Trim();
                if (line.Length <= 5) continue;
                var head = line.Substring(0, 4).ToLowerInvariant();
                if (head != "exit") continue;
                var rest = line.Substring(4).Trim();
                if (rest.Length == 0) continue;
                int parsed;
                if (Int32.TryParse(rest, out parsed)) return parsed & 0xFF;
            }
            return null;
        }
        /// <summary>
        /// 从结果项里读哨兵值；不是哨兵对象返回 null。
        /// 字段在 PSObject.Properties 里（PSCustomObject 的 CLR 反射看不到）。
        /// </summary>
        private static string SentinelValue(PSObject item)
        {
            if (item == null) return null;
            // [pscustomobject] 是 PSCustomObject 包装：字段在 PSObject.Properties 里，
            // CLR 反射看不到（实测 GetType().GetProperty("__DshNativeExit") 恒 null）。
            var prop = item.Properties["__DshNativeExit"];
            if (prop == null) return null;
            return prop.Value == null ? "" : prop.Value.ToString();
        }
        /// <summary>
        /// 把哨兵带来的 $LASTEXITCODE 映射成脚本退出码。
        /// 空串 = 脚本没设置过 LASTEXITCODE，按 0；整数按其值（pwsh 的 exit 语义就是 0-255）。
        /// </summary>
        private static int ResolveScriptExitCode(string native)
        {
            if (String.IsNullOrEmpty(native)) return kExitOk;
            int parsed;
            return Int32.TryParse(native, out parsed) ? (parsed & 0xFF) : kExitOk;
        }

        /// <summary>
        /// 在给定 runspace 上跑一段脚本（不负责开/关 runspace）。
        ///
        /// 每次请求都新建一个 PowerShell 实例并 ps.Commands.Clear()，但 runspace
        /// 本身是共用的 —— 所以函数定义、变量、$PSVersionTable、当前位置跨命令
        /// 保留（语义变化见 README 第 5 节）。
        /// </summary>
        private static RunOutcome RunScriptOnRunspace(Runspace runspace, string script, string cwd)
        {
            var outcome = new RunOutcome();
            var stderr = new StringBuilder();
            try
            {
                // cwd：PowerShell 的当前位置是 runspace 状态，不是进程 cwd，
                // 所以必须显式 Set-Location，否则 Read 工具里的相对路径全错。
                // 内核保证传进来的永远是绝对目录（空串 =「不切」），见 pwsh_hosted.cc
                // 的 Run() 与 engine.cc 的 script_dir 兜底。
                if (!String.IsNullOrEmpty(cwd))
                {
                    using (var setLoc = PowerShell.Create())
                    {
                        setLoc.Runspace = runspace;
                        setLoc.AddCommand("Set-Location").AddParameter("LiteralPath", cwd);
                        try { setLoc.Invoke(); }
                        catch (Exception ex) { stderr.Append("pwsh-host: cannot chdir to ").Append(cwd).Append(": ").Append(ex.Message).Append('\n'); }
                    }
                }

                var stdout = new StringBuilder();
                using (var ps = PowerShell.Create())
                {
                    ps.Runspace = runspace;
                    // `exit N` 捕获：1.9.28 实测 exit 5 → exitCode 0。本地用 SDK 7.4.6 复现后确认，
                    // exit 只会调 host.SetShouldExit(N) 然后 pipeline 静默结束 ——
                    //   * InvocationStateInfo.Reason 恒 null（不抛 ExitException），
                    //   * 抓 [ExitException] 也抓不到，$LASTEXITCODE 只记原生命令、不记 exit。
                    // 所以退出码从 ExitTrackingHost.SetShouldExit 读（见该类的注释）。
                    // 哨兵只用来区分「脚本走完」与「exit 提前结束」：exit 时哨兵那一句不执行。                    // 先清掉上一轮的 exit 记录，再执行（否则「上一条 exit 5」会串到这一条）。
                    ExitTrackingHost.Instance.ExitCode = null;
                    ps.AddScript(script, useLocalScope: false).AddStatement().AddScript(ScriptExitSentinel, useLocalScope: false);
                    var results = ps.Invoke();
                    // 退出码来源（按可靠性排序）：
                    //   1) ExitTrackingHost.SetShouldExit —— SDK 宿主里 exit 的唯一真实来源（已验证 exit 5→5、错误+exit 3→3）；
                    //   2) 脚本里顶层整行 `exit N` 的静态兜底 —— 实测 bionic/Mono 的对端进程不回 1)；
                    //   3) 出错为 1；4) 原生命令的 $LASTEXITCODE。
                    int? staticallyDeclaredExit = ScriptDeclaredExitCode(script);
                    // 哨兵对象（__DshNativeExit）只区分「脚本正常走完」与 exit 提前结束，不参与取值。
                    int? scriptExit = ExitTrackingHost.Instance.ExitCode ?? staticallyDeclaredExit;
                    if (scriptExit.HasValue) outcome.ExitCode = scriptExit.Value;


                    // 哨兵对象（见 ScriptExitSentinel）：先从结果流里摘掉，它只用来回传退出码。

                    var visible = new List<PSObject>(results.Count);
                    foreach (var r in results)
                    {
                        var captured = SentinelValue(r);
                        if (captured != null)
                        {
                            outcome.NativeExitCode = captured;
                            continue;
                        }
                        visible.Add(r);
                    }

                    // 管道结果按 Out-String 渲染（与 pwsh -Command 的默认观感一致）。
                    if (visible.Count > 0)
                    {
                        using (var fmt = PowerShell.Create())
                        {
                            fmt.Runspace = runspace;
                            fmt.AddCommand("Out-String").AddParameter("Width", 200);
                            var input = new PSDataCollection<PSObject>();
                            foreach (var r in visible) input.Add(r);
                            try
                            {
                                var formatted = fmt.Invoke(input);
                                foreach (var line in formatted) stdout.Append(line.ToString());
                            }
                            catch (Exception)
                            {
                                // 格式化失败就退回 ToString，绝不让渲染问题吞掉输出。
                                foreach (var r in visible) stdout.Append(r.ToString()).Append('\n');
                            }
                        }
                    }

                    foreach (var e in ps.Streams.Error)
                    {
                        stderr.Append(e.ToString()).Append('\n');
                    }
                    foreach (var w in ps.Streams.Warning)
                    {
                        stderr.Append(w.ToString()).Append('\n');
                    }
                    foreach (var info in ps.Streams.Information)
                    {
                        // Write-Host / Write-Information 归到 stdout：这正是用户在
                        // pwsh 里看到的东西，模型也应该看到。
                        stdout.Append(info.ToString()).Append('\n');
                    }
                    foreach (var v in ps.Streams.Verbose)
                    {
                        stderr.Append(v.ToString()).Append('\n');
                    }
                    foreach (var d in ps.Streams.Debug)
                    {
                        stderr.Append(d.ToString()).Append('\n');
                    }

                    // 退出码优先级：exit（host 记录）> 有 PowerShell 错误（1）> 原生命令的 LASTEXITCODE。
                    if (scriptExit.HasValue) outcome.ExitCode = scriptExit.Value;
                    else if (ps.Streams.Error.Count > 0) outcome.ExitCode = kExitScriptError;
                    else outcome.ExitCode = ResolveScriptExitCode(outcome.NativeExitCode);
                }
                outcome.Stdout = stdout.ToString();
            }
            catch (Exception ex)
            {
                // 终止错误（throw / RuntimeException）：与 pwsh 一样落 stderr 并退 1。
                stderr.Append(ex.Message).Append('\n');
                outcome.ExitCode = kExitScriptError;
                outcome.Error = ex.GetType().FullName + ": " + ex.Message;
            }
            outcome.Stderr = stderr.ToString();
            return outcome;
        }

        // ------------------------------------------------------------ 常驻服务模式
        //
        // 文件邮箱协议（与内核 src/tools/pwsh_hosted.cc 的 Serve 部分逐条对应）：
        //   <run-dir>/req.json   {"id":"1","script":"2+3","cwd":"/data/..."}
        //   <run-dir>/resp.json  {"id":"1","exitCode":0,"stdout":"5\n",...}
        //   <run-dir>/ready      本进程 runspace 开成功后写（内核等它才发第一条）
        // 双方都不用管道：Android 上 SELinux 与 fd 继承要额外验证，收益不明显
        //（见 README 第 5 节）。

        /// <summary>文件邮箱里的一条请求。</summary>
        private sealed class ServeRequest
        {
            public long Id;
            public string Script;
            public string Cwd;
            public bool Shutdown;
        }

        private const int kServePollMs = 15;
        /// <summary>坏请求/旧请求的退让间隔（避免解析失败时把 CPU 打满）。</summary>
        private const int kServeSkipMs = 20;

        /// <summary>
        /// 常驻循环：开一次 runspace，然后一直等到 req.json 出现、执行、写 resp.json。
        /// 退出条件：{"shutdown":true} 的请求；或者内核把整个进程 SIGKILL 掉。
        /// </summary>
        private static int Serve(string runDir)
        {
            var reqPath = Path.Combine(runDir, "req.json");
            var respPath = Path.Combine(runDir, "resp.json");
            var readyPath = Path.Combine(runDir, "ready");
            Directory.CreateDirectory(runDir);

            Runspace runspace;
            try
            {
                runspace = OpenRunspace();
            }
            catch (Exception ex)
            {
                Console.Error.WriteLine("pwsh-host: cannot open runspace: " + ex.Message);
                return kExitHostError;
            }

            // 启动顺序要紧：先清掉上一次进程（被 SIGKILL 后）可能残留的 req，
            // 再写 ready。反过来的话内核可能在我们清 req 之前就写了新请求，
            // 会被这里误删。
            TryDelete(reqPath);
            WriteFileAtomically(readyPath, "ready\n");

            long lastId = 0;
            while (true)
            {
                if (!File.Exists(reqPath))
                {
                    Thread.Sleep(kServePollMs);
                    continue;
                }

                ServeRequest req;
                try
                {
                    req = ReadServeRequest(reqPath);
                }
                catch (Exception ex)
                {
                    // 读不到（内核正在 rename）或 JSON 坏：等一下再来，不要自杀。
                    Console.Error.WriteLine("pwsh-host: bad request: " + ex.Message);
                    Thread.Sleep(kServeSkipMs);
                    continue;
                }
                if (req == null || req.Id <= lastId)
                {
                    // 旧的/已处理过的 id：等内核把 req.json 删掉（内核写完响应就会删）。
                    Thread.Sleep(kServeSkipMs);
                    continue;
                }
                lastId = req.Id;

                if (req.Shutdown)
                {
                    TryDelete(reqPath);
                    Console.Error.WriteLine("pwsh-host: shutdown requested");
                    break;
                }

                RunOutcome outcome;
                try
                {
                    outcome = RunScriptOnRunspace(runspace, req.Script ?? string.Empty, req.Cwd);
                }
                catch (Exception ex)
                {
                    // 跑脚本本身抛了（runspace 被打坏等）：也一定要给内核一个响应，
                    // 否则内核只能等超时。
                    outcome = new RunOutcome();
                    outcome.ExitCode = kExitScriptError;
                    outcome.Stderr = ex.Message + "\n";
                    outcome.Error = ex.GetType().FullName + ": " + ex.Message;
                }
                try
                {
                    WriteServeResponse(respPath, req.Id, outcome);
                }
                catch (Exception ex)
                {
                    Console.Error.WriteLine("pwsh-host: cannot write response: " + ex.Message);
                    return kExitHostError;
                }
                TryDelete(reqPath);
            }

            try { TryDelete(readyPath); } catch (Exception) { }
            // **不**调 runspace.Close()：实测在 shutdown 时关闭已经跑过命令的
            // runspace，.NET 会在内部清理路径上走到 CryptoInitializer/SslInitializer
            // 的静态构造，然后 SIGABRT（"Cannot get required symbol a2d_ASN1_OBJECT
            // from libssl"）。不关它是安全的：进程马上就 exit，CoreCLR 的
            // runspace 不需要显式 Close 才释放资源。退出码用 0，让内核看到
            // 「按请求正常退出」而不是「崩溃」。
            return kExitOk;
        }

        /// <summary>读 req.json；文件不存在/正在被替换时返回 null。</summary>
        private static ServeRequest ReadServeRequest(string path)
        {
            string text = File.ReadAllText(path, new UTF8Encoding(false));
            if (String.IsNullOrEmpty(text)) return null;
            using (var doc = JsonDocument.Parse(text))
            {
                var root = doc.RootElement;
                if (root.ValueKind != JsonValueKind.Object) return null;
                var req = new ServeRequest();
                JsonElement value;
                if (root.TryGetProperty("id", out value))
                {
                    if (value.ValueKind == JsonValueKind.Number) req.Id = value.GetInt64();
                    else if (value.ValueKind == JsonValueKind.String)
                    {
                        long parsed;
                        if (long.TryParse(value.GetString(), out parsed)) req.Id = parsed;
                    }
                }
                if (root.TryGetProperty("shutdown", out value) && value.ValueKind == JsonValueKind.True)
                {
                    req.Shutdown = true;
                }
                if (root.TryGetProperty("script", out value) && value.ValueKind == JsonValueKind.String)
                {
                    req.Script = value.GetString();
                }
                if (root.TryGetProperty("cwd", out value) && value.ValueKind == JsonValueKind.String)
                {
                    req.Cwd = value.GetString();
                }
                return req;
            }
        }

        /// <summary>写响应；先写 .tmp 再 rename，读方永远看不到写了一半的文件。</summary>
        private static void WriteServeResponse(string path, long id, RunOutcome result)
        {
            var json = new StringBuilder();
            json.Append("{\"id\":").Append(id);
            json.Append(",\"exitCode\":").Append(result.ExitCode);
            json.Append(",\"timedOut\":").Append(result.TimedOut ? "true" : "false");
            json.Append(",\"stdout\":").Append(JsonString(result.Stdout));
            json.Append(",\"stderr\":").Append(JsonString(result.Stderr));
            json.Append(",\"error\":").Append(JsonString(result.Error));
            json.Append('}');
            WriteFileAtomically(path, json.ToString());
        }

        private static void WriteFileAtomically(string path, string content)
        {
            // 路径全部转成绝对：常驻模式下进程 cwd 会被 Set-Location 改到用户的
            // 目录，File.Move 的相对路径就会解析到别处（实测报
            // "Could not find file '/data/local/tmp/pwsh_probe_home/pwsh/.run/resp.json.tmp'"）。
            var full = Path.GetFullPath(path);
            var tmp = full + ".tmp";
            File.WriteAllText(tmp, content, new UTF8Encoding(false));
            if (File.Exists(full)) TryDelete(full);
            File.Move(tmp, full);
        }

        private static void TryDelete(string path)
        {
            try
            {
                if (File.Exists(path)) File.Delete(path);
            }
            catch (Exception)
            {
                // 内核可能正在读/删同一个文件：删不掉不算错。
            }
        }

        private static void WriteResultFile(string path, RunOutcome result)
        {
            var json = new StringBuilder();
            json.Append("{\"exitCode\":").Append(result.ExitCode);
            json.Append(",\"timedOut\":").Append(result.TimedOut ? "true" : "false");
            json.Append(",\"stdout\":").Append(JsonString(result.Stdout));
            json.Append(",\"stderr\":").Append(JsonString(result.Stderr));
            json.Append(",\"error\":").Append(JsonString(result.Error));
            json.Append('}');
            var dir = Path.GetDirectoryName(path);
            if (!String.IsNullOrEmpty(dir)) Directory.CreateDirectory(dir);
            File.WriteAllText(path, json.ToString(), new UTF8Encoding(false));
        }

        /// <summary>最小 JSON 字符串转义（不引 System.Text.Json，免得再多一个程序集依赖）。</summary>
        private static string JsonString(string text)
        {
            if (text == null) return "null";
            var sb = new StringBuilder(text.Length + 2);
            sb.Append('"');
            foreach (char c in text)
            {
                switch (c)
                {
                    case '"': sb.Append("\\\""); break;
                    case '\\': sb.Append("\\\\"); break;
                    case '\b': sb.Append("\\b"); break;
                    case '\f': sb.Append("\\f"); break;
                    case '\n': sb.Append("\\n"); break;
                    case '\r': sb.Append("\\r"); break;
                    case '\t': sb.Append("\\t"); break;
                    default:
                        if (c < 0x20)
                        {
                            sb.Append("\\u").Append(((int)c).ToString("x4"));
                        }
                        else
                        {
                            sb.Append(c);
                        }
                        break;
                }
            }
            sb.Append('"');
            return sb.ToString();
        }
    }
}
