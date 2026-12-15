using System;
using System.Collections;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.IO;
using System.Net;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Web.Script.Serialization;
using System.Windows.Forms;

// 哔哩哔哩原生登录窗口：
//   1) 默认 Tab：哔哩哔哩 App 扫码登录（官方 passport.bilibili.com QR API，全本地 QR 编码，直连不走代理）
//   2) 兜底 Tab：手动粘贴 Cookie / SESSDATA
//   3) 结果写为 UTF-8 无 BOM JSON 至 --out <path>，由 bili_auth.lua 读取并 DPAPI 加密落盘。
//   4) 支持 --self-test 与 --self-test-png <path> 用于离线自检与解码核验。

internal static class QrEncoder
{
    private struct VersionSpec
    {
        public int DataCodewords;
        public int EcPerBlock;
        public int Group1Blocks;
        public int Group1Data;
        public int Group2Blocks;
        public int Group2Data;
        public int[] AlignCenters;
    }

    // ISO/IEC 18004:2015 Version 1..10, ECC Level L
    private static readonly VersionSpec[] SpecsL = new VersionSpec[]
    {
        default(VersionSpec), // 0 unused
        new VersionSpec { DataCodewords = 19,  EcPerBlock = 7,  Group1Blocks = 1, Group1Data = 19,  Group2Blocks = 0, Group2Data = 0,  AlignCenters = new int[0] },
        new VersionSpec { DataCodewords = 34,  EcPerBlock = 10, Group1Blocks = 1, Group1Data = 34,  Group2Blocks = 0, Group2Data = 0,  AlignCenters = new[] { 6, 18 } },
        new VersionSpec { DataCodewords = 55,  EcPerBlock = 15, Group1Blocks = 1, Group1Data = 55,  Group2Blocks = 0, Group2Data = 0,  AlignCenters = new[] { 6, 22 } },
        new VersionSpec { DataCodewords = 80,  EcPerBlock = 20, Group1Blocks = 1, Group1Data = 80,  Group2Blocks = 0, Group2Data = 0,  AlignCenters = new[] { 6, 26 } },
        new VersionSpec { DataCodewords = 108, EcPerBlock = 26, Group1Blocks = 1, Group1Data = 108, Group2Blocks = 0, Group2Data = 0,  AlignCenters = new[] { 6, 30 } },
        new VersionSpec { DataCodewords = 136, EcPerBlock = 18, Group1Blocks = 2, Group1Data = 68,  Group2Blocks = 0, Group2Data = 0,  AlignCenters = new[] { 6, 34 } },
        new VersionSpec { DataCodewords = 156, EcPerBlock = 20, Group1Blocks = 2, Group1Data = 78,  Group2Blocks = 0, Group2Data = 0,  AlignCenters = new[] { 6, 22, 38 } },
        new VersionSpec { DataCodewords = 194, EcPerBlock = 24, Group1Blocks = 2, Group1Data = 97,  Group2Blocks = 0, Group2Data = 0,  AlignCenters = new[] { 6, 24, 42 } },
        new VersionSpec { DataCodewords = 232, EcPerBlock = 30, Group1Blocks = 2, Group1Data = 116, Group2Blocks = 0, Group2Data = 0,  AlignCenters = new[] { 6, 26, 46 } },
        new VersionSpec { DataCodewords = 274, EcPerBlock = 18, Group1Blocks = 2, Group1Data = 68,  Group2Blocks = 2, Group2Data = 69, AlignCenters = new[] { 6, 28, 50 } },
    };

    // ISO/IEC 18004:2015 Version 1..10, ECC Level M
    private static readonly VersionSpec[] SpecsM = new VersionSpec[]
    {
        default(VersionSpec),
        new VersionSpec { DataCodewords = 16,  EcPerBlock = 10, Group1Blocks = 1, Group1Data = 16,  Group2Blocks = 0, Group2Data = 0,  AlignCenters = new int[0] },
        new VersionSpec { DataCodewords = 28,  EcPerBlock = 16, Group1Blocks = 1, Group1Data = 28,  Group2Blocks = 0, Group2Data = 0,  AlignCenters = new[] { 6, 18 } },
        new VersionSpec { DataCodewords = 44,  EcPerBlock = 26, Group1Blocks = 1, Group1Data = 44,  Group2Blocks = 0, Group2Data = 0,  AlignCenters = new[] { 6, 22 } },
        new VersionSpec { DataCodewords = 64,  EcPerBlock = 18, Group1Blocks = 2, Group1Data = 32,  Group2Blocks = 0, Group2Data = 0,  AlignCenters = new[] { 6, 26 } },
        new VersionSpec { DataCodewords = 86,  EcPerBlock = 24, Group1Blocks = 2, Group1Data = 43,  Group2Blocks = 0, Group2Data = 0,  AlignCenters = new[] { 6, 30 } },
        new VersionSpec { DataCodewords = 108, EcPerBlock = 16, Group1Blocks = 4, Group1Data = 27,  Group2Blocks = 0, Group2Data = 0,  AlignCenters = new[] { 6, 34 } },
        new VersionSpec { DataCodewords = 124, EcPerBlock = 18, Group1Blocks = 4, Group1Data = 31,  Group2Blocks = 0, Group2Data = 0,  AlignCenters = new[] { 6, 22, 38 } },
        new VersionSpec { DataCodewords = 154, EcPerBlock = 22, Group1Blocks = 2, Group1Data = 38,  Group2Blocks = 2, Group2Data = 39, AlignCenters = new[] { 6, 24, 42 } },
        new VersionSpec { DataCodewords = 182, EcPerBlock = 22, Group1Blocks = 3, Group1Data = 36,  Group2Blocks = 2, Group2Data = 37, AlignCenters = new[] { 6, 26, 46 } },
        new VersionSpec { DataCodewords = 216, EcPerBlock = 26, Group1Blocks = 4, Group1Data = 43,  Group2Blocks = 1, Group2Data = 44, AlignCenters = new[] { 6, 28, 50 } },
    };

    private static readonly int[] RemainderBits = { 0, 0, 7, 7, 7, 7, 7, 0, 0, 0, 0 };

    private static readonly int[] GfExp = new int[512];
    private static readonly int[] GfLog = new int[256];

    static QrEncoder()
    {
        int x = 1;
        for (int i = 0; i < 255; i++)
        {
            GfExp[i] = x;
            GfExp[i + 255] = x;
            GfLog[x] = i;
            x <<= 1;
            if ((x & 0x100) != 0) x ^= 0x11d;
        }
    }

    private static int GfMul(int a, int b)
    {
        if (a == 0 || b == 0) return 0;
        return GfExp[GfLog[a] + GfLog[b]];
    }

    private static byte[] RsGeneratorPoly(int degree)
    {
        byte[] gen = new byte[] { 1 };
        for (int i = 0; i < degree; i++)
        {
            byte[] next = new byte[gen.Length + 1];
            int factor = GfExp[i];
            for (int j = 0; j < gen.Length; j++)
            {
                next[j] ^= gen[j];
                next[j + 1] ^= (byte)GfMul(gen[j], factor);
            }
            gen = next;
        }
        return gen;
    }

    private static byte[] RsComputeRemainder(byte[] data, int ecLen)
    {
        byte[] gen = RsGeneratorPoly(ecLen);
        byte[] res = new byte[ecLen];
        foreach (byte b in data)
        {
            int factor = b ^ res[0];
            Array.Copy(res, 1, res, 0, ecLen - 1);
            res[ecLen - 1] = 0;
            for (int j = 0; j < ecLen; j++)
            {
                res[j] ^= (byte)GfMul(gen[j + 1], factor);
            }
        }
        return res;
    }

    private static void AppendBits(List<bool> bits, int val, int len)
    {
        for (int i = len - 1; i >= 0; i--)
        {
            bits.Add(((val >> i) & 1) != 0);
        }
    }

    public static bool[,] Encode(string text, bool eccMedium, out int versionOut)
    {
        byte[] payload = Encoding.UTF8.GetBytes(text ?? "");
        VersionSpec[] table = eccMedium ? SpecsM : SpecsL;
        int version = 0;
        for (int v = 1; v <= 10; v++)
        {
            int headerBits = (v <= 9) ? (4 + 8) : (4 + 16);
            int availBits = table[v].DataCodewords * 8;
            if (headerBits + payload.Length * 8 <= availBits)
            {
                version = v;
                break;
            }
        }
        if (version == 0)
        {
            throw new InvalidOperationException("QR payload exceeds Version 10 capacity: " + payload.Length);
        }
        versionOut = version;
        VersionSpec spec = table[version];

        // Byte mode bit stream
        var bits = new List<bool>(spec.DataCodewords * 8);
        AppendBits(bits, 0x4, 4);
        AppendBits(bits, payload.Length, version <= 9 ? 8 : 16);
        foreach (byte b in payload) AppendBits(bits, b, 8);

        int maxBits = spec.DataCodewords * 8;
        int term = Math.Min(4, maxBits - bits.Count);
        AppendBits(bits, 0, term);
        while (bits.Count % 8 != 0) bits.Add(false);

        int padIdx = 0;
        while (bits.Count < maxBits)
        {
            AppendBits(bits, (padIdx % 2 == 0) ? 0xEC : 0x11, 8);
            padIdx++;
        }

        byte[] dataBytes = new byte[spec.DataCodewords];
        for (int i = 0; i < spec.DataCodewords; i++)
        {
            int v = 0;
            for (int b = 0; b < 8; b++)
            {
                if (bits[i * 8 + b]) v |= (1 << (7 - b));
            }
            dataBytes[i] = (byte)v;
        }

        // Split blocks + compute RS EC + interleave
        int totalBlocks = spec.Group1Blocks + spec.Group2Blocks;
        byte[][] dataBlocks = new byte[totalBlocks][];
        byte[][] ecBlocks = new byte[totalBlocks][];
        int offset = 0;
        for (int i = 0; i < totalBlocks; i++)
        {
            int len = (i < spec.Group1Blocks) ? spec.Group1Data : spec.Group2Data;
            dataBlocks[i] = new byte[len];
            Array.Copy(dataBytes, offset, dataBlocks[i], 0, len);
            offset += len;
            ecBlocks[i] = RsComputeRemainder(dataBlocks[i], spec.EcPerBlock);
        }

        var codewords = new List<byte>(spec.DataCodewords + totalBlocks * spec.EcPerBlock);
        int maxDataLen = Math.Max(spec.Group1Data, spec.Group2Data);
        for (int col = 0; col < maxDataLen; col++)
        {
            for (int b = 0; b < totalBlocks; b++)
            {
                if (col < dataBlocks[b].Length) codewords.Add(dataBlocks[b][col]);
            }
        }
        for (int col = 0; col < spec.EcPerBlock; col++)
        {
            for (int b = 0; b < totalBlocks; b++)
            {
                codewords.Add(ecBlocks[b][col]);
            }
        }

        var allBits = new List<bool>(codewords.Count * 8 + RemainderBits[version]);
        foreach (byte cw in codewords) AppendBits(allBits, cw, 8);
        for (int i = 0; i < RemainderBits[version]; i++) allBits.Add(false);

        int size = 17 + version * 4;
        bool[,] modules = new bool[size, size];
        bool[,] isFunc = new bool[size, size];

        DrawFinder(modules, isFunc, size, 0, 0);
        DrawFinder(modules, isFunc, size, size - 7, 0);
        DrawFinder(modules, isFunc, size, 0, size - 7);
        DrawAlignmentPatterns(modules, isFunc, spec.AlignCenters);
        DrawTimingAndDarkModule(modules, isFunc, size, version);
        ReserveFormatAndVersion(isFunc, size, version);

        // Zigzag data placement
        int bitIdx = 0;
        for (int right = size - 1; right >= 1; right -= 2)
        {
            if (right == 6) right = 5;
            for (int vert = 0; vert < size; vert++)
            {
                for (int j = 0; j < 2; j++)
                {
                    int x = right - j;
                    bool upward = ((right + 1) & 2) == 0;
                    int y = upward ? (size - 1 - vert) : vert;
                    if (!isFunc[y, x] && bitIdx < allBits.Count)
                    {
                        modules[y, x] = allBits[bitIdx++];
                    }
                }
            }
        }

        // Mask selection 0..7
        int bestMask = 0;
        int bestPenalty = int.MaxValue;
        bool[,] bestGrid = null;
        int eccBits = eccMedium ? 0 : 1; // M=00, L=01

        for (int mask = 0; mask < 8; mask++)
        {
            bool[,] trial = (bool[,])modules.Clone();
            ApplyMask(trial, isFunc, size, mask);
            DrawFormatBits(trial, size, eccBits, mask);
            if (version >= 7) DrawVersionBits(trial, size, version);
            int pen = ComputePenalty(trial, size);
            if (pen < bestPenalty)
            {
                bestPenalty = pen;
                bestMask = mask;
                bestGrid = trial;
            }
        }
        return bestGrid;
    }

    private static void SetFunc(bool[,] mod, bool[,] func, int y, int x, bool dark)
    {
        mod[y, x] = dark;
        func[y, x] = true;
    }

    private static void DrawFinder(bool[,] mod, bool[,] func, int size, int top, int left)
    {
        for (int dy = -1; dy <= 7; dy++)
        {
            for (int dx = -1; dx <= 7; dx++)
            {
                int y = top + dy, x = left + dx;
                if (y < 0 || y >= size || x < 0 || x >= size) continue;
                bool dark = (dy >= 0 && dy <= 6 && dx >= 0 && dx <= 6) &&
                    (dy == 0 || dy == 6 || dx == 0 || dx == 6 || (dy >= 2 && dy <= 4 && dx >= 2 && dx <= 4));
                SetFunc(mod, func, y, x, dark);
            }
        }
    }

    private static void DrawAlignmentPatterns(bool[,] mod, bool[,] func, int[] centers)
    {
        if (centers == null || centers.Length == 0) return;
        for (int i = 0; i < centers.Length; i++)
        {
            for (int j = 0; j < centers.Length; j++)
            {
                int cy = centers[i], cx = centers[j];
                if (func[cy, cx]) continue; // skip overlap with finders
                for (int dy = -2; dy <= 2; dy++)
                {
                    for (int dx = -2; dx <= 2; dx++)
                    {
                        bool dark = Math.Max(Math.Abs(dy), Math.Abs(dx)) != 1;
                        SetFunc(mod, func, cy + dy, cx + dx, dark);
                    }
                }
            }
        }
    }

    private static void DrawTimingAndDarkModule(bool[,] mod, bool[,] func, int size, int version)
    {
        for (int i = 8; i < size - 8; i++)
        {
            bool dark = (i % 2 == 0);
            if (!func[6, i]) SetFunc(mod, func, 6, i, dark);
            if (!func[i, 6]) SetFunc(mod, func, i, 6, dark);
        }
        SetFunc(mod, func, 4 * version + 9, 8, true);
    }

    private static void ReserveFormatAndVersion(bool[,] func, int size, int version)
    {
        for (int i = 0; i <= 8; i++)
        {
            if (i != 6)
            {
                func[8, i] = true;
                func[i, 8] = true;
            }
        }
        for (int i = 0; i < 8; i++)
        {
            func[8, size - 1 - i] = true;
            if (i < 7) func[size - 1 - i, 8] = true;
        }
        if (version >= 7)
        {
            for (int i = 0; i < 6; i++)
            {
                for (int j = 0; j < 3; j++)
                {
                    func[i, size - 11 + j] = true;
                    func[size - 11 + j, i] = true;
                }
            }
        }
    }

    private static void ApplyMask(bool[,] mod, bool[,] func, int size, int mask)
    {
        for (int y = 0; y < size; y++)
        {
            for (int x = 0; x < size; x++)
            {
                if (func[y, x]) continue;
                bool inv;
                switch (mask)
                {
                    case 0: inv = ((y + x) % 2) == 0; break;
                    case 1: inv = (y % 2) == 0; break;
                    case 2: inv = (x % 3) == 0; break;
                    case 3: inv = ((y + x) % 3) == 0; break;
                    case 4: inv = (((y / 2) + (x / 3)) % 2) == 0; break;
                    case 5: inv = ((y * x) % 2 + (y * x) % 3) == 0; break;
                    case 6: inv = ((((y * x) % 2) + ((y * x) % 3)) % 2) == 0; break;
                    default: inv = ((((y + x) % 2) + ((y * x) % 3)) % 2) == 0; break;
                }
                if (inv) mod[y, x] = !mod[y, x];
            }
        }
    }

    private static void DrawFormatBits(bool[,] mod, int size, int eccBits, int mask)
    {
        int data = (eccBits << 3) | mask;
        int rem = data;
        for (int i = 0; i < 10; i++)
        {
            rem = (rem << 1) ^ (((rem >> 9) & 1) * 0x537);
        }
        int bits = ((data << 10) | rem) ^ 0x5412;

        for (int i = 0; i <= 5; i++) mod[i, 8] = ((bits >> i) & 1) != 0;
        mod[7, 8] = ((bits >> 6) & 1) != 0;
        mod[8, 8] = ((bits >> 7) & 1) != 0;
        mod[8, 7] = ((bits >> 8) & 1) != 0;
        for (int i = 9; i < 15; i++) mod[8, 14 - i] = ((bits >> i) & 1) != 0;

        for (int i = 0; i < 8; i++) mod[8, size - 1 - i] = ((bits >> i) & 1) != 0;
        for (int i = 8; i < 15; i++) mod[size - 15 + i, 8] = ((bits >> i) & 1) != 0;
    }

    private static void DrawVersionBits(bool[,] mod, int size, int version)
    {
        int rem = version;
        for (int i = 0; i < 12; i++)
        {
            rem = (rem << 1) ^ (((rem >> 11) & 1) * 0x1F25);
        }
        int bits = (version << 12) | rem;
        for (int i = 0; i < 18; i++)
        {
            bool dark = ((bits >> i) & 1) != 0;
            int a = size - 11 + (i % 3);
            int b = i / 3;
            mod[b, a] = dark;
            mod[a, b] = dark;
        }
    }

    private static int ComputePenalty(bool[,] mod, int size)
    {
        int pen = 0;
        // Rule 1: runs >= 5
        for (int r = 0; r < size; r++)
        {
            int runH = 1, runV = 1;
            for (int c = 1; c < size; c++)
            {
                if (mod[r, c] == mod[r, c - 1]) runH++;
                else { if (runH >= 5) pen += 3 + (runH - 5); runH = 1; }

                if (mod[c, r] == mod[c - 1, r]) runV++;
                else { if (runV >= 5) pen += 3 + (runV - 5); runV = 1; }
            }
            if (runH >= 5) pen += 3 + (runH - 5);
            if (runV >= 5) pen += 3 + (runV - 5);
        }
        // Rule 2: 2x2 blocks
        for (int r = 0; r < size - 1; r++)
        {
            for (int c = 0; c < size - 1; c++)
            {
                bool v = mod[r, c];
                if (mod[r, c + 1] == v && mod[r + 1, c] == v && mod[r + 1, c + 1] == v) pen += 3;
            }
        }
        // Rule 3: finder-like 1:1:3:1:1 with 4 light
        for (int r = 0; r < size; r++)
        {
            for (int c = 0; c <= size - 11; c++)
            {
                if (MatchesPattern(mod, r, c, true) || MatchesPattern(mod, c, r, false)) pen += 40;
            }
        }
        // Rule 4: dark ratio
        int dark = 0;
        for (int r = 0; r < size; r++)
            for (int c = 0; c < size; c++)
                if (mod[r, c]) dark++;
        int pct = (dark * 100) / (size * size);
        int k = Math.Abs(pct - 50) / 5;
        pen += k * 10;
        return pen;
    }

    private static bool MatchesPattern(bool[,] mod, int r, int c, bool horiz)
    {
        bool[] pat1 = { true, false, true, true, true, false, true, false, false, false, false };
        bool[] pat2 = { false, false, false, false, true, false, true, true, true, false, true };
        bool m1 = true, m2 = true;
        for (int i = 0; i < 11; i++)
        {
            bool v = horiz ? mod[r, c + i] : mod[r + i, c];
            if (v != pat1[i]) m1 = false;
            if (v != pat2[i]) m2 = false;
            if (!m1 && !m2) return false;
        }
        return true;
    }

    internal static bool[,] EncodeAuto(string text, out int versionOut)
    {
        try
        {
            return Encode(text, true, out versionOut);
        }
        catch (InvalidOperationException)
        {
            return Encode(text, false, out versionOut);
        }
    }

    internal static int ReadFormatTopLeft(bool[,] mod)
    {
        int v = 0;
        for (int i = 0; i <= 5; i++) if (mod[i, 8]) v |= (1 << i);
        if (mod[7, 8]) v |= (1 << 6);
        if (mod[8, 8]) v |= (1 << 7);
        if (mod[8, 7]) v |= (1 << 8);
        for (int i = 9; i < 15; i++) if (mod[8, 14 - i]) v |= (1 << i);
        return v;
    }

    internal static int ReadFormatSecondary(bool[,] mod)
    {
        int size = mod.GetLength(0);
        int v = 0;
        for (int i = 0; i < 8; i++) if (mod[8, size - 1 - i]) v |= (1 << i);
        for (int i = 8; i < 15; i++) if (mod[size - 15 + i, 8]) v |= (1 << i);
        return v;
    }

    private static bool[,] BuildFunctionMask(int size, int version, int[] alignCenters)
    {
        bool[,] dummy = new bool[size, size];
        bool[,] func = new bool[size, size];
        DrawFinder(dummy, func, size, 0, 0);
        DrawFinder(dummy, func, size, size - 7, 0);
        DrawFinder(dummy, func, size, 0, size - 7);
        DrawAlignmentPatterns(dummy, func, alignCenters);
        DrawTimingAndDarkModule(dummy, func, size, version);
        ReserveFormatAndVersion(func, size, version);
        return func;
    }

    private static int ReadBits(byte[] data, ref int bitPos, int count)
    {
        int v = 0;
        for (int i = 0; i < count; i++)
        {
            int byteIdx = bitPos >> 3;
            int bitInByte = 7 - (bitPos & 7);
            if (byteIdx >= data.Length)
            {
                throw new InvalidOperationException("QR bitstream truncated");
            }
            v = (v << 1) | ((data[byteIdx] >> bitInByte) & 1);
            bitPos++;
        }
        return v;
    }

    // 反向解码器：读取格式位 -> 去掩码 -> zigzag 读码字 -> 解交织 -> 跳过 EC -> Byte mode
    public static string Decode(bool[,] grid)
    {
        if (grid == null) throw new ArgumentNullException("grid");
        int size = grid.GetLength(0);
        if (size != grid.GetLength(1)) throw new InvalidOperationException("QR grid is not square");
        if (size < 21 || (size - 17) % 4 != 0) throw new InvalidOperationException("QR size invalid: " + size);
        int version = (size - 17) / 4;
        if (version < 1 || version > 10) throw new InvalidOperationException("QR version unsupported: " + version);

        int fmt = ReadFormatTopLeft(grid);
        int fmtOther = ReadFormatSecondary(grid);
        if (fmt != fmtOther) throw new InvalidOperationException("QR format copies mismatch");

        int fmtData = (fmt ^ 0x5412) >> 10;
        int eccBits = (fmtData >> 3) & 3;
        int mask = fmtData & 7;

        int rem = fmtData;
        for (int i = 0; i < 10; i++)
        {
            rem = (rem << 1) ^ (((rem >> 9) & 1) * 0x537);
        }
        int expectFmt = ((fmtData << 10) | rem) ^ 0x5412;
        if (expectFmt != fmt) throw new InvalidOperationException("QR format BCH invalid");

        VersionSpec[] table;
        if (eccBits == 0) table = SpecsM;
        else if (eccBits == 1) table = SpecsL;
        else throw new InvalidOperationException("QR ECC level unsupported: " + eccBits);
        VersionSpec spec = table[version];
        if (spec.DataCodewords == 0) throw new InvalidOperationException("QR version spec missing");

        bool[,] func = BuildFunctionMask(size, version, spec.AlignCenters);
        bool[,] work = (bool[,])grid.Clone();
        ApplyMask(work, func, size, mask);

        var bits = new List<bool>();
        for (int right = size - 1; right >= 1; right -= 2)
        {
            if (right == 6) right = 5;
            for (int vert = 0; vert < size; vert++)
            {
                for (int j = 0; j < 2; j++)
                {
                    int x = right - j;
                    bool upward = ((right + 1) & 2) == 0;
                    int y = upward ? (size - 1 - vert) : vert;
                    if (!func[y, x]) bits.Add(work[y, x]);
                }
            }
        }

        int totalBlocks = spec.Group1Blocks + spec.Group2Blocks;
        int totalCodewords = spec.DataCodewords + totalBlocks * spec.EcPerBlock;
        if (bits.Count < totalCodewords * 8)
        {
            throw new InvalidOperationException("QR data bits insufficient");
        }
        byte[] codewords = new byte[totalCodewords];
        for (int i = 0; i < totalCodewords; i++)
        {
            int val = 0;
            for (int b = 0; b < 8; b++)
            {
                if (bits[i * 8 + b]) val |= (1 << (7 - b));
            }
            codewords[i] = (byte)val;
        }

        int[] blockLen = new int[totalBlocks];
        byte[][] dataBlocks = new byte[totalBlocks][];
        for (int b = 0; b < totalBlocks; b++)
        {
            blockLen[b] = (b < spec.Group1Blocks) ? spec.Group1Data : spec.Group2Data;
            dataBlocks[b] = new byte[blockLen[b]];
        }
        int idx = 0;
        int maxDataLen = Math.Max(spec.Group1Data, spec.Group2Data);
        for (int col = 0; col < maxDataLen; col++)
        {
            for (int b = 0; b < totalBlocks; b++)
            {
                if (col < blockLen[b])
                {
                    dataBlocks[b][col] = codewords[idx++];
                }
            }
        }

        byte[] dataBytes = new byte[spec.DataCodewords];
        int offset = 0;
        for (int b = 0; b < totalBlocks; b++)
        {
            Array.Copy(dataBlocks[b], 0, dataBytes, offset, dataBlocks[b].Length);
            offset += dataBlocks[b].Length;
        }

        int bitPos = 0;
        int mode = ReadBits(dataBytes, ref bitPos, 4);
        if (mode != 4) throw new InvalidOperationException("QR mode not Byte: " + mode);
        int lenBits = (version <= 9) ? 8 : 16;
        int len = ReadBits(dataBytes, ref bitPos, lenBits);
        if (len < 0 || bitPos + len * 8 > dataBytes.Length * 8)
        {
            throw new InvalidOperationException("QR payload length invalid: " + len);
        }
        byte[] payload = new byte[len];
        for (int i = 0; i < len; i++)
        {
            payload[i] = (byte)ReadBits(dataBytes, ref bitPos, 8);
        }
        return Encoding.UTF8.GetString(payload);
    }

    public static Bitmap RenderBitmap(string text, int scale, int quiet)
    {
        int ver;
        bool[,] grid = EncodeAuto(text, out ver);
        int n = grid.GetLength(0);
        int total = (n + quiet * 2) * scale;
        var bmp = new Bitmap(total, total, PixelFormat.Format24bppRgb);
        using (Graphics g = Graphics.FromImage(bmp))
        {
            g.Clear(Color.White);
            using (var br = new SolidBrush(Color.Black))
            {
                for (int y = 0; y < n; y++)
                {
                    for (int x = 0; x < n; x++)
                    {
                        if (grid[y, x])
                        {
                            g.FillRectangle(br, (x + quiet) * scale, (y + quiet) * scale, scale, scale);
                        }
                    }
                }
            }
        }
        return bmp;
    }
}

internal static class CookieExtractor
{
    private static readonly string[] ExtractOrder =
    {
        "SESSDATA", "bili_jct", "DedeUserID", "DedeUserID__ckMd5", "sid",
        "buvid3", "buvid4", "b_nut", "bili_ticket"
    };

    internal static readonly string[] FormOrder =
    {
        "SESSDATA", "bili_jct", "DedeUserID", "DedeUserID__ckMd5", "sid",
        "buvid3", "buvid4", "b_nut"
    };

    private static readonly string[] KnownKeys =
    {
        "SESSDATA", "bili_jct", "DedeUserID", "DedeUserID__ckMd5", "sid",
        "buvid3", "buvid4", "b_nut", "bili_ticket"
    };

    private static readonly HashSet<string> KnownSet = new HashSet<string>(KnownKeys, StringComparer.OrdinalIgnoreCase);

    internal static string CanonicalKey(string name)
    {
        if (string.IsNullOrEmpty(name)) return null;
        string n = name.Trim();
        if (!KnownSet.Contains(n)) return null;
        for (int i = 0; i < KnownKeys.Length; i++)
        {
            if (string.Equals(KnownKeys[i], n, StringComparison.OrdinalIgnoreCase)) return KnownKeys[i];
        }
        return null;
    }

    internal static bool TryParseSetCookie(string header, out string name, out string value)
    {
        name = "";
        value = "";
        if (string.IsNullOrEmpty(header)) return false;
        string first = header.Trim();
        if (first.StartsWith("Set-Cookie:", StringComparison.OrdinalIgnoreCase))
        {
            first = first.Substring("Set-Cookie:".Length);
        }
        int semi = first.IndexOf(';');
        if (semi >= 0) first = first.Substring(0, semi);
        int eq = first.IndexOf('=');
        if (eq <= 0) return false;
        name = first.Substring(0, eq).Trim();
        value = first.Substring(eq + 1).Trim();
        return name.Length > 0;
    }

    internal static bool IsDeletionCookie(string value, string fullHeader)
    {
        string v = CleanValue(value);
        if (v.Length == 0) return true;
        if (string.Equals(v, "deleted", StringComparison.OrdinalIgnoreCase)) return true;
        if (string.Equals(v, "null", StringComparison.OrdinalIgnoreCase)) return true;
        if (!string.IsNullOrEmpty(fullHeader) &&
            Regex.IsMatch(fullHeader, @"(?:^|;)\s*Max-Age\s*=\s*0\s*(?:;|$)", RegexOptions.IgnoreCase))
        {
            return true;
        }
        return false;
    }

    internal static string NormalizeSessData(string raw)
    {
        string s = raw ?? "";
        try
        {
            if (s.IndexOf("%25", StringComparison.OrdinalIgnoreCase) >= 0)
            {
                s = Uri.UnescapeDataString(s);
            }
            s = Uri.UnescapeDataString(s);
        }
        catch { }
        return s.Replace(",", "%2C");
    }

    private static string CleanValue(string value)
    {
        if (value == null) return "";
        string v = value.Trim();
        for (int pass = 0; pass < 2; pass++)
        {
            while (v.Length > 0 && (v[v.Length - 1] == ',' || v[v.Length - 1] == ';'))
            {
                v = v.Substring(0, v.Length - 1).TrimEnd();
            }
            if (v.Length >= 2 &&
                ((v[0] == '"' && v[v.Length - 1] == '"') || (v[0] == '\'' && v[v.Length - 1] == '\'')))
            {
                v = v.Substring(1, v.Length - 2).Trim();
            }
        }
        return v.Trim();
    }

    internal static bool AddKnown(Dictionary<string, string> map, string name, string value)
    {
        string canon = CanonicalKey(name);
        if (canon == null) return false;
        string v = CleanValue(value);
        if (v.Length == 0) return false;
        if (string.Equals(v, "deleted", StringComparison.OrdinalIgnoreCase)) return false;
        if (string.Equals(v, "null", StringComparison.OrdinalIgnoreCase)) return false;
        map[canon] = v;
        return true;
    }

    internal static bool HasSessData(Dictionary<string, string> map)
    {
        if (map == null) return false;
        string v;
        return map.TryGetValue("SESSDATA", out v) && !string.IsNullOrEmpty(v);
    }

    internal static string BuildCookieString(Dictionary<string, string> map, string[] order)
    {
        if (!HasSessData(map)) return "";
        var list = new List<string>();
        foreach (string key in order)
        {
            string v;
            if (map.TryGetValue(key, out v) && !string.IsNullOrEmpty(v))
            {
                list.Add(key + "=" + v);
            }
        }
        return string.Join("; ", list.ToArray());
    }

    internal static string GetValue(string cookieString, string key)
    {
        if (string.IsNullOrEmpty(cookieString)) return "";
        string[] parts = cookieString.Split(';');
        foreach (string part in parts)
        {
            int eq = part.IndexOf('=');
            if (eq <= 0) continue;
            string n = part.Substring(0, eq).Trim();
            if (string.Equals(n, key, StringComparison.OrdinalIgnoreCase))
            {
                return part.Substring(eq + 1).Trim();
            }
        }
        return "";
    }

    private static bool ExtractCookiePairs(string text, Dictionary<string, string> map)
    {
        if (string.IsNullOrEmpty(text)) return false;
        bool any = false;
        string normalized = text.Replace("\r\n", "\n").Replace('\r', '\n');
        string[] parts = normalized.Split(new char[] { ';', '\n' }, StringSplitOptions.RemoveEmptyEntries);
        foreach (string rawPart in parts)
        {
            string part = rawPart.Trim();
            if (part.Length == 0) continue;
            if (Regex.IsMatch(part, @"^cookie\s*:", RegexOptions.IgnoreCase))
            {
                int colon = part.IndexOf(':');
                if (colon >= 0) part = part.Substring(colon + 1).Trim();
            }
            int eq = part.IndexOf('=');
            if (eq <= 0) continue;
            string name = part.Substring(0, eq).Trim();
            if (CanonicalKey(name) == null) continue;
            if (AddKnown(map, name, part.Substring(eq + 1))) any = true;
        }
        return any;
    }

    private static void AddJsonNode(object node, Dictionary<string, string> map)
    {
        if (node == null) return;
        var dict = node as Dictionary<string, object>;
        if (dict != null)
        {
            object nameObj, valueObj;
            if (dict.TryGetValue("name", out nameObj) && dict.TryGetValue("value", out valueObj) &&
                !(nameObj is Dictionary<string, object>) && !(valueObj is Dictionary<string, object>) &&
                !(nameObj is object[]) && !(valueObj is object[]))
            {
                AddKnown(map, Convert.ToString(nameObj), Convert.ToString(valueObj));
                return;
            }
            foreach (KeyValuePair<string, object> kv in dict)
            {
                if (string.Equals(kv.Key, "cookies", StringComparison.OrdinalIgnoreCase) ||
                    string.Equals(kv.Key, "cookiesList", StringComparison.OrdinalIgnoreCase) ||
                    string.Equals(kv.Key, "data", StringComparison.OrdinalIgnoreCase))
                {
                    if (kv.Value is Dictionary<string, object> || kv.Value is object[] || kv.Value is ArrayList)
                    {
                        AddJsonNode(kv.Value, map);
                    }
                    continue;
                }
                string canon = CanonicalKey(kv.Key);
                if (canon != null && kv.Value != null &&
                    !(kv.Value is Dictionary<string, object>) && !(kv.Value is object[]) && !(kv.Value is ArrayList))
                {
                    AddKnown(map, canon, Convert.ToString(kv.Value));
                }
            }
            return;
        }
        var arr = node as object[];
        if (arr != null)
        {
            foreach (object item in arr) AddJsonNode(item, map);
            return;
        }
        var al = node as ArrayList;
        if (al != null)
        {
            foreach (object item in al) AddJsonNode(item, map);
        }
    }

    private static bool TryExtractJson(string raw, Dictionary<string, string> map)
    {
        try
        {
            var serializer = new JavaScriptSerializer();
            object obj = serializer.DeserializeObject(raw);
            AddJsonNode(obj, map);
            return HasSessData(map);
        }
        catch
        {
            return false;
        }
    }

    private static bool LooksLikeCurl(string raw)
    {
        if (Regex.IsMatch(raw, @"(?i)\bcurl(?:\.exe)?\b")) return true;
        if (Regex.IsMatch(raw, @"(?i)(?:^|\s)-(?:H|b)(?:\s|'|\x22)")) return true;
        if (Regex.IsMatch(raw, @"(?i)--(?:cookie|header)\b")) return true;
        return false;
    }

    private static bool TryExtractCurl(string raw, Dictionary<string, string> map)
    {
        string s = Regex.Replace(raw, @"\\\r?\n", "");
        s = Regex.Replace(s, @"\^\r?\n", "");
        bool any = false;

        MatchCollection headers = Regex.Matches(s, @"(?is)(?:-H|--header)\s+(?:'([^']*)'|""([^""]*)""|([^\s]+))");
        foreach (Match m in headers)
        {
            string h = m.Groups[1].Success ? m.Groups[1].Value : (m.Groups[2].Success ? m.Groups[2].Value : m.Groups[3].Value);
            h = (h ?? "").Trim();
            if (!Regex.IsMatch(h, @"^cookie\s*:", RegexOptions.IgnoreCase)) continue;
            int colon = h.IndexOf(':');
            if (colon < 0) continue;
            if (ExtractCookiePairs(h.Substring(colon + 1), map)) any = true;
        }

        MatchCollection cookieOpts = Regex.Matches(s, @"(?is)(?:^|\s)(?:-b|--cookie)\s+(?:'([^']*)'|""([^""]*)""|([^\s]+))");
        foreach (Match m in cookieOpts)
        {
            string val = m.Groups[1].Success ? m.Groups[1].Value : (m.Groups[2].Success ? m.Groups[2].Value : m.Groups[3].Value);
            val = (val ?? "").Trim();
            if (Regex.IsMatch(val, @"^cookie\s*:", RegexOptions.IgnoreCase))
            {
                int colon = val.IndexOf(':');
                if (colon >= 0) val = val.Substring(colon + 1).Trim();
            }
            if (ExtractCookiePairs(val, map)) any = true;
        }
        return any && HasSessData(map);
    }

    private static bool TryExtractHttpHeaders(string raw, Dictionary<string, string> map)
    {
        string[] lines = raw.Replace("\r\n", "\n").Replace('\r', '\n').Split('\n');
        for (int i = 0; i < lines.Length; i++)
        {
            Match m = Regex.Match(lines[i], @"^\s*cookie\s*:\s*(.*)$", RegexOptions.IgnoreCase);
            if (!m.Success) continue;
            string val = m.Groups[1].Value.Trim();
            int next = i + 1;
            if (val.Length == 0)
            {
                while (next < lines.Length && lines[next].Trim().Length == 0) next++;
                if (next < lines.Length)
                {
                    string cand = lines[next].Trim();
                    if (!Regex.IsMatch(cand, @"^[A-Za-z0-9_-]+\s*:"))
                    {
                        val = cand;
                        i = next;
                    }
                }
            }
            else
            {
                while (next < lines.Length && lines[next].Length > 0 && (lines[next][0] == ' ' || lines[next][0] == '\t'))
                {
                    string cand = lines[next].Trim();
                    if (cand.Length == 0) break;
                    if (Regex.IsMatch(cand, @"^[A-Za-z0-9_-]+\s*:") && cand.IndexOf('=') < 0) break;
                    val += " " + cand;
                    i = next;
                    next++;
                }
            }
            if (val.Length > 0) ExtractCookiePairs(val, map);
        }
        return HasSessData(map);
    }

    private static bool TryExtractTsv(string raw, Dictionary<string, string> map)
    {
        string[] lines = raw.Replace("\r\n", "\n").Replace('\r', '\n').Split('\n');
        foreach (string rawLine in lines)
        {
            string line = rawLine;
            if (line.Length == 0) continue;
            bool httpOnlyPrefix = false;
            if (line.StartsWith("#HttpOnly_", StringComparison.OrdinalIgnoreCase))
            {
                line = line.Substring("#HttpOnly_".Length);
                httpOnlyPrefix = true;
            }
            if (!httpOnlyPrefix && line.TrimStart().StartsWith("#")) continue;
            if (line.Trim().Length == 0) continue;
            string[] cols = line.Split('\t');
            if (cols.Length >= 7 && CanonicalKey(cols[5].Trim()) != null && CanonicalKey(cols[0].Trim()) == null)
            {
                AddKnown(map, cols[5], cols[6]);
            }
            else if (cols.Length >= 2 && CanonicalKey(cols[0].Trim()) != null)
            {
                AddKnown(map, cols[0], cols[1]);
            }
        }
        return HasSessData(map);
    }

    private static bool TryExtractColon(string raw, Dictionary<string, string> map)
    {
        string[] lines = raw.Replace("\r\n", "\n").Replace('\r', '\n').Split('\n');
        foreach (string rawLine in lines)
        {
            string line = rawLine.Trim();
            if (line.Length == 0) continue;
            string[] segments = line.Split(';');
            foreach (string rawSeg in segments)
            {
                string seg = rawSeg.Trim();
                if (seg.Length == 0) continue;
                Match m = Regex.Match(seg, @"^([A-Za-z0-9_]+)\s*:\s*(.+)$");
                if (!m.Success) continue;
                string key = m.Groups[1].Value;
                if (CanonicalKey(key) == null) continue;
                AddKnown(map, key, m.Groups[2].Value);
            }
        }
        return HasSessData(map);
    }

    private static bool TryBareSessData(string raw, Dictionary<string, string> map)
    {
        string v = (raw ?? "").Trim();
        if (v.IndexOf('\r') >= 0 || v.IndexOf('\n') >= 0) return false;
        for (int pass = 0; pass < 2; pass++)
        {
            if (v.Length >= 2 && ((v[0] == '"' && v[v.Length - 1] == '"') || (v[0] == '\'' && v[v.Length - 1] == '\'')))
            {
                v = v.Substring(1, v.Length - 2).Trim();
            }
        }
        if (v.Length < 16) return false;
        for (int i = 0; i < v.Length; i++)
        {
            char c = v[i];
            if (char.IsWhiteSpace(c) || c == ';' || c == ':') return false;
        }
        int firstEq = v.IndexOf('=');
        if (firstEq >= 0)
        {
            bool onlyTrailing = true;
            for (int i = firstEq; i < v.Length; i++)
            {
                if (v[i] != '=') { onlyTrailing = false; break; }
            }
            bool biliShape = v.IndexOf("%2C", StringComparison.OrdinalIgnoreCase) >= 0 || v.IndexOf(',') >= 0;
            if (!onlyTrailing && !biliShape) return false;
        }
        return AddKnown(map, "SESSDATA", v);
    }

    public static string Extract(string raw)
    {
        if (string.IsNullOrEmpty(raw)) return "";
        string s = raw.Trim();
        if (s.Length > 0 && s[0] == '\uFEFF') s = s.Substring(1).TrimStart();
        if (s.Length == 0) return "";

        if (s[0] == '[' || s[0] == '{')
        {
            var jm = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            if (TryExtractJson(s, jm)) return BuildCookieString(jm, ExtractOrder);
        }

        if (LooksLikeCurl(s))
        {
            var cm = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            if (TryExtractCurl(s, cm)) return BuildCookieString(cm, ExtractOrder);
        }

        {
            var hm = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            if (TryExtractHttpHeaders(s, hm)) return BuildCookieString(hm, ExtractOrder);
        }

        if (s.IndexOf('\t') >= 0)
        {
            var tm = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            if (TryExtractTsv(s, tm)) return BuildCookieString(tm, ExtractOrder);
        }

        {
            var km = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            if (TryExtractColon(s, km)) return BuildCookieString(km, ExtractOrder);
        }

        {
            var pm = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            if (ExtractCookiePairs(s, pm) && HasSessData(pm)) return BuildCookieString(pm, ExtractOrder);
        }

        {
            var bm = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            if (TryBareSessData(s, bm)) return BuildCookieString(bm, ExtractOrder);
        }

        return "";
    }
}

internal sealed class BiliLoginForm : Form
{
    private const string ChromeUA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36";

    private readonly string _outPath;
    private CookieContainer _cookies = new CookieContainer();
    private readonly object _cookieLock = new object();
    private readonly Dictionary<string, string> _rawCookies = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
    private readonly object _outputLock = new object();
    private bool _outputWritten;

    private TabControl _tabs;
    private PictureBox _qrBox;
    private Label _statusLbl;
    private Button _refreshBtn;
    private TextBox _manualBox;
    private Label _manualStatusLbl;

    private System.Windows.Forms.Timer _pollTimer;
    private volatile bool _closed;
    private volatile bool _polling;
    private string _qrKey = "";
    private int _sessionSeq = 0;
    private int _pollErrors = 0;

    public string ResultMode { get; private set; }
    public string ResultCookie { get; private set; }

    public BiliLoginForm(string outPath)
    {
        _outPath = outPath;
        ResultMode = "cancelled";
        ResultCookie = "";
        BuildUi();
    }

    private void BuildUi()
    {
        Text = "登录哔哩哔哩（解锁 1080P+ / 4K / 大会员）";
        ClientSize = new Size(460, 420);
        FormBorderStyle = FormBorderStyle.FixedDialog;
        MaximizeBox = false;
        MinimizeBox = false;
        StartPosition = FormStartPosition.CenterScreen;
        TopMost = true;
        BackColor = Color.FromArgb(24, 26, 32);
        ForeColor = Color.FromArgb(240, 242, 248);
        Font = new Font("Microsoft YaHei UI", 9.5f);

        _tabs = new TabControl
        {
            Dock = DockStyle.Fill,
            Padding = new Point(12, 6),
        };

        var tabQr = new TabPage("扫码登录（推荐）")
        {
            BackColor = Color.FromArgb(24, 26, 32),
            ForeColor = Color.FromArgb(240, 242, 248),
            Padding = new Padding(12),
        };
        var tabManual = new TabPage("手动粘贴 Cookie")
        {
            BackColor = Color.FromArgb(24, 26, 32),
            ForeColor = Color.FromArgb(240, 242, 248),
            Padding = new Padding(12),
        };

        // ---- QR Tab ----
        var qrTitle = new Label
        {
            Text = "请使用哔哩哔哩手机 App 扫描下方二维码登录",
            Location = new Point(20, 14),
            Size = new Size(400, 24),
            TextAlign = ContentAlignment.MiddleCenter,
            ForeColor = Color.FromArgb(230, 234, 242),
        };
        tabQr.Controls.Add(qrTitle);

        var qrFrame = new Panel
        {
            Location = new Point(108, 46),
            Size = new Size(228, 228),
            BackColor = Color.White,
            Padding = new Padding(6),
        };
        _qrBox = new PictureBox
        {
            Dock = DockStyle.Fill,
            SizeMode = PictureBoxSizeMode.Zoom,
            BackColor = Color.White,
        };
        qrFrame.Controls.Add(_qrBox);
        tabQr.Controls.Add(qrFrame);

        _statusLbl = new Label
        {
            Text = "正在获取登录二维码…",
            Location = new Point(20, 286),
            Size = new Size(400, 26),
            TextAlign = ContentAlignment.MiddleCenter,
            ForeColor = Color.FromArgb(148, 198, 255),
        };
        tabQr.Controls.Add(_statusLbl);

        _refreshBtn = new Button
        {
            Text = "刷新二维码",
            Location = new Point(162, 322),
            Size = new Size(120, 32),
            FlatStyle = FlatStyle.Flat,
            BackColor = Color.FromArgb(46, 52, 66),
            ForeColor = Color.White,
        };
        _refreshBtn.FlatAppearance.BorderColor = Color.FromArgb(74, 84, 104);
        _refreshBtn.Click += delegate { StartQrSession(); };
        tabQr.Controls.Add(_refreshBtn);

        // ---- Manual Tab ----
        var manTip = new Label
        {
            Text = "从浏览器 F12 网络请求或开发者工具复制 Cookie：\r\n"
                 + "支持 Cookie 串、请求头、cURL、TSV、JSON、冒号写法或裸 SESSDATA 值。",
            Location = new Point(16, 12),
            Size = new Size(408, 44),
            ForeColor = Color.FromArgb(205, 212, 225),
        };
        tabManual.Controls.Add(manTip);

        _manualBox = new TextBox
        {
            Location = new Point(16, 60),
            Size = new Size(408, 176),
            Multiline = true,
            ScrollBars = ScrollBars.Vertical,
            BackColor = Color.FromArgb(34, 37, 46),
            ForeColor = Color.FromArgb(240, 242, 248),
            BorderStyle = BorderStyle.FixedSingle,
        };
        _manualBox.KeyDown += delegate(object s, KeyEventArgs e)
        {
            if (e.Control && e.KeyCode == Keys.A)
            {
                e.Handled = true;
                e.SuppressKeyPress = true;
                _manualBox.SelectAll();
            }
        };
        _manualBox.TextChanged += delegate { UpdateManualStatus(); };
        tabManual.Controls.Add(_manualBox);

        _manualStatusLbl = new Label
        {
            Text = "未识别到有效 SESSDATA",
            Location = new Point(16, 240),
            Size = new Size(408, 22),
            ForeColor = Color.FromArgb(255, 138, 138),
            TextAlign = ContentAlignment.MiddleLeft,
            AutoEllipsis = true,
        };
        tabManual.Controls.Add(_manualStatusLbl);

        var pasteBtn = new Button
        {
            Text = "从剪贴板粘贴",
            Location = new Point(16, 270),
            Size = new Size(130, 32),
            FlatStyle = FlatStyle.Flat,
            BackColor = Color.FromArgb(46, 52, 66),
            ForeColor = Color.White,
        };
        pasteBtn.FlatAppearance.BorderColor = Color.FromArgb(74, 84, 104);
        pasteBtn.Click += delegate
        {
            try
            {
                string clip = Clipboard.GetText();
                if (!string.IsNullOrEmpty(clip))
                {
                    _manualBox.Text = clip;
                    _manualBox.SelectionStart = _manualBox.TextLength;
                    UpdateManualStatus();
                }
            }
            catch
            {
                MessageBox.Show(this, "读取剪贴板失败，请直接在文本框中粘贴。", "提示", MessageBoxButtons.OK, MessageBoxIcon.Information);
            }
        };
        tabManual.Controls.Add(pasteBtn);

        var saveBtn = new Button
        {
            Text = "保存并登录",
            Location = new Point(160, 269),
            Size = new Size(140, 34),
            FlatStyle = FlatStyle.Flat,
            BackColor = Color.FromArgb(0, 145, 224),
            ForeColor = Color.White,
        };
        saveBtn.FlatAppearance.BorderSize = 0;
        saveBtn.Click += delegate
        {
            string normalized = CookieExtractor.Extract(_manualBox.Text ?? "");
            if (normalized.Length == 0)
            {
                UpdateManualStatus();
                MessageBox.Show(this, "未识别到有效 SESSDATA，请检查粘贴内容。", "提示", MessageBoxButtons.OK, MessageBoxIcon.Warning);
                return;
            }
            ResultMode = "manual";
            ResultCookie = normalized;
            Close();
        };
        tabManual.Controls.Add(saveBtn);

        _tabs.TabPages.Add(tabQr);
        _tabs.TabPages.Add(tabManual);
        Controls.Add(_tabs);

        _pollTimer = new System.Windows.Forms.Timer { Interval = 2000 };
        _pollTimer.Tick += delegate { PollOnceAsync(); };

        Shown += delegate { StartQrSession(); };
        FormClosed += delegate
        {
            _closed = true;
            try { _pollTimer.Stop(); } catch { }
            WriteOutput();
        };
    }

    private void UpdateManualStatus()
    {
        if (_manualStatusLbl == null) return;
        string normalized = CookieExtractor.Extract(_manualBox != null ? _manualBox.Text : "");
        if (normalized.Length == 0)
        {
            _manualStatusLbl.ForeColor = Color.FromArgb(255, 138, 138);
            _manualStatusLbl.Text = "未识别到有效 SESSDATA";
            return;
        }
        string sess = CookieExtractor.GetValue(normalized, "SESSDATA");
        string uid = CookieExtractor.GetValue(normalized, "DedeUserID");
        _manualStatusLbl.ForeColor = Color.FromArgb(116, 232, 152);
        _manualStatusLbl.Text = "已识别 SESSDATA（" + MaskSecret(sess) + "）"
            + (uid.Length > 0 ? "  DedeUserID=" + uid : "");
    }

    private static string MaskSecret(string value)
    {
        if (string.IsNullOrEmpty(value)) return "";
        if (value.Length <= 4) return "…";
        if (value.Length <= 10) return value.Substring(0, 2) + "…" + value.Substring(value.Length - 2);
        return value.Substring(0, 4) + "…" + value.Substring(value.Length - 4);
    }

    private string HttpGet(string url, string referer)
    {
        var req = (HttpWebRequest)WebRequest.Create(url);
        req.Method = "GET";
        req.Proxy = null; // 直连，不走系统代理
        req.Timeout = 10000;
        req.ReadWriteTimeout = 10000;
        req.UserAgent = ChromeUA;
        req.Referer = referer ?? "https://passport.bilibili.com/";
        CookieContainer cookies;
        lock (_cookieLock)
        {
            cookies = _cookies;
        }
        req.CookieContainer = cookies;
        req.AutomaticDecompression = DecompressionMethods.GZip | DecompressionMethods.Deflate;
        using (var resp = (HttpWebResponse)req.GetResponse())
        {
            try
            {
                string[] setCookies = resp.Headers.GetValues("Set-Cookie");
                if (setCookies != null)
                {
                    foreach (string sc in setCookies)
                    {
                        string name, value;
                        if (!CookieExtractor.TryParseSetCookie(sc, out name, out value)) continue;
                        if (CookieExtractor.IsDeletionCookie(value, sc))
                        {
                            lock (_cookieLock)
                            {
                                _rawCookies.Remove(name);
                            }
                            continue;
                        }
                        lock (_cookieLock)
                        {
                            _rawCookies[name] = value;
                        }
                    }
                }
            }
            catch { }
            using (var stream = resp.GetResponseStream())
            using (var reader = new StreamReader(stream, Encoding.UTF8))
            {
                return reader.ReadToEnd();
            }
        }
    }

    private bool UiInvoke(Action act)
    {
        if (_closed || IsDisposed) return false;
        try
        {
            if (InvokeRequired)
            {
                BeginInvoke(act);
                return true;
            }
            act();
            return true;
        }
        catch
        {
            return false;
        }
    }

    private void StartQrSession()
    {
        int seq = Interlocked.Increment(ref _sessionSeq);
        _pollTimer.Stop();
        Interlocked.Exchange(ref _pollErrors, 0);
        lock (_cookieLock)
        {
            _rawCookies.Clear();
            _cookies = new CookieContainer();
        }
        _qrKey = "";
        _refreshBtn.Enabled = false;
        _statusLbl.ForeColor = Color.FromArgb(148, 198, 255);
        _statusLbl.Text = "正在获取登录二维码…";

        ThreadPool.QueueUserWorkItem(delegate
        {
            try
            {
                string raw = HttpGet("https://passport.bilibili.com/x/passport-login/web/qrcode/generate", "https://passport.bilibili.com/");
                var root = new JavaScriptSerializer().DeserializeObject(raw) as Dictionary<string, object>;
                if (root == null || Convert.ToInt32(root["code"]) != 0)
                {
                    throw new Exception("二维码接口返回异常");
                }
                var data = root["data"] as Dictionary<string, object>;
                string qrUrl = data != null && data.ContainsKey("url") ? Convert.ToString(data["url"]) : "";
                string qrKey = data != null && data.ContainsKey("qrcode_key") ? Convert.ToString(data["qrcode_key"]) : "";
                if (string.IsNullOrEmpty(qrUrl) || string.IsNullOrEmpty(qrKey))
                {
                    throw new Exception("二维码数据缺失");
                }
                Bitmap bmp = QrEncoder.RenderBitmap(qrUrl, 5, 4);

                bool handedOff = false;
                try
                {
                    handedOff = UiInvoke(delegate
                    {
                        if (_closed || seq != _sessionSeq) { bmp.Dispose(); return; }
                        var old = _qrBox.Image;
                        _qrBox.Image = bmp;
                        if (old != null) old.Dispose();
                        _qrKey = qrKey;
                        _refreshBtn.Enabled = true;
                        _statusLbl.ForeColor = Color.FromArgb(148, 198, 255);
                        _statusLbl.Text = "请打开手机 B 站 App 扫码";
                        Interlocked.Exchange(ref _pollErrors, 0);
                        _pollTimer.Start();
                    });
                }
                finally
                {
                    if (!handedOff)
                    {
                        bmp.Dispose();
                    }
                }
            }
            catch (Exception ex)
            {
                UiInvoke(delegate
                {
                    if (_closed || seq != _sessionSeq) return;
                    _refreshBtn.Enabled = true;
                    _statusLbl.ForeColor = Color.FromArgb(255, 138, 138);
                    _statusLbl.Text = "获取失败：" + ex.Message;
                });
            }
        });
    }

    private void RecordPollError(int seq)
    {
        int errors = Interlocked.Increment(ref _pollErrors);
        if (errors < 5) return;
        UiInvoke(delegate
        {
            if (_closed || seq != _sessionSeq) return;
            _pollTimer.Stop();
            _statusLbl.ForeColor = Color.FromArgb(255, 138, 138);
            _statusLbl.Text = "网络或接口连续出错，已停止轮询，请点击「刷新二维码」重试";
        });
    }

    private void PollOnceAsync()
    {
        if (_closed || _polling || string.IsNullOrEmpty(_qrKey)) return;
        _polling = true;
        string key = _qrKey;
        int seq = _sessionSeq;

        ThreadPool.QueueUserWorkItem(delegate
        {
            try
            {
                string raw = HttpGet(
                    "https://passport.bilibili.com/x/passport-login/web/qrcode/poll?qrcode_key=" + Uri.EscapeDataString(key),
                    "https://passport.bilibili.com/");
                var root = new JavaScriptSerializer().DeserializeObject(raw) as Dictionary<string, object>;
                if (root == null || !root.ContainsKey("code") || Convert.ToInt32(root["code"]) != 0)
                {
                    RecordPollError(seq);
                    return;
                }
                Interlocked.Exchange(ref _pollErrors, 0);
                var data = root.ContainsKey("data") ? root["data"] as Dictionary<string, object> : null;
                if (data == null)
                {
                    RecordPollError(seq);
                    return;
                }
                int code = data.ContainsKey("code") ? Convert.ToInt32(data["code"]) : -1;

                if (code == 0)
                {
                    if (_closed || seq != _sessionSeq) return;
                    string cookieStr = CollectCookies(data.ContainsKey("url") ? Convert.ToString(data["url"]) : "");
                    UiInvoke(delegate
                    {
                        if (_closed || seq != _sessionSeq) return;
                        _pollTimer.Stop();
                        if (!string.IsNullOrEmpty(cookieStr))
                        {
                            ResultMode = "qrcode";
                            ResultCookie = cookieStr;
                            _statusLbl.ForeColor = Color.FromArgb(116, 232, 152);
                            _statusLbl.Text = "登录成功，正在保存…";
                            Close();
                        }
                        else
                        {
                            _statusLbl.ForeColor = Color.FromArgb(255, 138, 138);
                            _statusLbl.Text = "登录成功但未提取到 SESSDATA，请尝试手动粘贴";
                        }
                    });
                }
                else if (code == 86090)
                {
                    UiInvoke(delegate
                    {
                        if (_closed || seq != _sessionSeq) return;
                        _statusLbl.ForeColor = Color.FromArgb(255, 214, 102);
                        _statusLbl.Text = "已扫码，请在手机上点击「确认登录」";
                    });
                }
                else if (code == 86038)
                {
                    UiInvoke(delegate
                    {
                        if (_closed || seq != _sessionSeq) return;
                        _pollTimer.Stop();
                        _statusLbl.ForeColor = Color.FromArgb(255, 138, 138);
                        _statusLbl.Text = "二维码已过期，请点击「刷新二维码」";
                    });
                }
                else if (code == 86101)
                {
                    UiInvoke(delegate
                    {
                        if (_closed || seq != _sessionSeq) return;
                        _statusLbl.ForeColor = Color.FromArgb(148, 198, 255);
                        _statusLbl.Text = "等待扫码中…";
                    });
                }
            }
            catch
            {
                RecordPollError(seq);
            }
            finally
            {
                _polling = false;
            }
        });
    }

    private static string UrlDecodeSafe(string value)
    {
        try { return Uri.UnescapeDataString(value ?? ""); }
        catch { return value ?? ""; }
    }

    private string CollectCookies(string redirectUrl)
    {
        var map = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);

        // 1) 原始 Set-Cookie（最高优先级，原样保留，规避 CookieContainer 逗号截断）
        lock (_cookieLock)
        {
            foreach (KeyValuePair<string, string> kv in _rawCookies)
            {
                if (!string.IsNullOrEmpty(kv.Key) && !string.IsNullOrEmpty(kv.Value))
                {
                    map[kv.Key] = kv.Value;
                }
            }
        }

        // 2) CookieContainer（依次查三个域；不覆盖高优先级值）
        CookieContainer cookies;
        lock (_cookieLock)
        {
            cookies = _cookies;
        }
        string[] urls =
        {
            "https://www.bilibili.com/",
            "https://bilibili.com/",
            "https://passport.bilibili.com/",
        };
        foreach (string u in urls)
        {
            try
            {
                CookieCollection cc = cookies.GetCookies(new Uri(u));
                foreach (Cookie c in cc)
                {
                    if (string.IsNullOrEmpty(c.Name) || string.IsNullOrEmpty(c.Value)) continue;
                    string existing;
                    if (!map.TryGetValue(c.Name, out existing) || string.IsNullOrEmpty(existing))
                    {
                        map[c.Name] = c.Value;
                    }
                }
            }
            catch { }
        }

        // 3) 回调 URL query 参数补充（不覆盖高优先级值）
        if (!string.IsNullOrEmpty(redirectUrl))
        {
            string q = null;
            try
            {
                q = new Uri(redirectUrl).Query;
            }
            catch
            {
                int qi = redirectUrl.IndexOf('?');
                if (qi >= 0) q = redirectUrl.Substring(qi);
            }
            if (!string.IsNullOrEmpty(q))
            {
                q = q.TrimStart('?');
                foreach (string pair in q.Split('&'))
                {
                    int eq = pair.IndexOf('=');
                    if (eq <= 0) continue;
                    string k = UrlDecodeSafe(pair.Substring(0, eq));
                    if (!(string.Equals(k, "SESSDATA", StringComparison.OrdinalIgnoreCase) ||
                          string.Equals(k, "bili_jct", StringComparison.OrdinalIgnoreCase) ||
                          string.Equals(k, "DedeUserID", StringComparison.OrdinalIgnoreCase) ||
                          string.Equals(k, "DedeUserID__ckMd5", StringComparison.OrdinalIgnoreCase) ||
                          string.Equals(k, "sid", StringComparison.OrdinalIgnoreCase)))
                    {
                        continue;
                    }
                    string rawVal = pair.Substring(eq + 1);
                    string v = string.Equals(k, "SESSDATA", StringComparison.OrdinalIgnoreCase)
                        ? CookieExtractor.NormalizeSessData(rawVal)
                        : UrlDecodeSafe(rawVal);
                    if (string.IsNullOrEmpty(v)) continue;
                    string existing;
                    if (!map.TryGetValue(k, out existing) || string.IsNullOrEmpty(existing))
                    {
                        string canon = CookieExtractor.CanonicalKey(k);
                        if (canon != null) map[canon] = v;
                    }
                }
            }
        }

        // 4) 缺 buvid3 或 buvid4 时调 spi 补齐
        string tmp;
        bool needB3 = !map.TryGetValue("buvid3", out tmp) || string.IsNullOrEmpty(tmp);
        bool needB4 = !map.TryGetValue("buvid4", out tmp) || string.IsNullOrEmpty(tmp);
        if (needB3 || needB4)
        {
            try
            {
                string spiRaw = HttpGet("https://api.bilibili.com/x/frontend/finger/spi", "https://www.bilibili.com/");
                var root = new JavaScriptSerializer().DeserializeObject(spiRaw) as Dictionary<string, object>;
                var data = root != null && root.ContainsKey("data") ? root["data"] as Dictionary<string, object> : null;
                if (data != null)
                {
                    if (needB3 && data.ContainsKey("b_3"))
                    {
                        string b3 = Convert.ToString(data["b_3"]);
                        if (!string.IsNullOrEmpty(b3)) map["buvid3"] = b3;
                    }
                    if (needB4 && data.ContainsKey("b_4"))
                    {
                        string b4 = Convert.ToString(data["b_4"]);
                        if (!string.IsNullOrEmpty(b4)) map["buvid4"] = b4;
                    }
                }
            }
            catch { }
        }

        if (!CookieExtractor.HasSessData(map)) return "";
        return CookieExtractor.BuildCookieString(map, CookieExtractor.FormOrder);
    }

    private void WriteOutput()
    {
        lock (_outputLock)
        {
            if (_outputWritten) return;
        }
        try
        {
            var obj = new Dictionary<string, string>
            {
                { "mode", ResultMode ?? "cancelled" },
                { "cookie", ResultCookie ?? "" },
            };
            string json = new JavaScriptSerializer().Serialize(obj);
            bool wrote = false;
            if (!string.IsNullOrEmpty(_outPath))
            {
                try
                {
                    File.WriteAllText(_outPath, json, new UTF8Encoding(false));
                    wrote = true;
                }
                catch { }
            }
            try
            {
                Console.Out.WriteLine("LG_BILI_RESULT_JSON:" + json);
                Console.Out.Flush();
                wrote = true;
            }
            catch { }
            if (wrote)
            {
                lock (_outputLock)
                {
                    _outputWritten = true;
                }
            }
        }
        catch { }
    }
}

internal static class Program
{
    [STAThread]
    private static int Main(string[] args)
    {
        try { ServicePointManager.SecurityProtocol = (SecurityProtocolType)3072 | SecurityProtocolType.Tls12; }
        catch { ServicePointManager.SecurityProtocol = SecurityProtocolType.Tls12; }

        string outPath = null;
        string selfTestPng = null;
        bool selfTest = false;

        for (int i = 0; i < args.Length; i++)
        {
            if (args[i] == "--out" && i + 1 < args.Length) { outPath = args[++i]; }
            else if (args[i] == "--self-test") { selfTest = true; }
            else if (args[i] == "--self-test-png" && i + 1 < args.Length) { selfTestPng = args[++i]; }
        }

        if (selfTest || !string.IsNullOrEmpty(selfTestPng))
        {
            return RunSelfTest(selfTestPng);
        }

        Application.EnableVisualStyles();
        Application.SetCompatibleTextRenderingDefault(false);
        using (var form = new BiliLoginForm(outPath))
        {
            Application.Run(form);
        }
        return 0;
    }

    private static int Fail(int code, string message)
    {
        try
        {
            Console.Error.WriteLine("QR_SELF_TEST_FAIL code=" + code + " " + message);
            Console.Error.Flush();
        }
        catch { }
        return code;
    }

    private static bool TestExtractCase(string label, string input, string expected, ref string failedLabel)
    {
        string actual = null;
        try { actual = CookieExtractor.Extract(input); }
        catch { actual = null; }
        if (!string.Equals(actual, expected, StringComparison.Ordinal))
        {
            failedLabel = label;
            return false;
        }
        return true;
    }

    private static int RunSelfTest(string selfTestPng)
    {
        try
        {
            string sample = "https://account.bilibili.com/h5/account-h5/auth/scan-web?navhide=1&callback=close&qrcode_key=d6c4864e88c6274902fa7b6a8dd9a699&from=";
            string shortUrl = "https://example.com/x";
            string[] urls = new string[] { sample, shortUrl };
            int sampleVer = 0;
            int sampleSize = 0;

            foreach (string url in urls)
            {
                int ver = 0;
                bool[,] grid;
                try { grid = QrEncoder.Encode(url, true, out ver); }
                catch (Exception ex) { return Fail(2, "QR encode failed: " + ex.Message); }
                int n = grid.GetLength(0);
                if (n != 17 + ver * 4) return Fail(2, "QR size mismatch");
                if (!grid[3, 3] || !grid[3, n - 4] || !grid[n - 4, 3]) return Fail(3, "QR finder center missing");
                if (!grid[4 * ver + 9, 8]) return Fail(4, "QR dark module missing");

                int fmt1 = QrEncoder.ReadFormatTopLeft(grid);
                int fmt2 = QrEncoder.ReadFormatSecondary(grid);
                if (fmt1 != fmt2) return Fail(5, "QR format copies mismatch: " + fmt1 + " != " + fmt2);

                string decoded;
                try { decoded = QrEncoder.Decode(grid); }
                catch (Exception ex) { return Fail(6, "QR decode failed: " + ex.Message); }
                if (!string.Equals(decoded, url, StringComparison.Ordinal))
                {
                    return Fail(6, "QR decode payload mismatch len=" + (decoded == null ? -1 : decoded.Length) + " expected=" + url.Length);
                }
                if (string.Equals(url, sample, StringComparison.Ordinal))
                {
                    sampleVer = ver;
                    sampleSize = n;
                }
            }

            // ECC M 超容量自动回退 L 的闭环验证
            string longUrl = "https://account.bilibili.com/h5/account-h5/auth/scan-web?fallback=" + new string('a', 180);
            int lv = 0;
            bool[,] lgrid;
            try { lgrid = QrEncoder.EncodeAuto(longUrl, out lv); }
            catch (Exception ex) { return Fail(9, "QR fallback encode failed: " + ex.Message); }
            if (lv != 10) return Fail(9, "QR fallback version=" + lv);
            string ldecoded;
            try { ldecoded = QrEncoder.Decode(lgrid); }
            catch (Exception ex) { return Fail(9, "QR fallback decode failed: " + ex.Message); }
            if (!string.Equals(ldecoded, longUrl, StringComparison.Ordinal))
            {
                return Fail(9, "QR fallback payload mismatch");
            }
            using (Bitmap lbmp = QrEncoder.RenderBitmap(longUrl, 2, 4))
            {
                if (lbmp.Width <= 0) return Fail(9, "QR fallback bitmap invalid");
            }

            // 原始 Set-Cookie 解析：保留值内逗号，忽略 Expires 日期逗号
            string header = "SESSDATA=abc,123,456*78; Expires=Thu, 01-Jan-2026 00:00:00 GMT; Path=/; HttpOnly";
            string cname, cval;
            if (!CookieExtractor.TryParseSetCookie(header, out cname, out cval)) return Fail(7, "Set-Cookie parse failed");
            if (cname != "SESSDATA" || cval != "abc,123,456*78")
            {
                return Fail(7, "Set-Cookie mismatch name=" + cname + " valLen=" + (cval == null ? -1 : cval.Length));
            }
            if (CookieExtractor.IsDeletionCookie(cval, header)) return Fail(7, "valid cookie treated as deletion");
            if (!CookieExtractor.IsDeletionCookie("", "SESSDATA=; Path=/")) return Fail(7, "empty cookie not treated as deletion");
            if (!CookieExtractor.IsDeletionCookie("deleted", "SESSDATA=deleted; Path=/")) return Fail(7, "deleted cookie marker not detected");

            // SESSDATA 规范化
            if (CookieExtractor.NormalizeSessData("abc%2C123") != "abc%2C123") return Fail(8, "SESSDATA normalize %2C broken");
            if (CookieExtractor.NormalizeSessData("abc%252C123") != "abc%2C123") return Fail(8, "SESSDATA normalize %252C failed");
            if (CookieExtractor.NormalizeSessData("abc,123") != "abc%2C123") return Fail(8, "SESSDATA normalize comma failed");

            // CookieExtractor 8 种粘贴格式闭环
            const string sess = "abc%2C123%2C456*78";
            const string jct = "0123456789abcdef0123456789abcdef";
            const string uid = "123456";
            string expectedBase = "SESSDATA=" + sess + "; bili_jct=" + jct + "; DedeUserID=" + uid;
            string expectedSess = "SESSDATA=" + sess;
            string expectedTicket = expectedBase + "; bili_ticket=ticketTest";

            var labels = new List<string>();
            var inputs = new List<string>();
            var expects = new List<string>();

            // 1 标准 Cookie 串
            labels.Add("1-standard");
            inputs.Add("SESSDATA=" + sess + "; bili_jct=" + jct + "; DedeUserID=" + uid + "; unknown=ignored");
            expects.Add(expectedBase);
            labels.Add("1-standard-quotes");
            inputs.Add("SESSDATA=\"" + sess + "\"; bili_jct='" + jct + "'; DedeUserID=" + uid + ",");
            expects.Add(expectedBase);

            // 2 多行 HTTP 请求头
            labels.Add("2-http-header");
            inputs.Add("GET / HTTP/1.1\r\nHost: www.bilibili.com\r\nUser-Agent: Mozilla/5.0\r\nCookie: SESSDATA=" + sess + "; bili_jct=" + jct + "; DedeUserID=" + uid + "\r\nReferer: https://www.bilibili.com/\r\n");
            expects.Add(expectedBase);
            labels.Add("2-http-header-newline");
            inputs.Add("GET / HTTP/1.1\r\nHost: www.bilibili.com\r\nCookie:\r\n  SESSDATA=" + sess + "; bili_jct=" + jct + "; DedeUserID=" + uid + "\r\nAccept: */*\r\n");
            expects.Add(expectedBase);

            // 3 Copy as cURL
            labels.Add("3-curl-H-single");
            inputs.Add("curl 'https://www.bilibili.com/' -H 'accept: */*' -H 'cookie: SESSDATA=" + sess + "; bili_jct=" + jct + "; DedeUserID=" + uid + "' -H 'referer: https://www.bilibili.com/' --compressed");
            expects.Add(expectedBase);
            labels.Add("3-curl-H-double");
            inputs.Add("curl \"https://www.bilibili.com/\" -H \"Cookie: SESSDATA=" + sess + "; bili_jct=" + jct + "; DedeUserID=" + uid + "\"");
            expects.Add(expectedBase);
            labels.Add("3-curl-b");
            inputs.Add("curl 'https://www.bilibili.com/' -b 'SESSDATA=" + sess + "; bili_jct=" + jct + "; DedeUserID=" + uid + "'");
            expects.Add(expectedBase);
            labels.Add("3-curl-cookie-long");
            inputs.Add("curl 'https://www.bilibili.com/' --cookie \"SESSDATA=" + sess + "; bili_jct=" + jct + "; DedeUserID=" + uid + "\"");
            expects.Add(expectedBase);

            // 4 Netscape 7 列 TSV
            labels.Add("4-netscape");
            inputs.Add("# Netscape HTTP Cookie File\n# https://curl.haxx.se/docs/http-cookies.html\n.bilibili.com\tTRUE\t/\tFALSE\t0\tSESSDATA\t" + sess + "\n.bilibili.com\tTRUE\t/\tFALSE\t0\tbili_jct\t" + jct + "\n.bilibili.com\tFALSE\t/\tFALSE\t0\tDedeUserID\t" + uid + "\n");
            expects.Add(expectedBase);

            // 5 DevTools Cookies 表 TSV
            labels.Add("5-devtools");
            inputs.Add("Name\tValue\tDomain\tPath\tExpires / Max-Age\tSize\tHttpOnly\nSESSDATA\t" + sess + "\t.bilibili.com\t/\tSession\t20\tfalse\nbili_jct\t" + jct + "\t.bilibili.com\t/\tSession\t32\tfalse\nDedeUserID\t" + uid + "\t.bilibili.com\t/\tSession\t6\tfalse\n");
            expects.Add(expectedBase);

            // 6 JSON 数组 / 对象
            labels.Add("6-json-array");
            inputs.Add("[{\"name\":\"SESSDATA\",\"value\":\"" + sess + "\"},{\"name\":\"bili_jct\",\"value\":\"" + jct + "\"},{\"name\":\"DedeUserID\",\"value\":\"" + uid + "\"}]");
            expects.Add(expectedBase);
            labels.Add("6-json-object");
            inputs.Add("{\"SESSDATA\":\"" + sess + "\",\"bili_jct\":\"" + jct + "\",\"DedeUserID\":\"" + uid + "\"}");
            expects.Add(expectedBase);

            // 7 冒号写法
            labels.Add("7-colon");
            inputs.Add("SESSDATA: " + sess + "\r\nbili_jct: " + jct + "\nDedeUserID: " + uid + "\nbili_ticket: ticketTest\n");
            expects.Add(expectedTicket);
            labels.Add("7-colon-semicolon");
            inputs.Add("SESSDATA: " + sess + "; bili_jct: " + jct + "; DedeUserID: " + uid);
            expects.Add(expectedBase);

            // 8 裸 SESSDATA
            labels.Add("8-bare");
            inputs.Add("  \"" + sess + "\"  ");
            expects.Add(expectedSess);
            labels.Add("8-bare-padding");
            inputs.Add("'" + sess + "=='");
            expects.Add("SESSDATA=" + sess + "==");

            // 额外：Set-Cookie 头直接进 Extract、非法输入
            labels.Add("extra-set-cookie");
            inputs.Add(header);
            expects.Add("SESSDATA=abc,123,456*78");
            labels.Add("invalid-short");
            inputs.Add("abc123");
            expects.Add("");
            labels.Add("invalid-text");
            inputs.Add("hello world");
            expects.Add("");
            labels.Add("invalid-empty-sess");
            inputs.Add("SESSDATA=; Path=/; HttpOnly");
            expects.Add("");

            for (int i = 0; i < inputs.Count; i++)
            {
                string failed = null;
                if (!TestExtractCase(labels[i], inputs[i], expects[i], ref failed))
                {
                    return Fail(8, "CookieExtractor failed case=" + failed);
                }
            }

            if (!string.IsNullOrEmpty(selfTestPng))
            {
                try
                {
                    using (Bitmap bmp = QrEncoder.RenderBitmap(sample, 6, 4))
                    {
                        bmp.Save(selfTestPng, ImageFormat.Png);
                    }
                    if (!File.Exists(selfTestPng) || new FileInfo(selfTestPng).Length == 0)
                    {
                        return Fail(11, "self-test png missing or empty");
                    }
                }
                catch (Exception ex)
                {
                    return Fail(11, "self-test png failed: " + ex.Message);
                }
            }

            Console.WriteLine("QR_SELF_TEST_OK version=" + sampleVer + " size=" + sampleSize + " len=" + sample.Length + " cookie_formats=8");
            Console.Out.Flush();
            return 0;
        }
        catch (Exception ex)
        {
            return Fail(99, "unexpected: " + ex.Message);
        }
    }
}
