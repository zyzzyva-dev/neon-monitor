using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;

// Desktop decoration: snow and falling leaves.
// Everything is drawn into one pixel buffer; PowerShell only copies it to a bitmap.
public static class NeonDeco
{
    [StructLayout(LayoutKind.Sequential)]
    struct RECT { public int Left, Top, Right, Bottom; }

    // one falling snowflake or leaf (Vt is the speed it settles to, Vx a push to the side that fades)
    struct P { public float X, Y, Vx, Vy, Vt, Size, Phase, Spin, Angle, Alpha; public int Color; }
    struct FR { public float L, T, R, B; }

    // the top edge of a window (or the taskbar line) that things can land on
    class Seg
    {
        public IntPtr Hwnd;
        public float Left, Right, Top;
        public List<float> Spans = new List<float>();   // visible parts: pairs left, right
    }

    class Rest
    {
        public IntPtr Hwnd;
        public float RelX, Angle, A, B, Age, Life;
        public int Color;
    }

    // where a window was a moment ago: used to notice that it is being shaken
    class WinState
    {
        public float Left, Top, Vx, Vy, Time;
        public bool Has;
    }

    delegate bool EnumProc(IntPtr hWnd, IntPtr lParam);

    [DllImport("user32.dll")]
    static extern bool EnumWindows(EnumProc proc, IntPtr lParam);

    [DllImport("user32.dll")]
    static extern bool IsWindowVisible(IntPtr hWnd);

    [DllImport("user32.dll")]
    static extern bool IsIconic(IntPtr hWnd);

    [DllImport("user32.dll")]
    static extern bool GetWindowRect(IntPtr hWnd, out RECT rect);

    [DllImport("user32.dll")]
    static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint pid);

    [DllImport("user32.dll", EntryPoint = "GetWindowLongW")]
    static extern int GetStyle(IntPtr hWnd, int index);

    [DllImport("user32.dll", EntryPoint = "SetWindowLongW")]
    static extern int SetStyle(IntPtr hWnd, int index, int value);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    static extern int GetClassNameW(IntPtr hWnd, StringBuilder text, int count);

    [DllImport("user32.dll")]
    static extern int GetWindowTextLengthW(IntPtr hWnd);

    [DllImport("user32.dll")]
    static extern IntPtr GetForegroundWindow();

    [DllImport("user32.dll")]
    static extern bool SetWindowPos(IntPtr hWnd, IntPtr after, int x, int y, int cx, int cy, uint flags);

    [DllImport("dwmapi.dll")]
    static extern int DwmGetWindowAttribute(IntPtr hWnd, int attr, out RECT value, int size);

    [DllImport("dwmapi.dll")]
    static extern int DwmGetWindowAttribute(IntPtr hWnd, int attr, out int value, int size);

    // modes: 1 snow, 2 leaves. All sizes and speeds below are tuned for a buffer of half the screen;
    // "unit" converts them to the real buffer size.
    static int bufW, bufH, floorY, mode, level, selfPid;
    static float scale, unit, clock, lastEnum, wind;
    static long lastTicks;
    static Random rnd = new Random();
    public static int[] Pixels;
    static P[] ps = new P[0];
    static List<P> shed = new List<P>();
    static List<Seg> segs = new List<Seg>();
    static List<Seg> building = new List<Seg>();
    static List<FR> seen = new List<FR>();
    static Dictionary<IntPtr, Seg> segMap = new Dictionary<IntPtr, Seg>();
    static Dictionary<IntPtr, float[]> piles = new Dictionary<IntPtr, float[]>();
    static Dictionary<IntPtr, float> lastSeen = new Dictionary<IntPtr, float>();
    static Dictionary<IntPtr, WinState> wstates = new Dictionary<IntPtr, WinState>();
    static List<Rest> rests = new List<Rest>();
    static float[] surf = new float[0];
    const int TexW = 2048;
    const int TexH = 32;
    static float[] texFine = new float[0];
    static float[] texSpec = new float[0];
    static float[] texSite = new float[0];
    static float[] texPhase = new float[0];
    static EnumProc enumProc = new EnumProc(OnWindow);

    const float JoltLimit = 700f;
    // every falling snowflake is a soft translucent dot of about this radius
    const float SnowRadius = 1.5f;

    static readonly int[] LeafR = new int[] { 214, 186, 232, 150, 124, 205 };
    static readonly int[] LeafG = new int[] { 88, 48, 168, 98, 142, 120 };
    static readonly int[] LeafB = new int[] { 28, 28, 36, 44, 40, 30 };
    static readonly int[] SnowCount = new int[] { 80, 150, 300 };
    static readonly int[] LeafCount = new int[] { 14, 28, 55 };
    static readonly float[] SnowSpread = new float[] { 0.1f, 0.25f, 0.5f, 0.25f, 0.1f };

    public static int BufferWidth { get { return bufW; } }
    public static int BufferHeight { get { return bufH; } }

    // ---------- setup ----------
    public static void Setup(int widthPx, int heightPx, int workBottomPx, int processId, double bufScale)
    {
        scale = (float)bufScale;
        unit = scale / 0.5f;
        bufW = Math.Max(32, (int)Math.Round(widthPx * bufScale));
        bufH = Math.Max(32, (int)Math.Round(heightPx * bufScale));
        if (workBottomPx < heightPx - 2) floorY = (int)Math.Round(workBottomPx * bufScale);
        else floorY = -1;
        selfPid = processId;
        Pixels = new int[bufW * bufH];
        BuildTexture();
        lastTicks = Stopwatch.GetTimestamp();
        mode = 0;
        ClearWorld();
    }

    static void ClearWorld()
    {
        piles.Clear();
        lastSeen.Clear();
        wstates.Clear();
        rests.Clear();
        shed.Clear();
        segMap.Clear();
        segs = new List<Seg>();
        lastEnum = -10f;
    }

    // 1 snow, 2 leaves, 0 nothing; level 1..3
    public static void SetMode(int newMode, int newLevel)
    {
        mode = newMode;
        level = Math.Max(1, Math.Min(3, newLevel));
        ClearWorld();
        if (mode == 0 || bufW == 0)
        {
            ps = new P[0];
            return;
        }
        float area = ((float)bufW / scale) * ((float)bufH / scale) / (1920f * 1080f);
        int[] table = mode == 1 ? SnowCount : LeafCount;
        int n = Math.Max(8, (int)(table[level - 1] * area));
        ps = new P[n];
        for (int i = 0; i < n; i++) Respawn(ref ps[i], true);
    }

    // The window never takes the mouse or the focus
    public static void Prepare(IntPtr hWnd)
    {
        int style = GetStyle(hWnd, -20);
        SetStyle(hWnd, -20, style | 0x00000020 | 0x08000000 | 0x00000080);
    }

    public static void Raise(IntPtr hWnd)
    {
        const uint flags = 0x0001 | 0x0002 | 0x0010;
        SetWindowPos(hWnd, new IntPtr(-1), 0, 0, 0, 0, flags);
    }

    // A full-screen program (a game, a video) is in front: the decoration is paused
    public static bool FullscreenActive(int screenW, int screenH)
    {
        IntPtr h = GetForegroundWindow();
        if (h == IntPtr.Zero) return false;
        uint pid;
        GetWindowThreadProcessId(h, out pid);
        if ((int)pid == selfPid) return false;
        StringBuilder sb = new StringBuilder(64);
        GetClassNameW(h, sb, 64);
        string cls = sb.ToString();
        if (cls == "Progman" || cls == "WorkerW" || cls == "Shell_TrayWnd" || cls == "Shell_SecondaryTrayWnd") return false;
        RECT r;
        if (!GetWindowRect(h, out r)) return false;
        if (r.Left > 0 || r.Top > 0 || r.Right < screenW || r.Bottom < screenH) return false;
        int st = GetStyle(h, -16);
        if ((st & 0x00C00000) == 0x00C00000) return false;
        return true;
    }

    // ---------- windows ----------
    static bool OnWindow(IntPtr h, IntPtr lParam)
    {
        try { Consider(h); }
        catch (Exception) { }
        return true;
    }

    static void Consider(IntPtr h)
    {
        if (!IsWindowVisible(h) || IsIconic(h)) return;
        uint pid;
        GetWindowThreadProcessId(h, out pid);
        if ((int)pid == selfPid) return;
        int ex = GetStyle(h, -20);
        if ((ex & 0x20) != 0 || (ex & 0x80) != 0) return;
        int cloaked;
        DwmGetWindowAttribute(h, 14, out cloaked, 4);
        if (cloaked != 0) return;
        if (GetWindowTextLengthW(h) == 0) return;
        StringBuilder sb = new StringBuilder(64);
        GetClassNameW(h, sb, 64);
        string cls = sb.ToString();
        if (cls == "Progman" || cls == "WorkerW" || cls == "Shell_TrayWnd" || cls == "Shell_SecondaryTrayWnd") return;

        RECT r;
        if (DwmGetWindowAttribute(h, 9, out r, 16) != 0)
        {
            if (!GetWindowRect(h, out r)) return;
        }
        float left = r.Left * scale;
        float right = r.Right * scale;
        float bottom = r.Bottom * scale;
        float top = (float)Math.Round(r.Top * scale);
        if (right - left < 40f * unit || bottom - top < 20f * unit) return;

        float lowest = (floorY > 0 ? floorY : bufH) - 10f * unit;
        if (top > 12f * unit && top < lowest)
        {
            Seg g = new Seg();
            g.Hwnd = h;
            g.Left = left;
            g.Right = right;
            g.Top = top;
            g.Spans.Add(left);
            g.Spans.Add(right);
            // windows that are higher in the stack hide parts of this edge
            for (int i = 0; i < seen.Count; i++)
            {
                FR o = seen[i];
                if (o.T <= top && o.B > top) Subtract(g.Spans, o.L, o.R);
            }
            building.Add(g);
        }
        FR me = new FR();
        me.L = left;
        me.T = top;
        me.R = right;
        me.B = bottom;
        seen.Add(me);
    }

    static void Subtract(List<float> spans, float a, float b)
    {
        List<float> next = new List<float>();
        for (int i = 0; i + 1 < spans.Count; i += 2)
        {
            float l = spans[i];
            float r = spans[i + 1];
            if (b <= l || a >= r)
            {
                next.Add(l);
                next.Add(r);
                continue;
            }
            if (a > l)
            {
                next.Add(l);
                next.Add(a);
            }
            if (b < r)
            {
                next.Add(b);
                next.Add(r);
            }
        }
        spans.Clear();
        spans.AddRange(next);
    }

    static bool InSpans(Seg g, float x)
    {
        for (int i = 0; i + 1 < g.Spans.Count; i += 2)
        {
            if (x >= g.Spans[i] && x < g.Spans[i + 1]) return true;
        }
        return false;
    }

    static void EnumNow()
    {
        building = new List<Seg>();
        seen = new List<FR>();
        try { EnumWindows(enumProc, IntPtr.Zero); }
        catch (Exception) { }
        if (floorY > 0)
        {
            Seg f = new Seg();
            f.Hwnd = new IntPtr(-1);
            f.Left = 0f;
            f.Right = bufW;
            f.Top = floorY;
            f.Spans.Add(0f);
            f.Spans.Add(bufW);
            building.Add(f);
        }
        segs = building;
        segMap.Clear();
        for (int i = 0; i < segs.Count; i++)
        {
            segMap[segs[i].Hwnd] = segs[i];
            lastSeen[segs[i].Hwnd] = clock;
        }

        // a window that is shaken loses its snow (or leaves)
        for (int i = 0; i < segs.Count; i++)
        {
            Seg g = segs[i];
            if (g.Hwnd == new IntPtr(-1)) continue;
            WinState st;
            if (!wstates.TryGetValue(g.Hwnd, out st))
            {
                st = new WinState();
                wstates[g.Hwnd] = st;
            }
            float span = clock - st.Time;
            if (st.Has && span > 0.02f && span < 0.5f)
            {
                float vx = (g.Left - st.Left) / span;
                float vy = (g.Top - st.Top) / span;
                float dvx = vx - st.Vx;
                float dvy = vy - st.Vy;
                float jolt = (float)Math.Sqrt(dvx * dvx + dvy * dvy);
                if (jolt > JoltLimit * unit) Shake(g, jolt, vx);
                st.Vx = vx;
                st.Vy = vy;
            }
            else
            {
                st.Vx = 0f;
                st.Vy = 0f;
            }
            st.Left = g.Left;
            st.Top = g.Top;
            st.Time = clock;
            st.Has = true;
        }

        // piles of windows that are gone (closed, minimized) melt away
        List<IntPtr> gone = new List<IntPtr>();
        foreach (KeyValuePair<IntPtr, float[]> kv in piles)
        {
            float t;
            if (!lastSeen.TryGetValue(kv.Key, out t) || clock - t > 1.5f) gone.Add(kv.Key);
        }
        for (int i = 0; i < gone.Count; i++)
        {
            piles.Remove(gone[i]);
            lastSeen.Remove(gone[i]);
        }
        gone.Clear();
        foreach (KeyValuePair<IntPtr, WinState> kv in wstates)
        {
            if (!segMap.ContainsKey(kv.Key)) gone.Add(kv.Key);
        }
        for (int i = 0; i < gone.Count; i++) wstates.Remove(gone[i]);
    }

    // ---------- one frame ----------
    public static void Frame()
    {
        if (Pixels == null || mode == 0) return;
        long now = Stopwatch.GetTimestamp();
        float dt = (float)(now - lastTicks) / (float)Stopwatch.Frequency;
        lastTicks = now;
        if (dt > 0.1f) dt = 0.1f;
        if (dt < 0.001f) dt = 0.001f;
        clock += dt;
        wind = ((float)Math.Sin(clock * 0.17) * 14f + (float)Math.Sin(clock * 0.53) * 5f) * unit;
        if (clock - lastEnum > 0.07f)
        {
            lastEnum = clock;
            EnumNow();
        }

        StepParticles(dt);
        StepShed(dt);
        StepRests(dt);

        Array.Clear(Pixels, 0, Pixels.Length);
        DrawPiles();
        DrawRests();
        for (int i = 0; i < ps.Length; i++) DrawParticle(ps[i]);
        for (int i = 0; i < shed.Count; i++) DrawParticle(shed[i]);
    }

    static void Respawn(ref P p, bool anywhere)
    {
        p.X = (float)(rnd.NextDouble() * (bufW + 100) - 70);
        if (anywhere) p.Y = (float)(rnd.NextDouble() * bufH);
        else p.Y = -6f - (float)(rnd.NextDouble() * 50);
        p.Phase = (float)(rnd.NextDouble() * 6.28);
        p.Vx = 0f;
        float k = (float)rnd.NextDouble();
        if (mode == 1)
        {
            // all flakes are the same plain dot; the speed differs a little so they do not fall in step
            p.Size = SnowRadius * unit;
            p.Vy = (18f + (float)rnd.NextDouble() * 10f) * unit;
            p.Vt = p.Vy;
            p.Alpha = 0.55f + 0.3f * (float)rnd.NextDouble();
            p.Color = rnd.Next(100000);
            p.Spin = 0.8f + (float)rnd.NextDouble() * 0.9f;
            p.Angle = (float)(rnd.NextDouble() * 6.28);
        }
        else
        {
            p.Size = (2.6f + k * 1.6f) * unit;
            p.Vy = (24f + (float)rnd.NextDouble() * 24f) * unit;
            p.Vt = p.Vy;
            p.Alpha = 1f;
            p.Spin = 1.0f + (float)rnd.NextDouble() * 1.6f;
            p.Angle = (float)(rnd.NextDouble() * 6.28);
            p.Color = rnd.Next(LeafR.Length);
        }
    }

    static void StepParticles(float dt)
    {
        for (int i = 0; i < ps.Length; i++)
        {
            float oldY = ps[i].Y;
            float vx;
            ps[i].Phase += dt * ps[i].Spin;
            if (mode == 1)
            {
                ps[i].Angle += dt * (ps[i].Spin - 1.2f);
                vx = (float)Math.Sin(ps[i].Phase) * 9f * unit + wind * (0.6f + ps[i].Size / unit * 0.2f);
            }
            else
            {
                ps[i].Angle += dt * 0.6f * ps[i].Spin * (float)Math.Cos(ps[i].Phase);
                vx = (float)Math.Sin(ps[i].Phase) * 34f * unit + wind * 1.5f;
            }
            ps[i].X += vx * dt;
            ps[i].Y += ps[i].Vy * dt;

            if (CheckLanding(ref ps[i], oldY))
            {
                Respawn(ref ps[i], false);
                continue;
            }
            if (ps[i].Y > bufH + 12 || ps[i].X > bufW + 80 || ps[i].X < -90) Respawn(ref ps[i], false);
        }
    }

    // snow and leaves that fell off a shaken window
    static void StepShed(float dt)
    {
        for (int i = shed.Count - 1; i >= 0; i--)
        {
            P p = shed[i];
            float oldY = p.Y;
            p.Vy += (p.Vt - p.Vy) * Math.Min(1f, 2.5f * dt);
            p.Vx -= p.Vx * Math.Min(1f, 1.5f * dt);
            p.Phase += dt * p.Spin;
            float sway;
            if (mode == 1)
            {
                p.Angle += dt * (p.Spin - 1.2f);
                sway = (float)Math.Sin(p.Phase) * 9f * unit;
            }
            else
            {
                p.Angle += dt * 0.6f * p.Spin * (float)Math.Cos(p.Phase);
                sway = (float)Math.Sin(p.Phase) * 34f * unit;
            }
            p.X += (p.Vx + sway) * dt;
            p.Y += p.Vy * dt;
            if (CheckLanding(ref p, oldY) || p.Y > bufH + 12 || p.X > bufW + 80 || p.X < -90)
            {
                shed.RemoveAt(i);
                continue;
            }
            shed[i] = p;
        }
    }

    static bool CheckLanding(ref P p, float oldY)
    {
        for (int s = 0; s < segs.Count; s++)
        {
            Seg g = segs[s];
            if (oldY >= g.Top || p.X < g.Left || p.X >= g.Right) continue;
            float surface = g.Top;
            if (mode == 1)
            {
                float[] h = PileOf(g);
                int c = (int)(p.X - g.Left);
                if (c >= 0 && c < h.Length) surface -= h[c];
            }
            if (p.Y < surface) continue;
            if (!InSpans(g, p.X)) continue;
            if (mode == 1) AddSnow(g, p.X);
            else AddLeaf(g, ref p);
            return true;
        }
        return false;
    }

    // ---------- shaking ----------
    static void Shake(Seg g, float jolt, float vx)
    {
        float limit = JoltLimit * unit;
        if (mode == 1)
        {
            float[] h;
            if (!piles.TryGetValue(g.Hwnd, out h)) return;
            float frac = Math.Min(0.7f, 0.2f + (jolt - limit) / (limit * 3f));
            for (int c = 1; c < h.Length - 1 && shed.Count < 700; c += 2)
            {
                if (h[c] < 0.3f * unit) continue;
                float take = h[c] * frac;
                h[c] -= take;
                h[c + 1] -= h[c + 1] * frac;
                int n = (int)(take / (0.5f * unit) + (float)rnd.NextDouble());
                for (int k = 0; k < n && shed.Count < 700; k++)
                {
                    P p = new P();
                    p.X = g.Left + c + (float)rnd.NextDouble() * 2f;
                    p.Y = g.Top + (float)rnd.NextDouble() * 3f * unit;
                    p.Size = SnowRadius * unit;
                    p.Alpha = 0.55f + 0.3f * (float)rnd.NextDouble();
                    p.Color = rnd.Next(100000);
                    p.Vy = (float)rnd.NextDouble() * 20f * unit;
                    p.Vt = (90f + (float)rnd.NextDouble() * 70f) * unit;
                    p.Vx = ((float)rnd.NextDouble() - 0.5f) * 50f * unit - vx * 0.1f;
                    p.Phase = (float)(rnd.NextDouble() * 6.28);
                    p.Spin = 1f + (float)rnd.NextDouble();
                    p.Angle = (float)(rnd.NextDouble() * 6.28);
                    shed.Add(p);
                }
            }
        }
        else
        {
            for (int i = rests.Count - 1; i >= 0; i--)
            {
                Rest r = rests[i];
                if (r.Hwnd != g.Hwnd) continue;
                rests.RemoveAt(i);
                if (shed.Count >= 700) continue;
                P p = new P();
                p.X = g.Left + r.RelX;
                p.Y = g.Top + 1f;
                p.Size = r.A;
                p.Alpha = 1f;
                p.Vy = 0f;
                p.Vt = (35f + (float)rnd.NextDouble() * 25f) * unit;
                p.Vx = ((float)rnd.NextDouble() - 0.5f) * 60f * unit - vx * 0.1f;
                p.Phase = (float)(rnd.NextDouble() * 6.28);
                p.Spin = 1f + (float)rnd.NextDouble() * 1.6f;
                p.Angle = r.Angle;
                p.Color = r.Color;
                shed.Add(p);
            }
        }
    }

    // ---------- snow piles ----------
    static float[] PileOf(Seg g)
    {
        int len = (int)(g.Right - g.Left) + 2;
        float[] h;
        if (!piles.TryGetValue(g.Hwnd, out h))
        {
            h = new float[len];
            piles[g.Hwnd] = h;
        }
        else if (h.Length != len)
        {
            float[] bigger = new float[len];
            Array.Copy(h, bigger, Math.Min(h.Length, len));
            h = bigger;
            piles[g.Hwnd] = h;
        }
        return h;
    }

    static void AddSnow(Seg g, float x)
    {
        float[] h = PileOf(g);
        int c = (int)(x - g.Left);
        if (c < 1 || c >= h.Length - 1) return;
        float cap = (g.Hwnd == new IntPtr(-1) ? 4.5f : 8f) * unit;
        if (h[c] >= cap)
        {
            int best = c;
            for (int d = -3; d <= 3; d++)
            {
                int j = c + d;
                if (j >= 1 && j < h.Length - 1 && h[j] < h[best]) best = j;
            }
            c = best;
        }
        for (int k = -2; k <= 2; k++)
        {
            int j = c + k;
            if (j >= 1 && j < h.Length - 1 && h[j] < cap) h[j] += SnowSpread[k + 2] * unit;
        }
        // the pile slumps: neighbouring columns do not differ much
        int from = Math.Max(1, c - 6);
        int to = Math.Min(h.Length - 2, c + 6);
        float step = 0.15f * unit;
        float lim = 0.9f * unit;
        for (int pass = 0; pass < 3; pass++)
        {
            for (int i = from; i <= to; i++)
            {
                float d = h[i] - h[i + 1];
                if (d > lim)
                {
                    h[i] -= step;
                    h[i + 1] += step;
                }
                else if (d < -lim)
                {
                    h[i] += step;
                    h[i + 1] -= step;
                }
            }
        }
    }

    // deterministic noise: the same window column always gets the same relief and grain
    static uint HashU(int a, int b)
    {
        unchecked
        {
            uint v = (uint)(a * 374761393) + (uint)(b * 668265263);
            v = (v ^ (v >> 13)) * 1274126177u;
            return v ^ (v >> 16);
        }
    }

    static float Hash01(int a, int b)
    {
        return (HashU(a, b) & 0xFFFFFFu) / 16777216f;
    }

    static float Noise1(float x, int seed)
    {
        int i = (int)Math.Floor(x);
        float f = x - i;
        f = f * f * (3f - 2f * f);
        float a = Hash01(i, seed);
        float b = Hash01(i + 1, seed);
        return a + (b - a) * f;
    }

    static int Clamp255(float v)
    {
        if (v < 0f) return 0;
        if (v > 255f) return 255;
        return (int)v;
    }

    // a fixed grain / speckle / spark pattern, built once; every window reads it at its own offset,
    // so the snow keeps the same texture when the window moves
    static void BuildTexture()
    {
        texFine = new float[TexW * TexH];
        texSpec = new float[TexW * TexH];
        texSite = new float[TexW * TexH];
        texPhase = new float[TexW * TexH];
        int coarse = Math.Max(1, (int)(1.5f * unit));
        for (int ry = 0; ry < TexH; ry++)
        {
            for (int c = 0; c < TexW; c++)
            {
                int i = ry * TexW + c;
                float grain = (Hash01(c * 3 + 5, ry * 7 + 3) - 0.5f) * 12f + (Hash01((c / coarse) * 5 + 11, (ry / coarse) * 9 + 1) - 0.5f) * 8f;
                // faint wind ripples
                float rip = (float)Math.Sin((c * 0.22f - ry * 0.5f) / unit + Noise1(c / (9f * unit), 21) * 5f) * 4f;
                texFine[i] = grain + rip;
                float sh = Hash01(c * 5 + 9, ry * 3 + 17);
                float spec = 0f;
                if (sh > 0.94f) spec = 16f * (sh - 0.94f) / 0.06f;
                else if (sh < 0.05f) spec = -9f * (0.05f - sh) / 0.05f;
                texSpec[i] = spec;
                float site = Hash01(c * 13 + 3, ry * 11 + 5);
                texSite[i] = site > 0.988f ? (site - 0.988f) / 0.012f : -1f;
                texPhase[i] = Hash01(c + 7, ry + 99) * 6.2832f;
            }
        }
    }

    // a twinkling spark: a white point with a cross of coloured, fading arms (white on white snow would not show)
    static void Glint(int x, int y, float strength, int r, int g, int b, int arm)
    {
        Blend(x, y, 255, 255, 255, Math.Min(1f, 0.95f * strength));
        for (int a = 1; a <= arm; a++)
        {
            float f = strength * (1f - (float)(a - 1) / (float)arm) * 0.75f;
            Blend(x - a, y, r, g, b, f);
            Blend(x + a, y, r, g, b, f);
            Blend(x, y - a, r, g, b, f);
            Blend(x, y + a, r, g, b, f * 0.7f);
        }
    }

    static void DrawPiles()
    {
        if (mode != 1) return;
        for (int s = 0; s < segs.Count; s++)
        {
            Seg g = segs[s];
            float[] h;
            if (!piles.TryGetValue(g.Hwnd, out h)) continue;
            bool isFloor = g.Hwnd == new IntPtr(-1);
            float width = g.Right - g.Left;
            float round = 4f * unit;
            int baseY = (int)g.Top;
            int n = h.Length;
            int seed = unchecked((int)(g.Hwnd.ToInt64() * 31L)) & 0x7FFF;

            // the visible surface: smoothed height map, round corners, drifts of several sizes
            if (surf.Length < n) surf = new float[n];
            for (int c = 0; c < n; c++)
            {
                if (c < 2 || c >= n - 2)
                {
                    surf[c] = 0f;
                    continue;
                }
                float hs = (h[c - 2] + 2f * h[c - 1] + 3f * h[c] + 2f * h[c + 1] + h[c + 2]) / 9f;
                if (!isFloor)
                {
                    float fromEdge = Math.Min(c, width - c);
                    if (fromEdge < round) hs *= Math.Max(0f, fromEdge / round);
                }
                float rel = 0.45f * Noise1(c / (14f * unit), seed) + 0.27f * Noise1(c / (5f * unit), seed + 7)
                          + 0.18f * Noise1(c / (2.2f * unit), seed + 13) + 0.10f * Hash01(c, seed + 3);
                surf[c] = hs * (0.74f + 0.52f * rel);
            }

            for (int k = 0; k + 1 < g.Spans.Count; k += 2)
            {
                int x0 = (int)Math.Ceiling(g.Spans[k]);
                int x1 = (int)Math.Floor(g.Spans[k + 1]);
                for (int x = x0; x < x1; x++)
                {
                    int c = (int)(x + 0.5f - g.Left);
                    if (c < 2 || c >= n - 2) continue;
                    float hh = surf[c];
                    if (hh < 0.12f * unit) continue;

                    // light comes from the upper left: broad drifts and small bumps both catch it
                    int cl = Math.Max(0, c - 3);
                    int cr = Math.Min(n - 1, c + 3);
                    float broad = (surf[cr] - surf[cl]) / (float)(cr - cl);
                    int ml = Math.Max(0, c - 1);
                    int mr = Math.Min(n - 1, c + 1);
                    float small = (surf[mr] - surf[ml]) / (float)(mr - ml) / unit;
                    float lit = 0.5f + broad * 1.6f + small * 1.1f;
                    if (lit < 0f) lit = 0f;
                    if (lit > 1f) lit = 1f;
                    float lg = (lit - 0.5f) * 2f;

                    float edge = g.Top - hh;
                    int yi = (int)Math.Floor(edge);
                    float cov = 1f - (edge - yi);
                    float topLayer = 4f * unit;
                    float rimDepth = 1.3f * unit;
                    float glintDepth = 3.6f * unit;
                    float aoDepth = 1.7f * unit;
                    int tc = (c + seed * 37) & (TexW - 1);

                    // powdery fluff and loose grains above the top edge
                    if (hh > 1.2f * unit)
                    {
                        float fz = Hash01(c + seed, 77);
                        if (fz > 0.4f) Blend(x, yi - 1, 244, 249, 255, 0.34f * (fz - 0.4f) / 0.6f);
                        if (fz > 0.72f) Blend(x, yi - 2, 244, 249, 255, 0.2f * (fz - 0.72f) / 0.28f);
                        if (Hash01(c * 7 + seed, 31) > 0.985f) Blend(x, yi - 2 - (int)unit, 250, 252, 255, 0.5f);
                    }

                    for (int y = yi; y < baseY; y++)
                    {
                        float below = y - edge;
                        float depth = below / hh;
                        if (depth < 0f) depth = 0f;
                        if (depth > 1f) depth = 1f;
                        int ry = baseY - y;
                        int ti = (ry & (TexH - 1)) * TexW + tc;

                        // bright white under the surface, cooler blue-grey towards the window
                        float r = 244f - 54f * depth;
                        float gg = 250f - 38f * depth;
                        float b = 255f - 17f * depth;
                        if (below < topLayer)
                        {
                            // light and shadow act on the top layer
                            float w = 1f - below / topLayer;
                            w *= w;
                            r += lg * 30f * w;
                            gg += lg * 19f * w;
                            b += lg * 6f * w;
                            if (below < rimDepth)
                            {
                                float rim = (1f - below / rimDepth) * (0.3f + 0.45f * lit);
                                r += (255f - r) * rim;
                                gg += (255f - gg) * rim;
                                b += (255f - b) * rim;
                            }
                        }
                        // contact shadow where the pile meets the window
                        if (ry < aoDepth)
                        {
                            float ao = 0.88f + 0.12f * (float)ry / aoDepth;
                            r *= ao;
                            gg *= ao;
                            b *= ao;
                        }
                        float add = texFine[ti];
                        if (below < 3f * unit) add += texSpec[ti];
                        float al = 0.97f;
                        if (y == yi) al *= cov;
                        Blend(x, y, Clamp255(r + add), Clamp255(gg + add), Clamp255(b + add * 0.6f), al);

                        // glitter: tiny crystals twinkling in the top layer, some with a cross of light
                        float site = texSite[ti];
                        if (site >= 0f && below < glintDepth)
                        {
                            float tw = (float)Math.Sin(clock * (1.6f + 2.2f * site) + texPhase[ti]);
                            if (tw > 0.5f)
                            {
                                float ga = (tw - 0.5f) / 0.5f;
                                int arm = Math.Max(1, (int)(unit * (0.6f + 1.6f * site)));
                                if (site < 0.33f) Glint(x, y, ga, 120, 210, 255, arm);
                                else if (site < 0.66f) Glint(x, y, ga, 255, 170, 225, arm);
                                else Glint(x, y, ga, 255, 214, 120, arm);
                            }
                        }
                    }

                    // a soft shadow of the pile on the window frame
                    if (!isFloor)
                    {
                        float sd = 2.2f * unit;
                        float strength = Math.Min(1f, hh / (2f * unit));
                        for (int j = 0; j < (int)Math.Ceiling(sd); j++)
                        {
                            Blend(x, baseY + j, 14, 22, 44, 0.2f * strength * (1f - j / sd));
                        }
                    }
                }
            }
        }
    }

    // ---------- leaves lying on windows ----------
    static void AddLeaf(Seg g, ref P p)
    {
        int count = 0;
        for (int i = 0; i < rests.Count; i++)
        {
            if (rests[i].Hwnd == g.Hwnd) count++;
        }
        if (count >= 14) return;
        Rest r = new Rest();
        r.Hwnd = g.Hwnd;
        r.RelX = p.X - g.Left;
        r.Angle = (float)(rnd.NextDouble() - 0.5) * 1.4f;
        r.A = p.Size;
        r.B = Math.Max(0.9f * unit, p.Size * 0.35f);
        r.Age = 0f;
        r.Life = 25f + (float)rnd.NextDouble() * 25f;
        r.Color = p.Color;
        rests.Add(r);
    }

    static void StepRests(float dt)
    {
        for (int i = rests.Count - 1; i >= 0; i--)
        {
            Rest r = rests[i];
            r.Age += dt;
            if (r.Age > r.Life || !segMap.ContainsKey(r.Hwnd)) rests.RemoveAt(i);
        }
    }

    static void DrawRests()
    {
        for (int i = 0; i < rests.Count; i++)
        {
            Rest r = rests[i];
            Seg g;
            if (!segMap.TryGetValue(r.Hwnd, out g)) continue;
            if (r.RelX > g.Right - g.Left) continue;
            float x = g.Left + r.RelX;
            if (x < 0f || x > bufW || !InSpans(g, x)) continue;
            float fade = Math.Min(1f, (r.Life - r.Age) / 3f);
            Leaf(x, g.Top - r.B * 0.8f, r.A, r.B, r.Angle, LeafR[r.Color], LeafG[r.Color], LeafB[r.Color], 0.95f * fade);
        }
    }

    // ---------- falling things ----------
    static void DrawParticle(P p)
    {
        if (p.Y < -12f || p.Y > bufH + 12) return;
        if (mode == 1)
        {
            DrawSnowflake(p);
        }
        else
        {
            float flat = 0.3f + 0.7f * Math.Abs((float)Math.Cos(p.Phase * 1.3f));
            int c = p.Color;
            Leaf(p.X, p.Y, p.Size, p.Size * 0.45f * flat + 0.4f * unit, p.Angle, LeafR[c], LeafG[c], LeafB[c], 0.95f);
        }
    }

    // a soft translucent dot; every flake has its own slightly uneven outline
    static void DrawSnowflake(P p)
    {
        float e1 = 0.035f + 0.045f * Hash01(p.Color, 11);
        float e2 = 0.02f + 0.03f * Hash01(p.Color, 12);
        Blob(p.X, p.Y, p.Size, p.Angle, e1, e2, 250, 252, 255, p.Alpha);
    }

    // the radius changes a little with the direction (two gentle waves), the edge is feathered
    static void Blob(float cx, float cy, float rad, float angle, float e1, float e2, int r, int g, int b, float a)
    {
        float ext = rad * (1f + e1 + e2) + 1.5f;
        int x0 = (int)Math.Floor(cx - ext);
        int x1 = (int)Math.Ceiling(cx + ext);
        int y0 = (int)Math.Floor(cy - ext);
        int y1 = (int)Math.Ceiling(cy + ext);
        float soft = 0.3f * rad + 0.5f;
        float ca = (float)Math.Cos(angle);
        float sa = (float)Math.Sin(angle);
        float cb = (float)Math.Cos(angle * 0.5f);
        float sb = (float)Math.Sin(angle * 0.5f);
        for (int y = y0; y <= y1; y++)
        {
            for (int x = x0; x <= x1; x++)
            {
                float dx = x + 0.5f - cx;
                float dy = y + 0.5f - cy;
                float d = (float)Math.Sqrt(dx * dx + dy * dy);
                if (d > ext) continue;
                float rr = rad;
                if (d > 0.0001f)
                {
                    float ux = dx / d;
                    float uy = dy / d;
                    float c1 = ux * ca + uy * sa;
                    float c2 = 2f * c1 * c1 - 1f;
                    float c3b = ux * cb - uy * sb;
                    float c3 = 4f * c3b * c3b * c3b - 3f * c3b;
                    rr = rad * (1f + e1 * c2 + e2 * c3);
                }
                float cov = (rr + 0.5f - d) / soft;
                if (cov <= 0f) continue;
                if (cov > 1f) cov = 1f;
                cov = cov * cov * (3f - 2f * cov);
                float core = 0.82f + 0.18f * (1f - Math.Min(1f, d / rr));
                Blend(x, y, r, g, b, a * cov * core);
            }
        }
    }

    // ---------- drawing ----------
    // premultiplied "over": the buffer is Pbgra32
    static void Blend(int x, int y, int r, int g, int b, float a)
    {
        if (x < 0 || y < 0 || x >= bufW || y >= bufH || a <= 0.004f) return;
        if (a > 1f) a = 1f;
        int i = y * bufW + x;
        int dst = Pixels[i];
        int sa = (int)(a * 255f + 0.5f);
        int ia = 255 - sa;
        int da = (dst >> 24) & 255;
        int dr = (dst >> 16) & 255;
        int dg = (dst >> 8) & 255;
        int db = dst & 255;
        int na = Math.Min(255, sa + (da * ia + 127) / 255);
        int nr = Math.Min(255, (r * sa + 127) / 255 + (dr * ia + 127) / 255);
        int ng = Math.Min(255, (g * sa + 127) / 255 + (dg * ia + 127) / 255);
        int nb = Math.Min(255, (b * sa + 127) / 255 + (db * ia + 127) / 255);
        Pixels[i] = (na << 24) | (nr << 16) | (ng << 8) | nb;
    }

    static void Disc(float cx, float cy, float rad, int r, int g, int b, float a)
    {
        int x0 = (int)Math.Floor(cx - rad - 1f);
        int x1 = (int)Math.Ceiling(cx + rad + 1f);
        int y0 = (int)Math.Floor(cy - rad - 1f);
        int y1 = (int)Math.Ceiling(cy + rad + 1f);
        for (int y = y0; y <= y1; y++)
        {
            for (int x = x0; x <= x1; x++)
            {
                float dx = x + 0.5f - cx;
                float dy = y + 0.5f - cy;
                float d = (float)Math.Sqrt(dx * dx + dy * dy);
                float cov = rad + 0.5f - d;
                if (cov <= 0f) continue;
                if (cov > 1f) cov = 1f;
                Blend(x, y, r, g, b, a * cov);
            }
        }
    }

    static void Line(float x0, float y0, float x1, float y1, int r, int g, int b, float a)
    {
        float dx = x1 - x0;
        float dy = y1 - y0;
        int steps = (int)(Math.Sqrt(dx * dx + dy * dy) * 1.5f) + 1;
        for (int s = 0; s <= steps; s++)
        {
            float t = (float)s / (float)steps;
            Disc(x0 + dx * t, y0 + dy * t, 0.5f, r, g, b, a * 0.6f);
        }
    }

    // a leaf: a pointed oval with half-length a and half-width b, turned by angle
    static void Leaf(float cx, float cy, float a, float b, float angle, int r, int g, int bl, float alpha)
    {
        float ca = (float)Math.Cos(angle);
        float sa = (float)Math.Sin(angle);
        int ext = (int)Math.Ceiling(Math.Max(a, b)) + 1;
        int xs = (int)Math.Floor(cx);
        int ys = (int)Math.Floor(cy);
        for (int y = ys - ext; y <= ys + ext; y++)
        {
            for (int x = xs - ext; x <= xs + ext; x++)
            {
                float dx = x + 0.5f - cx;
                float dy = y + 0.5f - cy;
                float u = (dx * ca + dy * sa) / a;
                float v = (-dx * sa + dy * ca) / b;
                float lens = 1f - u * u;
                if (lens <= 0f) continue;
                float edge = Math.Abs(v) - lens;
                float cov = 0.5f - edge * b;
                if (cov <= 0f) continue;
                if (cov > 1f) cov = 1f;
                Blend(x, y, r, g, bl, alpha * cov);
            }
        }
    }
}
