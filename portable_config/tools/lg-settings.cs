using System;
using System.Collections;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.Drawing.Text;
using System.Globalization;
using System.IO;
using System.IO.Pipes;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Web.Script.Serialization;
using System.Windows.Forms;
using Timer = System.Windows.Forms.Timer;

namespace LiquidGlass.Settings
{
    internal static class NativeMethods
    {
        internal const int SW_RESTORE = 9;
        internal const int DWMWA_USE_IMMERSIVE_DARK_MODE = 0x14;
        internal const int DWMWA_WINDOW_CORNER_PREFERENCE = 0x21;
        internal const int DWMWA_BORDER_COLOR = 0x22;
        internal const int DWMWA_CAPTION_COLOR = 0x23;
        internal const int DWMWCP_ROUND = 2;

        [DllImport("user32.dll", SetLastError = true)]
        internal static extern bool SetProcessDPIAware();

        [DllImport("user32.dll", SetLastError = true)]
        internal static extern bool SetProcessDpiAwarenessContext(IntPtr dpiContext);

        [DllImport("dwmapi.dll")]
        internal static extern int DwmSetWindowAttribute(IntPtr hwnd, int attribute, ref int value, int size);

        [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        internal static extern IntPtr FindWindow(string className, string windowName);

        [DllImport("user32.dll")]
        internal static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);

        [DllImport("user32.dll")]
        internal static extern bool SetForegroundWindow(IntPtr hWnd);

        [DllImport("kernel32.dll")]
        internal static extern bool AttachConsole(int processId);

        internal static void EnableDpiAwareness()
        {
            bool ok = false;
            try
            {
                ok = SetProcessDpiAwarenessContext(new IntPtr(-4));
            }
            catch (EntryPointNotFoundException)
            {
                ok = false;
            }
            catch (DllNotFoundException)
            {
                ok = false;
            }
            catch (Exception)
            {
                ok = false;
            }

            if (!ok)
            {
                try
                {
                    SetProcessDPIAware();
                }
                catch (Exception)
                {
                }
            }
        }

        internal static void ApplyWindowEffects(IntPtr hwnd)
        {
            if (hwnd == IntPtr.Zero)
            {
                return;
            }

            TrySetAttribute(hwnd, DWMWA_USE_IMMERSIVE_DARK_MODE, 1);
            TrySetAttribute(hwnd, DWMWA_WINDOW_CORNER_PREFERENCE, DWMWCP_ROUND);
            TrySetAttribute(hwnd, DWMWA_CAPTION_COLOR, 0x1e130d);
            TrySetAttribute(hwnd, DWMWA_BORDER_COLOR, 0x523b2d);
        }

        internal static void TrySetAttribute(IntPtr hwnd, int attribute, int value)
        {
            try
            {
                int v = value;
                DwmSetWindowAttribute(hwnd, attribute, ref v, 4);
            }
            catch (Exception)
            {
            }
        }
    }

    internal static class Palette
    {
        internal static readonly Color WindowBg = ColorTranslator.FromHtml("#0D1320");
        internal static readonly Color HeaderBg = ColorTranslator.FromHtml("#0D1320");
        internal static readonly Color FooterBg = ColorTranslator.FromHtml("#0D1320");
        internal static readonly Color SidebarBg = ColorTranslator.FromHtml("#11182A");
        internal static readonly Color CardBg = ColorTranslator.FromHtml("#172036");
        internal static readonly Color CardBorder = ColorTranslator.FromHtml("#2A3B5E");
        internal static readonly Color Accent = ColorTranslator.FromHtml("#4AA8FF");
        internal static readonly Color AccentHover = ColorTranslator.FromHtml("#64B8FF");
        internal static readonly Color AccentPill = ColorTranslator.FromHtml("#234B7C");
        internal static readonly Color TextPrimary = ColorTranslator.FromHtml("#F4F7FC");
        internal static readonly Color TextSecondary = ColorTranslator.FromHtml("#A8B7D0");
        internal static readonly Color TextMuted = ColorTranslator.FromHtml("#7688A8");
        internal static readonly Color InputBg = ColorTranslator.FromHtml("#121A2C");
        internal static readonly Color InputBorder = ColorTranslator.FromHtml("#2A3B5E");
        internal static readonly Color BadgeBg = ColorTranslator.FromHtml("#1B2740");
        internal static readonly Color OkGreen = ColorTranslator.FromHtml("#6EE68A");
        internal static readonly Color WarnAmber = ColorTranslator.FromHtml("#FFC45C");
        internal static readonly Color HoverRow = ColorTranslator.FromHtml("#1B2740");
        internal static readonly Color PrimaryTextOnAccent = ColorTranslator.FromHtml("#061223");
    }

    internal static class Ui
    {
        internal static float Scale = 1f;

        internal static int S(int px)
        {
            return (int)Math.Round(px * Scale, MidpointRounding.AwayFromZero);
        }

        internal static int SF(double px)
        {
            return (int)Math.Round(px * Scale, MidpointRounding.AwayFromZero);
        }

        internal static GraphicsPath Round(Rectangle rect, int radius)
        {
            GraphicsPath path = new GraphicsPath();
            if (rect.Width <= 0 || rect.Height <= 0)
            {
                path.AddRectangle(new Rectangle(rect.X, rect.Y, Math.Max(1, rect.Width), Math.Max(1, rect.Height)));
                return path;
            }

            int r = radius;
            int max = Math.Min(rect.Width, rect.Height) / 2;
            if (r > max)
            {
                r = max;
            }
            if (r < 1)
            {
                r = 1;
            }
            int d = r * 2;

            path.AddArc(rect.X, rect.Y, d, d, 180f, 90f);
            path.AddArc(rect.Right - d, rect.Y, d, d, 270f, 90f);
            path.AddArc(rect.Right - d, rect.Bottom - d, d, d, 0f, 90f);
            path.AddArc(rect.X, rect.Bottom - d, d, d, 90f, 90f);
            path.CloseFigure();
            return path;
        }

        internal static void FillRounded(Graphics g, Rectangle rect, int radius, Color fill)
        {
            using (GraphicsPath path = Round(rect, radius))
            {
                using (SolidBrush brush = new SolidBrush(fill))
                {
                    g.FillPath(brush, path);
                }
            }
        }

        internal static void FillRoundedGradient(Graphics g, Rectangle rect, int radius, Color top, Color bottom)
        {
            if (rect.Width <= 0 || rect.Height <= 0)
            {
                return;
            }

            using (GraphicsPath path = Round(rect, radius))
            {
                using (LinearGradientBrush brush = new LinearGradientBrush(new Rectangle(rect.X, rect.Y, rect.Width, rect.Height + 1), top, bottom, 90f))
                {
                    g.FillPath(brush, path);
                }
            }
        }

        internal static void StrokeRounded(Graphics g, Rectangle rect, int radius, Color color, float width)
        {
            if (rect.Width <= 2 || rect.Height <= 2)
            {
                return;
            }

            Rectangle r = new Rectangle(rect.X, rect.Y, rect.Width - 1, rect.Height - 1);
            using (GraphicsPath path = Round(r, radius))
            {
                using (Pen pen = new Pen(color, width))
                {
                    g.DrawPath(pen, path);
                }
            }
        }

        internal static GraphicsPath RoundF(RectangleF rect, float radius)
        {
            GraphicsPath path = new GraphicsPath();
            if (rect.Width <= 0f || rect.Height <= 0f)
            {
                path.AddRectangle(new RectangleF(rect.X, rect.Y, Math.Max(1f, rect.Width), Math.Max(1f, rect.Height)));
                return path;
            }

            float r = radius;
            float max = Math.Min(rect.Width, rect.Height) / 2f;
            if (r > max)
            {
                r = max;
            }
            if (r < 0.5f)
            {
                r = 0.5f;
            }
            float d = r * 2f;

            path.AddArc(rect.X, rect.Y, d, d, 180f, 90f);
            path.AddArc(rect.Right - d, rect.Y, d, d, 270f, 90f);
            path.AddArc(rect.Right - d, rect.Bottom - d, d, d, 0f, 90f);
            path.AddArc(rect.X, rect.Bottom - d, d, d, 90f, 90f);
            path.CloseFigure();
            return path;
        }

        internal static void FillRoundedF(Graphics g, RectangleF rect, float radius, Color fill)
        {
            if (rect.Width <= 0f || rect.Height <= 0f)
            {
                return;
            }

            using (GraphicsPath path = RoundF(rect, radius))
            {
                using (SolidBrush brush = new SolidBrush(fill))
                {
                    g.FillPath(brush, path);
                }
            }
        }

        internal static void StrokeRoundedF(Graphics g, RectangleF rect, float radius, Color color, float width)
        {
            if (rect.Width <= 2f || rect.Height <= 2f)
            {
                return;
            }

            using (GraphicsPath path = RoundF(rect, radius))
            {
                using (Pen pen = new Pen(color, width))
                {
                    pen.Alignment = PenAlignment.Center;
                    g.DrawPath(pen, path);
                }
            }
        }

        internal static Color BackdropOf(Control control)
        {
            if (control == null)
            {
                return Palette.WindowBg;
            }

            Control parent = control.Parent;
            while (parent != null)
            {
                Color bg = parent.BackColor;
                if (bg.A > 0)
                {
                    return bg;
                }
                parent = parent.Parent;
            }

            Color own = control.BackColor;
            if (own.A > 0)
            {
                return own;
            }
            return Palette.WindowBg;
        }

        internal static void PrepareGraphics(Graphics g)
        {
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.PixelOffsetMode = PixelOffsetMode.HighQuality;
            g.TextRenderingHint = TextRenderingHint.ClearTypeGridFit;
        }

        internal static string FormatNumber(double value, int decimals)
        {
            if (decimals <= 0)
            {
                double rounded = Math.Round(value, MidpointRounding.AwayFromZero);
                return rounded.ToString("0", CultureInfo.InvariantCulture);
            }

            string format = "0." + new string('0', decimals);
            return value.ToString(format, CultureInfo.InvariantCulture);
        }
    }

    internal static class Typ
    {
        internal static Font Body;
        internal static Font BodyBold;
        internal static Font Small;
        internal static Font Tiny;
        internal static Font SectionTitle;
        internal static Font Header;
        internal static Font Subtitle;
        internal static Font Badge;
        internal static Font Button;
        internal static Font Nav;
        private static bool _ready;

        internal static void Init()
        {
            if (_ready)
            {
                return;
            }
            _ready = true;

            string family = "Microsoft YaHei UI";
            try
            {
                using (FontFamily ff = new FontFamily(family))
                {
                }
            }
            catch (Exception)
            {
                family = "Segoe UI";
            }

            string mono = "Consolas";
            try
            {
                using (FontFamily ff = new FontFamily(mono))
                {
                }
            }
            catch (Exception)
            {
                mono = "Courier New";
            }

            Body = new Font(family, 9.5f, FontStyle.Regular, GraphicsUnit.Point);
            BodyBold = new Font(family, 9.5f, FontStyle.Bold, GraphicsUnit.Point);
            Small = new Font(family, 8.75f, FontStyle.Regular, GraphicsUnit.Point);
            Tiny = new Font(family, 8.25f, FontStyle.Regular, GraphicsUnit.Point);
            SectionTitle = new Font(family, 11.5f, FontStyle.Bold, GraphicsUnit.Point);
            Header = new Font(family, 14f, FontStyle.Bold, GraphicsUnit.Point);
            Subtitle = new Font(family, 9f, FontStyle.Regular, GraphicsUnit.Point);
            Badge = new Font(mono, 8.25f, FontStyle.Regular, GraphicsUnit.Point);
            Button = new Font(family, 9.5f, FontStyle.Bold, GraphicsUnit.Point);
            Nav = new Font(family, 10.5f, FontStyle.Bold, GraphicsUnit.Point);
        }
    }

    internal static class Json
    {
        internal static string Serialize(object value)
        {
            JavaScriptSerializer serializer = new JavaScriptSerializer();
            serializer.MaxJsonLength = 16777216;
            return serializer.Serialize(value);
        }

        internal static object Deserialize(string text)
        {
            JavaScriptSerializer serializer = new JavaScriptSerializer();
            serializer.MaxJsonLength = 16777216;
            return serializer.DeserializeObject(text);
        }
    }

    internal sealed class IpcReply
    {
        internal bool Ok;
        internal string Error = "";
        internal object Data;
    }

    internal sealed class MpvIpcClient : IDisposable
    {
        private readonly string _pipeName;
        private NamedPipeClientStream _pipe;
        private StreamWriter _writer;
        private StreamReader _reader;
        private Thread _readerThread;
        private volatile bool _running;
        private int _nextRequestId;
        private int _connGen;
        private readonly object _gate = new object();
        private readonly object _writeGate = new object();
        private readonly Dictionary<int, IpcReply> _answers = new Dictionary<int, IpcReply>();
        internal int TimeoutMs;

        internal MpvIpcClient(string pipePath)
        {
            TimeoutMs = 350;
            _pipeName = NormalizePipeName(pipePath);
        }

        internal string PipeName
        {
            get { return _pipeName; }
        }

        internal bool Connected
        {
            get { return _running; }
        }

        internal static string NormalizePipeName(string pipePath)
        {
            if (pipePath == null)
            {
                return "";
            }
            string text = pipePath.Trim();
            if (text.Length == 0)
            {
                return "";
            }
            string prefix = "\\\\?\\pipe\\";
            if (text.StartsWith(prefix, StringComparison.OrdinalIgnoreCase))
            {
                return text.Substring(prefix.Length);
            }
            prefix = "\\\\.\\pipe\\";
            if (text.StartsWith(prefix, StringComparison.OrdinalIgnoreCase))
            {
                return text.Substring(prefix.Length);
            }
            return text;
        }

        internal bool Connect(int connectTimeoutMs)
        {
            Close();
            if (_pipeName.Length == 0)
            {
                return false;
            }
            int myGen = Interlocked.Increment(ref _connGen);
            NamedPipeClientStream pipe = null;
            try
            {
                pipe = new NamedPipeClientStream(".", _pipeName, PipeDirection.InOut, PipeOptions.Asynchronous);
                pipe.Connect(connectTimeoutMs);
                _pipe = pipe;
                _writer = new StreamWriter(pipe, new UTF8Encoding(false));
                _writer.AutoFlush = true;
                _writer.NewLine = "\n";
                _reader = new StreamReader(pipe, new UTF8Encoding(false));
                _running = true;
                Thread thread = new Thread(new ThreadStart(delegate() { ReadLoop(myGen); }));
                thread.IsBackground = true;
                thread.Name = "lg-mpv-ipc-reader";
                _readerThread = thread;
                thread.Start();
                return true;
            }
            catch (Exception)
            {
                if (pipe != null)
                {
                    try
                    {
                        pipe.Dispose();
                    }
                    catch (Exception)
                    {
                    }
                }
                DisposePipe();
                if (myGen == _connGen)
                {
                    _running = false;
                }
                return false;
            }
        }

        private void ReadLoop(int myGen)
        {
            try
            {
                StreamReader reader = _reader;
                if (reader == null || myGen != _connGen)
                {
                    return;
                }
                while (_running)
                {
                    string line = reader.ReadLine();
                    if (line == null)
                    {
                        break;
                    }
                    if (line.Length == 0)
                    {
                        continue;
                    }
                    object obj = null;
                    try
                    {
                        obj = Json.Deserialize(line);
                    }
                    catch (Exception)
                    {
                        continue;
                    }
                    Dictionary<string, object> dictionary = obj as Dictionary<string, object>;
                    if (dictionary == null)
                    {
                        continue;
                    }
                    object value;
                    if (!dictionary.TryGetValue("request_id", out value))
                    {
                        continue;
                    }
                    int requestId;
                    try
                    {
                        requestId = Convert.ToInt32(value, CultureInfo.InvariantCulture);
                    }
                    catch (Exception)
                    {
                        continue;
                    }
                    IpcReply reply = new IpcReply();
                    object errorValue;
                    if (dictionary.TryGetValue("error", out errorValue))
                    {
                        reply.Error = Convert.ToString(errorValue, CultureInfo.InvariantCulture);
                    }
                    reply.Ok = string.Equals(reply.Error, "success", StringComparison.Ordinal);
                    object dataValue;
                    if (dictionary.TryGetValue("data", out dataValue))
                    {
                        reply.Data = dataValue;
                    }
                    lock (_gate)
                    {
                        if (_answers.Count > 128)
                        {
                            _answers.Clear();
                        }
                        _answers[requestId] = reply;
                        Monitor.PulseAll(_gate);
                    }
                }
            }
            catch (Exception)
            {
            }
            if (myGen == _connGen)
            {
                _running = false;
            }
        }

        private IpcReply WaitFor(int requestId, int timeoutMs)
        {
            int waited = 0;
            lock (_gate)
            {
                while (true)
                {
                    IpcReply reply;
                    if (_answers.TryGetValue(requestId, out reply))
                    {
                        _answers.Remove(requestId);
                        return reply;
                    }
                    if (!_running)
                    {
                        return null;
                    }
                    if (waited >= timeoutMs)
                    {
                        return null;
                    }
                    Monitor.Wait(_gate, 15);
                    waited += 15;
                }
            }
        }

        internal IpcReply Call(object[] command)
        {
            StreamWriter writer = _writer;
            if (!_running || writer == null)
            {
                return null;
            }
            int requestId;
            lock (_gate)
            {
                _nextRequestId++;
                requestId = _nextRequestId;
            }
            Dictionary<string, object> payload = new Dictionary<string, object>();
            payload["command"] = command;
            payload["request_id"] = requestId;
            string text = Json.Serialize(payload);
            try
            {
                lock (_writeGate)
                {
                    writer.Write(text);
                    writer.Write("\n");
                    writer.Flush();
                }
            }
            catch (Exception)
            {
                return null;
            }
            return WaitFor(requestId, TimeoutMs);
        }

        internal IpcReply GetProperty(string name)
        {
            return Call(new object[] { "get_property", name });
        }

        internal bool TryGetString(string name, out string value)
        {
            value = null;
            IpcReply reply = GetProperty(name);
            if (reply == null || !reply.Ok)
            {
                return false;
            }
            if (reply.Data == null)
            {
                return false;
            }
            value = ToMpvText(reply.Data);
            return true;
        }

        internal bool SetProperty(string name, string value)
        {
            IpcReply reply = Call(new object[] { "set_property", name, value });
            return reply != null && reply.Ok;
        }

        internal bool ScriptMessage(string message, string arg1, string arg2)
        {
            IpcReply reply = Call(new object[] { "script-message", message, arg1, arg2 });
            return reply != null && reply.Ok;
        }

        internal bool Ping()
        {
            string text;
            return TryGetString("mpv-version", out text);
        }

        internal static string ToMpvText(object data)
        {
            if (data == null)
            {
                return "";
            }
            IList list = data as IList;
            if (list != null)
            {
                List<string> parts = new List<string>();
                for (int i = 0; i < list.Count; i++)
                {
                    string text = ToMpvText(list[i]);
                    if (text.Length > 0)
                    {
                        parts.Add(text);
                    }
                }
                return string.Join(",", parts.ToArray());
            }
            string str = data as string;
            if (str != null)
            {
                return str;
            }
            if (data is bool)
            {
                return (bool)data ? "yes" : "no";
            }
            if (data is double)
            {
                double number = (double)data;
                return number.ToString("0.######", CultureInfo.InvariantCulture);
            }
            if (data is float)
            {
                float number2 = (float)data;
                return number2.ToString("0.######", CultureInfo.InvariantCulture);
            }
            if (data is int)
            {
                int number3 = (int)data;
                return number3.ToString(CultureInfo.InvariantCulture);
            }
            if (data is long)
            {
                long number4 = (long)data;
                return number4.ToString(CultureInfo.InvariantCulture);
            }
            try
            {
                return Convert.ToString(data, CultureInfo.InvariantCulture);
            }
            catch (Exception)
            {
                return "";
            }
        }

        private void DisposePipe()
        {
            try
            {
                if (_writer != null)
                {
                    _writer.Dispose();
                }
            }
            catch (Exception)
            {
            }
            try
            {
                if (_reader != null)
                {
                    _reader.Dispose();
                }
            }
            catch (Exception)
            {
            }
            try
            {
                if (_pipe != null)
                {
                    _pipe.Dispose();
                }
            }
            catch (Exception)
            {
            }
            _writer = null;
            _reader = null;
            _pipe = null;
        }

        internal void Close()
        {
            Interlocked.Increment(ref _connGen);
            _running = false;
            DisposePipe();
            lock (_gate)
            {
                _answers.Clear();
                Monitor.PulseAll(_gate);
            }
            Thread thread = _readerThread;
            _readerThread = null;
            if (thread != null && thread != Thread.CurrentThread && thread.IsAlive)
            {
                try
                {
                    thread.Join(80);
                }
                catch (Exception)
                {
                }
            }
        }

        public void Dispose()
        {
            Close();
        }
    }

    internal enum OptKind
    {
        Toggle = 0,
        Combo = 1,
        IntRange = 2,
        FloatRange = 3,
        Text = 4
    }

    internal sealed class Choice
    {
        internal string Text;
        internal string Value;

        internal Choice(string text, string value)
        {
            this.Text = text;
            this.Value = value;
        }
    }

    internal sealed class OptionDef
    {
        internal string Category;
        internal string Key;
        internal string Label;
        internal string Desc;
        internal OptKind Kind;
        internal List<Choice> Choices;
        internal double Min;
        internal double Max;
        internal double Step;
        internal int Decimals;
        internal string DefaultValue;
        internal bool UiPref;
        internal bool Optional;
        internal bool Editable;
        internal bool Virtual;
        internal bool Dynamic;
        internal bool OmitWhenEmpty;

        internal OptionDef()
        {
            Choices = new List<Choice>();
            Step = 1.0;
            Decimals = 0;
            DefaultValue = "";
            Label = "";
            Desc = "";
            Key = "";
            Category = "";
        }

        internal string BadgeText
        {
            get
            {
                if (Virtual)
                {
                    return Key;
                }
                if (UiPref)
                {
                    return "ui:" + Key;
                }
                return Key;
            }
        }

        internal bool IsNumeric
        {
            get
            {
                return Kind == OptKind.IntRange || Kind == OptKind.FloatRange;
            }
        }
    }

    internal sealed class CategoryDef
    {
        internal string Key;
        internal string Title;
        internal string Subtitle;

        internal CategoryDef(string key, string title, string subtitle)
        {
            Key = key;
            Title = title;
            Subtitle = subtitle;
        }
    }

    internal static class Catalog
    {
        internal static List<CategoryDef> Categories()
        {
            List<CategoryDef> list = new List<CategoryDef>();
            list.Add(new CategoryDef("ui", "用户界面", "界面字体、字号、性能档位、自动隐藏与最近播放记录"));
            list.Add(new CategoryDef("video", "视频与渲染", "解码、缩放算法、画面几何微调"));
            list.Add(new CategoryDef("hdr", "HDR 与色彩", "色调映射、峰值亮度与广色域映射"));
            list.Add(new CategoryDef("audio", "音频与声道", "输出设备、声道布局、响度与滤镜链"));
            list.Add(new CategoryDef("subtitles", "字幕", "外挂匹配、双语字幕与样式渲染"));
            list.Add(new CategoryDef("playback", "播放与控制", "播放收尾行为、精确寻帧与窗口磁吸"));
            list.Add(new CategoryDef("network", "缓存与网络", "流媒体缓存、代理、在线解析与画质上限"));
            list.Add(new CategoryDef("screenshot", "截图", "截图命名、画质与文件处理规则"));
            return list;
        }

        private static Choice C(string text, string value)
        {
            return new Choice(text, value);
        }

        private static Choice V(string value)
        {
            return new Choice(value, value);
        }

        private static OptionDef Toggle(string category, string key, string label, string desc, bool defaultValue)
        {
            OptionDef optionDef = new OptionDef();
            optionDef.Category = category;
            optionDef.Key = key;
            optionDef.Label = label;
            optionDef.Desc = desc;
            optionDef.Kind = OptKind.Toggle;
            optionDef.DefaultValue = defaultValue ? "yes" : "no";
            return optionDef;
        }

        private static OptionDef Combo(string category, string key, string label, string desc, string defaultValue, params Choice[] choices)
        {
            OptionDef optionDef = new OptionDef();
            optionDef.Category = category;
            optionDef.Key = key;
            optionDef.Label = label;
            optionDef.Desc = desc;
            optionDef.Kind = OptKind.Combo;
            optionDef.DefaultValue = defaultValue;
            optionDef.Choices.AddRange(choices);
            return optionDef;
        }

        private static OptionDef EditableCombo(string category, string key, string label, string desc, string defaultValue, params Choice[] choices)
        {
            OptionDef optionDef = Combo(category, key, label, desc, defaultValue, choices);
            optionDef.Editable = true;
            return optionDef;
        }

        private static OptionDef IntRange(string category, string key, string label, string desc, int min, int max, int defaultValue)
        {
            OptionDef optionDef = new OptionDef();
            optionDef.Category = category;
            optionDef.Key = key;
            optionDef.Label = label;
            optionDef.Desc = desc;
            optionDef.Kind = OptKind.IntRange;
            optionDef.Min = (double)min;
            optionDef.Max = (double)max;
            optionDef.Step = 1.0;
            optionDef.Decimals = 0;
            optionDef.DefaultValue = defaultValue.ToString(CultureInfo.InvariantCulture);
            return optionDef;
        }

        private static OptionDef FloatRange(string category, string key, string label, string desc, double min, double max, double step, int decimals, string defaultValue)
        {
            OptionDef optionDef = new OptionDef();
            optionDef.Category = category;
            optionDef.Key = key;
            optionDef.Label = label;
            optionDef.Desc = desc;
            optionDef.Kind = OptKind.FloatRange;
            optionDef.Min = min;
            optionDef.Max = max;
            optionDef.Step = step;
            optionDef.Decimals = decimals;
            optionDef.DefaultValue = defaultValue;
            return optionDef;
        }

        private static OptionDef TextOpt(string category, string key, string label, string desc, string defaultValue, bool optional, bool omitWhenEmpty)
        {
            OptionDef optionDef = new OptionDef();
            optionDef.Category = category;
            optionDef.Key = key;
            optionDef.Label = label;
            optionDef.Desc = desc;
            optionDef.Kind = OptKind.Text;
            optionDef.DefaultValue = defaultValue;
            optionDef.Optional = optional;
            optionDef.OmitWhenEmpty = omitWhenEmpty;
            return optionDef;
        }

        internal static List<OptionDef> Build()
        {
            List<OptionDef> list = new List<OptionDef>();

            list.Add(Combo("video", "hwdec", "硬件解码模式", "交给 GPU 解码，显著降低 4K/8K 播放时的 CPU 占用。auto-safe 会自动回避已知问题的驱动组合。", "auto-safe",
                C("自动（安全，推荐）", "auto-safe"),
                C("自动（不回避风险）", "auto"),
                C("D3D11 硬件 · 零拷贝", "d3d11va"),
                C("D3D11 硬件 · 拷贝回内存", "d3d11va-copy"),
                C("NVIDIA NVDEC · 零拷贝", "nvdec"),
                C("NVIDIA NVDEC · 拷贝回内存", "nvdec-copy"),
                C("NVIDIA CUDA", "cuda"),
                C("Vulkan 视频解码", "vulkan"),
                C("关闭（纯软解）", "no")));

            list.Add(Toggle("video", "deband", "去色带滤镜", "消除暗部渐变里的色带断层，动画、低码率与高压缩片源效果最明显。", false));

            list.Add(IntRange("video", "deband-iterations", "去色带迭代次数", "每帧重复去色带的次数，越多越干净；GPU 开销近似线性上升。", 1, 4, 1));

            list.Add(IntRange("video", "deband-threshold", "去色带阈值", "判定为色带梯度的阈值，数值越大识别越激进（也更容易吃掉细节）。", 0, 200, 48));

            list.Add(IntRange("video", "deband-range", "去色带采样半径", "采样邻域半径，越大过渡越平滑，但过大会让画面发糊。", 4, 64, 16));

            list.Add(IntRange("video", "deband-grain", "去色带补偿颗粒", "往平坦区域补回细小颗粒，抵消去色带后常见的塑料感。", 0, 128, 32));

            list.Add(Combo("video", "deinterlace", "隔行扫描视频去隔行", "处理 1080i / DVD 等隔行片源；auto 只在检测到隔行帧时启用。", "auto",
                C("自动（检测到再启用）", "auto"),
                C("强制开启", "yes"),
                C("关闭", "no")));

            list.Add(Combo("video", "scale", "画面放大缩放算法", "ewa_lanczossharp 最锐利但最吃性能；lanczos 是通用均衡之选；mitchell 偏柔和。", "lanczos",
                V("lanczos"),
                V("spline36"),
                V("ewa_lanczos"),
                V("ewa_lanczossharp"),
                V("mitchell"),
                V("bicubic_fast"),
                V("bilinear")));

            list.Add(Combo("video", "cscale", "色度平面放大算法", "色度信息量低于亮度，通常无需最锐利的算法；spline36 是高性价比默认。", "lanczos",
                V("lanczos"),
                V("spline36"),
                V("ewa_lanczos"),
                V("mitchell"),
                V("bilinear")));

            list.Add(Combo("video", "dscale", "画面缩小算法", "缩小窗口时使用的滤镜；hermite 锐利，catmull_rom 均衡，mitchell 环形更少。", "hermite",
                V("hermite"),
                V("mitchell"),
                V("spline36"),
                V("catmull_rom"),
                V("bilinear")));

            list.Add(Toggle("video", "correct-downscaling", "精确缩小滤波", "对缩放核做线性化修正，明显减少缩放时的摩尔纹与锯齿。", true));

            list.Add(Toggle("video", "linear-downscaling", "线性光空间缩小", "在采样前转换到线性光空间，暗部细节与色彩过渡更准确。", true));

            list.Add(Toggle("video", "sigmoid-upscaling", "Sigmoid 抗振铃放大", "放大时用 sigmoid 曲线抑制边缘振铃与光晕，文字与线条更干净。", true));

            list.Add(Combo("video", "dither-depth", "色彩抖动位深", "按显示器位深抖动，消除 8bit 面板上的渐变断层；auto 自动探测。", "auto",
                C("自动探测", "auto"),
                C("不抖动", "no"),
                V("8"),
                V("10"),
                V("12")));

            list.Add(Combo("video", "dither", "色彩抖动算法", "fruit 是 mpv 默认的误差扩散抖动，静态画面最干净。", "fruit",
                V("fruit"),
                V("ordered"),
                V("error-diffusion"),
                C("关闭", "no")));

            list.Add(Toggle("video", "icc-profile-auto", "自动加载显示器 ICC 校色", "自动读取系统为当前显示器登记的 ICC 配置文件，还原校色后的色彩。", false));

            list.Add(Toggle("video", "interpolation", "时间轴帧插值", "配合 display-resample 做运动补偿，减少 24fps 片源在大屏上的抖动感（更吃性能）。", false));

            list.Add(Combo("video", "tscale", "时间轴插值滤镜", "帧插值使用的时域核，oversample 最稳，sphinx 更锐利。", "oversample",
                V("oversample"),
                V("mitchell"),
                V("catmull_rom"),
                V("sphinx"),
                V("linear")));

            list.Add(FloatRange("video", "video-zoom", "画面缩放倍率", "对数缩放，0 为原始大小；配合平移可裁掉画面黑边或放大局部。", -2.0, 2.0, 0.05, 2, "0.00"));

            list.Add(FloatRange("video", "panscan", "裁剪填充比例（Pan & Scan）", "把 16:9 片源裁切填满 21:9 屏幕，0 为完整保留黑边。", 0.0, 1.0, 0.05, 2, "0.00"));

            list.Add(FloatRange("video", "video-pan-x", "画面水平平移", "负值左移、正值右移；配合缩放做非对称裁切。", -1.0, 1.0, 0.05, 3, "0.000"));

            list.Add(FloatRange("video", "video-pan-y", "画面垂直平移", "负值上移、正值下移；常用于去掉顶部台标或底部水印。", -1.0, 1.0, 0.05, 3, "0.000"));

            list.Add(Combo("hdr", "tone-mapping", "HDR 色调映射算法", "把 HDR 的高动态范围压到 SDR 屏幕；spline / bt.2446a 最通用，st2094-40 保留高光更多。", "auto",
                C("自动（按内容选择）", "auto"),
                V("bt.2446a"),
                V("spline"),
                V("st2094-40"),
                V("st2094-10"),
                V("reinhard"),
                V("hable"),
                V("mobius"),
                V("clip")));

            list.Add(Combo("hdr", "hdr-compute-peak", "动态计算每帧 HDR 峰值", "逐帧统计实际峰值亮度，让色调映射随画面变化，避免全片一刀切。", "auto",
                C("自动", "auto"),
                C("开启", "yes"),
                C("关闭（用静态峰值）", "no")));

            list.Add(FloatRange("hdr", "hdr-peak-percentile", "动态峰值百分位阈值", "统计峰值时忽略的高光百分位，99.995 表示几乎取最亮像素。", 50.0, 100.0, 0.5, 3, "99.995"));

            list.Add(Combo("hdr", "target-peak", "目标显示器峰值亮度 (nits)", "告诉 mpv 你的屏幕实际亮度；auto 会尝试从系统读取 HDR 元数据。", "auto",
                C("自动", "auto"),
                C("100 nits", "100"),
                C("203 nits", "203"),
                C("300 nits", "300"),
                C("400 nits", "400"),
                C("500 nits", "500"),
                C("600 nits", "600"),
                C("800 nits", "800"),
                C("1000 nits", "1000")));

            list.Add(Combo("hdr", "gamut-mapping-mode", "广色域映射模式", "把 BT.2020 / DCI-P3 内容映射到显示器色域的方式；perceptual 观感最自然。", "auto",
                C("自动", "auto"),
                V("perceptual"),
                V("relative"),
                V("saturation"),
                V("absolute"),
                V("desaturate"),
                V("clip"),
                V("warn")));

            list.Add(Combo("hdr", "target-colorspace-hint", "向 Windows 发送 HDR 直通信号", "让系统在播放 HDR 时切换到 HDR 模式（Win11 需开启自动 HDR / HDR 显示）。", "auto",
                C("自动", "auto"),
                C("开启", "yes"),
                C("关闭", "no")));

            list.Add(Combo("hdr", "d3d11-output-csp", "D3D11 输出色彩空间", "指定 D3D11 交换链的色度空间；pq 用于 HDR10 直出，srgb 用于 SDR。", "auto",
                C("自动", "auto"),
                V("srgb"),
                V("pq"),
                V("bt.709"),
                V("linear")));

            list.Add(Toggle("hdr", "tone-mapping-visualize", "显示色调映射曲线调试图", "在画面上叠加色调映射曲线，用于调参对比，日常观看请关闭。", false));

            list.Add(FloatRange("hdr", "hdr-contrast-recovery", "HDR 对比度恢复强度", "从被压暗的高光中恢复对比度与色彩，0 为关闭，过高会偏色。", 0.0, 2.0, 0.05, 2, "0.00"));

            OptionDef oAudioDevice = Combo("audio", "audio-device", "音频输出设备", "从 mpv 实时设备列表读取；auto 跟随 Windows 默认输出设备切换。", "auto");
            oAudioDevice.Dynamic = true;
            oAudioDevice.Choices.Add(C("自动（跟随系统默认）", "auto"));
            list.Add(oAudioDevice);

            list.Add(Toggle("audio", "audio-exclusive", "WASAPI 独占模式", "绕过系统混音器直接独占声卡，避免重采样与音效处理；独占时其它程序无声音。", false));

            list.Add(Combo("audio", "audio-channels", "输出声道布局", "auto-safe 只在确定安全时才用多声道；强制 5.1 / 7.1 可能在某些声卡上无声。", "auto-safe",
                C("自动（安全）", "auto-safe"),
                C("自动", "auto"),
                V("stereo"),
                V("5.1"),
                V("7.1"),
                V("mono")));

            list.Add(Combo("audio", "audio-spdif", "HDMI / 光纤源码透传", "把压缩音频码流直接送给功放解码；留空表示全部由 mpv 解码后输出 PCM。", "",
                C("禁用（解码为 PCM）", ""),
                C("AC3 + DTS", "ac3,dts"),
                C("全格式透传（AC3/EAC3/DTS/DTS-HD/TrueHD）", "ac3,eac3,dts,dts-hd,truehd")));

            list.Add(Combo("audio", "video-sync", "音画同步与时钟模式", "display-resample 用音频重采样对齐刷新率，画面最顺滑（推荐）。", "audio",
                V("display-resample"),
                C("以音频为主时钟", "audio"),
                V("display-vdrop"),
                V("display-adrop"),
                V("desync")));

            list.Add(Toggle("audio", "audio-pitch-correction", "倍速播放保持原声调", "变速播放时做音高校正，1.5 倍速也不会变成花栗鼠。", true));

            list.Add(IntRange("audio", "volume-max", "最大音量上限 (%)", "允许音量放大到的上限，配合软增益；超过 100 可能出现削波。", 100, 300, 150));

            list.Add(Toggle("audio", "audio-normalize-downmix", "缩混防削波规范化", "多声道缩混到立体声时自动衰减，避免叠加后爆音。", false));

            list.Add(FloatRange("audio", "audio-resample-cutoff", "重采样低通截止频率", "相对奈奎斯特频率的截止点；越接近 1 越亮但越容易混叠。", 0.5, 1.0, 0.01, 2, "0.96"));

            OptionDef oAfPreset = Combo("audio", "af-preset", "音频滤镜预设", "一键填充常用滤镜链，切换后会自动写进下方自定义滤镜框。", "");
            oAfPreset.Virtual = true;
            oAfPreset.Choices.Add(C("无滤镜", ""));
            oAfPreset.Choices.Add(C("EBU R128 响度均衡", "lavfi=[loudnorm=I=-16:TP=-1.5:LRA=11]"));
            oAfPreset.Choices.Add(C("夜间动态压缩 · 人声更清", "lavfi=[dynaudnorm=f=150:g=15]"));
            oAfPreset.Choices.Add(C("低音增强", "lavfi=[equalizer=f=80:width_type=o:w=2:g=5]"));
            oAfPreset.Choices.Add(C("人声清晰增强", "lavfi=[highpass=f=120,lowpass=f=3800,dynaudnorm]"));
            list.Add(oAfPreset);

            list.Add(TextOpt("audio", "af", "自定义音频滤镜链", "直接写给 mpv 的 af 选项，支持 lavfi=[...] 语法；留空表示不启用滤镜。", "", true, true));

            list.Add(Combo("audio", "gapless-audio", "专辑无缝连播", "同一专辑内曲目切换不重启音频输出；weak 在格式变化时才重开。", "weak",
                C("弱（格式变化才重开）", "weak"),
                C("强制无缝", "yes"),
                C("关闭", "no")));

            list.Add(Combo("subtitles", "sub-auto", "同目录外挂字幕自动加载", "fuzzy 按片名模糊匹配（推荐），exact 只认完全同名文件。", "fuzzy",
                C("模糊匹配", "fuzzy"),
                C("精确同名", "exact"),
                C("加载目录内全部字幕", "all"),
                C("关闭自动加载", "no")));

            list.Add(TextOpt("subtitles", "slang", "优先字幕语言列表", "逗号分隔的语言优先级，越靠前越优先；zh-Hans 为简体中文。", "zh-Hans,chs,sc,zh,chi,zho,en,eng", false, false));

            list.Add(TextOpt("subtitles", "alang", "优先音轨语言列表", "逗号分隔的音轨语言优先级，决定默认播放哪条音轨。", "zh,chi,zho,ja,jpn,en,eng", false, false));

            list.Add(Combo("subtitles", "sub-ass-override", "ASS/SSA 特效字幕样式覆盖", "scale 保留字幕组样式只做缩放（严格优先字幕文件设定）；force 用播放器样式完全覆盖。", "scale",
                C("缩放（保留原样式）", "scale"),
                C("不覆盖", "no"),
                C("覆盖样式", "yes"),
                C("强制覆盖", "force"),
                C("剥离样式", "strip")));

            OptionDef oSecondarySid = Combo("subtitles", "secondary-sid", "双语次字幕轨道", "在屏幕上方叠加第二条字幕，用于中英双语对照；从当前视频字幕轨实时读取。", "no");
            oSecondarySid.Dynamic = true;
            oSecondarySid.Choices.Add(C("关闭", "no"));
            oSecondarySid.Choices.Add(C("自动", "auto"));
            list.Add(oSecondarySid);

            list.Add(IntRange("subtitles", "secondary-sub-pos", "次字幕垂直位置 (%)", "0 贴近屏幕顶部，100 贴近底部；避免与主字幕重叠建议 0-15。", 0, 100, 0));

            list.Add(Toggle("subtitles", "embeddedfonts", "优先使用内嵌字幕字体", "ASS 字幕内嵌字体优先于系统字体，还原字幕组设计意图。", true));

            list.Add(Combo("subtitles", "blend-subtitles", "字幕与视频混合模式", "yes 让字幕参与缩放与色彩处理，画面更统一；video 仅在必要时混合。", "no",
                C("不混合", "no"),
                C("混合", "yes"),
                C("仅视频时混合", "video")));

            list.Add(Toggle("subtitles", "sub-fix-timing", "自动修正字幕时间轴", "修复相邻字幕重叠、闪现等时间轴瑕疵。", true));

            list.Add(Toggle("subtitles", "sub-gray", "图片字幕转灰度", "把 DVD / 蓝光 PGS 图形字幕去色，减少彩色描边在 HDR 下的溢色。", false));

            list.Add(Toggle("subtitles", "sub-use-margins", "字幕渲染至黑边区域", "允许字幕落在画面下方黑边里，避免遮挡画面内容。", true));

            list.Add(IntRange("subtitles", "sub-font-size", "纯文本字幕字号", "仅作用于 SRT / VTT 等纯文本字幕，ASS 字幕由字幕文件自带样式决定。", 16, 96, 44));

            list.Add(Toggle("subtitles", "sub-bold", "纯文本字幕加粗", "为 SRT / VTT 字幕增加字重，对小屏或亮背景下更易读。", false));

            list.Add(FloatRange("subtitles", "sub-border-size", "纯文本字幕描边粗细", "描边越粗越抗亮背景，但过粗会让小字糊成一团。", 0.0, 8.0, 0.2, 2, "2.20"));

            list.Add(FloatRange("subtitles", "sub-shadow-offset", "纯文本字幕阴影偏移", "阴影距离，轻微阴影能提升暗场与亮场下的可读性。", 0.0, 8.0, 0.5, 2, "1.50"));

            list.Add(FloatRange("subtitles", "sub-spacing", "纯文本字幕字间距", "负值收紧、正值放宽；中文建议 0 到 2 之间。", -2.0, 10.0, 0.2, 2, "0.00"));

            list.Add(EditableCombo("subtitles", "sub-color", "纯文本字幕颜色", "mpv 使用 #AARRGGBB 格式，可直接输入自定义颜色。", "#FFFFFFFF",
                C("纯白 #FFFFFFFF", "#FFFFFFFF"),
                C("柔暖黄 #FFF5E6C8", "#FFF5E6C8"),
                C("冰川青 #FF8CE6FF", "#FF8CE6FF"),
                C("柔银灰 #FFCCCCCC", "#FFCCCCCC")));

            list.Add(EditableCombo("subtitles", "sub-border-color", "字幕描边颜色", "同样使用 #AARRGGBB，第一位为不透明度（FF 完全不透明）。", "#FF000000",
                C("纯黑 #FF000000", "#FF000000"),
                C("深蓝黑 #CC101420", "#CC101420"),
                C("半透黑 #80000000", "#80000000")));

            list.Add(Combo("playback", "keep-open", "播放结束后保持窗口", "always 让 mpv 永远停在最后一帧，方便回看与截图。", "no",
                C("是", "yes"),
                C("否", "no"),
                C("总是保持", "always")));

            list.Add(Toggle("playback", "save-position-on-quit", "退出时保存播放进度", "写入 watch_later，下次打开同一文件自动续播。", true));

            list.Add(Combo("playback", "hr-seek", "精确寻帧定位", "拖动进度条时精确定位到帧；default 只在小幅跳转时启用精确模式。", "default",
                C("始终精确", "yes"),
                C("默认策略", "default"),
                C("绝对精确", "absolute"),
                C("关闭（快速但不精确）", "no")));

            list.Add(Toggle("playback", "hr-seek-framedrop", "精确寻帧期间丢帧提速", "允许解码时丢弃中间帧，让长距离精确跳转明显更快。", true));

            list.Add(IntRange("playback", "volume", "启动时默认音量 (%)", "mpv 启动时的初始音量，与 volume-max 上限配合使用。", 0, 150, 85));

            list.Add(Combo("playback", "loop-file", "单文件循环", "当前文件播放完毕后的行为。", "no",
                C("不循环", "no"),
                C("无限循环", "inf"),
                C("循环 1 次", "1"),
                C("循环 2 次", "2")));

            list.Add(Combo("playback", "loop-playlist", "播放列表循环", "播放列表整体循环；inf 适合音乐列表常驻。", "no",
                C("不循环", "no"),
                C("无限循环", "inf")));

            list.Add(Toggle("playback", "pause", "打开媒体时默认暂停", "启动即停在第 0 帧，方便先调字幕与音轨再播放。", false));

            list.Add(Combo("playback", "stop-screensaver", "播放期间阻止息屏休眠", "always 在暂停时也保持屏幕常亮，适合长时间看文档或监控画面。", "yes",
                C("是", "yes"),
                C("否", "no"),
                C("总是", "always")));

            list.Add(Toggle("playback", "snap-window", "窗口靠近屏幕边缘自动缩放", "拖动窗口靠近屏幕边缘时自动对齐，多显示器场景很顺手。", true));

            list.Add(Combo("network", "cache", "媒体流缓存开关", "auto 只对网络流启用缓存；本地文件默认不缓存以减少延迟。", "auto",
                C("自动", "auto"),
                C("开启", "yes"),
                C("关闭", "no")));

            list.Add(Combo("network", "demuxer-max-bytes", "前向最大解复用缓存", "预读缓冲上限；越大越抗网络抖动，也越占内存。", "150MiB",
                V("64MiB"),
                V("150MiB"),
                V("300MiB"),
                V("512MiB"),
                V("1024MiB")));

            list.Add(Combo("network", "demuxer-max-back-bytes", "后向回退最大缓存", "允许回退（拖动进度条往回）时的缓冲深度。", "75MiB",
                V("32MiB"),
                V("75MiB"),
                V("150MiB"),
                V("256MiB")));

            list.Add(IntRange("network", "demuxer-readahead-secs", "预读取缓冲时长 (秒)", "按时间维度预读的秒数，与字节上限共同生效。", 1, 300, 20));

            list.Add(IntRange("network", "network-timeout", "网络连接超时 (秒)", "建立连接的最长等待时间；弱网环境可适当调大。", 5, 120, 60));

            list.Add(Toggle("network", "ytdl", "启用 yt-dlp 在线视频解析", "允许直接粘贴网页地址播放；需要 yt-dlp 在 PATH 或 ~~/yt-dlp.exe。", true));

            list.Add(EditableCombo("network", "ytdl-format", "在线流画质上限偏好", "yt-dlp 的格式选择表达式，可自定义更精细的编码与帧率条件。", "",
                C("默认（自动最好）", ""),
                C("最高 2160p", "bestvideo[height<=2160]+bestaudio/best"),
                C("最高 1080p", "bestvideo[height<=1080]+bestaudio/best"),
                C("最高 720p（省流量）", "bestvideo[height<=720]+bestaudio/best")));

            list.Add(TextOpt("network", "http-proxy", "HTTP / SOCKS 代理地址", "例 http://127.0.0.1:7890 或 socks5://127.0.0.1:1080；留空表示直连。", "", true, true));

            list.Add(TextOpt("network", "user-agent", "自定义 HTTP User-Agent", "部分站点会按 UA 返回不同清晰度；留空使用 mpv 默认 UA。", "", true, true));

            OptionDef oKeepAspect = Toggle("video", "keepaspect", "保留视频原始宽高比", "默认开启，由液态玻璃渲染管线保持视频原始比例；关闭后画面拉伸填满窗口", true);
            oKeepAspect.UiPref = true;
            list.Add(oKeepAspect);

            list.Add(Toggle("video", "keepaspect-window", "缩放窗口时锁定宽高比", "拖动窗口边缘时按视频比例同步调整另一边。", true));

            OptionDef oUiFont = EditableCombo("ui", "ui_font", "界面字体", "全局修改液态玻璃 UI 文本字体（留空使用内置 HarmonyOS + 汉仪旗黑字体）", "", BuildFontChoices());
            oUiFont.UiPref = true;
            list.Add(oUiFont);

            OptionDef oUiFontSize = IntRange("ui", "ui_font_size", "界面字号", "按比例缩放全部液态玻璃界面字体大小（默认 14 px）", 10, 28, 14);
            oUiFontSize.UiPref = true;
            list.Add(oUiFontSize);

            OptionDef oUiCharset = Combo("ui", "ui_charset", "界面字符集", "ASS 文本渲染字符集代码（\\fe 参数；1 = 自动默认，134 = 简体中文 GB2312）", "1",
                C("1 · 自动默认 (Default)", "1"),
                C("134 · 简体中文 (GB2312)", "134"),
                C("136 · 繁体中文 (Big5)", "136"),
                C("0 · 西文 (ANSI)", "0"),
                C("128 · 日文 (Shift-JIS)", "128"),
                C("129 · 韩文 (Hangul)", "129"),
                C("204 · 俄文 (Cyrillic)", "204"),
                C("161 · 希腊文 (Greek)", "161"),
                C("162 · 土耳其文 (Turkish)", "162"),
                C("163 · 越南文 (Vietnamese)", "163"),
                C("177 · 希伯来文 (Hebrew)", "177"),
                C("178 · 阿拉伯文 (Arabic)", "178"),
                C("186 · 波罗的海 (Baltic)", "186"),
                C("222 · 泰文 (Thai)", "222"),
                C("238 · 中欧 (East Europe)", "238"),
                C("2 · 符号 (Symbol)", "2"));
            oUiCharset.UiPref = true;
            list.Add(oUiCharset);

            OptionDef oPerfMode = Combo("ui", "perf_mode", "界面性能档位", "仅调整液态玻璃 UI 动画与着色器同步频率，绝不修改视频帧同步或缓存", "auto",
                C("自动（优先极致 120Hz）", "auto"),
                C("极致流畅 (120Hz)", "high"),
                C("均衡节能 (60Hz)", "balanced"),
                C("省电流畅 (30Hz)", "lite"));
            oPerfMode.UiPref = true;
            list.Add(oPerfMode);

            OptionDef oAutoHide = FloatRange("ui", "ui_autohide_sec", "界面自动隐藏延迟 (秒)", "鼠标静止多久后隐藏 Liquid Glass 控制条；会同步写入 cursor-autohide 毫秒值。", 0.5, 10.0, 0.1, 1, "1.8");
            oAutoHide.UiPref = true;
            list.Add(oAutoHide);

            OptionDef oRecentHistory = Toggle("ui", "recent_history", "记录最近播放", "开启后在根目录 lg_recent.json 保存最近播放历史，并在欢迎页显示最近播放；关闭后不再记录并隐藏最近播放列表", true);
            oRecentHistory.UiPref = true;
            list.Add(oRecentHistory);

            list.Add(Combo("screenshot", "screenshot-format", "截图保存格式", "webp / avif 体积最小，png 无损，jxl 适合归档。", "png",
                V("png"),
                V("jpg"),
                V("webp"),
                V("jxl"),
                V("avif")));

            list.Add(IntRange("screenshot", "screenshot-jpeg-quality", "JPG 截图质量", "10-100，90 以上肉眼几乎无损。", 10, 100, 90));

            list.Add(IntRange("screenshot", "screenshot-webp-quality", "WebP 截图质量", "10-100，WebP 在同等质量下体积约为 JPG 的 70%。", 10, 100, 90));

            list.Add(IntRange("screenshot", "screenshot-png-compression", "PNG 压缩级别", "0 最快、9 最小；级别越高编码耗时越久。", 0, 9, 6));

            list.Add(Toggle("screenshot", "screenshot-high-bit-depth", "保存高位深截图", "在 HDR / 10bit 片源下保留 16bit 精度，普通 SDR 片源无差异。", false));

            list.Add(TextOpt("screenshot", "screenshot-template", "截图文件命名模板", "%F 文件名、%P 播放位置、%02n 序号，例 %F_%P_%02n。", "%F_%P_%02n", false, false));

            list.Add(TextOpt("screenshot", "screenshot-directory", "文件处理规则 · 截图保存位置", "支持 ~~/ 占位符（~~/ 表示 portable_config 目录），决定静态截图的保存目录，例如 ~~/screenshots。", "~~/screenshots", false, false));

            OptionDef oScreenshotConflict = Combo("screenshot", "screenshot_conflict", "文件处理规则 · 同名冲突处理", "仅在目标文件名已存在时生效，由播放器脚本执行。", "rename",
                C("同名时自动追加序号", "rename"),
                C("同名时跳过保存", "skip"),
                C("同名时覆盖旧文件", "overwrite"));
            oScreenshotConflict.UiPref = true;
            list.Add(oScreenshotConflict);

            return list;
        }

        private static Choice[] BuildFontChoices()
        {
            List<Choice> result = new List<Choice>();
            HashSet<string> seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            result.Add(C("默认（内置字体）", ""));

            string[] bundled = new string[]
            {
                "HarmonyOS Sans SC",
                "HarmonyOS Sans SC Medium",
                "HYQiHeiX1-55W",
                "HYQiHeiX1-65W"
            };
            for (int i = 0; i < bundled.Length; i++)
            {
                if (seen.Add(bundled[i]))
                {
                    result.Add(V(bundled[i]));
                }
            }

            string[] pinned = new string[]
            {
                "Microsoft YaHei UI",
                "Microsoft YaHei",
                "SimSun",
                "NSimSun",
                "SimHei",
                "KaiTi",
                "FangSong",
                "DengXian",
                "Microsoft JhengHei",
                "Yu Gothic UI",
                "Malgun Gothic",
                "Segoe UI",
                "Arial",
                "Consolas"
            };
            for (int i = 0; i < pinned.Length; i++)
            {
                if (seen.Add(pinned[i]))
                {
                    result.Add(V(pinned[i]));
                }
            }

            List<string> installed = new List<string>();
            try
            {
                InstalledFontCollection fonts = new InstalledFontCollection();
                FontFamily[] families = fonts.Families;
                for (int i = 0; i < families.Length; i++)
                {
                    string name = families[i].Name;
                    if (!string.IsNullOrEmpty(name))
                    {
                        installed.Add(name);
                    }
                }
            }
            catch (Exception)
            {
            }
            installed.Sort(StringComparer.OrdinalIgnoreCase);
            for (int i = 0; i < installed.Count; i++)
            {
                string name = installed[i].Trim();
                if (name.Length > 0 && seen.Add(name))
                {
                    result.Add(V(name));
                }
            }
            return result.ToArray();
        }
    }

    internal class GlassPanel : Panel
    {
        internal Color Fill = Palette.CardBg;
        internal Color Stroke = Palette.CardBorder;
        internal int Radius = 12;
        internal bool DrawStroke = true;

        internal GlassPanel()
        {
            SetStyle(
                ControlStyles.UserPaint |
                ControlStyles.AllPaintingInWmPaint |
                ControlStyles.OptimizedDoubleBuffer |
                ControlStyles.ResizeRedraw,
                true);
            BackColor = Palette.WindowBg;
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            Ui.PrepareGraphics(e.Graphics);
            Color backdrop = Ui.BackdropOf(this);
            e.Graphics.Clear(backdrop);

            RectangleF full = new RectangleF(0f, 0f, Width, Height);
            RectangleF border = new RectangleF(
                0.5f,
                0.5f,
                Math.Max(1f, Width - 1f),
                Math.Max(1f, Height - 1f));

            Ui.FillRoundedF(e.Graphics, full, Ui.S(Radius), Fill);

            if (DrawStroke)
            {
                Ui.StrokeRoundedF(e.Graphics, border, Ui.S(Radius), Stroke, 1f);
            }

            base.OnPaint(e);
        }
    }

    internal sealed class SectionHeading : Control
    {
        private string _title = "";
        private string _subtitle = "";
        private string _count = "";

        internal SectionHeading(string title, string subtitle, string count)
        {
            SetStyle(
                ControlStyles.UserPaint |
                ControlStyles.AllPaintingInWmPaint |
                ControlStyles.OptimizedDoubleBuffer |
                ControlStyles.ResizeRedraw,
                true);

            _title = title;
            _subtitle = subtitle;
            _count = count;

            BackColor = Palette.WindowBg;
            Height = Ui.S(52);
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            Ui.PrepareGraphics(e.Graphics);
            e.Graphics.Clear(Ui.BackdropOf(this));

            TextRenderer.DrawText(
                e.Graphics,
                _title,
                Typ.SectionTitle,
                new Rectangle(0, 0, Width - Ui.S(90), Ui.S(28)),
                Palette.TextPrimary,
                TextFormatFlags.VerticalCenter | TextFormatFlags.EndEllipsis);

            if (_subtitle.Length > 0)
            {
                TextRenderer.DrawText(
                    e.Graphics,
                    _subtitle,
                    Typ.Small,
                    new Rectangle(0, Ui.S(27), Width - Ui.S(90), Ui.S(20)),
                    Palette.TextMuted,
                    TextFormatFlags.VerticalCenter | TextFormatFlags.EndEllipsis);
            }

            if (_count.Length > 0)
            {
                Size countSize = TextRenderer.MeasureText(_count, Typ.Tiny);
                int badgeWidth = countSize.Width + Ui.S(16);
                Rectangle badge = new Rectangle(
                    Width - badgeWidth,
                    Ui.S(4),
                    badgeWidth,
                    Ui.S(20));

                Ui.FillRounded(e.Graphics, badge, Ui.S(9), Palette.BadgeBg);
                Ui.StrokeRounded(e.Graphics, badge, Ui.S(9), Palette.CardBorder, 1f);

                TextRenderer.DrawText(
                    e.Graphics,
                    _count,
                    Typ.Tiny,
                    badge,
                    Palette.TextMuted,
                    TextFormatFlags.VerticalCenter | TextFormatFlags.HorizontalCenter);
            }
        }
    }

    internal sealed class NavButton : Control
    {
        internal string TabKey = "";
        internal string Title = "";
        internal int Count;
        internal bool Active;
        private bool _hover;

        internal NavButton(string tabKey, string title, int count)
        {
            SetStyle(
                ControlStyles.UserPaint |
                ControlStyles.AllPaintingInWmPaint |
                ControlStyles.OptimizedDoubleBuffer |
                ControlStyles.ResizeRedraw,
                true);

            TabKey = tabKey;
            Title = title;
            Count = count;

            Cursor = Cursors.Hand;
            BackColor = Palette.SidebarBg;
        }

        protected override void OnMouseEnter(EventArgs e)
        {
            _hover = true;
            Invalidate();
            base.OnMouseEnter(e);
        }

        protected override void OnMouseLeave(EventArgs e)
        {
            _hover = false;
            Invalidate();
            base.OnMouseLeave(e);
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            Ui.PrepareGraphics(e.Graphics);
            Color backdrop = Ui.BackdropOf(this);
            e.Graphics.Clear(backdrop);

            RectangleF full = new RectangleF(0f, 0f, Width, Height);
            RectangleF border = new RectangleF(
                0.5f,
                0.5f,
                Math.Max(1f, Width - 1f),
                Math.Max(1f, Height - 1f));

            if (Active)
            {
                Ui.FillRoundedF(e.Graphics, full, Ui.S(10), Palette.AccentPill);
                Ui.StrokeRoundedF(
                    e.Graphics,
                    border,
                    Ui.S(10),
                    Color.FromArgb(120, Palette.Accent),
                    1f);

                RectangleF pill = new RectangleF(
                    0f,
                    Ui.S(9),
                    Ui.S(3),
                    Math.Max(1, Height - Ui.S(18)));

                Ui.FillRoundedF(e.Graphics, pill, Ui.S(2), Palette.Accent);
            }
            else if (_hover)
            {
                Ui.FillRoundedF(e.Graphics, full, Ui.S(10), Palette.HoverRow);
            }

            Color textColor = Active ? Palette.TextPrimary : Palette.TextSecondary;
            if (_hover && !Active)
            {
                textColor = Palette.TextPrimary;
            }

            TextRenderer.DrawText(
                e.Graphics,
                Title,
                Active ? Typ.Nav : Typ.Body,
                new Rectangle(Ui.S(16), 0, Width - Ui.S(52), Height),
                textColor,
                TextFormatFlags.VerticalCenter | TextFormatFlags.EndEllipsis);

            string countText = Count.ToString(CultureInfo.InvariantCulture);
            Size countSize = TextRenderer.MeasureText(countText, Typ.Tiny);

            TextRenderer.DrawText(
                e.Graphics,
                countText,
                Typ.Tiny,
                new Rectangle(
                    Width - countSize.Width - Ui.S(12),
                    0,
                    countSize.Width + Ui.S(2),
                    Height),
                Active ? Palette.Accent : Palette.TextMuted,
                TextFormatFlags.VerticalCenter | TextFormatFlags.Right);
        }
    }

    internal sealed class KeyBadge : Control
    {
        private string _text = "key";

        internal KeyBadge(string text)
        {
            SetStyle(
                ControlStyles.UserPaint |
                ControlStyles.AllPaintingInWmPaint |
                ControlStyles.OptimizedDoubleBuffer |
                ControlStyles.ResizeRedraw,
                true);

            _text = text;
            BackColor = Palette.CardBg;
        }

        internal int MeasureWidth()
        {
            Size size = TextRenderer.MeasureText(_text, Typ.Badge);
            return size.Width + Ui.S(14);
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            Ui.PrepareGraphics(e.Graphics);
            Color backdrop = Ui.BackdropOf(this);
            e.Graphics.Clear(backdrop);

            RectangleF full = new RectangleF(0f, 0f, Width, Height);
            RectangleF border = new RectangleF(
                0.5f,
                0.5f,
                Math.Max(1f, Width - 1f),
                Math.Max(1f, Height - 1f));

            Ui.FillRoundedF(e.Graphics, full, Ui.S(5), Palette.BadgeBg);
            Ui.StrokeRoundedF(e.Graphics, border, Ui.S(5), Palette.CardBorder, 1f);

            TextRenderer.DrawText(
                e.Graphics,
                _text,
                Typ.Badge,
                new Rectangle(0, 0, Width, Height),
                Palette.TextMuted,
                TextFormatFlags.VerticalCenter | TextFormatFlags.HorizontalCenter);
        }
    }

    internal sealed class GlassToggle : Control
    {
        private bool _checked;
        private bool _hover;
        internal event EventHandler CheckedChanged;

        internal GlassToggle(bool initial)
        {
            SetStyle(
                ControlStyles.StandardClick |
                ControlStyles.SupportsTransparentBackColor |
                ControlStyles.AllPaintingInWmPaint |
                ControlStyles.OptimizedDoubleBuffer,
                true);
            _checked = initial;
            Cursor = Cursors.Hand;
            BackColor = Palette.CardBg;
            Size = new Size(Ui.S(44), Ui.S(24));
            TabStop = true;
        }

        internal bool Checked
        {
            get
            {
                return _checked;
            }
            set
            {
                if (_checked == value)
                {
                    return;
                }
                _checked = value;
                Invalidate();
                EventHandler handler = CheckedChanged;
                if (handler != null)
                {
                    handler(this, EventArgs.Empty);
                }
            }
        }

        protected override void OnClick(EventArgs e)
        {
            Checked = !Checked;
            base.OnClick(e);
        }

        protected override void OnMouseEnter(EventArgs e)
        {
            _hover = true;
            Invalidate();
            base.OnMouseEnter(e);
        }

        protected override void OnMouseLeave(EventArgs e)
        {
            _hover = false;
            Invalidate();
            base.OnMouseLeave(e);
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            Ui.PrepareGraphics(e.Graphics);
            Color backdrop = Ui.BackdropOf(this);
            e.Graphics.Clear(backdrop);
            int height = Math.Min(Height, Ui.S(24));
            RectangleF rect = new RectangleF(0f, (Height - height) / 2f, Width, height);
            if (_checked)
            {
                Ui.FillRoundedF(e.Graphics, rect, height / 2f, _hover ? Palette.AccentHover : Palette.Accent);
            }
            else
            {
                Ui.FillRoundedF(e.Graphics, rect, height / 2f, Palette.BadgeBg);
                RectangleF inner = new RectangleF(rect.X + 0.5f, rect.Y + 0.5f, Math.Max(1f, rect.Width - 1f), Math.Max(1f, rect.Height - 1f));
                Ui.StrokeRoundedF(e.Graphics, inner, height / 2f, Palette.CardBorder, 1f);
            }
            int thumbSize = height - Ui.S(6);
            int thumbX = _checked ? Width - thumbSize - Ui.S(3) : Ui.S(3);
            Rectangle thumb = new Rectangle(thumbX, (int)Math.Round(rect.Y) + Ui.S(3), thumbSize, thumbSize);
            using (GraphicsPath path = new GraphicsPath())
            {
                path.AddEllipse(thumb);
                using (SolidBrush brush = new SolidBrush(_checked ? Color.White : ColorTranslator.FromHtml("#8FA0BE")))
                {
                    e.Graphics.FillPath(brush, path);
                }
            }
        }
    }

    internal sealed class GlassSlider : Control
    {
        private double _minimum;
        private double _maximum = 100.0;
        private double _value;
        private double _step = 1.0;
        private bool _dragging;
        private bool _hover;
        internal event EventHandler ValueChanged;
        internal event EventHandler ValueCommitted;

        internal GlassSlider()
        {
            SetStyle(
                ControlStyles.StandardClick |
                ControlStyles.SupportsTransparentBackColor |
                ControlStyles.AllPaintingInWmPaint |
                ControlStyles.OptimizedDoubleBuffer,
                true);
            BackColor = Palette.CardBg;
            Height = Ui.S(24);
            Cursor = Cursors.Hand;
            TabStop = true;
        }

        internal double Minimum
        {
            get
            {
                return _minimum;
            }
            set
            {
                _minimum = value;
                Invalidate();
            }
        }

        internal double Maximum
        {
            get
            {
                return _maximum;
            }
            set
            {
                _maximum = value;
                Invalidate();
            }
        }

        internal double StepSize
        {
            get
            {
                return _step;
            }
            set
            {
                _step = value <= 0.0 ? 1.0 : value;
            }
        }

        internal double Value
        {
            get
            {
                return _value;
            }
            set
            {
                double snapped = Snap(value);
                if (Math.Abs(snapped - _value) < 1e-7)
                {
                    return;
                }
                _value = snapped;
                Invalidate();
                EventHandler handler = ValueChanged;
                if (handler != null)
                {
                    handler(this, EventArgs.Empty);
                }
            }
        }

        internal void SetValueSilent(double value)
        {
            _value = Snap(value);
            Invalidate();
        }

        private double Snap(double candidate)
        {
            if (candidate < _minimum)
            {
                candidate = _minimum;
            }
            if (candidate > _maximum)
            {
                candidate = _maximum;
            }
            if (_step > 0.0)
            {
                double steps = Math.Round((candidate - _minimum) / _step, MidpointRounding.AwayFromZero);
                candidate = _minimum + steps * _step;
            }
            if (candidate < _minimum)
            {
                candidate = _minimum;
            }
            if (candidate > _maximum)
            {
                candidate = _maximum;
            }
            return candidate;
        }

        private double Fraction
        {
            get
            {
                double range = _maximum - _minimum;
                if (range <= 0.0)
                {
                    return 0.0;
                }
                double fraction = (_value - _minimum) / range;
                if (fraction < 0.0)
                {
                    fraction = 0.0;
                }
                if (fraction > 1.0)
                {
                    fraction = 1.0;
                }
                return fraction;
            }
        }

        private int TrackLeft
        {
            get
            {
                return Ui.S(7);
            }
        }

        private int TrackRight
        {
            get
            {
                return Width - Ui.S(7);
            }
        }

        private void ApplyPoint(int x)
        {
            int left = TrackLeft;
            int right = TrackRight;
            int span = right - left;
            if (span <= 0)
            {
                return;
            }
            double fraction = (double)(x - left) / span;
            if (fraction < 0.0)
            {
                fraction = 0.0;
            }
            if (fraction > 1.0)
            {
                fraction = 1.0;
            }
            Value = _minimum + fraction * (_maximum - _minimum);
        }

        protected override void OnMouseDown(MouseEventArgs e)
        {
            if (e.Button == MouseButtons.Left)
            {
                _dragging = true;
                Capture = true;
                Focus();
                ApplyPoint(e.X);
            }
            base.OnMouseDown(e);
        }

        protected override void OnMouseMove(MouseEventArgs e)
        {
            if (_dragging)
            {
                ApplyPoint(e.X);
            }
            base.OnMouseMove(e);
        }

        protected override void OnMouseUp(MouseEventArgs e)
        {
            if (_dragging)
            {
                _dragging = false;
                Capture = false;
                EventHandler handler = ValueCommitted;
                if (handler != null)
                {
                    handler(this, EventArgs.Empty);
                }
            }
            base.OnMouseUp(e);
        }

        protected override void OnMouseEnter(EventArgs e)
        {
            _hover = true;
            Invalidate();
            base.OnMouseEnter(e);
        }

        protected override void OnMouseLeave(EventArgs e)
        {
            _hover = false;
            Invalidate();
            base.OnMouseLeave(e);
        }

        protected override void OnKeyDown(KeyEventArgs e)
        {
            bool handled = true;
            if (e.KeyCode == Keys.Left)
            {
                Value = _value - _step;
            }
            else if (e.KeyCode == Keys.Right)
            {
                Value = _value + _step;
            }
            else if (e.KeyCode == Keys.Home)
            {
                Value = _minimum;
            }
            else if (e.KeyCode == Keys.End)
            {
                Value = _maximum;
            }
            else
            {
                handled = false;
            }
            if (handled)
            {
                EventHandler handler = ValueCommitted;
                if (handler != null)
                {
                    handler(this, EventArgs.Empty);
                }
                e.Handled = true;
            }
            base.OnKeyDown(e);
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            Ui.PrepareGraphics(e.Graphics);
            Color backdrop = Ui.BackdropOf(this);
            e.Graphics.Clear(backdrop);
            int midY = Height / 2;
            int left = TrackLeft;
            int right = TrackRight;
            int span = right - left;
            if (span <= 2)
            {
                return;
            }
            int thick = Ui.S(4);
            Rectangle track = new Rectangle(left, midY - thick / 2, span, thick);
            Ui.FillRounded(e.Graphics, track, thick / 2, ColorTranslator.FromHtml("#22304A"));
            int filled = (int)Math.Round(span * Fraction);
            if (filled > 0)
            {
                Rectangle fill = new Rectangle(left, midY - thick / 2, Math.Max(thick, filled), thick);
                Ui.FillRounded(e.Graphics, fill, thick / 2, Palette.Accent);
            }
            int radius = Ui.S(7);
            int centerX = left + filled;
            Rectangle thumb = new Rectangle(centerX - radius, midY - radius, radius * 2, radius * 2);
            using (GraphicsPath path = new GraphicsPath())
            {
                path.AddEllipse(thumb);
                using (SolidBrush brush = new SolidBrush((_dragging || _hover) ? Palette.AccentHover : Palette.TextPrimary))
                {
                    e.Graphics.FillPath(brush, path);
                }
                using (Pen pen = new Pen(Palette.AccentPill, 1f))
                {
                    e.Graphics.DrawPath(pen, path);
                }
            }
        }
    }

    internal sealed class GlassButton : Button
    {
        internal bool Primary;
        private bool _hover;

        internal GlassButton(string caption, bool primary)
        {
            SetStyle(
                ControlStyles.StandardClick |
                ControlStyles.SupportsTransparentBackColor |
                ControlStyles.AllPaintingInWmPaint |
                ControlStyles.OptimizedDoubleBuffer,
                true);
            Text = caption;
            Primary = primary;
            FlatStyle = FlatStyle.Flat;
            FlatAppearance.BorderSize = 0;
            UseVisualStyleBackColor = false;
            BackColor = Palette.WindowBg;
            ForeColor = Palette.TextPrimary;
            Font = Typ.Button;
            Cursor = Cursors.Hand;
            Height = Ui.S(36);
            TabStop = true;
        }

        protected override void OnMouseEnter(EventArgs e)
        {
            _hover = true;
            Invalidate();
            base.OnMouseEnter(e);
        }

        protected override void OnMouseLeave(EventArgs e)
        {
            _hover = false;
            Invalidate();
            base.OnMouseLeave(e);
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            Ui.PrepareGraphics(e.Graphics);
            Color color = Ui.BackdropOf(this);
            e.Graphics.Clear(color);
            RectangleF rect = new RectangleF(0f, 0f, (float)Width, (float)Height);
            RectangleF rect2 = new RectangleF(0.5f, 0.5f, Math.Max(1f, Width - 1f), Math.Max(1f, Height - 1f));
            Color fill;
            Color fore;
            if (Primary)
            {
                fill = _hover ? Palette.AccentHover : Palette.Accent;
                fore = Palette.PrimaryTextOnAccent;
            }
            else
            {
                fill = _hover ? Palette.HoverRow : Palette.InputBg;
                fore = _hover ? Palette.TextPrimary : Palette.TextSecondary;
            }
            Ui.FillRoundedF(e.Graphics, rect, (float)Ui.S(9), fill);
            if (!Primary)
            {
                Ui.StrokeRoundedF(e.Graphics, rect2, (float)Ui.S(9), Palette.CardBorder, 1f);
            }
            TextRenderer.DrawText(
                e.Graphics,
                Text,
                Font,
                new Rectangle(0, 0, Width, Height),
                fore,
                TextFormatFlags.HorizontalCenter | TextFormatFlags.VerticalCenter | TextFormatFlags.NoPrefix | TextFormatFlags.EndEllipsis);
        }
    }

    internal sealed class GlassCombo : ComboBox
    {
        private readonly bool _editable;

        internal GlassCombo(bool editable)
        {
            _editable = editable;
            DrawMode = DrawMode.OwnerDrawFixed;
            FlatStyle = FlatStyle.Flat;
            BackColor = Palette.InputBg;
            ForeColor = Palette.TextPrimary;
            Font = Typ.Body;
            IntegralHeight = false;
            DropDownStyle = editable ? ComboBoxStyle.DropDown : ComboBoxStyle.DropDownList;
            ItemHeight = Math.Max(Ui.S(22), Font.Height + Ui.S(6));
            DropDownHeight = Ui.S(240);
        }

        internal bool Editable
        {
            get { return _editable; }
        }

        protected override void OnDrawItem(DrawItemEventArgs e)
        {
            if (e.Index < 0 || e.Index >= Items.Count)
            {
                return;
            }
            bool selected = (e.State & DrawItemState.Selected) == DrawItemState.Selected;
            using (SolidBrush brush = new SolidBrush(selected ? Palette.AccentPill : Palette.InputBg))
            {
                e.Graphics.FillRectangle(brush, e.Bounds);
            }
            string text = Convert.ToString(Items[e.Index], CultureInfo.InvariantCulture);
            Rectangle rect = new Rectangle(e.Bounds.X + Ui.S(7), e.Bounds.Y, Math.Max(0, e.Bounds.Width - Ui.S(10)), e.Bounds.Height);
            TextRenderer.DrawText(e.Graphics, text, Font, rect, selected ? Palette.TextPrimary : Palette.TextSecondary, TextFormatFlags.VerticalCenter | TextFormatFlags.EndEllipsis);
        }
    }

    internal sealed class OptionRow : Panel
    {
        private readonly OptionDef _def;
        private readonly Label _label;
        private readonly KeyBadge _badge;
        private readonly Label _desc;
        private readonly bool _showDivider;
        private GlassToggle _toggle;
        private GlassCombo _combo;
        private GlassSlider _slider;
        private Label _readout;
        private GlassPanel _textHost;
        private TextBox _text;
        private bool _silent;
        private bool _sliderEdited;
        private string _sliderExactValue;
        internal event EventHandler ValueCommitted;

        internal OptionRow(OptionDef def, bool showDivider)
        {
            SetStyle(
                ControlStyles.StandardClick |
                ControlStyles.SupportsTransparentBackColor |
                ControlStyles.AllPaintingInWmPaint |
                ControlStyles.OptimizedDoubleBuffer,
                true);
            _def = def;
            _showDivider = showDivider;
            BackColor = Palette.CardBg;
            Height = def.Kind == OptKind.Text ? Ui.S(78) : Ui.S(76);
            _label = new Label();
            _label.Text = def.Label;
            _label.Font = Typ.BodyBold;
            _label.ForeColor = Palette.TextPrimary;
            _label.AutoSize = false;
            _label.BackColor = Palette.CardBg;
            _label.TextAlign = ContentAlignment.MiddleLeft;
            _label.UseMnemonic = false;
            Controls.Add(_label);
            _badge = new KeyBadge(def.BadgeText);
            Controls.Add(_badge);
            _desc = new Label();
            _desc.Text = def.Desc;
            _desc.Font = Typ.Small;
            _desc.ForeColor = Palette.TextMuted;
            _desc.AutoSize = false;
            _desc.BackColor = Palette.CardBg;
            _desc.TextAlign = ContentAlignment.TopLeft;
            _desc.UseMnemonic = false;
            Controls.Add(_desc);
            BuildEditor();
            LayoutChildren();
        }

        internal OptionDef Def
        {
            get { return _def; }
        }

        private void BuildEditor()
        {
            if (_def.Kind == OptKind.Toggle)
            {
                _toggle = new GlassToggle(string.Equals(_def.DefaultValue, "yes", StringComparison.OrdinalIgnoreCase));
                _toggle.BackColor = Palette.CardBg;
                _toggle.CheckedChanged += OnEditorChanged;
                Controls.Add(_toggle);
                return;
            }
            if (_def.Kind == OptKind.Combo)
            {
                _combo = new GlassCombo(_def.Editable);
                _combo.BackColor = Palette.InputBg;
                for (int i = 0; i < _def.Choices.Count; i++)
                {
                    _combo.Items.Add(_def.Choices[i].Text);
                }
                if (_def.Choices.Count > 0)
                {
                    _combo.SelectedIndex = 0;
                }
                _combo.SelectedIndexChanged += OnEditorChanged;
                if (_def.Editable)
                {
                    _combo.TextChanged += OnEditorChanged;
                }
                Controls.Add(_combo);
                return;
            }
            if (_def.IsNumeric)
            {
                _slider = new GlassSlider();
                _slider.Minimum = _def.Min;
                _slider.Maximum = _def.Max;
                _slider.StepSize = _def.Step;
                _slider.ValueChanged += OnSliderMoved;
                _slider.ValueCommitted += OnEditorChanged;
                Controls.Add(_slider);
                _readout = new Label();
                _readout.AutoSize = false;
                _readout.BackColor = Palette.CardBg;
                _readout.ForeColor = Palette.Accent;
                _readout.Font = Typ.BodyBold;
                _readout.TextAlign = ContentAlignment.MiddleRight;
                _readout.Text = _def.DefaultValue;
                Controls.Add(_readout);
                return;
            }
            _textHost = new GlassPanel();
            _textHost.Fill = Palette.InputBg;
            _textHost.Stroke = Palette.InputBorder;
            _textHost.Radius = 8;
            _textHost.BackColor = Palette.CardBg;
            Controls.Add(_textHost);
            _text = new TextBox();
            _text.BorderStyle = BorderStyle.None;
            _text.BackColor = Palette.InputBg;
            _text.ForeColor = Palette.TextPrimary;
            _text.Font = Typ.Body;
            _text.Text = _def.DefaultValue;
            _text.TextChanged += OnEditorChanged;
            _textHost.Controls.Add(_text);
        }

        private void OnSliderMoved(object sender, EventArgs e)
        {
            if (!_silent)
            {
                _sliderEdited = true;
            }
            if (_readout != null)
            {
                _readout.Text = Ui.FormatNumber(_slider.Value, _def.Decimals);
            }
        }

        private void OnEditorChanged(object sender, EventArgs e)
        {
            if (_silent)
            {
                return;
            }
            EventHandler handler = ValueCommitted;
            if (handler != null)
            {
                handler(this, EventArgs.Empty);
            }
        }

        protected override void OnSizeChanged(EventArgs e)
        {
            base.OnSizeChanged(e);
            LayoutChildren();
        }

        private void LayoutChildren()
        {
            if (_label == null)
            {
                return;
            }
            int num = Ui.S(248);
            if (Width < Ui.S(620))
            {
                num = Ui.S(196);
            }
            int num2 = Width - Ui.S(200);
            if (num > num2)
            {
                num = Math.Max(Ui.S(150), num2);
            }
            int num3 = Width - num;
            int num4 = Math.Max(Ui.S(120), num3 - Ui.S(16));
            Size size = TextRenderer.MeasureText(_label.Text, _label.Font);
            int num5 = Math.Min(num4, size.Width + Ui.S(6));
            _label.SetBounds(Ui.S(2), Ui.S(9), num5, Ui.S(22));
            int num6 = _badge.MeasureWidth();
            int num7 = _label.Right + Ui.S(8);
            if (num7 + num6 > num4)
            {
                num7 = Math.Max(Ui.S(2), num4 - num6);
            }
            _badge.SetBounds(num7, Ui.S(11), num6, Ui.S(18));
            _desc.SetBounds(Ui.S(2), Ui.S(34), num4, Ui.S(36));
            if (_toggle != null)
            {
                _toggle.SetBounds(num3, (Height - Ui.S(24)) / 2, Ui.S(44), Ui.S(24));
            }
            if (_combo != null)
            {
                _combo.SetBounds(num3, (Height - Ui.S(28)) / 2, num, Ui.S(28));
            }
            if (_slider != null)
            {
                int num8 = Ui.S(56);
                _slider.SetBounds(num3, (Height - Ui.S(24)) / 2, Math.Max(Ui.S(60), num - num8 - Ui.S(10)), Ui.S(24));
                _readout.SetBounds(num3 + num - num8, (Height - Ui.S(22)) / 2, num8, Ui.S(22));
            }
            if (_textHost != null)
            {
                int num9 = Ui.S(32);
                _textHost.SetBounds(num3, (Height - num9) / 2, num, num9);
                int num10 = _text.PreferredHeight;
                _text.SetBounds(Ui.S(10), Math.Max(Ui.S(2), (num9 - num10) / 2), Math.Max(Ui.S(40), num - Ui.S(20)), num10);
            }
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            e.Graphics.Clear(Ui.BackdropOf(this));
            base.OnPaint(e);
            if (!_showDivider)
            {
                return;
            }
            int y = Height - 1;
            using (Pen pen = new Pen(Color.FromArgb(38, Palette.CardBorder), 1f))
            {
                e.Graphics.DrawLine(pen, Ui.S(2), y, Width - Ui.S(2), y);
            }
        }

        internal string GetValue()
        {
            if (_toggle != null)
            {
                return _toggle.Checked ? "yes" : "no";
            }
            if (_combo != null)
            {
                if (_def.Editable)
                {
                    string text = _combo.Text;
                    if (text == null)
                    {
                        return "";
                    }
                    text = text.Trim();
                    if (text.Length == 0 || string.Equals(text, "默认（内置字体）", StringComparison.Ordinal))
                    {
                        return "";
                    }
                    return text;
                }
                int selectedIndex = _combo.SelectedIndex;
                if (selectedIndex >= 0 && selectedIndex < _def.Choices.Count)
                {
                    return _def.Choices[selectedIndex].Value;
                }
                return _def.DefaultValue;
            }
            if (_slider != null)
            {
                if (!_sliderEdited && _sliderExactValue != null)
                {
                    return _sliderExactValue;
                }
                return Ui.FormatNumber(_slider.Value, _def.Decimals);
            }
            if (_text != null)
            {
                string text2 = _text.Text;
                if (text2 == null)
                {
                    return "";
                }
                return text2.Trim();
            }
            return _def.DefaultValue;
        }

        internal void SetValue(string raw)
        {
            string value = raw ?? "";
            _silent = true;
            try
            {
                if (_toggle != null)
                {
                    bool isChecked = string.Equals(value, "yes", StringComparison.OrdinalIgnoreCase) || string.Equals(value, "true", StringComparison.OrdinalIgnoreCase) || value == "1";
                    _toggle.Checked = isChecked;
                }
                else if (_combo != null)
                {
                    int index = -1;
                    for (int i = 0; i < _def.Choices.Count; i++)
                    {
                        if (string.Equals(_def.Choices[i].Value, value, StringComparison.OrdinalIgnoreCase))
                        {
                            index = i;
                            break;
                        }
                    }
                    if (index >= 0)
                    {
                        _combo.SelectedIndex = index;
                        if (_def.Editable)
                        {
                            _combo.Text = _def.Choices[index].Text;
                        }
                    }
                    else if (_def.Editable)
                    {
                        _combo.Text = value;
                    }
                    else
                    {
                        _combo.Items.Add(value);
                        _def.Choices.Add(new Choice(value, value));
                        _combo.SelectedIndex = _combo.Items.Count - 1;
                    }
                }
                else if (_slider != null)
                {
                    _sliderEdited = false;
                    double num;
                    if (!double.TryParse(value, NumberStyles.Float, CultureInfo.InvariantCulture, out num))
                    {
                        num = _def.Min;
                        _sliderExactValue = null;
                    }
                    else
                    {
                        _sliderExactValue = value;
                    }
                    _slider.SetValueSilent(num);
                    if (_readout != null)
                    {
                        _readout.Text = Ui.FormatNumber(_slider.Value, _def.Decimals);
                    }
                }
                else if (_text != null)
                {
                    _text.Text = value;
                }
            }
            finally
            {
                _silent = false;
            }
        }

        internal void SetDynamicChoices(List<Choice> choices, string currentValue)
        {
            if (_combo == null || choices == null)
            {
                return;
            }
            _silent = true;
            try
            {
                _def.Choices.Clear();
                _def.Choices.AddRange(choices);
                _combo.Items.Clear();
                for (int i = 0; i < _def.Choices.Count; i++)
                {
                    _combo.Items.Add(_def.Choices[i].Text);
                }
                int index = -1;
                for (int j = 0; j < _def.Choices.Count; j++)
                {
                    if (string.Equals(_def.Choices[j].Value, currentValue, StringComparison.OrdinalIgnoreCase))
                    {
                        index = j;
                        break;
                    }
                }
                if (index < 0)
                {
                    string custom = currentValue ?? "";
                    _def.Choices.Add(new Choice(custom, custom));
                    _combo.Items.Add(custom);
                    index = _def.Choices.Count - 1;
                }
                if (_combo.Items.Count > 0)
                {
                    _combo.SelectedIndex = index;
                }
            }
            finally
            {
                _silent = false;
            }
        }
    }

    internal sealed class ScrollHost : Panel
    {
        internal ScrollHost()
        {
            DoubleBuffered = true;
            AutoScroll = true;
            BackColor = Palette.WindowBg;
        }
    }

    internal sealed class SearchField : GlassPanel
    {
        internal TextBox Box;
        private readonly string _placeholder;

        internal SearchField(string placeholder)
        {
            _placeholder = placeholder;
            Fill = Palette.InputBg;
            Stroke = Palette.InputBorder;
            Radius = 9;
            Height = Ui.S(36);

            Box = new TextBox();
            Box.BorderStyle = BorderStyle.None;
            Box.BackColor = Palette.InputBg;
            Box.ForeColor = Palette.TextPrimary;
            Box.Font = Typ.Body;
            Box.TextChanged += OnBoxChanged;
            Controls.Add(Box);
        }

        private void OnBoxChanged(object sender, EventArgs e)
        {
            Invalidate();
        }

        protected override void OnResize(EventArgs eventargs)
        {
            base.OnResize(eventargs);
            LayoutBox();
        }

        private void LayoutBox()
        {
            if (Box == null)
            {
                return;
            }

            int preferredHeight = Box.PreferredHeight;
            Box.SetBounds(
                Ui.S(36),
                Math.Max(Ui.S(3), (Height - preferredHeight) / 2),
                Math.Max(Ui.S(40), Width - Ui.S(50)),
                preferredHeight);
        }

        protected override void OnPaint(PaintEventArgs e)
        {
            base.OnPaint(e);

            int midY = Height / 2;
            int gap = Ui.S(5);
            int padLeft = Ui.S(16);

            using (Pen pen = new Pen(Palette.TextMuted, (float)Ui.SF(1.4)))
            {
                e.Graphics.DrawEllipse(pen, padLeft - gap, midY - gap - Ui.S(2), gap * 2, gap * 2);
                e.Graphics.DrawLine(pen, padLeft + gap - Ui.S(1), midY + gap - Ui.S(3), padLeft + gap + Ui.S(4), midY + gap + Ui.S(2));
            }

            if (Box != null && Box.Text.Length == 0)
            {
                Rectangle rect = new Rectangle(Ui.S(34), 0, Width - Ui.S(46), Height);
                TextRenderer.DrawText(
                    e.Graphics,
                    _placeholder,
                    Typ.Body,
                    rect,
                    Palette.TextMuted,
                    TextFormatFlags.VerticalCenter | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);
            }
        }
    }

    internal sealed class SettingsForm : Form
    {
        private const string WindowTitle = "MPV 高级设置";
        private readonly List<OptionDef> _options;
        private readonly List<CategoryDef> _categories;
        private readonly Dictionary<string, OptionDef> _byKey = new Dictionary<string, OptionDef>();
        private readonly Dictionary<string, string> _values = new Dictionary<string, string>();
        private readonly Dictionary<string, string> _defaults = new Dictionary<string, string>();
        private readonly HashSet<string> _touched = new HashSet<string>();
        private readonly Dictionary<string, OptionRow> _rows = new Dictionary<string, OptionRow>();
        private readonly List<NavButton> _navButtons = new List<NavButton>();
        private readonly string _configDir;
        private readonly string _iconPath;
        private readonly string _initialTab;
        private readonly string _pipePath;
        private readonly bool _screenshotMode;
        private readonly string _screenshotPath;
        private readonly int _parentPid;
        private readonly object _ipcGate = new object();
        private MpvIpcClient _ipc;
        private Panel _top;
        private Panel _bottom;
        private Panel _sidebar;
        private Panel _contentHost;
        private ScrollHost _content;
        private SearchField _searchField;
        private Label _statusLabel;
        private GlassPanel _bannerPanel;
        private Label _bannerLabel;
        private GlassButton _btnResetTab;
        private GlassButton _btnReset;
        private GlassButton _btnApply;
        private GlassButton _btnSave;
        private GlassButton _btnClose;
        private GlassToggle _liveToggle;
        private Label _liveLabel;
        private Label _liveHint;
        private Label _verLabel;
        private Timer _switchTimer;
        private Timer _bannerTimer;
        private Timer _statusTimer;
        private string _currentTab = "video";
        private bool _livePreview = true;
        private bool _online;
        private int _tickCounter;
        private int _probeBusy;
        private volatile bool _closing;
        private int _lastRenderWidth;
        private bool _suppressSearch;
        private bool _rendering;

        internal SettingsForm(
            string configDir,
            string pipePath,
            string iconPath,
            string initialTab,
            bool screenshotMode,
            string screenshotPath,
            int parentPid = 0)
        {
            _configDir = configDir;
            _pipePath = pipePath;
            _iconPath = iconPath;
            _initialTab = initialTab;
            _screenshotMode = screenshotMode;
            _screenshotPath = screenshotPath;
            _parentPid = parentPid > 0 ? parentPid : 0;
            _currentTab = NormalizeTab(initialTab);
            _options = Catalog.Build();
            _categories = Catalog.Categories();
            for (int i = 0; i < _options.Count; i++)
            {
                OptionDef def = _options[i];
                _byKey[def.Key] = def;
                _defaults[def.Key] = def.DefaultValue;
                _values[def.Key] = def.DefaultValue;
            }
            _ipc = new MpvIpcClient(pipePath);
            _ipc.TimeoutMs = 350;
            InitializeWindow();
            BuildShell();
            LoadPersistedValues();
            LayoutShell();
        }

        internal bool ScreenshotMode
        {
            get { return _screenshotMode; }
        }

        internal static string NormalizeTab(string tab)
        {
            if (tab == null)
            {
                return "ui";
            }
            string s = tab.Trim().ToLowerInvariant();
            if (s == "tracks")
            {
                return "audio";
            }
            if (s == "tools")
            {
                return "playback";
            }
            if (s == "sub")
            {
                return "subtitles";
            }
            if (s == "subs")
            {
                return "subtitles";
            }
            if (s == "interface")
            {
                return "ui";
            }
            if (s == "ui" || s == "video" || s == "hdr" || s == "audio" || s == "subtitles" || s == "playback" || s == "network" || s == "screenshot")
            {
                return s;
            }
            return "ui";
        }

        private void InitializeWindow()
        {
            SuspendLayout();
            Text = WindowTitle;
            BackColor = Palette.WindowBg;
            ForeColor = Palette.TextPrimary;
            Font = Typ.Body;
            AutoScaleMode = AutoScaleMode.Dpi;
            AutoScaleDimensions = new SizeF(96f * Ui.Scale, 96f * Ui.Scale);
            ClientSize = new Size(Ui.S(960), Ui.S(680));
            MinimumSize = new Size(Ui.S(860), Ui.S(560));
            StartPosition = FormStartPosition.CenterScreen;
            FormBorderStyle = FormBorderStyle.Sizable;
            MaximizeBox = true;
            MinimizeBox = true;
            ShowIcon = true;
            DoubleBuffered = true;
            KeyPreview = true;
            SetStyle(ControlStyles.OptimizedDoubleBuffer | ControlStyles.AllPaintingInWmPaint, true);
            if (_iconPath != null && _iconPath.Length > 0 && File.Exists(_iconPath))
            {
                try
                {
                    Icon = new Icon(_iconPath);
                }
                catch
                {
                }
            }
            ResumeLayout(false);
        }

        protected override void OnHandleCreated(EventArgs e)
        {
            base.OnHandleCreated(e);
            NativeMethods.ApplyWindowEffects(Handle);
        }

        private void BuildShell()
        {
            _top = new Panel();
            _top.BackColor = Palette.HeaderBg;
            _top.Paint += PaintTopBar;
            Controls.Add(_top);

            _bottom = new Panel();
            _bottom.BackColor = Palette.FooterBg;
            _bottom.Paint += PaintBottomBar;
            Controls.Add(_bottom);

            _sidebar = new Panel();
            _sidebar.BackColor = Palette.SidebarBg;
            _sidebar.Paint += PaintSidebar;
            Controls.Add(_sidebar);

            _contentHost = new Panel();
            _contentHost.BackColor = Palette.WindowBg;
            Controls.Add(_contentHost);

            _content = new ScrollHost();
            _content.Resize += OnContentResize;
            _contentHost.Controls.Add(_content);

            _searchField = new SearchField("搜索选项名称或 mpv 参数（如 deband / hdr / 字幕 / 独占...");
            _searchField.BackColor = Palette.HeaderBg;
            _searchField.Box.TextChanged += OnSearchChanged;
            _top.Controls.Add(_searchField);

            _statusLabel = new Label();
            _statusLabel.AutoSize = false;
            _statusLabel.BackColor = Palette.FooterBg;
            _statusLabel.Font = Typ.Small;
            _statusLabel.ForeColor = Palette.WarnAmber;
            _statusLabel.TextAlign = ContentAlignment.MiddleLeft;
            _statusLabel.UseMnemonic = false;
            _statusLabel.AutoEllipsis = true;
            _statusLabel.Text = "○ 离线配置模式（保存后下次启动生效）";
            _bottom.Controls.Add(_statusLabel);

            _btnResetTab = new GlassButton("重置此选项卡", false);
            _btnResetTab.BackColor = Palette.FooterBg;
            _btnResetTab.Click += OnResetTabClick;
            _bottom.Controls.Add(_btnResetTab);

            _btnReset = new GlassButton("恢复全部默认", false);
            _btnReset.BackColor = Palette.FooterBg;
            _btnReset.Click += OnResetClick;
            _bottom.Controls.Add(_btnReset);

            _btnApply = new GlassButton("立即应用", false);
            _btnApply.BackColor = Palette.FooterBg;
            _btnApply.Click += OnApplyClick;
            _bottom.Controls.Add(_btnApply);

            _btnSave = new GlassButton("应用并保存", true);
            _btnSave.BackColor = Palette.FooterBg;
            _btnSave.Click += OnSaveClick;
            _bottom.Controls.Add(_btnSave);

            _btnClose = new GlassButton("关闭", false);
            _btnClose.BackColor = Palette.FooterBg;
            _btnClose.Click += OnCloseClick;
            _bottom.Controls.Add(_btnClose);

            _liveToggle = new GlassToggle(true);
            _liveToggle.BackColor = Palette.SidebarBg;
            _liveToggle.CheckedChanged += OnLivePreviewToggled;
            _sidebar.Controls.Add(_liveToggle);

            _liveLabel = new Label();
            _liveLabel.AutoSize = false;
            _liveLabel.BackColor = Palette.SidebarBg;
            _liveLabel.Font = Typ.Small;
            _liveLabel.ForeColor = Palette.TextSecondary;
            _liveLabel.TextAlign = ContentAlignment.MiddleLeft;
            _liveLabel.UseMnemonic = false;
            _liveLabel.Text = "修改即时预览";
            _sidebar.Controls.Add(_liveLabel);

            _liveHint = new Label();
            _liveHint.AutoSize = false;
            _liveHint.BackColor = Palette.SidebarBg;
            _liveHint.Font = Typ.Tiny;
            _liveHint.ForeColor = Palette.TextMuted;
            _liveHint.TextAlign = ContentAlignment.MiddleLeft;
            _liveHint.UseMnemonic = false;
            _liveHint.Text = "改动即时推送至运行 mpv";
            _sidebar.Controls.Add(_liveHint);

            _verLabel = new Label();
            _verLabel.AutoSize = false;
            _verLabel.BackColor = Palette.SidebarBg;
            _verLabel.Font = Typ.Tiny;
            _verLabel.ForeColor = Palette.TextMuted;
            _verLabel.TextAlign = ContentAlignment.MiddleLeft;
            _verLabel.UseMnemonic = false;
            _verLabel.Text = "LiquidGlass-MPV · v1.0";
            _sidebar.Controls.Add(_verLabel);

            for (int i = 0; i < _categories.Count; i++)
            {
                CategoryDef cat = _categories[i];
                NavButton nav = new NavButton(cat.Key, cat.Title, CountOptions(cat.Key));
                nav.Click += OnNavClick;
                _sidebar.Controls.Add(nav);
                _navButtons.Add(nav);
            }

            _bannerPanel = new GlassPanel();
            _bannerPanel.Fill = ColorTranslator.FromHtml("#12291C");
            _bannerPanel.Stroke = ColorTranslator.FromHtml("#2E6A45");
            _bannerPanel.Radius = 9;
            _bannerPanel.Visible = false;
            _contentHost.Controls.Add(_bannerPanel);

            _bannerLabel = new Label();
            _bannerLabel.AutoSize = false;
            _bannerLabel.BackColor = ColorTranslator.FromHtml("#12291C");
            _bannerLabel.ForeColor = Palette.OkGreen;
            _bannerLabel.Font = Typ.Small;
            _bannerLabel.TextAlign = ContentAlignment.MiddleCenter;
            _bannerLabel.UseMnemonic = false;
            _bannerPanel.Controls.Add(_bannerLabel);

            _bannerTimer = new Timer();
            _bannerTimer.Interval = 2600;
            _bannerTimer.Tick += OnBannerTick;

            _statusTimer = new Timer();
            _statusTimer.Interval = 4200;
            _statusTimer.Tick += OnStatusFlashTick;
        }

        private int CountOptions(string category)
        {
            int count = 0;
            for (int i = 0; i < _options.Count; i++)
            {
                if (_options[i].Category == category)
                {
                    count++;
                }
            }
            return count;
        }

        protected override void OnShown(EventArgs e)
        {
            base.OnShown(e);
            LayoutShell();
            RenderContent();
            if (_screenshotMode)
            {
                return;
            }
            StartLiveProbe();
            _switchTimer = new Timer();
            _switchTimer.Interval = 300;
            _switchTimer.Tick += OnSwitchTimerTick;
            _switchTimer.Start();
        }

        protected override void OnFormClosing(FormClosingEventArgs e)
        {
            _closing = true;
            if (_switchTimer != null)
            {
                _switchTimer.Stop();
                _switchTimer.Dispose();
                _switchTimer = null;
            }
            if (_bannerTimer != null)
            {
                _bannerTimer.Stop();
                _bannerTimer.Dispose();
                _bannerTimer = null;
            }
            if (_statusTimer != null)
            {
                _statusTimer.Stop();
                _statusTimer.Dispose();
                _statusTimer = null;
            }
            lock (_ipcGate)
            {
                if (_ipc != null)
                {
                    _ipc.Dispose();
                    _ipc = null;
                }
            }
            base.OnFormClosing(e);
        }

        protected override void OnResize(EventArgs e)
        {
            base.OnResize(e);
            LayoutShell();
        }

        private void LayoutShell()
        {
            if (_top == null || _bottom == null)
            {
                return;
            }
            int clientW = ClientSize.Width;
            int clientH = ClientSize.Height;
            int topH = Ui.S(60);
            int bottomH = Ui.S(64);
            int sidebarW = Ui.S(196);
            _top.SetBounds(0, 0, clientW, topH);
            _bottom.SetBounds(0, clientH - bottomH, clientW, bottomH);
            int bodyH = Math.Max(0, clientH - topH - bottomH);
            _sidebar.SetBounds(0, topH, sidebarW, bodyH);
            _contentHost.SetBounds(sidebarW, topH, Math.Max(0, clientW - sidebarW), bodyH);
            int padX = Ui.S(20);
            int padTop = Ui.S(14);
            int padBottom = Ui.S(12);
            _content.SetBounds(
                padX,
                padTop,
                Math.Max(Ui.S(240), _contentHost.Width - padX * 2),
                Math.Max(Ui.S(140), _contentHost.Height - padTop - padBottom));
            LayoutSearchField();
            LayoutSidebar();
            LayoutBottomBar();
            LayoutBanner();
        }

        private void LayoutSearchField()
        {
            if (_searchField == null)
            {
                return;
            }
            int width = Ui.S(360);
            int maxWidth = _top.Width - Ui.S(24) - Ui.S(300);
            if (width > maxWidth)
            {
                width = Math.Max(Ui.S(170), maxWidth);
            }
            int height = Ui.S(36);
            _searchField.SetBounds(
                _top.Width - width - Ui.S(24),
                (_top.Height - height) / 2,
                width,
                height);
        }

        private void LayoutSidebar()
        {
            if (_sidebar.Width <= 0)
            {
                return;
            }
            int contentW = _sidebar.Width - Ui.S(24);
            int y = Ui.S(42);
            for (int i = 0; i < _navButtons.Count; i++)
            {
                _navButtons[i].SetBounds(Ui.S(12), y, contentW, Ui.S(36));
                y += Ui.S(39);
            }
            int bottom = _sidebar.Height - Ui.S(104);
            if (bottom < y + Ui.S(8))
            {
                bottom = y + Ui.S(8);
            }
            _liveToggle.SetBounds(Ui.S(14), bottom + Ui.S(18), Ui.S(40), Ui.S(22));
            _liveLabel.SetBounds(
                Ui.S(62),
                bottom + Ui.S(16),
                Math.Max(Ui.S(60), contentW - Ui.S(52)),
                Ui.S(22));
            _liveHint.SetBounds(Ui.S(14), bottom + Ui.S(44), contentW, Ui.S(18));
            _verLabel.SetBounds(Ui.S(14), bottom + Ui.S(64), contentW, Ui.S(18));
        }

        private void LayoutBottomBar()
        {
            if (_bottom == null || _bottom.Width <= 0 || _btnResetTab == null)
            {
                return;
            }
            int height = _bottom.Height;
            int width = _bottom.ClientSize.Width;
            if (width <= 0)
            {
                width = _bottom.Width;
            }
            int btnH = Ui.S(36);
            int btnTop = (height - btnH) / 2;
            int gap = Ui.S(8);
            int rightPad = Ui.S(16);
            int edge = Ui.S(18);
            int textPad = Ui.S(22);
            int minBtnW = Ui.S(76);
            GlassButton[] buttons = new GlassButton[]
            {
                _btnResetTab,
                _btnReset,
                _btnApply,
                _btnSave,
                _btnClose
            };
            int[] widths = new int[buttons.Length];
            int total = 0;
            for (int i = 0; i < buttons.Length; i++)
            {
                int w = minBtnW;
                if (buttons[i] != null)
                {
                    Size size = TextRenderer.MeasureText(buttons[i].Text, buttons[i].Font);
                    w = size.Width + textPad * 2;
                    if (w < minBtnW)
                    {
                        w = minBtnW;
                    }
                }
                widths[i] = w;
                total += w;
            }
            int totalGaps = gap * (buttons.Length - 1);
            int statusReserve = Ui.S(150);
            int avail = width - edge - statusReserve - rightPad - totalGaps;
            if (total > avail && total > 0)
            {
                int minScaledW = Ui.S(74);
                double scale = Math.Max(0, avail) / (double)total;
                total = 0;
                for (int i = 0; i < widths.Length; i++)
                {
                    int nw = (int)Math.Round(widths[i] * scale, MidpointRounding.AwayFromZero);
                    if (nw < minScaledW)
                    {
                        nw = minScaledW;
                    }
                    widths[i] = nw;
                    total += nw;
                }
                if (gap > Ui.S(5))
                {
                    gap = Ui.S(5);
                }
            }
            int right = width - rightPad;
            for (int i = buttons.Length - 1; i >= 0; i--)
            {
                int x = right - widths[i];
                if (x < edge)
                {
                    x = edge;
                }
                if (buttons[i] != null)
                {
                    GlassButton btn = buttons[i];
                    btn.BackColor = Palette.FooterBg;
                    btn.SetBounds(x, btnTop, widths[i], btnH);
                    btn.BringToFront();
                }
                right = x - gap;
            }
            int statusW = Math.Max(Ui.S(80), _btnResetTab.Left - Ui.S(28));
            int statusMax = _btnResetTab.Left - Ui.S(10) - edge;
            if (statusW > statusMax)
            {
                statusW = Math.Max(0, statusMax);
            }
            if (_statusLabel != null)
            {
                _statusLabel.AutoEllipsis = true;
                _statusLabel.SetBounds(edge, btnTop, statusW, btnH);
            }
        }

        private void LayoutBanner()
        {
            if (_bannerPanel == null || !_bannerPanel.Visible)
            {
                return;
            }
            int w = _bannerLabel.PreferredWidth + Ui.S(40);
            if (w > _contentHost.Width - Ui.S(48))
            {
                w = Math.Max(Ui.S(200), _contentHost.Width - Ui.S(48));
            }
            int h = Ui.S(38);
            _bannerPanel.SetBounds(
                Math.Max(Ui.S(8), _contentHost.Width - w - Ui.S(22)),
                Math.Max(Ui.S(8), _contentHost.Height - h - Ui.S(16)),
                w,
                h);
            _bannerLabel.SetBounds(
                Ui.S(2),
                Ui.S(1),
                w - Ui.S(4),
                h - Ui.S(2));
            _bannerPanel.BringToFront();
        }

        private void PaintTopBar(object sender, PaintEventArgs e)
        {
            Ui.PrepareGraphics(e.Graphics);
            int x = Ui.S(20);
            int right = _top.Width - Ui.S(24);
            if (_searchField != null && _searchField.Width > 0)
            {
                right = _searchField.Left - Ui.S(24);
            }
            int titleW = right - x;
            if (titleW < Ui.S(120))
            {
                titleW = Math.Max(Ui.S(80), _top.Width - x - Ui.S(8));
            }
            TextRenderer.DrawText(
                e.Graphics,
                WindowTitle,
                Typ.Header,
                new Rectangle(x, 0, titleW, _top.Height),
                Palette.TextPrimary,
                TextFormatFlags.VerticalCenter | TextFormatFlags.EndEllipsis | TextFormatFlags.NoPrefix);
            using (Pen pen = new Pen(Color.FromArgb(90, Palette.CardBorder), 1f))
            {
                e.Graphics.DrawLine(pen, 0, _top.Height - 1, _top.Width, _top.Height - 1);
            }
        }

        private void PaintSidebar(object sender, PaintEventArgs e)
        {
            Ui.PrepareGraphics(e.Graphics);
            TextRenderer.DrawText(
                e.Graphics,
                "设置分类",
                Typ.Tiny,
                new Rectangle(Ui.S(14), Ui.S(16), _sidebar.Width - Ui.S(24), Ui.S(20)),
                Palette.TextMuted,
                TextFormatFlags.VerticalCenter);
            int bottom = _sidebar.Height - Ui.S(104);
            using (Pen pen = new Pen(Color.FromArgb(110, Palette.CardBorder), 1f))
            {
                e.Graphics.DrawLine(pen, Ui.S(14), bottom, _sidebar.Width - Ui.S(14), bottom);
            }
            using (Pen pen2 = new Pen(Color.FromArgb(120, Palette.CardBorder), 1f))
            {
                e.Graphics.DrawLine(pen2, _sidebar.Width - 1, 0, _sidebar.Width - 1, _sidebar.Height);
            }
        }

        private void PaintBottomBar(object sender, PaintEventArgs e)
        {
            Ui.PrepareGraphics(e.Graphics);
            using (Pen pen = new Pen(Color.FromArgb(90, Palette.CardBorder), 1f))
            {
                e.Graphics.DrawLine(pen, 0, 0, _bottom.Width, 0);
            }
        }

        private void OnContentResize(object sender, EventArgs e)
        {
            if (_rendering || _screenshotMode)
            {
                return;
            }
            int width = _content.ClientSize.Width;
            if (width < Ui.S(240))
            {
                return;
            }
            if (_lastRenderWidth == 0)
            {
                _lastRenderWidth = width;
                return;
            }
            if (Math.Abs(width - _lastRenderWidth) < Ui.S(28))
            {
                return;
            }
            RenderContent();
        }

        internal string ScreenshotPath
        {
            get { return _screenshotPath; }
        }

        private string OverridesPath
        {
            get { return Path.Combine(_configDir, "advanced_overrides.conf"); }
        }

        private string UiPrefsPath
        {
            get { return Path.Combine(_configDir, "watch_later", "lg_ui_prefs.json"); }
        }

        internal static string ConfigDirHash(string configDir)
        {
            string normalized = configDir;
            if (string.IsNullOrEmpty(normalized))
            {
                try
                {
                    normalized = AppDomain.CurrentDomain.BaseDirectory;
                }
                catch (Exception)
                {
                    normalized = "";
                }
            }
            try
            {
                normalized = Path.GetFullPath(normalized);
            }
            catch (Exception)
            {
            }
            normalized = (normalized ?? "").Replace('/', '\\').TrimEnd('\\');
            if (normalized.Length == 0)
            {
                normalized = "\\";
            }
            normalized = normalized.ToLowerInvariant();
            byte[] bytes = Encoding.UTF8.GetBytes(normalized);
            unchecked
            {
                ulong hash = 14695981039346656037UL;
                for (int i = 0; i < bytes.Length; i++)
                {
                    hash ^= bytes[i];
                    hash *= 1099511628211UL;
                }
                return hash.ToString("x16", CultureInfo.InvariantCulture);
            }
        }

        internal static string SwitchFilePath(string configDir)
        {
            return Path.Combine(Path.GetTempPath(), "lg_settings_switch_" + ConfigDirHash(configDir) + ".txt");
        }

        private string CategoryTitle(string key)
        {
            for (int i = 0; i < _categories.Count; i++)
            {
                if (_categories[i].Key == key)
                {
                    return _categories[i].Title;
                }
            }
            return key;
        }

        private string CategorySubtitle(string key)
        {
            for (int i = 0; i < _categories.Count; i++)
            {
                if (_categories[i].Key == key)
                {
                    return _categories[i].Subtitle;
                }
            }
            return "";
        }

        private void ClearContent()
        {
            _rows.Clear();
            while (_content.Controls.Count > 0)
            {
                Control c = _content.Controls[0];
                _content.Controls.RemoveAt(0);
                c.Dispose();
            }
        }

        private List<OptionDef> FilterOptions(string filter, string category)
        {
            List<OptionDef> result = new List<OptionDef>();
            string q = filter != null ? filter.ToLowerInvariant() : "";
            for (int i = 0; i < _options.Count; i++)
            {
                OptionDef def = _options[i];
                if (category != null && def.Category != category)
                {
                    continue;
                }
                if (q.Length > 0)
                {
                    bool match = def.Label.ToLowerInvariant().IndexOf(q, StringComparison.Ordinal) >= 0;
                    if (!match)
                    {
                        match = def.Key.ToLowerInvariant().IndexOf(q, StringComparison.Ordinal) >= 0;
                    }
                    if (!match)
                    {
                        match = def.Desc.ToLowerInvariant().IndexOf(q, StringComparison.Ordinal) >= 0;
                    }
                    if (!match)
                    {
                        continue;
                    }
                }
                result.Add(def);
            }
            return result;
        }

        internal void RenderContent()
        {
            if (_content == null || _content.IsDisposed || _rendering)
            {
                return;
            }
            _rendering = true;
            string filter = _searchField != null ? _searchField.Box.Text.Trim() : "";
            _content.SuspendLayout();
            _content.Visible = false;
            try
            {
                ClearContent();
                int width = _content.ClientSize.Width - Ui.S(18);
                if (width < Ui.S(380))
                {
                    width = Ui.S(680);
                }
                int y = 0;
                if (filter.Length > 0)
                {
                    List<OptionDef> results = FilterOptions(filter, null);
                    string summary = string.Concat(new string[]
                    {
                        "跨 ",
                        _categories.Count.ToString(CultureInfo.InvariantCulture),
                        " 个分类匹配「",
                        filter,
                        "」"
                    });
                    string countText = results.Count.ToString(CultureInfo.InvariantCulture) + " 项";
                    SectionHeading heading = new SectionHeading("搜索结果", summary + countText, countText);
                    heading.SetBounds(0, y, width, heading.Height);
                    _content.Controls.Add(heading);
                    y += heading.Height;
                    if (results.Count == 0)
                    {
                        Label empty = new Label();
                        empty.AutoSize = false;
                        empty.BackColor = Palette.WindowBg;
                        empty.ForeColor = Palette.TextMuted;
                        empty.Font = Typ.Body;
                        empty.UseMnemonic = false;
                        empty.Text = "没有匹配的选项。试试 deband / hdr / 字幕 / 独占 / cache 等关键词。";
                        empty.SetBounds(0, y + Ui.S(6), width, Ui.S(30));
                        _content.Controls.Add(empty);
                        y += Ui.S(40);
                    }
                    else
                    {
                        for (int i = 0; i < _categories.Count; i++)
                        {
                            string key = _categories[i].Key;
                            List<OptionDef> list = FilterOptions(filter, key);
                            if (list.Count == 0)
                            {
                                continue;
                            }
                            SectionHeading catHeading = new SectionHeading(
                                CategoryTitle(key),
                                CategorySubtitle(key),
                                list.Count.ToString(CultureInfo.InvariantCulture) + " 项");
                            catHeading.Height = Ui.S(46);
                            catHeading.SetBounds(0, y, width, Ui.S(46));
                            _content.Controls.Add(catHeading);
                            y += Ui.S(46);
                            Panel card = BuildCard(list, width);
                            card.Location = new Point(0, y);
                            _content.Controls.Add(card);
                            y += card.Height + Ui.S(10);
                        }
                    }
                }
                else
                {
                    List<OptionDef> options = FilterOptions("", _currentTab);
                    SectionHeading heading = new SectionHeading(
                        CategoryTitle(_currentTab),
                        CategorySubtitle(_currentTab),
                        options.Count.ToString(CultureInfo.InvariantCulture) + " 项");
                    heading.SetBounds(0, y, width, heading.Height);
                    _content.Controls.Add(heading);
                    y += heading.Height;
                    Panel card = BuildCard(options, width);
                    card.Location = new Point(0, y);
                    _content.Controls.Add(card);
                    y += card.Height + Ui.S(8);
                }
                Label footer = new Label();
                footer.AutoSize = false;
                footer.BackColor = Palette.WindowBg;
                footer.ForeColor = Palette.TextMuted;
                footer.Font = Typ.Tiny;
                footer.UseMnemonic = false;
                footer.Text = string.Concat("写入 ", OverridesPath, "  · 由 mpv.conf 的 include=~~/advanced_overrides.conf 加载");
                footer.SetBounds(0, y + Ui.S(4), width, Ui.S(22));
                _content.Controls.Add(footer);
                _content.AutoScrollPosition = new Point(0, 0);
                _lastRenderWidth = _content.ClientSize.Width;
            }
            finally
            {
                _content.Visible = true;
                _content.ResumeLayout();
                _rendering = false;
            }
        }

        private Panel BuildCard(List<OptionDef> defs, int width)
        {
            GlassPanel card = new GlassPanel();
            card.Fill = Palette.CardBg;
            card.Stroke = Palette.CardBorder;
            card.Radius = 12;
            card.BackColor = Palette.CardBg;
            card.Width = width;
            int pad = Ui.S(18);
            int rowW = Math.Max(Ui.S(220), width - pad * 2);
            int y = Ui.S(10);
            for (int i = 0; i < defs.Count; i++)
            {
                OptionRow row = new OptionRow(defs[i], i < defs.Count - 1);
                row.Width = rowW;
                row.Location = new Point(pad, y);
                string value;
                if (!_values.TryGetValue(defs[i].Key, out value))
                {
                    value = defs[i].DefaultValue;
                }
                row.SetValue(value);
                row.ValueCommitted += OnRowCommitted;
                card.Controls.Add(row);
                _rows[defs[i].Key] = row;
                y += row.Height + Ui.S(2);
            }
            card.Height = y + Ui.S(8);
            return card;
        }

        private void UpdateNavState()
        {
            for (int i = 0; i < _navButtons.Count; i++)
            {
                _navButtons[i].Active = string.Equals(_navButtons[i].TabKey, _currentTab, StringComparison.Ordinal);
                _navButtons[i].Invalidate();
            }
        }

        private string ReadJsonText(Dictionary<string, object> dict, string key, string fallback)
        {
            if (dict == null)
            {
                return fallback;
            }
            object value;
            if (!dict.TryGetValue(key, out value) || value == null)
            {
                return fallback;
            }
            return MpvIpcClient.ToMpvText(value);
        }

        private static int ClampIntValue(string text, int fallback, int min, int max)
        {
            if (text == null)
            {
                return fallback;
            }
            string trimmed = text.Trim();
            if (trimmed.Length == 0)
            {
                return fallback;
            }
            double number;
            if (!double.TryParse(trimmed, NumberStyles.Float, CultureInfo.InvariantCulture, out number))
            {
                return fallback;
            }
            if (double.IsNaN(number) || double.IsInfinity(number))
            {
                return fallback;
            }
            int value = (int)Math.Round(number, MidpointRounding.AwayFromZero);
            if (value < min)
            {
                value = min;
            }
            if (value > max)
            {
                value = max;
            }
            return value;
        }

        private string NormalizePerfMode(string value)
        {
            string text = value == null ? "" : value.Trim().ToLowerInvariant();
            if (text == "auto" || text == "high" || text == "balanced" || text == "lite")
            {
                return text;
            }
            return "auto";
        }

        private static bool ParseToggleValue(string value, bool fallback)
        {
            if (value == null)
            {
                return fallback;
            }
            string text = value.Trim().ToLowerInvariant();
            if (text == "yes" || text == "true" || text == "1" || text == "on")
            {
                return true;
            }
            if (text == "no" || text == "false" || text == "0" || text == "off")
            {
                return false;
            }
            return fallback;
        }

        private static string ToggleText(bool value)
        {
            return value ? "yes" : "no";
        }

        private static string NormalizeConflictMode(string value)
        {
            string text = value == null ? "" : value.Trim().ToLowerInvariant();
            if (text == "rename" || text == "skip" || text == "overwrite")
            {
                return text;
            }
            return "rename";
        }

        private void LoadPersistedValues()
        {
            try
            {
                string path = OverridesPath;
                if (File.Exists(path))
                {
                    string[] lines = File.ReadAllLines(path, Encoding.UTF8);
                    for (int i = 0; i < lines.Length; i++)
                    {
                        string line = lines[i].Trim();
                        if (line.Length == 0 || line.StartsWith("#", StringComparison.Ordinal))
                        {
                            continue;
                        }
                        int eq = line.IndexOf('=');
                        if (eq <= 0)
                        {
                            continue;
                        }
                        string key = line.Substring(0, eq).Trim();
                        string value = line.Substring(eq + 1).Trim();
                        if (value.Length >= 2
                            && value.StartsWith("\"", StringComparison.Ordinal)
                            && value.EndsWith("\"", StringComparison.Ordinal))
                        {
                            value = value.Substring(1, value.Length - 2);
                        }
                        OptionDef overriddenDef;
                        if (!_byKey.TryGetValue(key, out overriddenDef) || overriddenDef.UiPref)
                        {
                            continue;
                        }
                        _values[key] = value;
                        _touched.Add(key);
                    }
                }
            }
            catch
            {
            }
            try
            {
                string path2 = UiPrefsPath;
                if (File.Exists(path2))
                {
                    string json = File.ReadAllText(path2, Encoding.UTF8);
                    Dictionary<string, object> dict = Json.Deserialize(json) as Dictionary<string, object>;
                    if (dict != null)
                    {
                        foreach (string key in dict.Keys)
                        {
                            OptionDef def;
                            if (!_byKey.TryGetValue(key, out def))
                            {
                                continue;
                            }
                            if (!def.UiPref)
                            {
                                continue;
                            }
                            _values[key] = MpvIpcClient.ToMpvText(dict[key]);
                            _touched.Add(key);
                        }

                        if (dict.ContainsKey("ui_font"))
                        {
                            _values["ui_font"] = ReadJsonText(dict, "ui_font", "");
                            _touched.Add("ui_font");
                        }
                        if (dict.ContainsKey("ui_font_size"))
                        {
                            int fontSize = ClampIntValue(ReadJsonText(dict, "ui_font_size", "14"), 14, 10, 28);
                            _values["ui_font_size"] = fontSize.ToString(CultureInfo.InvariantCulture);
                            _touched.Add("ui_font_size");
                        }
                        if (dict.ContainsKey("ui_charset"))
                        {
                            int charset = ClampIntValue(ReadJsonText(dict, "ui_charset", "1"), 1, 0, 255);
                            _values["ui_charset"] = charset.ToString(CultureInfo.InvariantCulture);
                            _touched.Add("ui_charset");
                        }
                        if (dict.ContainsKey("perf_mode"))
                        {
                            _values["perf_mode"] = NormalizePerfMode(ReadJsonText(dict, "perf_mode", "auto"));
                            _touched.Add("perf_mode");
                        }
                        _values["keepaspect"] = ToggleText(ParseToggleValue(ReadJsonText(dict, "keepaspect", "yes"), true));
                        _touched.Add("keepaspect");
                        _values["recent_history"] = ToggleText(ParseToggleValue(ReadJsonText(dict, "recent_history", "yes"), true));
                        _touched.Add("recent_history");
                        _values["screenshot_conflict"] = NormalizeConflictMode(ReadJsonText(dict, "screenshot_conflict", "rename"));
                        _touched.Add("screenshot_conflict");
                    }
                }
            }
            catch
            {
            }
            for (int i = 0; i < _options.Count; i++)
            {
                if (_options[i].UiPref)
                {
                    _touched.Add(_options[i].Key);
                }
            }
        }

        private void CollectFromRows()
        {
            foreach (KeyValuePair<string, OptionRow> pair in _rows)
            {
                _values[pair.Key] = pair.Value.GetValue();
            }
        }

        private static string QuoteConfValue(string value)
        {
            if (value == null)
            {
                return "\"\"";
            }
            string text = value.Trim();
            if (text.Length == 0)
            {
                return "\"\"";
            }
            if (text.Length > 1 && text.StartsWith("\"", StringComparison.Ordinal) && text.EndsWith("\"", StringComparison.Ordinal))
            {
                return text;
            }
            if (text.IndexOf(' ') < 0
                && text.IndexOf('\t') < 0
                && text.IndexOf('"') < 0
                && text.IndexOf('\\') < 0
                && !text.StartsWith("#", StringComparison.Ordinal))
            {
                return text;
            }
            string escaped = text.Replace("\\", "\\\\").Replace("\"", "\\\"");
            return "\"" + escaped + "\"";
        }

        private string CursorAutohideMs(Dictionary<string, string> source)
        {
            string text;
            if (!source.TryGetValue("ui_autohide_sec", out text))
            {
                text = "1.8";
            }
            double value;
            if (!double.TryParse(text, NumberStyles.Float, CultureInfo.InvariantCulture, out value))
            {
                value = 1.8;
            }
            int num = (int)Math.Round(value * 1000.0, MidpointRounding.AwayFromZero);
            if (num < 500)
            {
                num = 500;
            }
            if (num > 10000)
            {
                num = 10000;
            }
            return num.ToString(CultureInfo.InvariantCulture);
        }

        private void SaveToDisk()
        {
            CollectFromRows();
            WriteOverridesFile();
            SaveUiPreferences();
        }

        private static void AtomicWriteUtf8(string path, string content)
        {
            string tmpPath = path + ".tmp";
            string backupPath = path + ".bak";
            string directory = Path.GetDirectoryName(path);
            if (!string.IsNullOrEmpty(directory))
            {
                Directory.CreateDirectory(directory);
            }
            try
            {
                File.WriteAllText(tmpPath, content, new UTF8Encoding(false));
                if (File.Exists(path))
                {
                    try
                    {
                        try
                        {
                            if (File.Exists(backupPath))
                            {
                                File.Delete(backupPath);
                            }
                        }
                        catch (Exception)
                        {
                        }
                        File.Replace(tmpPath, path, backupPath);
                    }
                    catch (Exception)
                    {
                        try
                        {
                            File.Delete(path);
                        }
                        catch (Exception)
                        {
                        }
                        File.Move(tmpPath, path);
                    }
                }
                else
                {
                    File.Move(tmpPath, path);
                }
            }
            catch (Exception)
            {
                try
                {
                    if (File.Exists(tmpPath))
                    {
                        File.Delete(tmpPath);
                    }
                }
                catch (Exception)
                {
                }
                throw;
            }
        }

        private void WriteOverridesFile()
        {
            Directory.CreateDirectory(_configDir);
            StringBuilder builder = new StringBuilder();
            builder.AppendLine("# LiquidGlass-MPV Advanced Overrides (Auto-generated by lg-settings.exe)");
            builder.AppendLine("# " + DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss", CultureInfo.InvariantCulture) + "  ·  " + _options.Count.ToString(CultureInfo.InvariantCulture) + " options tracked");
            builder.AppendLine();
            int num = 0;
            for (int i = 0; i < _options.Count; i++)
            {
                OptionDef optionDef = _options[i];
                if (optionDef.UiPref || optionDef.Virtual)
                {
                    continue;
                }
                string text;
                if (!_values.TryGetValue(optionDef.Key, out text))
                {
                    continue;
                }
                if (text == null)
                {
                    text = "";
                }
                text = text.Trim();
                if (text.Length == 0 && (optionDef.OmitWhenEmpty || optionDef.Optional))
                {
                    continue;
                }
                bool flag = _touched.Contains(optionDef.Key);
                bool flag2 = !string.Equals(text, optionDef.DefaultValue, StringComparison.Ordinal);
                if (flag || flag2)
                {
                    builder.AppendLine(optionDef.Key + "=" + QuoteConfValue(text));
                    num++;
                }
            }
            string autohideValue;
            bool hasAutohide = _values.TryGetValue("ui_autohide_sec", out autohideValue);
            if (hasAutohide)
            {
                builder.AppendLine("cursor-autohide=" + CursorAutohideMs(_values));
            }
            if (num == 0 && !hasAutohide)
            {
                builder.AppendLine("# (no non-default overrides)");
            }
            AtomicWriteUtf8(OverridesPath, builder.ToString());
        }

        private void SaveUiPreferences()
        {
            string directory = Path.Combine(_configDir, "watch_later");
            Directory.CreateDirectory(directory);

            Dictionary<string, object> dict = new Dictionary<string, object>();
            string existingPath = UiPrefsPath;
            try
            {
                if (File.Exists(existingPath))
                {
                    string raw = File.ReadAllText(existingPath, Encoding.UTF8);
                    object parsed = Json.Deserialize(raw);
                    Dictionary<string, object> existing = parsed as Dictionary<string, object>;
                    if (existing != null)
                    {
                        dict = existing;
                    }
                    else
                    {
                        try
                        {
                            File.Copy(existingPath, existingPath + ".corrupt.bak", true);
                        }
                        catch (Exception)
                        {
                        }
                        dict = new Dictionary<string, object>();
                    }
                }
            }
            catch (Exception)
            {
                try
                {
                    if (File.Exists(existingPath))
                    {
                        File.Copy(existingPath, existingPath + ".corrupt.bak", true);
                    }
                }
                catch (Exception)
                {
                }
                dict = new Dictionary<string, object>();
            }

            string[] numericKeys = new string[]
            {
                "ui_autohide_sec"
            };
            string[] numericDefaults = new string[]
            {
                "1.8"
            };
            for (int i = 0; i < numericKeys.Length; i++)
            {
                string text;
                if (!_values.TryGetValue(numericKeys[i], out text) || text == null)
                {
                    text = numericDefaults[i];
                }
                double value;
                if (!double.TryParse(text, NumberStyles.Float, CultureInfo.InvariantCulture, out value))
                {
                    double.TryParse(numericDefaults[i], NumberStyles.Float, CultureInfo.InvariantCulture, out value);
                }
                dict[numericKeys[i]] = value;
            }

            string uiFont = "";
            string fontValue;
            if (_values.TryGetValue("ui_font", out fontValue) && fontValue != null)
            {
                uiFont = fontValue;
            }
            dict["ui_font"] = uiFont;

            string fontSizeText;
            if (!_values.TryGetValue("ui_font_size", out fontSizeText))
            {
                fontSizeText = "14";
            }
            int fontSize = ClampIntValue(fontSizeText, 14, 10, 28);
            dict["ui_font_size"] = fontSize;

            string charsetText;
            if (!_values.TryGetValue("ui_charset", out charsetText))
            {
                charsetText = "1";
            }
            int charset = ClampIntValue(charsetText, 1, 0, 255);
            dict["ui_charset"] = charset;

            string perfText;
            if (!_values.TryGetValue("perf_mode", out perfText))
            {
                perfText = "auto";
            }
            dict["perf_mode"] = NormalizePerfMode(perfText);

            string keepaspectText;
            if (!_values.TryGetValue("keepaspect", out keepaspectText))
            {
                keepaspectText = "yes";
            }
            dict["keepaspect"] = ParseToggleValue(keepaspectText, true);

            string recentHistoryText;
            if (!_values.TryGetValue("recent_history", out recentHistoryText))
            {
                recentHistoryText = "yes";
            }
            dict["recent_history"] = ParseToggleValue(recentHistoryText, true);

            string conflictText;
            if (!_values.TryGetValue("screenshot_conflict", out conflictText))
            {
                conflictText = "rename";
            }
            dict["screenshot_conflict"] = NormalizeConflictMode(conflictText);

            string json = Json.Serialize(dict);
            AtomicWriteUtf8(UiPrefsPath, json);
        }

        private void OnRowCommitted(object sender, EventArgs e)
        {
            OptionRow optionRow = sender as OptionRow;
            if (optionRow == null)
            {
                return;
            }
            string key = optionRow.Def.Key;
            string value = optionRow.GetValue();
            _values[key] = value;
            _touched.Add(key);
            if (optionRow.Def.Virtual)
            {
                ApplyVirtual(key, value);
                return;
            }
            if (_livePreview && !_screenshotMode && _online)
            {
                PushOne(key, value, optionRow.Def.UiPref);
            }
        }

        private void ApplyVirtual(string key, string value)
        {
            if (!string.Equals(key, "af-preset", StringComparison.Ordinal))
            {
                return;
            }
            _values["af"] = value;
            _touched.Add("af");
            OptionRow optionRow;
            if (_rows.TryGetValue("af", out optionRow))
            {
                optionRow.SetValue(value);
            }
            if (_livePreview && !_screenshotMode && _online)
            {
                PushOne("af", value, false);
            }
        }

        private void PushOne(string key, string value, bool uiPref)
        {
            try
            {
                lock (_ipcGate)
                {
                    if (_ipc == null || !_ipc.Connected)
                    {
                        return;
                    }
                    if (uiPref)
                    {
                        string arg = value;
                        if (string.Equals(key, "ui_font", StringComparison.Ordinal) && string.IsNullOrEmpty(arg))
                        {
                            arg = "__default__";
                        }
                        _ipc.ScriptMessage("lg-sync-ui-pref", key, arg);
                    }
                    else
                    {
                        _ipc.SetProperty(key, value);
                    }
                    if (string.Equals(key, "ui_autohide_sec", StringComparison.Ordinal))
                    {
                        _ipc.SetProperty("cursor-autohide", CursorAutohideMs(_values));
                    }
                }
            }
            catch (Exception)
            {
            }
        }

        private void PushAllAsync(bool savedToDisk)
        {
            CollectFromRows();
            Dictionary<string, string> snapshot = new Dictionary<string, string>(_values);
            SetActionButtonsEnabled(false);
            ThreadPool.QueueUserWorkItem(delegate(object state)
            {
                int okCount = 0;
                int failCount = 0;
                bool isOnline = false;
                try
                {
                    lock (_ipcGate)
                    {
                        if (_ipc != null)
                        {
                            isOnline = _ipc.Connect(220);
                            if (isOnline)
                            {
                                isOnline = _ipc.Ping();
                            }
                        }
                    }
                    if (isOnline)
                    {
                        for (int i = 0; i < _options.Count; i++)
                        {
                            OptionDef optionDef = _options[i];
                            if (optionDef.Virtual)
                            {
                                continue;
                            }
                            string text;
                            if (!snapshot.TryGetValue(optionDef.Key, out text))
                            {
                                continue;
                            }
                            if (text == null)
                            {
                                text = "";
                            }
                            bool flag = false;
                            lock (_ipcGate)
                            {
                                if (_ipc == null)
                                {
                                    flag = false;
                                }
                                else if (optionDef.UiPref)
                                {
                                    string arg = text;
                                    if (string.Equals(optionDef.Key, "ui_font", StringComparison.Ordinal) && string.IsNullOrEmpty(arg))
                                    {
                                        arg = "__default__";
                                    }
                                    flag = _ipc.ScriptMessage("lg-sync-ui-pref", optionDef.Key, arg);
                                }
                                else
                                {
                                    flag = _ipc.SetProperty(optionDef.Key, text);
                                }
                            }
                            if (flag)
                            {
                                okCount++;
                            }
                            else
                            {
                                failCount++;
                            }
                        }
                        lock (_ipcGate)
                        {
                            if (_ipc != null)
                            {
                                _ipc.SetProperty("cursor-autohide", CursorAutohideMs(snapshot));
                            }
                        }
                    }
                }
                catch (Exception)
                {
                }
                PostToUi(delegate
                {
                    SetActionButtonsEnabled(true);
                    SetStatus(isOnline);
                    if (isOnline)
                    {
                        ShowBanner("✓ 已推送到正在运行的 mpv · " + okCount.ToString(CultureInfo.InvariantCulture) + " 项生效" + ((failCount > 0) ? ("（" + failCount.ToString(CultureInfo.InvariantCulture) + " 项被拒绝）") : ""), true);
                    }
                    else
                    {
                        if (savedToDisk)
                        {
                            ShowBanner("○ 未连接正在运行的 mpv，改动已保存到本地配置，下次启动生效", false);
                        }
                        else
                        {
                            ShowBanner("○ 未连接正在运行的 mpv，改动尚未保存到磁盘；请点击「应用并保存」", false);
                        }
                    }
                });
            });
        }

        private void SetActionButtonsEnabled(bool enabled)
        {
            if (_btnResetTab != null)
            {
                _btnResetTab.Enabled = enabled;
            }
            _btnReset.Enabled = enabled;
            _btnApply.Enabled = enabled;
            _btnSave.Enabled = enabled;
            _btnClose.Enabled = true;
        }

        private void SetStatus(bool online)
        {
            _online = online;
            _statusLabel.ForeColor = online ? Palette.OkGreen : Palette.WarnAmber;
            _statusLabel.Text = online ? "● 已实时连接 mpv" : "○ 离线配置模式（保存后下次启动生效）";
        }

        private void ShowBanner(string text, bool success)
        {
            if (_bannerPanel == null)
            {
                return;
            }
            Color fill = success ? ColorTranslator.FromHtml("#12291C") : ColorTranslator.FromHtml("#2A2113");
            Color stroke = success ? ColorTranslator.FromHtml("#2E6A45") : ColorTranslator.FromHtml("#6B5223");
            _bannerPanel.Fill = fill;
            _bannerPanel.Stroke = stroke;
            _bannerLabel.BackColor = fill;
            _bannerLabel.ForeColor = success ? Palette.OkGreen : Palette.WarnAmber;
            _bannerLabel.Text = text;
            _bannerPanel.Visible = true;
            _bannerPanel.BringToFront();
            LayoutBanner();
            if (_bannerTimer != null)
            {
                _bannerTimer.Stop();
                _bannerTimer.Start();
            }
        }

        private void OnBannerTick(object sender, EventArgs e)
        {
            if (_bannerTimer != null)
            {
                _bannerTimer.Stop();
            }
            if (_bannerPanel != null)
            {
                _bannerPanel.Visible = false;
            }
        }

        private void FlashStatus(string text, bool ok)
        {
            if (_statusLabel == null)
            {
                return;
            }
            _statusLabel.ForeColor = ok ? Palette.OkGreen : Palette.WarnAmber;
            _statusLabel.Text = text;
            if (_statusTimer != null)
            {
                _statusTimer.Stop();
                _statusTimer.Start();
            }
        }

        private void OnStatusFlashTick(object sender, EventArgs e)
        {
            if (_statusTimer != null)
            {
                _statusTimer.Stop();
            }
            SetStatus(_online);
        }

        private void PostToUi(MethodInvoker action)
        {
            if (_closing || action == null)
            {
                return;
            }
            try
            {
                if (IsHandleCreated && !IsDisposed)
                {
                    BeginInvoke(action);
                }
            }
            catch (Exception)
            {
            }
        }

        private void StartLiveProbe()
        {
            if (_screenshotMode)
            {
                return;
            }
            if (Interlocked.CompareExchange(ref _probeBusy, 1, 0) != 0)
            {
                return;
            }
            ThreadPool.QueueUserWorkItem(delegate(object state)
            {
                LiveProbeWorker();
            });
        }

        internal void RunLiveProbeSync()
        {
            UpdateNavState();
            if (_ipc == null)
            {
                return;
            }
            LiveProbeWorker();
            Application.DoEvents();
        }

        private void LiveProbeWorker()
        {
            bool online = false;
            Dictionary<string, string> probed = null;
            List<Choice> devices = null;
            List<Choice> tracks = null;
            try
            {
                lock (_ipcGate)
                {
                    if (_ipc != null)
                    {
                        if (_ipc.Connect(600))
                        {
                            online = _ipc.Ping();
                        }
                    }
                }
                if (online)
                {
                    probed = new Dictionary<string, string>();
                    for (int i = 0; i < _options.Count; i++)
                    {
                        OptionDef optionDef = _options[i];
                        if (optionDef.Virtual || optionDef.Dynamic || optionDef.UiPref)
                        {
                            continue;
                        }
                        string value = null;
                        bool flag = false;
                        lock (_ipcGate)
                        {
                            if (_ipc == null)
                            {
                                break;
                            }
                            flag = _ipc.TryGetString(optionDef.Key, out value);
                        }
                        if (flag && value != null)
                        {
                            probed[optionDef.Key] = value;
                        }
                    }
                    devices = ReadAudioDevices();
                    tracks = ReadSubtitleTracks();
                }
            }
            catch (Exception)
            {
                online = false;
            }
            finally
            {
                Interlocked.Exchange(ref _probeBusy, 0);
            }
            if (InvokeRequired)
            {
                PostToUi(delegate
                {
                    ApplyProbe(online, probed, devices, tracks);
                });
                return;
            }
            ApplyProbe(online, probed, devices, tracks);
        }

        private List<Choice> ReadAudioDevices()
        {
            List<Choice> list = new List<Choice>();
            list.Add(new Choice("自动（跟随系统默认）", "auto"));
            try
            {
                IpcReply reply;
                lock (_ipcGate)
                {
                    if (_ipc != null)
                    {
                        reply = _ipc.GetProperty("audio-device-list");
                    }
                    else
                    {
                        reply = null;
                    }
                }
                if (reply == null || !reply.Ok)
                {
                    return list;
                }
                object[] array = reply.Data as object[];
                if (array == null)
                {
                    return list;
                }
                for (int i = 0; i < array.Length; i++)
                {
                    Dictionary<string, object> dictionary = array[i] as Dictionary<string, object>;
                    if (dictionary == null)
                    {
                        continue;
                    }
                    object objName;
                    string text = dictionary.TryGetValue("name", out objName) ? MpvIpcClient.ToMpvText(objName) : "";
                    object objDescription;
                    string text2 = dictionary.TryGetValue("description", out objDescription) ? MpvIpcClient.ToMpvText(objDescription) : "";
                    if (text.Length == 0 || string.Equals(text, "auto", StringComparison.Ordinal))
                    {
                        continue;
                    }
                    list.Add(new Choice((text2.Length > 0) ? (text2 + "  ·  " + text) : text, text));
                }
            }
            catch (Exception)
            {
            }
            return list;
        }

        private List<Choice> ReadSubtitleTracks()
        {
            List<Choice> list = new List<Choice>();
            list.Add(new Choice("关闭（无次字幕）", "no"));
            list.Add(new Choice("自动", "auto"));
            try
            {
                IpcReply reply;
                lock (_ipcGate)
                {
                    if (_ipc != null)
                    {
                        reply = _ipc.GetProperty("track-list");
                    }
                    else
                    {
                        reply = null;
                    }
                }
                if (reply == null || !reply.Ok)
                {
                    return list;
                }
                object[] array = reply.Data as object[];
                if (array == null)
                {
                    return list;
                }
                for (int i = 0; i < array.Length; i++)
                {
                    Dictionary<string, object> dictionary = array[i] as Dictionary<string, object>;
                    if (dictionary == null)
                    {
                        continue;
                    }
                    object objType;
                    string text = dictionary.TryGetValue("type", out objType) ? MpvIpcClient.ToMpvText(objType) : "";
                    if (!string.Equals(text, "sub", StringComparison.Ordinal))
                    {
                        continue;
                    }
                    object objId;
                    string text2 = dictionary.TryGetValue("id", out objId) ? MpvIpcClient.ToMpvText(objId) : "";
                    object objLang;
                    string text3 = dictionary.TryGetValue("lang", out objLang) ? MpvIpcClient.ToMpvText(objLang) : "";
                    object objTitle;
                    string text4 = dictionary.TryGetValue("title", out objTitle) ? MpvIpcClient.ToMpvText(objTitle) : "";
                    if (text2.Length == 0)
                    {
                        continue;
                    }
                    string text5 = "轨道 " + text2;
                    if (text3.Length > 0)
                    {
                        text5 = text5 + " · " + text3;
                    }
                    if (text4.Length > 0)
                    {
                        text5 = text5 + " · " + text4;
                    }
                    list.Add(new Choice(text5, text2));
                }
            }
            catch (Exception)
            {
            }
            return list;
        }

        private void ApplyProbe(bool online, Dictionary<string, string> probed, List<Choice> devices, List<Choice> subtitleTracks)
        {
            SetStatus(online);
            if (!online)
            {
                return;
            }
            if (probed != null)
            {
                foreach (KeyValuePair<string, string> pair in probed)
                {
                    if (_touched.Contains(pair.Key))
                    {
                        continue;
                    }
                    OptionDef optionDef;
                    if (!_byKey.TryGetValue(pair.Key, out optionDef))
                    {
                        continue;
                    }
                    if (optionDef.UiPref)
                    {
                        continue;
                    }
                    string value = pair.Value;
                    if (value == null)
                    {
                        continue;
                    }
                    if (optionDef.Kind == OptKind.Combo && !optionDef.Editable && !optionDef.Dynamic)
                    {
                        bool flag = false;
                        for (int i = 0; i < optionDef.Choices.Count; i++)
                        {
                            if (string.Equals(optionDef.Choices[i].Value, value, StringComparison.Ordinal))
                            {
                                flag = true;
                                break;
                            }
                        }
                        if (!flag)
                        {
                            continue;
                        }
                    }
                    _values[pair.Key] = value;
                    OptionRow optionRow;
                    if (_rows.TryGetValue(pair.Key, out optionRow))
                    {
                        optionRow.SetValue(value);
                    }
                }
            }
            if (devices != null && devices.Count > 1)
            {
                string text;
                if (!_values.TryGetValue("audio-device", out text))
                {
                    text = "auto";
                }
                OptionRow optionRow2;
                if (_rows.TryGetValue("audio-device", out optionRow2))
                {
                    optionRow2.SetDynamicChoices(devices, text);
                }
                else
                {
                    OptionDef optionDef2;
                    if (_byKey.TryGetValue("audio-device", out optionDef2))
                    {
                        optionDef2.Choices.Clear();
                        optionDef2.Choices.AddRange(devices);
                    }
                }
            }
            if (subtitleTracks != null && subtitleTracks.Count > 2)
            {
                string text2;
                if (!_values.TryGetValue("secondary-sid", out text2))
                {
                    text2 = "no";
                }
                OptionRow optionRow3;
                if (_rows.TryGetValue("secondary-sid", out optionRow3))
                {
                    optionRow3.SetDynamicChoices(subtitleTracks, text2);
                    return;
                }
                OptionDef optionDef3;
                if (_byKey.TryGetValue("secondary-sid", out optionDef3))
                {
                    optionDef3.Choices.Clear();
                    optionDef3.Choices.AddRange(subtitleTracks);
                }
            }
        }

        private void RefreshStatusAsync()
        {
            if (_screenshotMode)
            {
                return;
            }
            if (Interlocked.CompareExchange(ref _probeBusy, 1, 0) != 0)
            {
                return;
            }
            ThreadPool.QueueUserWorkItem(delegate(object state)
            {
                bool online = false;
                try
                {
                    lock (_ipcGate)
                    {
                        if (_ipc != null)
                        {
                            if (!_ipc.Connected)
                            {
                                online = _ipc.Connect(160);
                            }
                            else
                            {
                                online = true;
                            }
                            if (online)
                            {
                                online = _ipc.Ping();
                            }
                        }
                    }
                }
                catch (Exception)
                {
                }
                finally
                {
                    Interlocked.Exchange(ref _probeBusy, 0);
                }
                PostToUi(delegate
                {
                    SetStatus(online);
                });
            });
        }

        private void OnNavClick(object sender, EventArgs e)
        {
            NavButton navButton = sender as NavButton;
            if (navButton == null)
            {
                return;
            }
            _currentTab = navButton.TabKey;
            if (_searchField.Box.Text.Length > 0)
            {
                _suppressSearch = true;
                _searchField.Box.Text = "";
                _suppressSearch = false;
            }
            UpdateNavState();
            RenderContent();
        }

        private void OnSearchChanged(object sender, EventArgs e)
        {
            if (_suppressSearch)
            {
                return;
            }
            RenderContent();
        }

        private void OnLivePreviewToggled(object sender, EventArgs e)
        {
            _livePreview = _liveToggle.Checked;
        }

        private void SwitchTab(string tab)
        {
            _currentTab = NormalizeTab(tab);
            if (_searchField.Box.Text.Length > 0)
            {
                _suppressSearch = true;
                _searchField.Box.Text = "";
                _suppressSearch = false;
            }
            UpdateNavState();
            RenderContent();
        }

        private void RestoreAndFocus()
        {
            try
            {
                if (base.WindowState == FormWindowState.Minimized)
                {
                    base.WindowState = FormWindowState.Normal;
                }
                IntPtr window = NativeMethods.FindWindow(null, "MPV 高级设置");
                if (window != IntPtr.Zero)
                {
                    NativeMethods.ShowWindow(window, 9);
                    NativeMethods.SetForegroundWindow(window);
                }
                Activate();
            }
            catch (Exception)
            {
            }
        }

        private bool IsParentProcessGone()
        {
            if (_parentPid <= 0)
            {
                return false;
            }
            Process parent = null;
            try
            {
                try
                {
                    parent = Process.GetProcessById(_parentPid);
                }
                catch (ArgumentException)
                {
                    return true;
                }
                catch (Exception)
                {
                    return false;
                }
                try
                {
                    if (parent.HasExited)
                    {
                        return true;
                    }
                    string processName = parent.ProcessName;
                    return !string.Equals(processName, "mpv", StringComparison.OrdinalIgnoreCase);
                }
                catch (ArgumentException)
                {
                    return true;
                }
                catch (Exception)
                {
                    return false;
                }
            }
            finally
            {
                if (parent != null)
                {
                    try
                    {
                        parent.Dispose();
                    }
                    catch (Exception)
                    {
                    }
                }
            }
        }

        private void OnSwitchTimerTick(object sender, EventArgs e)
        {
            if (_closing)
            {
                return;
            }
            if (IsParentProcessGone())
            {
                _closing = true;
                try
                {
                    Close();
                }
                catch (Exception)
                {
                }
                return;
            }
            _tickCounter++;
            try
            {
                string path = SwitchFilePath(_configDir);
                if (File.Exists(path))
                {
                    string text = "";
                    try
                    {
                        text = File.ReadAllText(path);
                    }
                    catch (Exception)
                    {
                    }
                    try
                    {
                        File.Delete(path);
                    }
                    catch (Exception)
                    {
                    }
                    if (text.Trim().Length > 0)
                    {
                        SwitchTab(text.Trim());
                    }
                    RestoreAndFocus();
                }
            }
            catch (Exception)
            {
            }
            if (_tickCounter % 100 == 0)
            {
                RefreshStatusAsync();
            }
        }

        private void OnResetTabClick(object sender, EventArgs e)
        {
            ResetCurrentTab();
        }

        private void OnResetClick(object sender, EventArgs e)
        {
            ResetAll();
        }

        private void OnApplyClick(object sender, EventArgs e)
        {
            PushAllAsync(false);
        }

        private void OnSaveClick(object sender, EventArgs e)
        {
            try
            {
                SaveToDisk();
                ShowBanner("✓ 已应用并保存到配置", true);
            }
            catch (Exception ex)
            {
                ShowBanner("⚠ 保存失败：" + ex.Message, false);
                return;
            }
            PushAllAsync(true);
        }

        private void OnCloseClick(object sender, EventArgs e)
        {
            Close();
        }

        private void ResetAll()
        {
            _touched.Clear();
            for (int i = 0; i < _options.Count; i++)
            {
                OptionDef optionDef = _options[i];
                string text;
                if (!_defaults.TryGetValue(optionDef.Key, out text))
                {
                    text = optionDef.DefaultValue;
                }
                _values[optionDef.Key] = text;
                OptionRow optionRow;
                if (_rows.TryGetValue(optionDef.Key, out optionRow))
                {
                    optionRow.SetValue(text);
                }
            }
            bool saved = false;
            try
            {
                Directory.CreateDirectory(_configDir);
                string overridesPath = OverridesPath;
                if (File.Exists(overridesPath))
                {
                    File.Delete(overridesPath);
                }
                StringBuilder builder = new StringBuilder();
                builder.AppendLine("# LiquidGlass-MPV Advanced Overrides (Auto-generated by lg-settings.exe)");
                builder.AppendLine("# Cleared " + DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss", CultureInfo.InvariantCulture) + " — mpv falls back to its built-in defaults.");
                AtomicWriteUtf8(overridesPath, builder.ToString());
                SaveUiPreferences();
                saved = true;
                ShowBanner("✓ 已恢复全部默认并清空覆盖文件", true);
            }
            catch (Exception ex)
            {
                ShowBanner("⚠ 重置失败：" + ex.Message, false);
            }
            RenderContent();
            if (_livePreview && !_screenshotMode)
            {
                PushAllAsync(saved);
            }
        }

        private void ResetCurrentTab()
        {
            string currentTab = _currentTab;
            string categoryTitle = CategoryTitle(currentTab);
            List<OptionDef> list = new List<OptionDef>();
            for (int i = 0; i < _options.Count; i++)
            {
                if (string.Equals(_options[i].Category, currentTab, StringComparison.Ordinal))
                {
                    list.Add(_options[i]);
                }
            }
            if (list.Count == 0)
            {
                ShowBanner("⚠ 「" + categoryTitle + "」没有可配置的选项", false);
                return;
            }
            for (int j = 0; j < list.Count; j++)
            {
                OptionDef optionDef = list[j];
                string text;
                if (!_defaults.TryGetValue(optionDef.Key, out text))
                {
                    text = optionDef.DefaultValue;
                }
                _values[optionDef.Key] = text;
                _touched.Remove(optionDef.Key);
                OptionRow optionRow;
                if (_rows.TryGetValue(optionDef.Key, out optionRow))
                {
                    optionRow.SetValue(text);
                }
            }
            bool flag = _livePreview && _online && _ipc != null && !_screenshotMode;
            if (flag)
            {
                for (int k = 0; k < list.Count; k++)
                {
                    OptionDef optionDef2 = list[k];
                    if (!optionDef2.Virtual)
                    {
                        string text2;
                        if (!_values.TryGetValue(optionDef2.Key, out text2))
                        {
                            text2 = optionDef2.DefaultValue;
                        }
                        PushOne(optionDef2.Key, text2, optionDef2.UiPref);
                    }
                }
                try
                {
                    lock (_ipcGate)
                    {
                        if (_ipc != null)
                        {
                            _ipc.SetProperty("cursor-autohide", CursorAutohideMs(_values));
                        }
                    }
                }
                catch (Exception)
                {
                }
            }
            bool wroteOverrides = false;
            bool wroteUiPrefs = false;
            try
            {
                if (File.Exists(OverridesPath))
                {
                    WriteOverridesFile();
                    wroteOverrides = true;
                }
                if (File.Exists(UiPrefsPath))
                {
                    SaveUiPreferences();
                    wroteUiPrefs = true;
                }
            }
            catch (Exception ex)
            {
                ShowBanner("⚠ 重置「" + categoryTitle + "」写盘失败：" + ex.Message, false);
                FlashStatus("⚠ 重置「" + categoryTitle + "」写盘失败", false);
                RenderContent();
                return;
            }
            RenderContent();
            string text3 = "已重置「" + categoryTitle + "」为默认设置";
            if (wroteOverrides && wroteUiPrefs)
            {
                text3 = text3 + " · 已同步两个配置文件";
            }
            else if (wroteOverrides)
            {
                text3 = text3 + " · 已同步 advanced_overrides.conf";
            }
            else if (wroteUiPrefs)
            {
                text3 = text3 + " · 已同步 lg_ui_prefs.json";
            }
            if (_searchField != null && _searchField.Box.Text.Trim().Length > 0)
            {
                text3 = text3 + "（搜索视图下仅影响「" + categoryTitle + "」分类）";
            }
            ShowBanner("✓ " + text3, true);
            FlashStatus("↺ " + text3, true);
        }

        internal bool CaptureTo(string path)
        {
            try
            {
                string directoryName = Path.GetDirectoryName(path);
                if (directoryName != null && directoryName.Length > 0)
                {
                    Directory.CreateDirectory(directoryName);
                }
                for (int i = 0; i < 5; i++)
                {
                    Application.DoEvents();
                    Thread.Sleep(80);
                }
                using (Bitmap bitmap = new Bitmap(Math.Max(1, Width), Math.Max(1, Height)))
                {
                    DrawToBitmap(bitmap, new Rectangle(0, 0, Width, Height));
                    bitmap.Save(path, ImageFormat.Png);
                }
                FileInfo fileInfo = new FileInfo(path);
                if (fileInfo.Exists && fileInfo.Length > 20000L)
                {
                    return true;
                }
                using (Bitmap bitmap2 = new Bitmap(Math.Max(1, Width), Math.Max(1, Height)))
                {
                    using (Graphics graphics = Graphics.FromImage(bitmap2))
                    {
                        graphics.CopyFromScreen(Left, Top, 0, 0, new Size(Math.Max(1, Width), Math.Max(1, Height)));
                    }
                    bitmap2.Save(path, ImageFormat.Png);
                }
                return File.Exists(path);
            }
            catch (Exception)
            {
                return false;
            }
        }
    }

    internal static class Program
    {
        private const string MutexName = "Local\\LiquidGlassMPV_SettingsWindow_V1";
        private const string ParentPidOption = "--parent-pid";

        [STAThread]
        internal static int Main(string[] args)
        {
            NativeMethods.EnableDpiAwareness();
            Ui.Scale = DetectScale();
            Typ.Init();
            Application.EnableVisualStyles();
            Application.SetCompatibleTextRenderingDefault(false);

            string pipePath = "";
            string iconPath = "";
            string configDir = DefaultConfigDir();
            string tab = "video";
            string screenshotPath = "";
            bool screenshotMode = false;
            int parentPid = 0;

            for (int i = 0; i < args.Length; i++)
            {
                string arg = args[i];
                if (arg == null)
                {
                    continue;
                }
                if (string.Equals(arg, "--pipe", StringComparison.OrdinalIgnoreCase))
                {
                    pipePath = NextValue(args, ref i);
                }
                else if (string.Equals(arg, "--config-dir", StringComparison.OrdinalIgnoreCase))
                {
                    string value = NextValue(args, ref i);
                    if (value.Length > 0)
                    {
                        configDir = value;
                    }
                }
                else if (string.Equals(arg, "--tab", StringComparison.OrdinalIgnoreCase))
                {
                    string value = NextValue(args, ref i);
                    if (value.Length > 0)
                    {
                        tab = value;
                    }
                }
                else if (string.Equals(arg, "--icon", StringComparison.OrdinalIgnoreCase))
                {
                    iconPath = NextValue(args, ref i);
                }
                else if (string.Equals(arg, "--test-screenshot", StringComparison.OrdinalIgnoreCase)
                    || string.Equals(arg, "--screenshot", StringComparison.OrdinalIgnoreCase))
                {
                    screenshotMode = true;
                    screenshotPath = NextValue(args, ref i);
                }
                else if (string.Equals(arg, ParentPidOption, StringComparison.OrdinalIgnoreCase))
                {
                    if (i + 1 < args.Length && args[i + 1] != null
                        && !args[i + 1].StartsWith("--", StringComparison.Ordinal))
                    {
                        int parsedPid;
                        if (TryParseParentPid(NextValue(args, ref i), out parsedPid))
                        {
                            parentPid = parsedPid;
                        }
                    }
                }
                else if (arg.StartsWith(ParentPidOption + "=", StringComparison.OrdinalIgnoreCase))
                {
                    int parsedPid;
                    if (TryParseParentPid(arg.Substring(ParentPidOption.Length + 1), out parsedPid))
                    {
                        parentPid = parsedPid;
                    }
                }
            }

            if (screenshotMode && screenshotPath.Length == 0)
            {
                screenshotPath = Path.Combine(Path.GetTempPath(), "lg_settings_preview.png");
            }

            if (screenshotMode)
            {
                return RunScreenshotMode(configDir, pipePath, iconPath, tab, screenshotPath);
            }

            bool createdNew = false;
            string scopedMutexName = MutexName + "_" + SettingsForm.ConfigDirHash(configDir);
            Mutex mutex = new Mutex(true, scopedMutexName, out createdNew);
            if (!createdNew)
            {
                HandoffToRunningInstance(tab, configDir);
                try
                {
                    mutex.Dispose();
                }
                catch (Exception)
                {
                }
                return 0;
            }

            try
            {
                using (SettingsForm form = new SettingsForm(configDir, pipePath, iconPath, tab, false, "", parentPid))
                {
                    Application.Run(form);
                }
            }
            finally
            {
                try
                {
                    mutex.ReleaseMutex();
                }
                catch (Exception)
                {
                }
                try
                {
                    mutex.Dispose();
                }
                catch (Exception)
                {
                }
            }
            return 0;
        }

        private static int RunScreenshotMode(string configDir, string pipePath, string iconPath, string tab, string screenshotPath)
        {
            PrepareConsole();
            int exitCode = 0;
            try
            {
                using (SettingsForm form = new SettingsForm(configDir, pipePath, iconPath, tab, true, screenshotPath, 0))
                {
                    form.Show();
                    Application.DoEvents();
                    form.RunLiveProbeSync();
                    form.RenderContent();
                    form.Refresh();
                    Application.DoEvents();

                    bool captured = form.CaptureTo(screenshotPath);
                    long length = 0L;
                    try
                    {
                        FileInfo info = new FileInfo(screenshotPath);
                        if (info.Exists)
                        {
                            length = info.Length;
                        }
                    }
                    catch (Exception)
                    {
                    }

                    if (captured && length > 0x5000L)
                    {
                        WriteStdout("SETTINGS_UI_OK");
                        WriteStdout("SETTINGS_UI_SCREENSHOT=" + screenshotPath);
                        WriteStdout("SETTINGS_UI_SCREENSHOT_BYTES=" + length.ToString(CultureInfo.InvariantCulture));
                        exitCode = 0;
                    }
                    else
                    {
                        WriteStdout("SETTINGS_UI_FAILED");
                        WriteStdout("SETTINGS_UI_SCREENSHOT_BYTES=" + length.ToString(CultureInfo.InvariantCulture));
                        exitCode = 2;
                    }
                    form.Close();
                }
            }
            catch (Exception ex)
            {
                WriteStdout("SETTINGS_UI_FAILED");
                WriteStdout("SETTINGS_UI_ERROR=" + ex.GetType().Name + ": " + ex.Message);
                exitCode = 3;
            }
            WriteSelfTestLog(exitCode, screenshotPath);
            return exitCode;
        }

        private static void HandoffToRunningInstance(string tab, string configDir)
        {
            try
            {
                string normalizedTab = SettingsForm.NormalizeTab(tab);
                File.WriteAllText(SettingsForm.SwitchFilePath(configDir), normalizedTab, new UTF8Encoding(false));
            }
            catch (Exception)
            {
            }

            try
            {
                IntPtr hwnd = NativeMethods.FindWindow(null, "MPV 高级设置");
                if (hwnd != IntPtr.Zero)
                {
                    NativeMethods.ShowWindow(hwnd, 9);
                    NativeMethods.SetForegroundWindow(hwnd);
                }
            }
            catch (Exception)
            {
            }
        }

        private static string NextValue(string[] args, ref int index)
        {
            if (index + 1 >= args.Length)
            {
                return "";
            }
            index++;
            return args[index];
        }

        private static bool TryParseParentPid(string value, out int parentPid)
        {
            parentPid = 0;
            int parsed;
            if (string.IsNullOrEmpty(value)
                || !int.TryParse(value, NumberStyles.Integer, CultureInfo.InvariantCulture, out parsed)
                || parsed <= 0)
            {
                return false;
            }
            parentPid = parsed;
            return true;
        }

        private static string DefaultConfigDir()
        {
            try
            {
                string baseDir = AppDomain.CurrentDomain.BaseDirectory;
                string parent = Path.GetFullPath(Path.Combine(baseDir, ".."));
                if (File.Exists(Path.Combine(parent, "mpv.conf")))
                {
                    return parent;
                }
                string grandParent = Path.GetFullPath(Path.Combine(baseDir, "..", ".."));
                if (File.Exists(Path.Combine(grandParent, "mpv.conf")))
                {
                    return grandParent;
                }
                if (Directory.Exists(parent))
                {
                    return parent;
                }
            }
            catch (Exception)
            {
            }
            try
            {
                return Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "mpv");
            }
            catch (Exception)
            {
            }
            return Path.GetTempPath();
        }

        private static float DetectScale()
        {
            try
            {
                using (Graphics g = Graphics.FromHwnd(IntPtr.Zero))
                {
                    float dpi = g.DpiX;
                    if (dpi < 72f)
                    {
                        dpi = 96f;
                    }
                    return dpi / 96f;
                }
            }
            catch (Exception)
            {
                return 1f;
            }
        }

        private static void PrepareConsole()
        {
            try
            {
                if (Console.IsOutputRedirected)
                {
                    return;
                }
                NativeMethods.AttachConsole(-1);
            }
            catch (Exception)
            {
            }
        }

        private static void WriteStdout(string message)
        {
            try
            {
                Console.Out.WriteLine(message);
                Console.Out.Flush();
            }
            catch (Exception)
            {
            }
        }

        private static void WriteSelfTestLog(int exitCode, string screenshotPath)
        {
            try
            {
                string logPath = Path.Combine(Path.GetTempPath(), "lg_settings_selftest.log");
                StringBuilder sb = new StringBuilder();
                sb.AppendLine("exit_code=" + exitCode.ToString(CultureInfo.InvariantCulture));
                sb.AppendLine("screenshot=" + screenshotPath);
                sb.AppendLine("tab_ok=" + (exitCode != 0 ? "no" : "yes"));
                File.WriteAllText(logPath, sb.ToString(), new UTF8Encoding(false));
            }
            catch (Exception)
            {
            }
        }
    }
}
