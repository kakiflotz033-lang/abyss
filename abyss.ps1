# ABYSS - an eye that follows your mouse, right inside your CMD, PowerShell or Windows Terminal tab.
Write-Host ''; Write-Host '  summoning the abyss...' -ForegroundColor DarkRed # compiling takes a few seconds
Add-Type -IgnoreWarnings -TypeDefinition @'
// ABYSS - a cursor-tracking eye for the Windows console.
// Build: C:\Windows\Microsoft.NET\Framework64\v4.0.30319\csc.exe /nologo /optimize /codepage:65001 ABYSS.cs
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

public static class Abyss
{
    [DllImport("kernel32.dll")] static extern IntPtr GetStdHandle(int n);
    [DllImport("kernel32.dll")] static extern bool GetConsoleMode(IntPtr h, out uint m);
    [DllImport("kernel32.dll")] static extern bool SetConsoleMode(IntPtr h, uint m);
    [DllImport("kernel32.dll")] static extern IntPtr GetConsoleWindow();
    [DllImport("user32.dll")] static extern bool GetCursorPos(out POINT p);
    [DllImport("user32.dll")] static extern bool ScreenToClient(IntPtr h, ref POINT p);
    [DllImport("user32.dll")] static extern bool GetClientRect(IntPtr h, out RECT r);
    [DllImport("user32.dll")] static extern short GetAsyncKeyState(int vk);
    [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetClassName(IntPtr h, StringBuilder s, int n);
    [DllImport("kernel32.dll")] static extern bool GetNumberOfConsoleInputEvents(IntPtr h, out uint n);
    [DllImport("kernel32.dll", EntryPoint = "ReadConsoleInputW")] static extern bool ReadConsoleInput(IntPtr h, out INPUT r, uint len, out uint read);
    [StructLayout(LayoutKind.Explicit, Size = 20)]
    struct INPUT // INPUT_RECORD: key fields and mouse fields overlap
    {
        [FieldOffset(0)] public ushort Type;
        [FieldOffset(4)] public int KeyDown;
        [FieldOffset(10)] public ushort Vk;
        [FieldOffset(14)] public ushort Char;
        [FieldOffset(16)] public uint Ctrl;
        [FieldOffset(4)] public short MouseX;
        [FieldOffset(6)] public short MouseY;
        [FieldOffset(8)] public uint Buttons;
    }
    struct POINT { public int X, Y; }
    struct RECT { public int L, T, R, B; }

    static Stream outS;
    static IntPtr hIn, hOut, hwnd;
    static uint inMode0, outMode0;
    static Random rng = new Random();
    static readonly UTF8Encoding Utf8 = new UTF8Encoding(false);

    // ---------- palette ----------
    static readonly int RED = C(235, 25, 50), WHITE = C(240, 238, 250), BLUE = C(30, 95, 255);
    static readonly int DIM = C(110, 110, 125), BLOOD = C(150, 10, 30);

    // ---------- cell screen with diff flush ----------
    static int W, H;
    static char[] ch, pch; static int[] fg, bg, pfg, pbg;
    static bool fullRedraw;
    static StringBuilder sb = new StringBuilder(1 << 18);

    // --inplace: run inside someone's existing console (the web script) without wiping their scrollback.
    static bool inPlace;
    // Windows Terminal gives no usable window handle; there the mouse comes from console input events instead.
    static bool classic;
    static Encoding enc0;
    static string title0;
    static readonly Queue<ConsoleKeyInfo> keys = new Queue<ConsoleKeyInfo>();
    static int evX = -1, evY = -1; static bool evDown;

    public static int Main(string[] args)
    {
        inPlace = Array.IndexOf(args, "--inplace") >= 0;
        Setup();
        try
        {
#if EYETEST
            EyeMode(); return 0; // test build: jump straight to the eye
#endif
            if (Intro()) { EyeMode(); TypeOut(new[] { "THE ABYSS NEVER FORGETS YOU.", "", "connection severed." }, new[] { RED, 0, DIM }, 1.6); }
            else TypeOut(new[] { "THE ABYSS REMAINS CLOSED.", "", "...for now." }, new[] { RED, 0, DIM }, 1.4);
        }
        finally { Restore(); }
        return 0;
    }

    static void Setup()
    {
        hIn = GetStdHandle(-10); hOut = GetStdHandle(-11); hwnd = GetConsoleWindow();
        GetConsoleMode(hIn, out inMode0); GetConsoleMode(hOut, out outMode0);
        var cls = new StringBuilder(64); GetClassName(hwnd, cls, 64);
        classic = cls.ToString() == "ConsoleWindowClass";
        if (!classic) inPlace = true;
        title0 = Console.Title;
        enc0 = Console.OutputEncoding;
        Console.OutputEncoding = Encoding.UTF8;
        Console.Title = "ABYSS";
        Console.TreatControlCAsInput = true;
        uint m; GetConsoleMode(hIn, out m);
        SetConsoleMode(hIn, (m & ~0x240u) | 0x90u); // mouse events on, QuickEdit off: a click must not freeze the animation
        SetConsoleMode(hOut, outMode0 | 0x4u | 0x1u); // VT sequences for 24-bit color
        if (!inPlace) try // in someone else's console, keep their window as it is; the eye adapts to any size
        {
            int w = Math.Min(130, Console.LargestWindowWidth), h = Math.Min(42, Console.LargestWindowHeight);
            if (w > Console.BufferWidth || h > Console.BufferHeight)
                Console.SetBufferSize(Math.Max(w, Console.BufferWidth), Math.Max(h, Console.BufferHeight));
            Console.SetWindowSize(w, h);
            Console.SetBufferSize(w, h);
        }
        catch { }
        Console.CursorVisible = false;
        outS = Console.OpenStandardOutput();
        if (inPlace) Emit("\x1b[?1049h"); // alternate screen: the user's console comes back untouched on exit
        Emit("\x1b[?25l\x1b[0m\x1b[2J");
    }

    static void Restore()
    {
        Emit("\x1b[0m\x1b[2J\x1b[H\x1b[?25h");
        if (inPlace) Emit("\x1b[?1049l");
        Console.TreatControlCAsInput = false;
        SetConsoleMode(hIn, inMode0); SetConsoleMode(hOut, outMode0);
        Console.CursorVisible = true;
        Console.OutputEncoding = enc0;
        Console.Title = title0;
    }

    // Drains console input: remembers the mouse, queues key presses. (Console.KeyAvailable would throw mouse events away.)
    static bool KeyReady()
    {
        uint n; INPUT e;
        while (GetNumberOfConsoleInputEvents(hIn, out n) && n > 0 && ReadConsoleInput(hIn, out e, 1, out n))
        {
            if (e.Type == 2) { evX = e.MouseX; evY = e.MouseY; evDown = (e.Buttons & 1) != 0; }
            else if (e.Type == 1 && e.KeyDown != 0 && e.Vk <= 255 && !(e.Vk >= 16 && e.Vk <= 20)) // 16-20: bare Shift, Ctrl, Alt...
            {
                bool ctrl = (e.Ctrl & 12) != 0;
                char c = !ctrl && e.Vk >= 'A' && e.Vk <= 'Z' ? (char)e.Vk : (char)e.Char; // physical letter, so Y/N work on a Hebrew layout
                keys.Enqueue(new ConsoleKeyInfo(c, (ConsoleKey)e.Vk, (e.Ctrl & 16) != 0, (e.Ctrl & 3) != 0, ctrl));
            }
        }
        return keys.Count > 0;
    }

    static void Emit(string s) { byte[] b = Utf8.GetBytes(s); outS.Write(b, 0, b.Length); outS.Flush(); }

    static void EnsureSize()
    {
        int w = Console.WindowWidth, h = Console.WindowHeight;
        if (w == W && h == H && ch != null) return;
        if (!inPlace) try { Console.SetBufferSize(w, h); } catch { } // no scrollbar, so cells map 1:1 to the client area
        W = w; H = h; int n = W * H;
        ch = new char[n]; fg = new int[n]; bg = new int[n];
        pch = new char[n]; pfg = new int[n]; pbg = new int[n];
        fullRedraw = true;
        Emit("\x1b[0m\x1b[2J");
    }

    static void Clear()
    {
        for (int i = 0; i < ch.Length; i++) { ch[i] = ' '; fg[i] = WHITE; bg[i] = 0; }
    }

    static void Put(int x, int y, string s, int f, int b)
    {
        if (y < 0 || y >= H) return;
        for (int k = 0; k < s.Length; k++)
        {
            int xx = x + k; if (xx < 0 || xx >= W) continue;
            int i = y * W + xx; ch[i] = s[k]; fg[i] = f; if (b >= 0) bg[i] = b;
        }
    }

    static void Flush()
    {
        sb.Length = 0;
        int lf = -1, lb = -1, cx = -1, cy = -1;
        for (int y = 0; y < H; y++)
            for (int x = 0; x < W; x++)
            {
                if (y == H - 1 && x == W - 1) continue; // writing the last cell would scroll the window
                int i = y * W + x; char c = ch[i]; int f = fg[i], b = bg[i];
                if (!fullRedraw && pch[i] == c && pbg[i] == b && (c == ' ' || pfg[i] == f)) continue;
                pch[i] = c; pfg[i] = f; pbg[i] = b;
                f = Grade(f); b = Grade(b);
                if (cx != x || cy != y) sb.Append("\x1b[").Append(y + 1).Append(';').Append(x + 1).Append('H');
                if (c != ' ' && f != lf) { sb.Append("\x1b[38;2;").Append((f >> 16) & 255).Append(';').Append((f >> 8) & 255).Append(';').Append(f & 255).Append('m'); lf = f; }
                if (b != lb) { sb.Append("\x1b[48;2;").Append((b >> 16) & 255).Append(';').Append((b >> 8) & 255).Append(';').Append(b & 255).Append('m'); lb = b; }
                sb.Append(c);
                cx = x + 1; cy = y;
            }
        fullRedraw = false;
        if (sb.Length > 0) Emit(sb.ToString());
    }

    static void Pace(Stopwatch frame) { int left = 33 - (int)frame.ElapsedMilliseconds; Thread.Sleep(Math.Max(1, left)); frame.Restart(); }

    // ---------- color / math ----------
    static int C(int r, int g, int b) { return (Cl(r) << 16) | (Cl(g) << 8) | Cl(b); }
    static int Cd(double r, double g, double b) { return C((int)r, (int)g, (int)b); }
    // Final color grade applied to everything on screen. One place controls the whole mood.
    static int Grade(int c)
    {
        double r = (c >> 16) & 255, g = (c >> 8) & 255, b = c & 255, l = 0.3 * r + 0.59 * g + 0.11 * b;
        const double SAT = 0.9, DARK = 0.88;
        return Cd((l + (r - l) * SAT) * DARK, (l + (g - l) * SAT) * DARK, (l + (b - l) * SAT) * DARK);
    }
    static int Cl(int v) { return v < 0 ? 0 : v > 255 ? 255 : v; }
    static double Clamp01(double v) { return v < 0 ? 0 : v > 1 ? 1 : v; }
    static double Ease(double t) { return t * t * (3 - 2 * t); }
    static double Smooth(double a, double b, double v) { return Ease(Clamp01((v - a) / (b - a))); }
    static int Lerp(int c1, int c2, double t)
    {
        t = Clamp01(t);
        return Cd(((c1 >> 16) & 255) + (((c2 >> 16) & 255) - ((c1 >> 16) & 255)) * t,
                  ((c1 >> 8) & 255) + (((c2 >> 8) & 255) - ((c1 >> 8) & 255)) * t,
                  (c1 & 255) + ((c2 & 255) - (c1 & 255)) * t);
    }
    static int Scale(int c, double k) { return Cd(((c >> 16) & 255) * k, ((c >> 8) & 255) * k, (c & 255) * k); }

    static double Hash(int x, int y)
    {
        unchecked
        {
            uint h = (uint)(x * 374761393 + y * 668265263);
            h = (h ^ (h >> 13)) * 1274126177u; h ^= h >> 16;
            return h / 4294967295.0;
        }
    }
    static double Noise(double x, double y)
    {
        int xi = (int)Math.Floor(x), yi = (int)Math.Floor(y);
        double xf = x - xi, yf = y - yi, u = xf * xf * (3 - 2 * xf), v = yf * yf * (3 - 2 * yf);
        double a = Hash(xi, yi), b = Hash(xi + 1, yi), c = Hash(xi, yi + 1), d = Hash(xi + 1, yi + 1);
        return a + (b - a) * u + (c - a) * v + (a - b - c + d) * u * v;
    }

    static bool IsCtrlC(ConsoleKeyInfo k) { return k.Key == ConsoleKey.C && (k.Modifiers & ConsoleModifiers.Control) != 0; }

    // ---------- big title font ----------
    static string[] Glyph(char c)
    {
        switch (c)
        {
            case 'A': return new[] { " \u2588\u2588\u2588\u2588\u2588\u2557 ", "\u2588\u2588\u2554\u2550\u2550\u2588\u2588\u2557", "\u2588\u2588\u2588\u2588\u2588\u2588\u2588\u2551", "\u2588\u2588\u2554\u2550\u2550\u2588\u2588\u2551", "\u2588\u2588\u2551  \u2588\u2588\u2551", "\u255A\u2550\u255D  \u255A\u2550\u255D" };
            case 'B': return new[] { "\u2588\u2588\u2588\u2588\u2588\u2588\u2557 ", "\u2588\u2588\u2554\u2550\u2550\u2588\u2588\u2557", "\u2588\u2588\u2588\u2588\u2588\u2588\u2554\u255D", "\u2588\u2588\u2554\u2550\u2550\u2588\u2588\u2557", "\u2588\u2588\u2588\u2588\u2588\u2588\u2554\u255D", "\u255A\u2550\u2550\u2550\u2550\u2550\u255D " };
            case 'Y': return new[] { "\u2588\u2588\u2557   \u2588\u2588\u2557", "\u255A\u2588\u2588\u2557 \u2588\u2588\u2554\u255D", " \u255A\u2588\u2588\u2588\u2588\u2554\u255D ", "  \u255A\u2588\u2588\u2554\u255D  ", "   \u2588\u2588\u2551   ", "   \u255A\u2550\u255D   " };
            case 'S': return new[] { "\u2588\u2588\u2588\u2588\u2588\u2588\u2588\u2557", "\u2588\u2588\u2554\u2550\u2550\u2550\u2550\u255D", "\u2588\u2588\u2588\u2588\u2588\u2588\u2588\u2557", "\u255A\u2550\u2550\u2550\u2550\u2588\u2588\u2551", "\u2588\u2588\u2588\u2588\u2588\u2588\u2588\u2551", "\u255A\u2550\u2550\u2550\u2550\u2550\u2550\u255D" };
        }
        return new[] { " ", " ", " ", " ", " ", " " };
    }
    static string[] BuildTitle(string word)
    {
        var rows = new string[6];
        for (int r = 0; r < 6; r++) { var s = new StringBuilder(); foreach (char c in word) s.Append(Glyph(c)[r]).Append(' '); rows[r] = s.ToString(); }
        return rows;
    }
    static int TitleColor(double g, int row, double t, bool solid)
    {
        int c = g < 0.5 ? Lerp(RED, WHITE, g * 2) : Lerp(WHITE, BLUE, (g - 0.5) * 2);
        double s = (t * 0.55) % 1.8 - 0.4, d = g - s;
        c = Lerp(c, C(255, 255, 255), Math.Exp(-d * d * 60) * 0.35); // slow sweeping shine
        c = Scale(c, 1 - row * 0.05);
        return solid ? c : Scale(c, 0.4);
    }

    const string NOISE = "\u2588\u2593\u2592\u2591#%&@$*+=-:";

    // ---------- intro + Y/N prompt ----------
    static bool Intro()
    {
        string[] title = BuildTitle("ABYSS");
        int tw = title[0].Length;
        string[] boot = {
            "> establishing neural link .............. [ OK ]",
            "> bypassing retinal firewall ............ [ OK ]",
            "> loading ABYSS.core .................... [ OK ]",
            "> calibrating iris to your cursor ....... [ OK ]",
            "> WARNING: IT CAN SEE YOU NOW"
        };
        const string sub = "S T A R E   L O N G   E N O U G H   A N D   I T   S T A R E S   B A C K";
        const string ask = "   AWAKEN THE EYE ?        [Y] YES        [N] NO   ";
        const double TITLE = 3.0, SUB = 4.3, PROMPT = 5.4;

        var sw = Stopwatch.StartNew(); var frame = Stopwatch.StartNew();
        double skip = 0, last = 0, errT = -10, acceptAt = -1;
        string input = "", err = ""; bool answer = false;
        int dW = -1;
        double[] dropY = null, dropV = null;

        while (true)
        {
            double t = sw.Elapsed.TotalSeconds + skip, dt = Math.Min(0.1, t - last); last = t;
            EnsureSize();
            if (dW != W)
            {
                dropY = new double[W]; dropV = new double[W];
                for (int i = 0; i < W; i++) { dropY[i] = -rng.NextDouble() * H * 1.5; dropV[i] = 5 + rng.NextDouble() * 12; }
                dW = W;
            }

            while (KeyReady())
            {
                var k = keys.Dequeue();
                if (IsCtrlC(k) || k.Key == ConsoleKey.Escape) return false;
                if (t < PROMPT) { skip += PROMPT - t; t = PROMPT; continue; } // any key skips the intro
                if (acceptAt >= 0) continue;
                if (k.Key == ConsoleKey.Enter)
                {
                    string a = input.Trim().ToUpperInvariant();
                    if (a == "Y" || a == "YES") { answer = true; acceptAt = t; }
                    else if (a == "N" || a == "NO") { answer = false; acceptAt = t; }
                    else { err = a.Length == 0 ? "SAY SOMETHING.  Y  OR  N." : "ONLY  Y  OR  N ,  MORTAL."; errT = t; input = ""; }
                }
                else if (k.Key == ConsoleKey.Backspace) { if (input.Length > 0) input = input.Substring(0, input.Length - 1); }
                else if (!char.IsControl(k.KeyChar) && input.Length < 6) input += char.ToUpperInvariant(k.KeyChar);
            }
            if (acceptAt >= 0 && t - acceptAt > 1.0) return answer;

            Clear();
            // sparse falling glyph rain behind everything
            for (int x = 0; x < W; x++)
            {
                if (Hash(x, 99) > 0.18) continue;
                dropY[x] += dropV[x] * dt;
                if (dropY[x] - 12 > H) { dropY[x] = -rng.NextDouble() * 10; dropV[x] = 5 + rng.NextDouble() * 12; }
                bool blue = Hash(x, 7) < 0.3;
                for (int k = 0; k < 12; k++)
                {
                    int yy = (int)dropY[x] - k; if (yy < 0 || yy >= H) continue;
                    double it = Math.Pow(1 - k / 12.0, 2) * 0.33;
                    int c = k == 0 ? (blue ? C(90, 130, 255) : C(220, 40, 70)) : (blue ? Cd(20 * it * 3, 50 * it * 3, 200 * it * 3) : Cd(200 * it * 3, 10 * it * 3, 35 * it * 3));
                    if (k == 0) c = Scale(c, 0.6);
                    char g = NOISE[(int)(Hash(x * 31 + yy, (int)(t * 9)) * NOISE.Length) % NOISE.Length];
                    Put(x, yy, g.ToString(), c, -1);
                }
            }

            int top = Math.Max(1, (H - 19) / 2);
            if (t < 2.7)
            {
                int bx = (W - boot[0].Length) / 2;
                for (int i = 0; i < boot.Length; i++)
                {
                    double st = 0.1 + 0.42 * i; if (t < st) break;
                    int n = Math.Min(boot[i].Length, (int)((t - st) * 120));
                    string s = boot[i].Substring(0, n);
                    bool warn = i == boot.Length - 1;
                    int col = warn ? ((int)(t * 6) % 2 == 0 ? RED : BLOOD) : DIM;
                    Put(bx, top + 3 + i * 2, s.PadRight(boot[i].Length), col, 0);
                    int ok = s.IndexOf("OK", StringComparison.Ordinal);
                    if (ok >= 0) Put(bx + ok, top + 3 + i * 2, "OK", BLUE, 0);
                }
                double p = Clamp01(t / 2.4); int bw = boot[0].Length - 7, fill = (int)(p * bw);
                Put(bx, top + 14, "[", DIM, 0); Put(bx + bw + 1, top + 14, "]", DIM, 0);
                for (int i = 0; i < bw; i++) Put(bx + 1 + i, top + 14, i < fill ? "\u2588" : "\u2591", i < fill ? Lerp(RED, BLUE, i / (double)bw) : C(40, 30, 45), 0);
                Put(bx + bw + 3, top + 14, ((int)(p * 100)).ToString().PadLeft(3) + "%", WHITE, 0);
            }
            else if (t >= TITLE)
            {
                // title: letters fade in left to right, then a slow shine
                int tx = (W - tw) / 2;
                for (int r = 0; r < 6; r++)
                {
                    for (int j = 0; j < tw; j++)
                    {
                        char c = title[r][j]; if (c == ' ') continue;
                        double reveal = TITLE + j / (double)tw * 0.9 + Hash(j, r) * 0.3;
                        if (t < reveal - 0.45) continue;
                        int col = TitleColor(j / (double)(tw - 1), r, t, c == '\u2588');
                        if (t < reveal) col = Scale(col, Clamp01(1 - (reveal - t) / 0.45));
                        Put(tx + j, top + r, c.ToString(), col, 0);
                    }
                }
                if (t > SUB)
                {
                    int n = Math.Min(sub.Length, (int)((t - SUB) * 45));
                    Put((W - sub.Length) / 2, top + 8, sub.Substring(0, n).PadRight(sub.Length), C(170, 170, 190), 0);
                }
                if (t > PROMPT)
                {
                    int bx = (W - ask.Length - 2) / 2, by = top + 11;
                    int border = Lerp(BLOOD, RED, 0.5 + 0.5 * Math.Sin(t * 4));
                    Put(bx, by, "\u2554" + new string('\u2550', ask.Length) + "\u2557", border, 0);
                    Put(bx, by + 1, "\u2551" + new string(' ', ask.Length) + "\u2551", border, 0);
                    Put(bx, by + 2, "\u255A" + new string('\u2550', ask.Length) + "\u255D", border, 0);
                    Put(bx + 1, by + 1, ask, WHITE, 0);
                    Put(bx + 1 + ask.IndexOf("[Y]", StringComparison.Ordinal), by + 1, "[Y] YES", C(80, 150, 255), 0);
                    Put(bx + 1 + ask.IndexOf("[N]", StringComparison.Ordinal), by + 1, "[N] NO", C(240, 45, 65), 0);

                    int iy = by + 4, ix = bx + 2;
                    if (acceptAt >= 0)
                    {
                        string msg = answer ? "ACCESS GRANTED.  OPENING THE EYE..." : "...";
                        Put(ix, iy, "\u00BB " + msg, (int)(t * 10) % 2 == 0 ? WHITE : (answer ? RED : DIM), 0);
                    }
                    else
                    {
                        Put(ix, iy, "\u00BB ", RED, 0);
                        Put(ix + 2, iy, input, WHITE, 0);
                        if ((int)(t * 2.5) % 2 == 0) Put(ix + 2 + input.Length, iy, "\u2588", RED, 0);
                        Put(ix, iy + 2, "type  Y  or  N  and press  ENTER", C(80, 80, 95), 0);
                        if (t - errT < 1.6) Put(ix, iy + 3, err, (int)(t * 8) % 2 == 0 ? RED : WHITE, 0);
                    }
                }
            }

            if (acceptAt >= 0) // fade to black
            {
                double a = Clamp01((t - acceptAt) / 1.0);
                for (int i = 0; i < fg.Length; i++) { fg[i] = Scale(fg[i], 1 - a); bg[i] = Scale(bg[i], 1 - a); }
            }
            Flush();
            Pace(frame);
        }
    }

    // ---------- the eye ----------
    static int IrisRamp(double u)
    {
        if (u < 0.16) return Lerp(C(255, 70, 40), C(210, 15, 55), u / 0.16);
        if (u < 0.30) return Lerp(C(210, 15, 55), C(70, 150, 255), (u - 0.16) / 0.14);
        if (u < 0.68) return Lerp(C(70, 150, 255), C(20, 55, 190), (u - 0.30) / 0.38);
        if (u < 0.88) return Lerp(C(20, 55, 190), C(8, 16, 80), (u - 0.68) / 0.20);
        return Lerp(C(8, 16, 80), C(2, 2, 14), (u - 0.88) / 0.12);
    }

    static readonly string[] WHISPERS = { "I SEE YOU", "DON'T LOOK AWAY", "IT IS ALREADY INSIDE", "YOU CAN'T LEAVE", "STAY", "WE ARE WATCHING", "CLOSER", "IT KNOWS YOUR NAME" };

    // A curved hair from (x,y): direction ang, bending by curl along its length.
    static void Lash(int[] pix, int PW, int PH, double x, double y, double ang, double len, double curl)
    {
        int steps = Math.Max(2, (int)(len * 2));
        for (int k = 0; k <= steps; k++)
        {
            double s = k / (double)steps, a = ang + curl * s;
            x += Math.Cos(a) * len / steps; y += Math.Sin(a) * len / steps;
            int ix = (int)x, iy = (int)y;
            if (ix < 0 || iy < 0 || ix >= PW || iy >= PH) continue;
            pix[iy * PW + ix] = Lerp(pix[iy * PW + ix], C(8, 2, 5), 0.95 - 0.45 * s);
        }
    }

    static void EyeMode()
    {
        var sw = Stopwatch.StartNew(); var frame = Stopwatch.StartNew();
        double last = 0, lookX = 0, lookY = 0, pupil = 0.62, nextBlink = 3.8, blinkStart = -10;
        double pmx = -1, pmy = -1, speed = 0, flinch = 0, closeAt = -1;
        double sacX = 0, sacY = 0, nextSac = 0.5;
        double anger = 0, idle = 0, sleep = 0;
        double nextWhisper = 6, whisperT = -100; string whisper = null; int wx = 0, wy = 0;
        double nextTear = 7, tearT = -100, tearX = 0, tearY = 0;
        int[] pix = null; int PW = 0, PH = 0;

        while (true)
        {
            double t = sw.Elapsed.TotalSeconds, dt = Math.Max(0.001, Math.Min(0.1, t - last)); last = t;
            EnsureSize();
            if (pix == null || PW != W || PH != H * 2) { PW = W; PH = H * 2; pix = new int[PW * PH]; }

            while (KeyReady())
            {
                var k = keys.Dequeue();
                if (closeAt < 0 && (k.Key == ConsoleKey.Escape || k.Key == ConsoleKey.Q || IsCtrlC(k))) closeAt = t;
            }

            // mouse in half-block pixel space (1 cell = 1 px wide, 2 px tall)
            double mx = PW / 2.0, my = PH / 2.0; int mcx = -1, mcy = -1; bool mouseIn = false;
            POINT pt; RECT rc;
            if (!classic)
            {
                if (evX >= 0) { mcx = evX; mcy = evY; mx = mcx + 0.5; my = mcy * 2 + 1; mouseIn = mcx < W && mcy >= 0 && mcy < H; }
            }
            else if (GetCursorPos(out pt) && ScreenToClient(hwnd, ref pt) && GetClientRect(hwnd, out rc) && rc.R > 0 && rc.B > 0)
            {
                double cw = rc.R / (double)W, chh = rc.B / (double)H;
                mx = pt.X / cw; my = pt.Y / chh * 2;
                mcx = (int)Math.Floor(pt.X / cw); mcy = (int)Math.Floor(pt.Y / chh);
                mouseIn = mcx >= 0 && mcy >= 0 && mcx < W && mcy < H;
            }
            double moved = pmx >= 0 ? Math.Sqrt((mx - pmx) * (mx - pmx) + (my - pmy) * (my - pmy)) : 0;
            speed = speed * 0.85 + 0.15 * moved / dt;
            pmx = mx; pmy = my;
            if (mouseIn && (classic ? (GetAsyncKeyState(1) & 0x8000) != 0 && GetForegroundWindow() == hwnd : evDown)) flinch = 1;
            flinch = Math.Max(0, flinch - dt * 2.5);

            // mood: fast motion enrages it, stillness puts it to sleep, motion snaps it awake
            anger = speed > 700 ? Math.Min(1, anger + dt * 1.5) : Math.Max(0, anger - dt / 3);
            idle = moved > 0.3 ? 0 : idle + dt;
            if (idle > 5 && closeAt < 0) sleep = Math.Min(1, sleep + dt / 3);
            else if (sleep > 0) { if (sleep > 0.5) { flinch = 1; anger = Math.Max(anger, 0.35); } sleep = Math.Max(0, sleep - dt / 0.12); }

            // geometry
            double b = Math.Min(PW * 0.43, (PH - 10) / 1.9 * 2.1) / 2.1, a = b * 2.1;
            double cx = PW / 2.0, cy = PH / 2.0 + b * 0.07, r = b * 0.82, offX = a * 0.5, offY = b * 0.3;

            // gaze follows the cursor
            double dx = mx - cx, dy = my - cy, dist = Math.Sqrt(dx * dx + dy * dy) + 1e-6, s = Math.Min(1, dist / (a * 0.85));
            if (t > nextSac) { sacX = (rng.NextDouble() - 0.5) * a * 0.025; sacY = (rng.NextDouble() - 0.5) * b * 0.04; nextSac = t + 0.3 + rng.NextDouble() * 0.9; }
            double kk = 1 - Math.Pow(0.0005, dt);
            lookX += (dx / dist * s * offX + sacX - lookX) * kk;
            lookY += (dy / dist * s * offY + sacY - lookY) * kk;

            // pupil: wide on wake, dilates with motion, narrows when stared at, clicked or angry
            double ix = cx + lookX, iy = cy + lookY;
            bool near = Math.Sqrt((mx - ix) * (mx - ix) + (my - iy) * (my - iy)) < r * 1.2;
            double target = 0.36 + 0.16 * Math.Min(1, speed / 600) - (near ? 0.14 : 0) - 0.2 * flinch - 0.18 * anger + 0.025 * Math.Sin(t * 2.1);
            if (t < 1.8) target = 0.62 - 0.26 * Clamp01((t - 0.8) / 1.0);
            pupil += (target - pupil) * (1 - Math.Pow(0.02, dt));
            pupil = Math.Max(0.12, Math.Min(0.7, pupil));

            // lids
            double open = Ease(Clamp01((t - 0.25) / 1.2));
            if (t > nextBlink) { if (sleep < 0.05) blinkStart = t; nextBlink = t + 2.8 + rng.NextDouble() * 4.5; }
            double bt = (t - blinkStart) / 0.24;
            if (bt >= 0 && bt < 1) open *= 1 - Math.Sin(bt * Math.PI) * 0.97;
            open *= 1 - Ease(sleep) * 0.98;
            if (closeAt >= 0) { double ct = (t - closeAt) / 0.7; open *= 1 - Ease(Clamp01(ct)); if (ct > 1.3) return; }

            double sq = 1 - 0.3 * Math.Abs(lookX) / offX; // iris foreshortens when looking sideways
            double glow = Math.Max(open, 0.25);

            for (int py = 0; py < PH; py++)
            {
                double y = py + 0.5 - cy;
                for (int px = 0; px < PW; px++)
                {
                    double x = px + 0.5 - cx, xn = x / a, yn = y / b;
                    double e = Math.Sqrt(xn * xn + yn * yn * 1.1);

                    // background: domain-warped smoke, lit red by the eye
                    double warp = Noise(px * 0.02 + t * 0.03, py * 0.03) * 4;
                    double sm = Noise(px * 0.03 + warp + t * 0.07, py * 0.045 - t * 0.02) * 0.55
                              + Noise(px * 0.07 - t * 0.05, py * 0.09 + warp) * 0.3
                              + Noise(px * 0.15 + t * 0.1, py * 0.2) * 0.15;
                    sm = Smooth(0.3, 0.85, sm);
                    double R = 4 + 40 * sm, G = 3 + 30 * sm, B = 7 + 46 * sm;
                    if (e > 0.9) { double au = Math.Exp(-(e - 0.9) * 2.5) * glow * (0.4 + 0.8 * sm); R += (130 + 90 * anger) * au; G += 5 * au; B += 18 * au; }
                    int col = Cd(R, G, B);

                    if (Math.Abs(xn) < 1)
                    {
                        double f = Math.Pow(1 - xn * xn, 0.78);
                        double dUp = y + b * f * open, dLo = b * 0.86 * f * open - y, ed = Math.Min(dUp, dLo);
                        if (ed > 0)
                        {
                            // sclera with crawling, throbbing veins
                            int c = Lerp(C(60, 5, 15), C(235, 228, 232), Math.Pow(Clamp01(ed / (b * 0.42)), 0.55));
                            c = Lerp(c, C(225, 120, 120), anger * 0.3);
                            double wv = Noise(px * 0.05 + t * 0.25, py * 0.05) * 1.5;
                            double vn = Noise(px * 0.11 + 3.1 + wv, py * 0.11 + t * 0.05) * 0.6 + Noise(px * 0.27 - wv * 0.5, py * 0.27 + 9.7 + t * 0.1) * 0.4;
                            double thr = 0.84 - 0.1 * anger;
                            double vein = Smooth(thr, thr + 0.12, 1 - Math.Abs(2 * vn - 1)) * (0.25 + 0.75 * Math.Abs(xn) + 0.4 * anger);
                            double throb = 0.7 + 0.3 * Math.Sin(t * 4 - Math.Abs(xn) * 6);
                            c = Lerp(c, C(210, 0, 22), vein * 0.95 * throb);

                            double rx = (x - lookX) / sq, ry = y - lookY, d = Math.Sqrt(rx * rx + ry * ry);
                            if (d < r)
                            {
                                double tt = d / r; int ic;
                                if (tt < pupil)
                                {
                                    double rim = Clamp01((tt - (pupil - 0.07)) / 0.07);
                                    ic = Lerp(C(3, 0, 5), C(170, 0, 35), rim * rim * 0.8);
                                }
                                else
                                {
                                    double u = (tt - pupil) / (1 - pupil), th = Math.Atan2(ry, rx), co = Math.Cos(th), si = Math.Sin(th);
                                    double fib = 0.5 + 0.5 * Math.Sin(th * 36 + 5 * Noise(co * 2.2 + u * 2.5 + 10, si * 2.2 + t * 0.12));
                                    double fib2 = Noise(co * 8 + 40 + u * 1.5, si * 8 - u * 2);
                                    double br = 0.5 + 0.62 * fib * (0.55 + 0.45 * fib2);
                                    ic = Scale(IrisRamp(u), br);
                                    if (anger > 0) ic = Lerp(ic, Scale(Lerp(C(255, 50, 30), C(70, 0, 12), u), br), anger * 0.8);
                                }
                                c = Lerp(c, ic, Clamp01((r - d) / 1.2));
                            }
                            c = Scale(c, (0.3 + 0.7 * Smooth(0, b * 0.38, dUp)) * (0.55 + 0.45 * Smooth(0, b * 0.15, dLo)));

                            double hx = x - lookX + r * 0.34, hy = y - lookY + r * 0.40;
                            double hx2 = x - lookX - r * 0.30, hy2 = y - lookY - r * 0.32;
                            double h = Math.Max(Clamp01(1.4 - Math.Sqrt(hx * hx + hy * hy) / (r * 0.15)), 0.8 * Clamp01(1.3 - Math.Sqrt(hx2 * hx2 + hy2 * hy2) / (r * 0.07)));
                            if (h > 0) c = Lerp(c, C(255, 255, 255), h);
                            col = c;
                        }
                        else if (ed > -1.8) col = Lerp(col, C(170, 0, 25), (1 + ed / 1.8) * 0.9); // lid edge
                    }
                    pix[py * PW + px] = col;
                }
            }

            // lashes ride the lids
            for (int i = 0; i < 20; i++)
            {
                double xn = -0.85 + 1.7 * i / 19.0 + (Hash(i, 1) - 0.5) * 0.04, f = Math.Pow(1 - xn * xn, 0.78);
                Lash(pix, PW, PH, cx + xn * a, cy - b * f * open - 0.6, -Math.PI / 2 + xn * 1.2, b * (0.14 + 0.06 * Hash(i, 3)) * (1 - 0.5 * xn * xn) * (0.6 + 0.4 * open), xn * 0.9 + 0.2);
            }
            for (int i = 0; i < 10; i++)
            {
                double xn = -0.7 + 1.4 * i / 9.0, f = Math.Pow(1 - xn * xn, 0.78);
                Lash(pix, PW, PH, cx + xn * a, cy + b * 0.86 * f * open + 0.6, Math.PI / 2 - xn * 1.0, b * 0.07 * (0.7 + 0.3 * Hash(i, 5)), -xn * 0.4);
            }

            // blood tear from the inner corner: swells, then runs down leaving a trail
            if (t > nextTear && sleep < 0.2 && closeAt < 0 && t - tearT > 8)
            {
                tearT = t; nextTear = t + 12 + rng.NextDouble() * 10;
                tearX = cx - a * 0.9; tearY = cy + b * 0.86 * Math.Pow(1 - 0.81, 0.78) + 0.5;
            }
            double te = t - tearT;
            if (te < 8)
            {
                double fall = te < 0.8 ? 0 : 9 * (te - 0.8) * (te - 0.8), dropY = tearY + fall;
                double trail = Clamp01(1 - (te - 3) / 4);
                for (int yy = (int)tearY; yy < (int)dropY && yy < PH; yy++)
                {
                    int xx = (int)(tearX + Math.Sin(yy * 0.3) * 0.6); if (yy < 0) continue;
                    for (int ox = -1; ox <= 1; ox++) // dark edges, glossy core so it reads on the red glow
                    {
                        int x2 = xx + ox; if (x2 < 0 || x2 >= PW) continue;
                        pix[yy * PW + x2] = Lerp(pix[yy * PW + x2], ox == 0 ? C(235, 20, 35) : C(35, 0, 4), 0.9 * trail);
                    }
                }
                double rad = te < 0.8 ? 2.6 * te / 0.8 : 2.6;
                int dxp = (int)(tearX + Math.Sin(dropY * 0.3) * 0.6);
                for (int yy = (int)(dropY - 3); yy <= (int)(dropY + 3); yy++)
                    for (int xx = dxp - 3; xx <= dxp + 3; xx++)
                    {
                        if (xx < 0 || yy < 0 || xx >= PW || yy >= PH) continue;
                        double dd = Math.Sqrt((xx - dxp) * (xx - dxp) + (yy - dropY) * (yy - dropY));
                        if (dd < rad) pix[yy * PW + xx] = dd > rad - 1 ? C(35, 0, 4) : (xx == dxp - 1 && yy == (int)dropY - 1) ? C(255, 170, 170) : C(225, 10, 30);
                    }
            }

            // thin fog drifting over everything, the eye included
            for (int py = 0; py < PH; py++)
                for (int px = 0; px < PW; px++)
                {
                    double ff = Noise(px * 0.025 + t * 0.12, py * 0.05 + 3) * 0.6 + Noise(px * 0.06 + t * 0.18, py * 0.1 - t * 0.03) * 0.4;
                    double dens = Smooth(0.55, 0.9, ff) * 0.55;
                    if (dens > 0) pix[py * PW + px] = Lerp(pix[py * PW + px], C(42, 36, 46), dens);
                }

            if (t < 1.0) { double fi = Ease(t); for (int i = 0; i < pix.Length; i++) pix[i] = Scale(pix[i], fi); } // fade in from black

            // two pixels per cell via the upper-half block
            for (int y = 0; y < H; y++)
                for (int x = 0; x < W; x++)
                {
                    int tp = pix[(2 * y) * PW + x] & 0xF8F8F8, bp = pix[(2 * y + 1) * PW + x] & 0xF8F8F8, i = y * W + x;
                    if (tp == bp) { ch[i] = ' '; bg[i] = tp; } else { ch[i] = '\u2580'; fg[i] = tp; bg[i] = bp; }
                }

            // whispers surface in the smoke above or below the eye
            if (whisper == null && t > nextWhisper && closeAt < 0)
            {
                var ws = new StringBuilder(); foreach (char c in WHISPERS[rng.Next(WHISPERS.Length)]) ws.Append(c).Append(' ');
                whisper = ws.ToString().TrimEnd();
                int topMax = (int)((cy - b * 1.35) / 2), botMin = (int)((cy + b * 1.2) / 2) + 1;
                bool up = rng.Next(2) == 0 && topMax > 2 || botMin > H - 3;
                wy = up ? 2 + rng.Next(Math.Max(1, topMax - 1)) : botMin + rng.Next(Math.Max(1, H - 3 - botMin));
                wx = rng.Next(2, Math.Max(3, W - whisper.Length - 2));
                whisperT = t;
            }
            if (whisper != null)
            {
                double wa = (t - whisperT) / 4.0;
                if (wa >= 1) { whisper = null; nextWhisper = t + 6 + rng.NextDouble() * 6; }
                else
                {
                    double alpha = Math.Sin(wa * Math.PI);
                    for (int k = 0; k < whisper.Length; k++)
                    {
                        int x = wx + k; if (x < 0 || x >= W || wy < 1 || wy >= H - 1 || whisper[k] == ' ') continue;
                        int i = wy * W + x;
                        ch[i] = whisper[k]; fg[i] = Lerp(bg[i], C(220, 25, 40), alpha * (0.8 + 0.2 * Hash(k, (int)(t * 10))));
                    }
                }
            }

            // HUD
            int hudBg = C(10, 0, 6);
            string state = sleep > 0.5 ? "DORMANT" : anger > 0.4 ? "ENRAGED" : near ? "LOCKED ON" : "SEARCHING";
            Put(0, 0, new string(' ', W), RED, hudBg);
            Put(0, H - 1, new string(' ', W), RED, hudBg);
            Put(1, 0, "\u25A0 ABYSS  //  IT STARES BACK", RED, hudBg);
            string subj = "SUBJECT ACQUIRED \u25A0";
            Put(W - subj.Length - 2, 0, subj, (int)(t * 2) % 2 == 0 ? C(80, 150, 255) : C(30, 50, 120), hudBg);
            Put(1, H - 1, string.Format("TRACKING \u00BB X:{0:000} Y:{1:000}  \u2502  PUPIL {2:00}%  \u2502  ", Math.Max(0, mcx), Math.Max(0, mcy), pupil * 100), C(80, 150, 255), hudBg);
            Put(42, H - 1, state, anger > 0.4 ? RED : C(80, 150, 255), hudBg);
            Put(W - 22, H - 1, "[ESC] SEAL THE EYE", C(170, 170, 185), hudBg);
            if (mouseIn && mcy > 0 && mcy < H - 1) Put(mcx, mcy, "\u253C", near ? C(255, 255, 255) : C(255, 40, 60), -1);

            Flush();
            Pace(frame);
        }
    }

    // ---------- centered typed message (goodbye / outro) ----------
    static void TypeOut(string[] lines, int[] cols, double hold)
    {
        var sw = Stopwatch.StartNew(); var frame = Stopwatch.StartNew();
        int total = 0; foreach (var l in lines) total += l.Length;
        double done = total / 32.0;
        while (true)
        {
            double t = sw.Elapsed.TotalSeconds; if (t > done + hold) return;
            while (KeyReady()) keys.Clear();
            EnsureSize(); Clear();
            int budget = (int)(t * 32), top = (H - lines.Length) / 2;
            double fade = 1 - Clamp01((t - done - hold + 0.5) / 0.5);
            for (int i = 0; i < lines.Length; i++)
            {
                int n = Math.Min(lines[i].Length, budget); budget -= lines[i].Length; if (n <= 0) break;
                int x = (W - lines[i].Length) / 2;
                Put(x, top + i, lines[i].Substring(0, n), Scale(cols[i], fade), 0);
                if (n < lines[i].Length) Put(x + n, top + i, NOISE[rng.Next(NOISE.Length)].ToString(), Scale(WHITE, fade), 0);
            }
            Flush();
            Pace(frame);
        }
    }
}

'@
[void][Abyss]::Main(@('--inplace'))