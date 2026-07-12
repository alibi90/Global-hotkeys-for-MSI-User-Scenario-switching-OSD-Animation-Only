# HotkeyListener.ps1 - global hotkeys for MSI User Scenario switching.
# Ctrl+Alt+1 = Extreme Performance   Ctrl+Alt+2 = Balanced
# Ctrl+Alt+3 = Silent                Ctrl+Alt+4 = Super ECO
# Shows a translucent black pill OSD; the mode text pops in one letter at a
# time (staggered scale-bounce), holds, then shrinks and fades out.
# Text is colored per mode.
# Runs non-elevated in the user session; triggers elevated scheduled tasks.
# To change hotkeys: edit the RegisterHotKey calls below, then restart the
# 'listener' task in Task Scheduler (folder MSIScenarioHotkeys) or log off/on.

$ErrorActionPreference = 'Stop'

# single instance guard
$created = $false
$mutex = New-Object System.Threading.Mutex($true, 'Global\MSIScenarioHotkeyListener', [ref]$created)
if (-not $created) { exit 0 }

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

Add-Type -ReferencedAssemblies System.Windows.Forms, System.Drawing -TypeDefinition @'
using System;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Text;
using System.Runtime.InteropServices;
using System.Windows.Forms;

// Layered-window OSD: per-pixel alpha, translucent black pill, pop-in text animation.
public class OsdForm : Form
{
    [DllImport("user32.dll")] static extern IntPtr GetDC(IntPtr hWnd);
    [DllImport("user32.dll")] static extern int ReleaseDC(IntPtr hWnd, IntPtr hDC);
    [DllImport("gdi32.dll")] static extern IntPtr CreateCompatibleDC(IntPtr hDC);
    [DllImport("gdi32.dll")] static extern bool DeleteDC(IntPtr hDC);
    [DllImport("gdi32.dll")] static extern IntPtr SelectObject(IntPtr hDC, IntPtr hObj);
    [DllImport("gdi32.dll")] static extern bool DeleteObject(IntPtr hObj);
    [DllImport("user32.dll")] static extern bool UpdateLayeredWindow(IntPtr hwnd, IntPtr hdcDst,
        ref Point pptDst, ref Size psize, IntPtr hdcSrc, ref Point pptSrc,
        int crKey, ref BLENDFUNCTION pblend, int dwFlags);

    [StructLayout(LayoutKind.Sequential, Pack = 1)]
    struct BLENDFUNCTION { public byte BlendOp, BlendFlags, SourceConstantAlpha, AlphaFormat; }
    const int ULW_ALPHA = 2;

    // --- design constants (tweak here) ---
    const int W = 520, H = 110;          // pill size (was 400x84, +30%)
    const double PillOpacity = 0.30;     // black bg: 0.30 opaque = 70% transparent
    const int PillFadeMs = 130;          // pill fades in this fast at the start
    const int TargetInMs = 1500;         // whole word finishes appearing near here
    const int CharPopMs = 300;           // each letter's own pop duration
    const int CharFadeMs = 150;          // each letter's own fade-in
    const int MinStagger = 45;           // clamp for gap between letters (long words)
    const int MaxStagger = 210;          // clamp for gap between letters (short words)
    const int HoldMs = 1000;             // fully visible after the last letter lands
    const int PopOutMs = 260;            // whole word shrink + fade out
    const double StartScale = 0.30;      // letter scale at the start of its pop
    const double EndScale = 0.70;        // word scale at the end of the pop-out
    const double BackOvershoot = 1.60;   // >0 gives the springy per-letter overshoot
    const float GlyphHeightFactor = 0.82f; // visible letter height as fraction of font em
    const float PadX = 24, PadY = 10;    // inner margin inside the pill (smaller = bigger text)

    Timer anim;
    Bitmap bmp;
    Stopwatch clock = new Stopwatch();
    int total, inTotal;
    double stagger;

    string curText = "";
    Color curColor = Color.White;
    FontFamily family;
    FontStyle familyStyle;
    Font layoutFont;
    float[] charCenterX = new float[0];  // per-character horizontal center in the pill
    StringFormat sfCenter, sfTypo;

    public OsdForm()
    {
        FormBorderStyle = FormBorderStyle.None;
        ShowInTaskbar = false;
        StartPosition = FormStartPosition.Manual;
        Size = new Size(W, H);

        family = ResolveFamily(new[] { "Montserrat Black", "Arial Black", "Segoe UI Black" });
        familyStyle = family.IsStyleAvailable(FontStyle.Regular) ? FontStyle.Regular : FontStyle.Bold;

        sfCenter = new StringFormat(StringFormat.GenericTypographic);
        sfCenter.Alignment = StringAlignment.Center;
        sfCenter.LineAlignment = StringAlignment.Center;
        sfCenter.FormatFlags |= StringFormatFlags.NoWrap | StringFormatFlags.MeasureTrailingSpaces;
        sfTypo = new StringFormat(StringFormat.GenericTypographic);
        sfTypo.FormatFlags |= StringFormatFlags.MeasureTrailingSpaces;

        anim = new Timer();
        anim.Interval = 16;   // ~60 fps
        anim.Tick += OnTick;
    }

    static FontFamily ResolveFamily(string[] names)
    {
        foreach (var n in names) { try { return new FontFamily(n); } catch { } }
        return FontFamily.GenericSansSerif;
    }

    protected override bool ShowWithoutActivation { get { return true; } }

    protected override CreateParams CreateParams
    {
        get
        {
            var cp = base.CreateParams;
            // WS_EX_LAYERED | WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW | WS_EX_TOPMOST
            cp.ExStyle |= 0x80000 | 0x08000000 | 0x80 | 0x8;
            return cp;
        }
    }

    protected override void OnPaintBackground(PaintEventArgs e) { }

    static GraphicsPath Pill(RectangleF r)
    {
        float d = r.Height;
        var gp = new GraphicsPath();
        gp.AddArc(r.X, r.Y, d, d, 90, 180);
        gp.AddArc(r.Right - d, r.Y, d, d, 270, 180);
        gp.CloseFigure();
        return gp;
    }

    // Advance width of a single character (spaces get a sensible fixed width).
    float CharAdvance(Graphics g, char c, Font f)
    {
        if (c == ' ') return f.Size * 0.32f;
        return g.MeasureString(c.ToString(), f, PointF.Empty, sfTypo).Width;
    }

    float TextWidth(Graphics g, string text, Font f)
    {
        float w = 0;
        foreach (char c in text) w += CharAdvance(g, c, f);
        return w;
    }

    // Largest font (in this family) whose text fits maxW x maxH (using per-char layout).
    Font FitFont(Graphics g, string text, float maxW, float maxH)
    {
        float lo = 8, hi = 96, best = 8;
        for (int i = 0; i < 14; i++)
        {
            float mid = (lo + hi) / 2f;
            using (var f = new Font(family, mid, familyStyle, GraphicsUnit.Pixel))
            {
                if (TextWidth(g, text, f) <= maxW && f.Size * GlyphHeightFactor <= maxH) { best = mid; lo = mid; }
                else hi = mid;
            }
        }
        return new Font(family, best, familyStyle, GraphicsUnit.Pixel);
    }

    static double EaseOutBack(double p)
    {
        double c1 = BackOvershoot, c3 = c1 + 1;
        double t = p - 1;
        return 1 + c3 * t * t * t + c1 * t * t;
    }
    static double Clamp01(double v) { return v < 0 ? 0 : (v > 1 ? 1 : v); }

    // Compute the per-letter layout and timing for the current text.
    void BuildLayout()
    {
        if (bmp == null) bmp = new Bitmap(W, H, System.Drawing.Imaging.PixelFormat.Format32bppArgb);
        using (var g = Graphics.FromImage(bmp))
        {
            g.TextRenderingHint = TextRenderingHint.AntiAlias;
            float maxW = (float)((W - PadX * 2) / 1.12);   // headroom for overshoot
            float maxH = (float)((H - PadY * 2) / 1.12);

            if (layoutFont != null) layoutFont.Dispose();
            layoutFont = FitFont(g, curText, maxW, maxH);

            int n = curText.Length;
            charCenterX = new float[n];
            float totalW = TextWidth(g, curText, layoutFont);
            float x = (W - totalW) / 2f;
            for (int i = 0; i < n; i++)
            {
                float adv = CharAdvance(g, curText[i], layoutFont);
                charCenterX[i] = x + adv / 2f;
                x += adv;
            }

            stagger = (n > 1) ? (double)(TargetInMs - CharPopMs) / (n - 1) : 0;
            if (stagger < MinStagger) stagger = MinStagger;
            if (stagger > MaxStagger) stagger = MaxStagger;
            inTotal = (int)((n - 1) * stagger) + CharPopMs;
            total = inTotal + HoldMs + PopOutMs;
        }
    }

    // Draw one frame. tMs drives the per-letter pop-in; outScale shrinks the whole word.
    void Render(double tMs, double outScale)
    {
        if (bmp == null) return;
        using (var g = Graphics.FromImage(bmp))
        {
            g.Clear(Color.Transparent);
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.InterpolationMode = InterpolationMode.HighQualityBicubic;
            g.TextRenderingHint = TextRenderingHint.AntiAlias;

            // translucent black pill (quick fade-in)
            double pillF = Clamp01(tMs / PillFadeMs);
            var rect = new RectangleF(1, 1, W - 2, H - 2);
            int bgA = (int)(255 * PillOpacity * pillF);
            using (var path = Pill(rect))
            {
                using (var fill = new SolidBrush(Color.FromArgb(bgA, 0, 0, 0)))
                    g.FillPath(fill, path);
                using (var pen = new Pen(Color.FromArgb((int)(bgA * 0.7), curColor), 1.4f))
                    g.DrawPath(pen, path);
            }

            // global shrink (used only during pop-out) about the pill center
            var gst = g.Save();
            g.TranslateTransform(W / 2f, H / 2f);
            g.ScaleTransform((float)outScale, (float)outScale);
            g.TranslateTransform(-W / 2f, -H / 2f);

            for (int i = 0; i < curText.Length; i++)
            {
                char c = curText[i];
                if (c == ' ') continue;
                double localStart = i * stagger;
                if (tMs < localStart) continue;            // this letter hasn't popped yet
                double lp = Clamp01((tMs - localStart) / CharPopMs);
                double cscale = StartScale + (1.0 - StartScale) * EaseOutBack(lp);
                int ca = (int)(255 * Clamp01((tMs - localStart) / CharFadeMs));
                using (var brush = new SolidBrush(Color.FromArgb(ca, curColor)))
                {
                    var st = g.Save();
                    g.TranslateTransform(charCenterX[i], H / 2f);
                    g.ScaleTransform((float)cscale, (float)cscale);
                    g.DrawString(c.ToString(), layoutFont, brush, 0, 0, sfCenter);
                    g.Restore(st);
                }
            }
            g.Restore(gst);
        }
    }

    void Push(byte a)
    {
        if (bmp == null || !IsHandleCreated) return;
        IntPtr screenDc = GetDC(IntPtr.Zero);
        IntPtr memDc = CreateCompatibleDC(screenDc);
        IntPtr hBmp = bmp.GetHbitmap(Color.FromArgb(0));
        IntPtr oldBmp = SelectObject(memDc, hBmp);
        var size = new Size(W, H);
        var src = Point.Empty;
        var pos = Location;
        var blend = new BLENDFUNCTION { BlendOp = 0, BlendFlags = 0, SourceConstantAlpha = a, AlphaFormat = 1 };
        UpdateLayeredWindow(Handle, screenDc, ref pos, ref size, memDc, ref src, 0, ref blend, ULW_ALPHA);
        SelectObject(memDc, oldBmp);
        DeleteObject(hBmp);
        DeleteDC(memDc);
        ReleaseDC(IntPtr.Zero, screenDc);
    }

    public void ShowMode(string name, Color color)
    {
        curText = name;
        curColor = color;
        BuildLayout();
        var wa = Screen.PrimaryScreen.WorkingArea;
        Location = new Point(wa.Left + (wa.Width - W) / 2, wa.Bottom - H - 96);
        if (!Visible) Show();
        clock.Restart();          // restart the pop even if already showing
        Render(0, 1.0);
        Push(255);
        anim.Start();
    }

    void OnTick(object s, EventArgs e)
    {
        double t = clock.Elapsed.TotalMilliseconds;

        if (t < inTotal)                       // letters popping in one by one
        {
            Render(t, 1.0);
            Push(255);
        }
        else if (t < inTotal + HoldMs)         // all letters shown, holding
        {
            Render(inTotal, 1.0);
            Push(255);
        }
        else if (t < total)                    // whole word shrinks + fades out
        {
            double q = (t - inTotal - HoldMs) / PopOutMs;
            double outScale = 1.0 - (1.0 - EndScale) * (q * q);
            Render(inTotal, outScale);
            Push((byte)(255 * (1.0 - q)));
        }
        else
        {
            anim.Stop(); clock.Stop(); Hide();
        }
    }
}

public class MsiHotkeyForm : Form
{
    [DllImport("user32.dll")] static extern bool RegisterHotKey(IntPtr hWnd, int id, uint mods, uint vk);
    [DllImport("user32.dll")] static extern bool UnregisterHotKey(IntPtr hWnd, int id);

    const uint MOD_ALT = 0x1, MOD_CONTROL = 0x2, MOD_NOREPEAT = 0x4000;
    const int WM_HOTKEY = 0x0312;

    static readonly string[] Names = { "Extreme Performance", "Balanced", "Silent", "Super ECO" };
    static readonly string[] Tasks = { "extreme", "balanced", "silent", "eco" };
    static readonly Color[] Accents = {
        Color.FromArgb(255, 45, 45),    // extreme  - bright red
        Color.FromArgb(60, 150, 255),   // balanced - bright blue
        Color.FromArgb(0, 214, 224),    // silent   - bright cyan
        Color.FromArgb(45, 226, 104)    // super eco- bright green
    };

    NotifyIcon tray;
    OsdForm osd;

    public MsiHotkeyForm()
    {
        ShowInTaskbar = false;
        WindowState = FormWindowState.Minimized;

        osd = new OsdForm();

        tray = new NotifyIcon();
        tray.Icon = SystemIcons.Shield;
        tray.Text = "MSI Scenario Hotkeys: Ctrl+Alt+1..4";
        var menu = new ContextMenuStrip();
        for (int i = 0; i < 4; i++)
        {
            int idx = i;
            menu.Items.Add(Names[i] + "  (Ctrl+Alt+" + (i + 1) + ")", null, (s, e) => Fire(idx));
        }
        menu.Items.Add(new ToolStripSeparator());
        menu.Items.Add("Exit", null, (s, e) => { tray.Visible = false; Application.Exit(); });
        tray.ContextMenuStrip = menu;
        tray.Visible = true;

        for (int i = 0; i < 4; i++)
            RegisterHotKey(Handle, i + 1, MOD_CONTROL | MOD_ALT | MOD_NOREPEAT, (uint)(0x31 + i)); // '1'..'4'
    }

    protected override void SetVisibleCore(bool value) { base.SetVisibleCore(false); }

    protected override void WndProc(ref Message m)
    {
        if (m.Msg == WM_HOTKEY)
        {
            int id = m.WParam.ToInt32();
            if (id >= 1 && id <= 4) Fire(id - 1);
        }
        base.WndProc(ref m);
    }

    void Fire(int i)
    {
        var psi = new ProcessStartInfo("schtasks.exe", "/run /tn \"MSIScenarioHotkeys\\" + Tasks[i] + "\"");
        psi.WindowStyle = ProcessWindowStyle.Hidden;
        psi.CreateNoWindow = true;
        psi.UseShellExecute = false;
        Process.Start(psi);
        osd.ShowMode(Names[i], Accents[i]);
    }

    protected override void OnFormClosed(FormClosedEventArgs e)
    {
        for (int i = 1; i <= 4; i++) UnregisterHotKey(Handle, i);
        base.OnFormClosed(e);
    }
}
'@

[System.Windows.Forms.Application]::Run((New-Object MsiHotkeyForm))
[GC]::KeepAlive($mutex)
