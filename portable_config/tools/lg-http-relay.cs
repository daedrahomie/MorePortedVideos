using System;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;

// lg-http-relay：给 mpv/ffmpeg 用的极简本地 HTTP 中转。
//
// 背景：本机网络只能经上游代理（默认取 HTTP_PROXY/HTTPS_PROXY 环境变量）访问外网，
// 而 mpv 内置的 ffmpeg 通过代理取流时会被上游回 400（curl 同样请求却是 206）。
// 这里在本地开一个标准 CONNECT 隧道，把请求以规范形式转给上游代理，
// 于是 ffmpeg 只要 --http-proxy=http://127.0.0.1:<port> 就能正常取流。
//
// 用法： lg-http-relay.exe [--upstream [user:pass@]host:port] [--listen 127.0.0.1:10801]
// 行为： 收到 CONNECT host:port → 向上游发 CONNECT 并双向转发；
//        收到绝对 URI 请求（GET http://...）→ 原样转发给上游。
//
// 2026-12 修复：
//  * 上游凭据：解析最后一个 '@' 前的 userinfo，生成 Proxy-Authorization: Basic。
//  * 端口非法一律报错退出（返回 1），不静默退回默认端口。
//  * 请求头 > 64 KB → 431。
//  * 握手阶段 15 s 超时；进入隧道后改无限超时（视频暂停 30 s 以上不再被断流）。
//  * Pump 半关闭：单侧 EOF 只 Shutdown(Send)，不再 Close 掉仍在传输的反向流。
internal static class Relay
{
    private const int HeadLimit = 65536;
    // ISO-8859-1：1 字节 = 1 字符，HTTP 头逐字节回写不丢信息
    private static readonly Encoding HeadEnc = Encoding.GetEncoding(28591);

    private static string upstreamHost = "127.0.0.1";
    private static int upstreamPort = 10080;
    // "" 或 "Proxy-Authorization: Basic xxx\r\n"（已含行尾）
    private static string upstreamAuthLine = "";

    private static int Main(string[] args)
    {
        string listenIp = "127.0.0.1";
        int listenPort = 10801;
        bool hasUpstreamArg = false;
        int parentPid = -1;

        for (int i = 0; i < args.Length; i++)
        {
            if (args[i] == "--upstream")
            {
                hasUpstreamArg = true;
                if (i + 1 >= args.Length)
                {
                    Console.Error.WriteLine("relay: --upstream 需要 [user:pass@]host:port");
                    return 1;
                }
                string err;
                if (!ParseUpstream(args[++i], out err))
                {
                    Console.Error.WriteLine("relay: --upstream 无效 (" + RedactUpstream(args[i]) + "): " + err);
                    return 1;
                }
            }
            else if (args[i] == "--listen")
            {
                if (i + 1 >= args.Length)
                {
                    Console.Error.WriteLine("relay: --listen 需要 ip:port");
                    return 1;
                }
                string v = args[++i].Trim();
                string host;
                int port;
                string err;
                if (!SplitHostPort(v, out host, out port, out err))
                {
                    Console.Error.WriteLine("relay: --listen 无效 (" + v + "): " + err);
                    return 1;
                }
                listenIp = host;
                if (string.Equals(listenIp, "localhost", StringComparison.OrdinalIgnoreCase))
                {
                    listenIp = "127.0.0.1";
                }
                listenPort = port;
            }
            else if (args[i] == "--parent-pid")
            {
                if (i + 1 >= args.Length)
                {
                    Console.Error.WriteLine("relay: --parent-pid 需要正整数 PID");
                    return 1;
                }
                int parsedPid;
                if (!int.TryParse(args[++i], NumberStyles.None, CultureInfo.InvariantCulture, out parsedPid) || parsedPid <= 0)
                {
                    Console.Error.WriteLine("relay: --parent-pid 无效: " + args[i]);
                    return 1;
                }
                parentPid = parsedPid;
            }
        }

        if (!hasUpstreamArg)
        {
            try
            {
                string env = Environment.GetEnvironmentVariable("HTTPS_PROXY");
                if (env != null) env = env.Trim();
                if (string.IsNullOrEmpty(env))
                {
                    env = Environment.GetEnvironmentVariable("HTTP_PROXY");
                    if (env != null) env = env.Trim();
                }
                if (!string.IsNullOrEmpty(env))
                {
                    string v = env;
                    if (v.StartsWith("http://", StringComparison.OrdinalIgnoreCase))
                    {
                        v = v.Substring("http://".Length);
                    }
                    else if (v.StartsWith("https://", StringComparison.OrdinalIgnoreCase))
                    {
                        v = v.Substring("https://".Length);
                    }
                    v = v.TrimEnd('/');
                    string err;
                    ParseUpstream(v, out err);
                }
            }
            catch { }
        }

        if (string.Equals(listenIp, "localhost", StringComparison.OrdinalIgnoreCase))
        {
            listenIp = "127.0.0.1";
        }
        IPAddress listenAddr;
        if (!IPAddress.TryParse(listenIp, out listenAddr))
        {
            Console.Error.WriteLine("relay: --listen 无效 IP: " + listenIp);
            return 1;
        }
        var listener = new TcpListener(listenAddr, listenPort);
        try { listener.Start(); }
        catch (Exception ex)
        {
            Console.Error.WriteLine("relay: listen failed: " + ex.Message);
            return 2;
        }

        if (parentPid > 0)
        {
            Thread watcher = new Thread(delegate()
            {
                try
                {
                    Process parent = null;
                    try { parent = Process.GetProcessById(parentPid); } catch { parent = null; }
                    if (parent != null)
                    {
                        while (true)
                        {
                            bool exited = false;
                            try
                            {
                                exited = parent.HasExited;
                            }
                            catch { }
                            if (exited) break;

                            bool waitOk = false;
                            try
                            {
                                if (parent.WaitForExit(2000)) break;
                                waitOk = true;
                            }
                            catch { }
                            if (waitOk) continue;

                            try { Thread.Sleep(2000); } catch { }
                            bool stillAlive = true;
                            try { Process.GetProcessById(parentPid); }
                            catch { stillAlive = false; }
                            if (!stillAlive) break;
                        }
                    }
                }
                catch { }
                try { listener.Stop(); } catch { }
                try { Environment.Exit(0); } catch { }
            });
            watcher.IsBackground = true;
            watcher.Start();
        }

        Console.Out.WriteLine("relay: listening " + listenIp + ":" + listenPort + " -> " + upstreamHost + ":" + upstreamPort);
        Console.Out.Flush();

        try { ThreadPool.SetMinThreads(32, 32); } catch { }

        while (true)
        {
            TcpClient client;
            try { client = listener.AcceptTcpClient(); }
            catch { break; }
            TuneSocket(client);
            ThreadPool.QueueUserWorkItem(delegate { Handle(client); });
        }
        return 0;
    }

    private static string RedactUpstream(string s)
    {
        if (string.IsNullOrEmpty(s)) return s;
        return Regex.Replace(s, "[^@]+@", "***@");
    }

    /// <summary>
    /// 解析 [user:pass@]host:port。最后一个 '@' 一定是分隔符（userinfo 里允许出现 '@' 之外的字符，
    /// 密码里允许 ':'），所以用 LastIndexOf('@')。
    /// </summary>
    private static bool ParseUpstream(string value, out string err)
    {
        err = null;
        string v = (value ?? "").Trim();
        if (v.Length == 0) { err = "空值"; return false; }

        string hostport = v;
        string userinfo = null;
        int at = v.LastIndexOf('@');
        if (at >= 0)
        {
            userinfo = v.Substring(0, at);
            hostport = v.Substring(at + 1);
            if (userinfo.Length == 0) { err = "userinfo 为空（应为 user:pass@host:port）"; return false; }
        }

        string host;
        int port;
        if (!SplitHostPort(hostport, out host, out port, out err)) return false;

        upstreamHost = host;
        upstreamPort = port;
        upstreamAuthLine = "";
        if (userinfo != null)
        {
            string token = Convert.ToBase64String(Encoding.UTF8.GetBytes(userinfo));
            upstreamAuthLine = "Proxy-Authorization: Basic " + token + "\r\n";
        }
        return true;
    }

    private static bool SplitHostPort(string value, out string host, out int port, out string err)
    {
        host = null;
        port = 0;
        err = null;

        string v = (value ?? "").Trim();
        if (v.Length == 0) { err = "空值"; return false; }

        string portStr;
        if (v[0] == '[')
        {
            // [::1]:8080
            int rb = v.IndexOf(']');
            if (rb < 0) { err = "IPv6 字面量缺少 ']'"; return false; }
            host = v.Substring(1, rb - 1);
            if (rb + 1 >= v.Length || v[rb + 1] != ':') { err = "缺少 ':' 与端口"; return false; }
            portStr = v.Substring(rb + 2);
        }
        else
        {
            int c = v.LastIndexOf(':');
            if (c <= 0) { err = "缺少 ':' 或主机名为空（应为 host:port）"; return false; }
            host = v.Substring(0, c).Trim();
            portStr = v.Substring(c + 1).Trim();
        }

        if (host.Length == 0) { err = "主机名为空"; return false; }
        if (portStr.Length == 0) { err = "端口为空"; return false; }

        int p;
        if (!int.TryParse(portStr, NumberStyles.None, CultureInfo.InvariantCulture, out p))
        {
            err = "端口不是十进制整数: \"" + portStr + "\"";
            return false;
        }
        if (p <= 0 || p > 65535)
        {
            err = "端口超出 1-65535: " + p.ToString(CultureInfo.InvariantCulture);
            return false;
        }

        port = p;
        return true;
    }

    private static void TuneSocket(TcpClient c)
    {
        if (c == null) return;
        try { c.NoDelay = true; } catch { }
        try { c.ReceiveBufferSize = 262144; } catch { }
        try { c.SendBufferSize = 262144; } catch { }
    }

    /// <summary>
    /// 找到头部结束位置（返回头部总字节数，含终止空行）；找不到返回 -1。
    /// 支持 \r\n\r\n，也接受 \n\n / \r\n\n / \n\r\n。
    /// </summary>
    private static int FindHeadEnd(byte[] data, int start, int len)
    {
        for (int i = start; i < len; i++)
        {
            if (data[i] != (byte)'\n') continue;
            int j = i + 1;
            if (j < len && data[j] == (byte)'\r') j++;
            if (j < len && data[j] == (byte)'\n') return j + 1;
        }
        return -1;
    }

    /// <summary>
    /// 批量读头部：byte[8192] 一次读多字节，扫 \r\n\r\n。
    /// 头部之后的字节放进 leftover（可为 null），由调用方在隧道建立后先写出去。
    /// 超过 HeadLimit 直接返回已累积的头部，调用方据 head.Length 走 431。
    /// </summary>
    private static string ReadHead(Stream s, out byte[] leftover)
    {
        leftover = null;
        var acc = new MemoryStream(8192);
        byte[] buf = new byte[8192];
        int scanned = 0;

        while (true)
        {
            int n;
            try { n = s.Read(buf, 0, buf.Length); }
            catch { n = 0; }
            if (n <= 0) return null;

            acc.Write(buf, 0, n);
            int len = (int)acc.Length;
            byte[] data = acc.GetBuffer();

            // 回退 3 字节重叠，避免分隔符被切在两次 read 之间
            int scanFrom = scanned > 3 ? scanned - 3 : 0;
            int end = FindHeadEnd(data, scanFrom, len);
            if (end >= 0)
            {
                string head = HeadEnc.GetString(data, 0, end);
                if (len > end)
                {
                    leftover = new byte[len - end];
                    Buffer.BlockCopy(data, end, leftover, 0, leftover.Length);
                }
                return head;
            }
            scanned = len;

            if (len > HeadLimit)
            {
                return HeadEnc.GetString(data, 0, len);
            }
        }
    }

    private static string StatusLine(string status)
    {
        return "HTTP/1.1 " + status + "\r\nConnection: close\r\nContent-Length: 0\r\n\r\n";
    }

    /// <summary>
    /// 回 431 后关闭。注意：接收缓冲里还有未读的请求头时直接 Close 会被内核变成 RST，
    /// 客户端会连 431 都收不到。所以先半关闭再短暂排空，确保状态行真的送达。
    /// </summary>
    private static void Send431AndClose(TcpClient client, Stream cs)
    {
        try { WriteAscii(cs, "HTTP/1.1 431 Request Header Fields Too Large\r\n\r\n"); } catch { }
        try { client.Client.Shutdown(SocketShutdown.Send); } catch { }
        try
        {
            cs.ReadTimeout = 1000;
            var sink = new byte[8192];
            long total = 0;
            while (total < 4L * 1024 * 1024)
            {
                int n = cs.Read(sink, 0, sink.Length);
                if (n <= 0) break;
                total += n;
            }
        }
        catch { }
    }

    private static void WriteAscii(Stream s, string text)
    {
        byte[] b = HeadEnc.GetBytes(text);
        s.Write(b, 0, b.Length);
        s.Flush();
    }

    /// <summary>在请求行之后插入 Proxy-Authorization（绝对 URI 转发时用）。</summary>
    private static string InjectUpstreamAuth(string head)
    {
        if (upstreamAuthLine.Length == 0) return head;
        int e = head.IndexOf("\r\n", StringComparison.Ordinal);
        if (e >= 0)
        {
            return head.Substring(0, e + 2) + upstreamAuthLine + head.Substring(e + 2);
        }
        int lf = head.IndexOf('\n');
        if (lf >= 0)
        {
            string line = upstreamAuthLine.Replace("\r\n", "\n");
            return head.Substring(0, lf + 1) + line + head.Substring(lf + 1);
        }
        return head;
    }

    private static bool ConnectWithTimeout(TcpClient up, string host, int port, int ms)
    {
        IAsyncResult ar = up.BeginConnect(host, port, null, null);
        if (!ar.AsyncWaitHandle.WaitOne(ms))
        {
            try { up.Close(); } catch { }
            return false;
        }
        up.EndConnect(ar);
        return true;
    }

    private static void Handle(TcpClient client)
    {
        try
        {
            using (client)
            using (var cs = client.GetStream())
            {
                // 握手阶段：15 s 必须收到完整请求头
                cs.ReadTimeout = 15000;
                byte[] clientLeftover = null;
                string head = ReadHead(cs, out clientLeftover);
                if (string.IsNullOrEmpty(head)) return;

                if (head.Length > HeadLimit)
                {
                    Send431AndClose(client, cs);
                    return;
                }

                string firstLine = head.Split('\n')[0].Trim();
                var parts = firstLine.Split(' ');
                if (parts.Length < 2) return;
                string method = parts[0].ToUpperInvariant();
                string target = parts[1];

                var up = new TcpClient();
                TuneSocket(up);
                bool connected = false;
                try { connected = ConnectWithTimeout(up, upstreamHost, upstreamPort, 10000); }
                catch { connected = false; }
                if (!connected)
                {
                    try { up.Close(); } catch { }
                    try { ((IDisposable)up).Dispose(); } catch { }
                    try { WriteAscii(cs, StatusLine("502 RelayUpstreamConnectFailed")); } catch { }
                    return;
                }

                using (up)
                using (var us = up.GetStream())
                {
                    us.ReadTimeout = 15000;
                    byte[] upLeftover = null;

                    if (method == "CONNECT")
                    {
                        // 规范化为 HTTP/1.1 + Host，上游对 HTTP/1.0 的 CONNECT 会回 400
                        string req = "CONNECT " + target + " HTTP/1.1\r\n"
                                   + "Host: " + target + "\r\n"
                                   + upstreamAuthLine
                                   + "\r\n";
                        WriteAscii(us, req);

                        string resp = ReadHead(us, out upLeftover);
                        if (resp == null)
                        {
                            try { WriteAscii(cs, StatusLine("502 RelayUpstreamNoResponse")); } catch { }
                            return;
                        }
                        if (resp.Length > HeadLimit)
                        {
                            try { WriteAscii(cs, StatusLine("502 RelayUpstreamHeadTooLarge")); } catch { }
                            return;
                        }
                        int code = 0;
                        var rp = resp.Split(' ');
                        if (rp.Length > 1) int.TryParse(rp[1], out code);
                        if (code != 200)
                        {
                            try { WriteAscii(cs, "HTTP/1.1 " + code + " RelayUpstream\r\n\r\n"); } catch { }
                            return;
                        }
                        try { WriteAscii(cs, "HTTP/1.1 200 Connection Established\r\n\r\n"); } catch { }
                    }
                    else
                    {
                        // 绝对 URI 请求：整段请求头（+ 上游凭据）转给上游，上游负责代理语义
                        WriteAscii(us, InjectUpstreamAuth(head));
                    }

                    // 与头部同包到达的字节（例如 CONNECT 后紧跟的 TLS ClientHello / 上游早到的响应）
                    if (clientLeftover != null && clientLeftover.Length > 0)
                    {
                        try { us.Write(clientLeftover, 0, clientLeftover.Length); us.Flush(); } catch { }
                    }
                    if (upLeftover != null && upLeftover.Length > 0)
                    {
                        try { cs.Write(upLeftover, 0, upLeftover.Length); cs.Flush(); } catch { }
                    }

                    // 隧道已建立：取消所有读写超时。
                    // ffmpeg 暂停/缓冲超过 30 s 时旧的 30 s 超时会把连接打断，视频直接卡死。
                    try { cs.ReadTimeout = Timeout.Infinite; } catch { }
                    try { us.ReadTimeout = Timeout.Infinite; } catch { }

                    var t1 = new Thread(delegate() { Pump(cs, us, up); });
                    t1.IsBackground = true;
                    t1.Start();
                    Pump(us, cs, client);

                    // 反向流可能还有尾巴（例如响应体仍在读），给它一点收尾时间再拆连接
                    try { if (t1.IsAlive) t1.Join(3000); } catch { }
                }
            }
        }
        catch { }
    }

    /// <summary>
    /// 单向转发。读到 EOF 时只半关闭目标端的发送方向（Shutdown(Send)），
    /// 让反方向仍在传输的字节流继续跑完；直接 Close 会把双向流一起拆掉。
    /// </summary>
    private static void Pump(Stream from, Stream to, TcpClient toClient)
    {
        var buf = new byte[131072];
        try
        {
            while (true)
            {
                int n = from.Read(buf, 0, buf.Length);
                if (n <= 0) break;
                to.Write(buf, 0, n);
            }
        }
        catch { }
        try
        {
            if (toClient != null && toClient.Client != null)
            {
                toClient.Client.Shutdown(SocketShutdown.Send);
            }
        }
        catch { }
    }
}
