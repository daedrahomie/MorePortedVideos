using System;
using System.Collections;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

// yt-dlp 启动器（mpv 的 ytdl_hook 只调用同名 exe，无法调用 .cmd）。
//
//  1) 把 TEMP/TMP/TMPDIR 钉到项目内可写目录（PyInstaller 版 yt-dlp 启动要解压，
//     某些环境的 %TEMP% 不可用 → "[PYI-xxxx:ERROR] Could not create temporary directory!"）。
//  2) 仅对 "-J"（JSON 探测）注入 --extractor-args youtube:player_client=<client> 并做
//     多客户端轮换重试（绕过 "Sign in to confirm you're not a bot"）。
//
// 2026-12 实测结论（见 docs/03-operations/youtube-streaming.md）：
//   * android_vr 产出的直链全 403 —— 已彻底移除，任何路径都不得再注入。
//   * default（不传 --extractor-args）、mweb、web_safari 可用；tv_embedded 已弃用并移除。
//   * --extractor-args 必须插在命令行第一个 "--" 之前；否则 yt-dlp 把它当 URL，
//     报 "'--extractor-args' is not a valid URL"。
//
// 实现注意：
//  * 不走 cmd：cmd 会把 -o 模板里的 %(ext)s 吃掉，也会搅乱引号。
//  * .NET 的 EnvironmentVariables 字典大小写不敏感，而 Windows 环境可能同时有
//    NO_PROXY 与 no_proxy（本机如此），构造即抛 ArgumentException。
//    先在本进程里清掉小写那份，就能安全地逐个赋值 TEMP/TMP。
internal static class Launcher
{
    // "" = default（不加 --extractor-args，直接跑原始参数）
    private static readonly string[] Clients = { "", "mweb", "web_safari" };

    private const int JobObjectExtendedLimitInformation = 9;
    private const uint JobObjectLimitKillOnJobClose = 0x00002000;

    [StructLayout(LayoutKind.Sequential)]
    private struct JOBOBJECT_BASIC_LIMIT_INFORMATION
    {
        public long PerProcessUserTimeLimit;
        public long PerJobUserTimeLimit;
        public uint LimitFlags;
        public UIntPtr MinimumWorkingSetSize;
        public UIntPtr MaximumWorkingSetSize;
        public uint ActiveProcessLimit;
        public UIntPtr Affinity;
        public uint PriorityClass;
        public uint SchedulingClass;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct IO_COUNTERS
    {
        public ulong ReadOperationCount;
        public ulong WriteOperationCount;
        public ulong OtherOperationCount;
        public ulong ReadTransferCount;
        public ulong WriteTransferCount;
        public ulong OtherTransferCount;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct JOBOBJECT_EXTENDED_LIMIT_INFORMATION
    {
        public JOBOBJECT_BASIC_LIMIT_INFORMATION BasicLimitInformation;
        public IO_COUNTERS IoInfo;
        public UIntPtr ProcessMemoryLimit;
        public UIntPtr JobMemoryLimit;
        public UIntPtr PeakProcessMemoryUsed;
        public UIntPtr PeakJobMemoryUsed;
    }

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern IntPtr CreateJobObjectW(IntPtr lpJobAttributes, string lpName);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool SetInformationJobObject(
        IntPtr hJob,
        int infoClass,
        ref JOBOBJECT_EXTENDED_LIMIT_INFORMATION info,
        uint cbJobObjectInfoLength);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool AssignProcessToJobObject(IntPtr hJob, IntPtr hProcess);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool CloseHandle(IntPtr hObject);

    // 需要独立取值的选项（扫描插入点时要把它们的值一起跳过）
    private static readonly string[] ValueOptions = {
        "-o", "--output", "-f", "--format", "-P", "--paths", "--cookies",
        "--proxy", "--user-agent", "--referer", "--add-header", "--extractor-args",
        "--cookies-from-browser", "--ytdl-format", "--http-header", "--socket-timeout",
        "--retries", "-N", "--concurrent-fragments", "--limit-rate", "--cache-dir",
        "--js-runtimes", "--extractor-retries", "--sub-langs", "--sub-format"
    };

    private sealed class RunResult { public int Code; public string Out = ""; public string Err = ""; }

    private static void CleanDuplicateEnv()
    {
        try
        {
            string[][] pairs = {
                new[] { "no_proxy", "NO_PROXY" },
                new[] { "http_proxy", "HTTP_PROXY" },
                new[] { "https_proxy", "HTTPS_PROXY" },
                new[] { "all_proxy", "ALL_PROXY" },
            };
            IDictionary env = Environment.GetEnvironmentVariables();
            foreach (string[] pair in pairs)
            {
                string lower = pair[0], upper = pair[1];
                bool hasLower = false, hasUpper = false;
                string lowerValue = null, upperValue = null;
                foreach (DictionaryEntry de in env)
                {
                    string k = de.Key as string;
                    if (k == lower)
                    {
                        hasLower = true;
                        lowerValue = de.Value as string;
                    }
                    else if (k == upper)
                    {
                        hasUpper = true;
                        upperValue = de.Value as string;
                    }
                }
                if (!hasLower) continue;
                // 先删小写副本，否则 Windows 上大小写不敏感删除会把刚设的大写副本一起删掉
                Environment.SetEnvironmentVariable(lower, null);
                if (!hasUpper && !string.IsNullOrEmpty(lowerValue))
                {
                    Environment.SetEnvironmentVariable(upper, lowerValue);
                }
                else if (hasUpper && !string.IsNullOrEmpty(upperValue))
                {
                    // 删小写时可能误删大写副本，这里补回大写值
                    Environment.SetEnvironmentVariable(upper, upperValue);
                }
            }
        }
        catch { }
    }

    /// <summary>
    /// 一次子进程调用。stdout/stderr 必须并行读：
    /// PyInstaller 版 yt-dlp 在 stderr 上打日志，若串行 ReadToEnd(stdout) 先跑，
    /// 4 KB 的 stderr 管道写满即死锁（双方互相等待）。
    /// 另外 stdout 也必须在后台线程读：主线程 ReadToEnd 会一直阻塞到子进程退出，
    /// 那样 WaitForExit(55000) 永远拿不到机会，卡死的 yt-dlp 会连带卡死 mpv。
    /// </summary>
    private static RunResult RunOnce(string core, string tmp, string arguments)
    {
        var psi = new ProcessStartInfo
        {
            FileName = core,
            Arguments = arguments,
            UseShellExecute = false,
            CreateNoWindow = true,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            StandardOutputEncoding = Encoding.UTF8,
            StandardErrorEncoding = Encoding.UTF8,
        };
        try
        {
            if (Directory.Exists(tmp))
            {
                psi.EnvironmentVariables["TEMP"] = tmp;
                psi.EnvironmentVariables["TMP"] = tmp;
                psi.EnvironmentVariables["TMPDIR"] = tmp;
            }
        }
        catch { /* 设不上就按原环境跑 */ }

        var r = new RunResult();
        var p = new Process();
        IntPtr job = IntPtr.Zero;
        try
        {
            p.StartInfo = psi;
            p.Start();

            // Job Object 保证超时/退出时连同 PyInstaller 子进程与 node.exe 一起终止
            try
            {
                job = CreateJobObjectW(IntPtr.Zero, null);
                if (job != IntPtr.Zero)
                {
                    var info = new JOBOBJECT_EXTENDED_LIMIT_INFORMATION();
                    info.BasicLimitInformation.LimitFlags = JobObjectLimitKillOnJobClose;
                    bool ok = SetInformationJobObject(
                        job,
                        JobObjectExtendedLimitInformation,
                        ref info,
                        (uint)Marshal.SizeOf(typeof(JOBOBJECT_EXTENDED_LIMIT_INFORMATION)));
                    if (!ok || !AssignProcessToJobObject(job, p.Handle))
                    {
                        CloseHandle(job);
                        job = IntPtr.Zero;
                    }
                }
            }
            catch
            {
                if (job != IntPtr.Zero)
                {
                    try { CloseHandle(job); } catch { }
                    job = IntPtr.Zero;
                }
            }

            string outLocal = "", errLocal = "";
            var outThread = new Thread(delegate() { try { outLocal = p.StandardOutput.ReadToEnd(); } catch { } });
            var errThread = new Thread(delegate() { try { errLocal = p.StandardError.ReadToEnd(); } catch { } });
            outThread.IsBackground = true;
            errThread.IsBackground = true;
            outThread.Start();
            errThread.Start();

            bool exited = false;
            try { exited = p.WaitForExit(55000); }
            catch { }

            if (!exited)
            {
                // 超过 55 s：强杀，避免 mpv 侧永远卡在解析上
                try
                {
                    if (job != IntPtr.Zero)
                    {
                        CloseHandle(job);
                        job = IntPtr.Zero;
                    }
                }
                catch { }
                try { p.Kill(); } catch { }
                try { p.WaitForExit(5000); } catch { }
            }

            try { outThread.Join(5000); } catch { }
            try { errThread.Join(5000); } catch { }
            r.Out = outLocal ?? "";
            r.Err = errLocal ?? "";
            if (!exited)
            {
                r.Err += "\n[launcher] yt-dlp 超过 55s 未退出，已强制终止。";
                r.Code = 124;
            }
            else
            {
                try { r.Code = p.ExitCode; } catch { r.Code = 124; }
            }
        }
        catch (Exception ex)
        {
            r.Err = (r.Err ?? "") + "[launcher] 启动失败: " + ex.Message + "\n";
            r.Code = 127;
        }
        finally
        {
            try
            {
                if (job != IntPtr.Zero)
                {
                    CloseHandle(job);
                    job = IntPtr.Zero;
                }
            }
            catch { }
            try { p.Dispose(); } catch { }
        }
        return r;
    }

    private static bool NeedsQuote(string a)
    {
        foreach (char c in a)
        {
            if (c == ' ' || c == '\t' || c == '\n' || c == '\v' || c == '"') return true;
        }
        return false;
    }

    /// <summary>
    /// 严格按 Windows CommandLineToArgvW 的规则转义一个参数：
    ///  * 无反斜杠歧义时，2n 个反斜杠 + 引号 → n 个反斜杠 + 字面引号；
    ///    所以每个嵌入式引号前的反斜杠要翻倍，再补一个 \"。
    ///  * 参数末尾的反斜杠在收尾引号前必须翻倍，否则会把收尾引号转义掉。
    /// </summary>
    private static string Quote(string a)
    {
        if (a == null) return "\"\"";
        if (a.Length == 0) return "\"\"";

        if (!NeedsQuote(a))
        {
            // 无空格/引号/制表符：直接原样输出最安全（不引入额外反斜杠语义）
            return a;
        }

        var sb = new StringBuilder(a.Length + 8);
        sb.Append('"');
        for (int i = 0; i < a.Length; )
        {
            int bs = 0;
            while (i < a.Length && a[i] == '\\') { bs++; i++; }

            if (i >= a.Length)
            {
                // 末尾反斜杠：收尾引号前翻倍
                sb.Append('\\', bs * 2);
                break;
            }

            if (a[i] == '"')
            {
                // 引号前：反斜杠翻倍后补一个，再写字面引号
                sb.Append('\\', bs * 2 + 1);
                sb.Append('"');
            }
            else
            {
                sb.Append('\\', bs);
                sb.Append(a[i]);
            }
            i++;
        }
        sb.Append('"');
        return sb.ToString();
    }

    private static bool IsValueOption(string a)
    {
        foreach (string o in ValueOptions)
        {
            if (string.Equals(a, o, StringComparison.OrdinalIgnoreCase)) return true;
        }
        return false;
    }

    /// <summary>
    /// 找注入点：必须在第一个 "--" 之前（否则 yt-dlp 会把选项当 URL）；
    /// 没有 "--" 时插在首个 http/https URL 之前；再不行插在首个位置参数之前；
    /// 全都没有则插在参数表头。
    /// </summary>
    private static int FindInsertIndex(string[] args)
    {
        for (int i = 0; i < args.Length; i++)
        {
            if (args[i] == "--") return i;
        }
        for (int i = 0; i < args.Length; i++)
        {
            string a = args[i];
            if (IsValueOption(a)) { i++; continue; }
            if (a.StartsWith("--", StringComparison.Ordinal) && a.IndexOf('=') >= 0) continue;
            if (a.StartsWith("http://", StringComparison.OrdinalIgnoreCase) ||
                a.StartsWith("https://", StringComparison.OrdinalIgnoreCase)) return i;
        }
        for (int i = 0; i < args.Length; i++)
        {
            string a = args[i];
            if (IsValueOption(a)) { i++; continue; }
            if (a.StartsWith("-") && a != "-") continue;
            return i;
        }
        return 0;
    }

    private static string JoinArgs(string[] args, int insertAt, string[] inject)
    {
        var sb = new StringBuilder();
        for (int i = 0; i <= args.Length; i++)
        {
            if (insertAt >= 0 && i == insertAt && inject != null)
            {
                foreach (string t in inject) sb.Append(' ').Append(Quote(t));
            }
            if (i == args.Length) break;
            sb.Append(' ').Append(Quote(args[i]));
        }
        return sb.ToString();
    }

    private static bool LooksLikeBlock(string err)
    {
        if (string.IsNullOrEmpty(err)) return false;
        return err.IndexOf("not a bot", StringComparison.OrdinalIgnoreCase) >= 0
            || err.IndexOf("Sign in to confirm", StringComparison.OrdinalIgnoreCase) >= 0
            || err.IndexOf("Requested format is not available", StringComparison.OrdinalIgnoreCase) >= 0
            || err.IndexOf("The page needs to be reloaded", StringComparison.OrdinalIgnoreCase) >= 0
            || err.IndexOf("Please sign in", StringComparison.OrdinalIgnoreCase) >= 0;
    }

    private static bool LooksLikeBrowserCookieProblem(string err)
    {
        if (string.IsNullOrEmpty(err)) return false;
        return err.IndexOf("cookie", StringComparison.OrdinalIgnoreCase) >= 0
            || err.IndexOf("browser", StringComparison.OrdinalIgnoreCase) >= 0
            || err.IndexOf("could not find", StringComparison.OrdinalIgnoreCase) >= 0
            || err.IndexOf("failed to decrypt", StringComparison.OrdinalIgnoreCase) >= 0
            || err.IndexOf("dpapi", StringComparison.OrdinalIgnoreCase) >= 0;
    }

    private static string[] DetectBrowsers()
    {
        var list = new List<string>();
        try
        {
            string appData = Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData);
            if (!string.IsNullOrEmpty(appData) &&
                Directory.Exists(Path.Combine(appData, "Mozilla", "Firefox", "Profiles")))
            {
                list.Add("firefox");
            }
            string localAppData = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
            if (!string.IsNullOrEmpty(localAppData) &&
                Directory.Exists(Path.Combine(localAppData, "Microsoft", "Edge", "User Data")))
            {
                list.Add("edge");
            }
            if (!string.IsNullOrEmpty(localAppData) &&
                Directory.Exists(Path.Combine(localAppData, "Google", "Chrome", "User Data")))
            {
                list.Add("chrome");
            }
        }
        catch { }
        if (list.Count == 0) list.Add("firefox");
        return list.ToArray();
    }

    private static void Emit(RunResult r)
    {
        try { Console.Out.Write(r.Out); Console.Out.Flush(); } catch { }
        try { Console.Error.Write(r.Err); Console.Error.Flush(); } catch { }
    }

    // JS runtime 探测优先级（yt-dlp 用它们解 YouTube 的 nsig/签名）
    private static readonly string[] JsRuntimeOrder = { "deno", "node", "bun", "qjs" };

    private static string FindInPath(string exeName)
    {
        try
        {
            string path = Environment.GetEnvironmentVariable("PATH");
            if (string.IsNullOrEmpty(path)) return null;
            string[] dirs = path.Split(';');
            foreach (string raw in dirs)
            {
                string d = (raw ?? "").Trim().Trim('"');
                if (d.Length == 0) continue;
                try
                {
                    string cand = Path.Combine(d, exeName + ".exe");
                    if (File.Exists(cand)) return cand;
                }
                catch { }
            }
        }
        catch { }
        return null;
    }

    /// <summary>
    /// 返回 yt-dlp 需要的形式 "name:C:\path\to\exe"，找不到返回 null。
    /// 每个 runtime 先查 PATH，再查常见绝对路径；runtime 之间按 deno→node→bun→qjs 的优先级。
    /// </summary>
    private static string DetectJsRuntime()
    {
        string profile = Environment.GetEnvironmentVariable("USERPROFILE");
        string localApp = Environment.GetEnvironmentVariable("LOCALAPPDATA");
        string pf = Environment.GetEnvironmentVariable("ProgramFiles");
        string pf86 = Environment.GetEnvironmentVariable("ProgramFiles(x86)");
        if (profile == null) profile = "";
        if (localApp == null) localApp = "";
        if (pf == null) pf = "";
        if (pf86 == null) pf86 = "";

        foreach (string rt in JsRuntimeOrder)
        {
            string inPath = FindInPath(rt);
            if (inPath != null) return rt + ":" + inPath;

            var cands = new List<string>();
            if (rt == "deno")
            {
                if (profile.Length > 0) cands.Add(Path.Combine(profile, ".deno", "bin", "deno.exe"));
                if (localApp.Length > 0) cands.Add(Path.Combine(localApp, "deno", "bin", "deno.exe"));
                if (profile.Length > 0) cands.Add(Path.Combine(profile, ".cargo", "bin", "deno.exe"));
            }
            else if (rt == "node")
            {
                if (pf.Length > 0) cands.Add(Path.Combine(pf, "nodejs", "node.exe"));
                if (pf86.Length > 0) cands.Add(Path.Combine(pf86, "nodejs", "node.exe"));
                if (localApp.Length > 0) cands.Add(Path.Combine(localApp, "Programs", "nodejs", "node.exe"));
                if (profile.Length > 0) cands.Add(Path.Combine(profile, "scoop", "shims", "node.exe"));
            }
            else if (rt == "bun")
            {
                if (profile.Length > 0) cands.Add(Path.Combine(profile, ".bun", "bin", "bun.exe"));
                if (localApp.Length > 0) cands.Add(Path.Combine(localApp, "bun", "bin", "bun.exe"));
                if (pf.Length > 0) cands.Add(Path.Combine(pf, "Bun", "bun.exe"));
            }
            else if (rt == "qjs")
            {
                if (pf.Length > 0) cands.Add(Path.Combine(pf, "qjs", "qjs.exe"));
                if (localApp.Length > 0) cands.Add(Path.Combine(localApp, "qjs", "qjs.exe"));
                if (profile.Length > 0) cands.Add(Path.Combine(profile, "scoop", "shims", "qjs.exe"));
            }

            foreach (string c in cands)
            {
                try { if (c.Length > 0 && File.Exists(c)) return rt + ":" + c; }
                catch { }
            }
        }
        return null;
    }

    private static int Main(string[] args)
    {
        CleanDuplicateEnv();

        string self = Path.GetDirectoryName(Process.GetCurrentProcess().MainModule.FileName);
        string tmp = Path.Combine(self, "portable_config", "cache", "ytdlp_tmp");
        try { Directory.CreateDirectory(tmp); } catch { }
        try
        {
            if (Directory.Exists(tmp))
            {
                foreach (string dir in Directory.GetDirectories(tmp, "_MEI*"))
                {
                    try
                    {
                        if (Directory.GetLastWriteTimeUtc(dir) < DateTime.UtcNow.AddHours(-2))
                        {
                            Directory.Delete(dir, true);
                        }
                    }
                    catch { }
                }
            }
        }
        catch { }

        string core = Path.Combine(self, "yt-dlp-core.exe");
        if (!File.Exists(core)) core = Path.Combine(self, "yt-dlp.exe");

        bool hasExtractorArgs = false, hasCookies = false, wantJson = false, needsYoutube = false, needsBilibili = false;
        bool hasJsRuntimes = false, hasSocketTimeout = false, hasProxy = false, singleShot = false;
        bool afterDashDash = false;
        var filtered = new List<string>(args.Length);
        for (int i = 0; i < args.Length; i++)
        {
            string a = args[i];
            if (!afterDashDash && a == "--")
            {
                afterDashDash = true;
                filtered.Add(a);
                continue;
            }
            if (!afterDashDash && a == "--lg-single") { singleShot = true; continue; }
            filtered.Add(a);
            if (!afterDashDash)
            {
                if (a == "--extractor-args" || a.StartsWith("--extractor-args=")) hasExtractorArgs = true;
                if (a == "--cookies-from-browser" || a.StartsWith("--cookies-from-browser=") ||
                    a == "--cookies" || a.StartsWith("--cookies=")) hasCookies = true;
                if (a == "--js-runtimes" || a.StartsWith("--js-runtimes=")) hasJsRuntimes = true;
                if (a == "--socket-timeout" || a.StartsWith("--socket-timeout=")) hasSocketTimeout = true;
                if (a == "--proxy" || a.StartsWith("--proxy=")) hasProxy = true;
                if (a == "-J" || a == "--dump-json" || a == "-j") wantJson = true;
            }
            if (!afterDashDash && IsValueOption(a))
            {
                if (i + 1 < args.Length) filtered.Add(args[++i]);
                continue;
            }
            bool positional = afterDashDash || a == "-" || !a.StartsWith("-");
            if (positional)
            {
                if (a.IndexOf("youtube.com", StringComparison.OrdinalIgnoreCase) >= 0 ||
                    a.IndexOf("youtu.be", StringComparison.OrdinalIgnoreCase) >= 0) needsYoutube = true;
                if (a.IndexOf("bilibili.com", StringComparison.OrdinalIgnoreCase) >= 0 ||
                    a.IndexOf("b23.tv", StringComparison.OrdinalIgnoreCase) >= 0 ||
                    a.IndexOf("bili2233.cn", StringComparison.OrdinalIgnoreCase) >= 0) needsBilibili = true;
            }
        }
        args = filtered.ToArray();

        int at = FindInsertIndex(args);

        // YouTube 调用（含下载/取流）统一前置：JS runtime + 超时/重试。
        // B 站调用默认禁用系统代理，防止因本地代理导致直连解析慢或失败。
        // 插入点仍在第一个 "--" / URL 之前，避免被当成 URL。
        var ytInject = new List<string>();
        if (needsYoutube)
        {
            if (!hasJsRuntimes)
            {
                string runtime = DetectJsRuntime();
                if (runtime != null)
                {
                    ytInject.Add("--js-runtimes");
                    ytInject.Add(runtime);
                }
            }
            if (!hasSocketTimeout)
            {
                ytInject.Add("--socket-timeout"); ytInject.Add("10");
                ytInject.Add("--retries"); ytInject.Add("2");
                ytInject.Add("--extractor-retries"); ytInject.Add("1");
            }
        }
        else if (needsBilibili && !hasProxy)
        {
            ytInject.Add("--proxy");
            ytInject.Add("");
        }
        string[] baseInject = ytInject.ToArray();

        // 非 JSON 探测（下载/取流）、非 YouTube，或显式单发/带 --extractor-args / cookie：
        // 只跑一次，不做 client 轮换（否则会把一次解析变成 4×N 次嵌套重试并破坏 Lua 粘性记忆）
        if (singleShot || hasExtractorArgs || hasCookies || !needsYoutube || !wantJson)
        {
            var r0 = RunOnce(core, tmp, JoinArgs(args, at, baseInject));
            Emit(r0);
            return r0.Code;
        }

        // 按 Clients 顺序轮换；"" 表示 default（不加 --extractor-args）
        RunResult last = null;
        for (int i = 0; i < Clients.Length; i++)
        {
            string[] inject;
            if (Clients[i].Length > 0)
            {
                inject = new string[baseInject.Length + 2];
                Array.Copy(baseInject, inject, baseInject.Length);
                inject[baseInject.Length] = "--extractor-args";
                inject[baseInject.Length + 1] = "youtube:player_client=" + Clients[i];
            }
            else
            {
                inject = baseInject;
            }
            string line = JoinArgs(args, at, inject);
            var r = RunOnce(core, tmp, line);
            if (r.Code == 0)
            {
                Emit(r);
                return 0;
            }
            last = r;
            if (!LooksLikeBlock(r.Err))
            {
                Emit(r);
                return r.Code;
            }
            Thread.Sleep(150 * (i + 1));
        }

        // 最后兜底：原始参数 + 浏览器 cookie（不注入任何 client，尤其不是 android_vr）
        {
            string[] browsers = DetectBrowsers();
            foreach (string browser in browsers)
            {
                string[] fallback = new string[baseInject.Length + 2];
                Array.Copy(baseInject, fallback, baseInject.Length);
                fallback[baseInject.Length] = "--cookies-from-browser";
                fallback[baseInject.Length + 1] = browser;
                string line = JoinArgs(args, at, fallback);
                var r = RunOnce(core, tmp, line);
                if (r.Code == 0)
                {
                    Emit(r);
                    return 0;
                }
                last = r;
                if (!LooksLikeBlock(r.Err) && !LooksLikeBrowserCookieProblem(r.Err))
                {
                    Emit(r);
                    return r.Code;
                }
            }
        }

        if (last != null)
        {
            Emit(last);
            return last.Code;
        }
        return 127;
    }
}
