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
using System.IO;
using System.Management.Automation;
using System.Management.Automation.Runspaces;
using System.Text;
using System.Text.Json;
using System.Threading;

namespace DshPwshHost
{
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
        }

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
        /// 开一个 FullLanguage 的 runspace。常驻模式（--serve）只在启动时调一次，
        /// 之后所有请求复用它 —— 这就是「热路径不再付 CoreCLR 冷启动」的全部秘密。
        /// </summary>
        private static Runspace OpenRunspace()
        {
            var iss = InitialSessionState.CreateDefault2();
            // 3 = FullLanguage。不显式设的话 Android 上的默认可能是受限模式，
            // 会让 Test-Path / 类型转换这类脚本静默变成不同的语义。
            iss.LanguageMode = PSLanguageMode.FullLanguage;
            var runspace = RunspaceFactory.CreateRunspace(iss);
            runspace.Open();
            return runspace;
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
                    ps.AddScript(script, useLocalScope: false);
                    var results = ps.Invoke();

                    // 管道结果按 Out-String 渲染（与 pwsh -Command 的默认观感一致）。
                    if (results.Count > 0)
                    {
                        using (var fmt = PowerShell.Create())
                        {
                            fmt.Runspace = runspace;
                            fmt.AddCommand("Out-String").AddParameter("Width", 200);
                            var input = new PSDataCollection<PSObject>();
                            foreach (var r in results) input.Add(r);
                            try
                            {
                                var formatted = fmt.Invoke(input);
                                foreach (var line in formatted) stdout.Append(line.ToString());
                            }
                            catch (Exception)
                            {
                                // 格式化失败就退回 ToString，绝不让渲染问题吞掉输出。
                                foreach (var r in results) stdout.Append(r.ToString()).Append('\n');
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

                    if (ps.Streams.Error.Count > 0) outcome.ExitCode = kExitScriptError;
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
