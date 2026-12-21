// Investigator - windowed app.
// A small WinForms window with a WebView2 browser control. The checks themselves run in
// app\Investigator.ps1 (started hidden, with -Gui) which reports progress as JSON lines.
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Security.Principal;
using System.Text;
using System.Threading.Tasks;
using System.Web.Script.Serialization;
using System.Windows.Forms;
using Microsoft.Web.WebView2.Core;
using Microsoft.Web.WebView2.WinForms;

[assembly: AssemblyTitle("Investigator")]
[assembly: AssemblyProduct("Investigator")]
[assembly: AssemblyVersion("2.0.0.0")]
[assembly: AssemblyFileVersion("2.0.0.0")]

static class Program
{
    public const string Version = "2.2.0";
    public static string Root, AppDir, BinDir;

    [DllImport("user32.dll")] static extern bool SetProcessDPIAware();

    [STAThread]
    static int Main(string[] args)
    {
        Root = AppDomain.CurrentDomain.BaseDirectory.TrimEnd('\\', '/');
        AppDir = Path.Combine(Root, "app");
        BinDir = Path.Combine(AppDir, "bin");

        // Show every startup problem instead of closing silently
        Application.SetUnhandledExceptionMode(UnhandledExceptionMode.CatchException);
        Application.ThreadException += (s, e) => Fatal(e.Exception);
        AppDomain.CurrentDomain.UnhandledException += (s, e) => Fatal(e.ExceptionObject as Exception);

        // Started from inside the zip (Windows only extracts the exe to a temp folder)
        if (!File.Exists(Path.Combine(AppDir, "ui.html")) || !File.Exists(Path.Combine(AppDir, "Investigator.ps1")))
        {
            MessageBox.Show("Investigator cannot find its app folder next to the exe:\n\n" + AppDir +
                "\n\nThis happens when the exe is started from inside the zip. Right-click the zip, choose \"Extract All...\", then open the extracted Investigator folder and start Investigator.exe from there.",
                "Investigator", MessageBoxButtons.OK, MessageBoxIcon.Warning);
            return 1;
        }
        UnblockFolder(Root);

        // Opened from inside WinRAR / 7-Zip / Explorer's zip view: runs from a temp copy that is deleted later
        bool tempOk = Array.IndexOf(args, "--tempok") >= 0;
        string rl = Root.ToLowerInvariant(), tmp = Path.GetTempPath().TrimEnd('\\').ToLowerInvariant();
        if (!tempOk && (rl.StartsWith(tmp) || rl.Contains("\\rar$") || rl.Contains("\\7z")))
        {
            var r = MessageBox.Show("Investigator is running from a temporary folder:\n\n" + Root +
                "\n\nThis happens when you open it straight from WinRAR, 7-Zip or the zip file. Saved results are deleted when that program closes.\n\nBetter: close this, right-click the zip, choose \"Extract All...\" (or \"Extract here\"), and start Investigator.exe from the extracted folder.\n\nContinue anyway?",
                "Investigator", MessageBoxButtons.YesNo, MessageBoxIcon.Warning, MessageBoxDefaultButton.Button2);
            if (r != DialogResult.Yes) return 1;
            tempOk = true;
        }

        bool noAdmin = Array.IndexOf(args, "--noadmin") >= 0;
        if (!noAdmin && !IsAdmin())
        {
            try
            {
                var psi = new ProcessStartInfo(Assembly.GetExecutingAssembly().Location)
                { UseShellExecute = true, Verb = "runas", WorkingDirectory = Root, Arguments = tempOk ? "--tempok" : "" };
                Process.Start(psi);
                return 0;
            }
            catch
            {
                // "No" on the prompt, or a standard account without an administrator password
                var r = MessageBox.Show("Investigator works best with administrator rights (SSD health, Secure Boot, TPM and some battery data need them).\n\nContinue without them? Those checks will show as \"not readable\".\n\nChoose No, then start Investigator again and click Yes on the Windows prompt, to get everything.",
                    "Investigator", MessageBoxButtons.YesNo, MessageBoxIcon.Information);
                if (r != DialogResult.Yes) return 0;
            }
        }

        AppDomain.CurrentDomain.AssemblyResolve += (s, e) =>
        {
            string p = Path.Combine(BinDir, new AssemblyName(e.Name).Name + ".dll");
            if (!File.Exists(p)) return null;
            try { return Assembly.LoadFrom(p); }
            catch (NotSupportedException) { return Assembly.Load(File.ReadAllBytes(p)); } // file still marked as downloaded
        };
        try { SetProcessDPIAware(); } catch { }
        Application.EnableVisualStyles();
        Application.SetCompatibleTextRenderingDefault(false);
        Run();
        return 0;
    }

    [MethodImpl(MethodImplOptions.NoInlining)]
    static void Run() { try { Application.Run(new MainForm()); } catch (Exception ex) { Fatal(ex); } }

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern bool DeleteFileW(string name);

    // Files unzipped from a download carry a "downloaded from the internet" mark that can stop
    // .NET and PowerShell from loading them. Remove it from our own files.
    static void UnblockFolder(string dir)
    {
        try
        {
            foreach (string f in Directory.GetFiles(dir, "*", SearchOption.AllDirectories))
            {
                string ext = Path.GetExtension(f).ToLowerInvariant();
                if (ext == ".dll" || ext == ".exe" || ext == ".ps1" || ext == ".html" || ext == ".cmd") DeleteFileW(f + ":Zone.Identifier");
            }
        }
        catch { }
    }

    static bool fatalShown;
    public static void Fatal(Exception ex)
    {
        if (fatalShown) return; fatalShown = true;
        string text = ex == null ? "unknown error" : ex.ToString();
        string log = null;
        try { log = Path.Combine(Path.GetTempPath(), "Investigator-error.txt"); File.WriteAllText(log, DateTime.Now + "\r\n" + text); } catch { }
        MessageBox.Show("Investigator stopped because of an error:\n\n" + (ex == null ? "" : ex.GetType().Name + ": " + ex.Message) +
            (log != null ? "\n\nThe full details are saved in:\n" + log + "\nPlease send that file." : ""),
            "Investigator", MessageBoxButtons.OK, MessageBoxIcon.Error);
        KillHelpers();
        Environment.Exit(2);
    }

    // Stress-test helpers keep the CPU and GPU at full load; never leave them running
    public static void KillHelpers()
    {
        try { foreach (var p in Process.GetProcessesByName("lqc-helper")) { try { p.Kill(); } catch { } } } catch { }
    }

    static bool IsAdmin()
    {
        try { return new WindowsPrincipal(WindowsIdentity.GetCurrent()).IsInRole(WindowsBuiltInRole.Administrator); }
        catch { return false; }
    }
}

class MainForm : Form
{
    WebView2 web;
    Process engine;
    string reportBase;     // last report, without extension
    string stopFile;
    bool engineRunning;
    readonly JavaScriptSerializer json = new JavaScriptSerializer { MaxJsonLength = int.MaxValue };
    readonly string reportsHost = "reports.lqc";

    public MainForm()
    {
        Text = "Investigator";
        StartPosition = FormStartPosition.CenterScreen;
        var wa = Screen.PrimaryScreen.WorkingArea;
        Width = Math.Min(1360, wa.Width - 40);
        Height = Math.Min(900, wa.Height - 40);
        MinimumSize = new Size(Math.Min(980, wa.Width), Math.Min(680, wa.Height));
        BackColor = Color.FromArgb(243, 243, 244);
        try { Icon = Icon.ExtractAssociatedIcon(Assembly.GetExecutingAssembly().Location); } catch { }
        web = new WebView2 { Dock = DockStyle.Fill, DefaultBackgroundColor = Color.FromArgb(243, 243, 244) };
        Controls.Add(web);
        Load += async (s, e) => await InitAsync();
        FormClosing += OnClosingForm;
    }

    async Task InitAsync()
    {
        try
        {
            if (Directory.Exists(Program.BinDir)) CoreWebView2Environment.SetLoaderDllFolderPath(Program.BinDir);
            string udf = Path.Combine(Path.GetTempPath(), "Investigator.WebView2");
            var env = await CoreWebView2Environment.CreateAsync(null, udf);
            await web.EnsureCoreWebView2Async(env);
        }
        catch (Exception ex)
        {
            var r = MessageBox.Show("This app shows its window with Microsoft Edge WebView2, which could not start:\n\n" + ex.Message +
                "\n\nWindows 11 normally has it. You can install it from microsoft.com (search \"WebView2 Runtime\").\n\nStart the classic console version instead?",
                "Investigator", MessageBoxButtons.YesNo, MessageBoxIcon.Warning);
            if (r == DialogResult.Yes)
            {
                string cmd = Path.Combine(Program.Root, "Start-Investigator.cmd");
                if (File.Exists(cmd)) Process.Start(new ProcessStartInfo(cmd) { UseShellExecute = true, WorkingDirectory = Program.Root });
            }
            Close();
            return;
        }
        var cw = web.CoreWebView2;
        cw.Settings.IsStatusBarEnabled = false;
        cw.Settings.AreDevToolsEnabled = true;
        cw.Settings.IsZoomControlEnabled = true;
        cw.SetVirtualHostNameToFolderMapping("lqc.app", Program.Root, CoreWebView2HostResourceAccessKind.Allow);
        cw.WebMessageReceived += OnWebMessage;
        cw.PermissionRequested += (s, e) =>
        {
            if (e.PermissionKind == CoreWebView2PermissionKind.Camera || e.PermissionKind == CoreWebView2PermissionKind.Microphone)
                e.State = CoreWebView2PermissionState.Allow;
        };
        cw.ContainsFullScreenElementChanged += (s, e) =>
        {
            if (cw.ContainsFullScreenElement) { FormBorderStyle = FormBorderStyle.None; WindowState = FormWindowState.Maximized; }
            else { FormBorderStyle = FormBorderStyle.Sizable; WindowState = FormWindowState.Normal; }
        };
        cw.NewWindowRequested += (s, e) =>
        {
            // open external links in the normal browser
            e.Handled = true;
            try { Process.Start(new ProcessStartInfo(e.Uri) { UseShellExecute = true }); } catch { }
        };
        cw.Navigate("https://lqc.app/app/ui.html");
    }

    // ------------------------------------------------------------------ messages from the page
    void OnWebMessage(object sender, CoreWebView2WebMessageReceivedEventArgs e)
    {
        Dictionary<string, object> m;
        try { m = json.Deserialize<Dictionary<string, object>>(e.TryGetWebMessageAsString()); }
        catch { return; }
        string cmd = Get(m, "cmd");
        try
        {
            switch (cmd)
            {
                case "hello":
                    Post(new Dictionary<string, object> { { "t", "host" }, { "version", Program.Version }, { "root", Program.Root }, { "running", engineRunning }, { "report", reportBase } });
                    break;
                case "start":
                    StartEngine("-Mode " + SafeArg(Get(m, "mode"), "Standard"));
                    break;
                case "stop":
                    StopEngine();
                    break;
                case "usbStart":
                    if (engineRunning) break;
                    stopFile = Path.Combine(Path.GetTempPath(), "lqc_usb_" + Guid.NewGuid().ToString("N") + ".stop");
                    StartEngine("-UsbOnly -StopFile \"" + stopFile + "\"");
                    break;
                case "export":
                    {
                        var dlg = new SaveFileDialog { Filter = "Investigator results (*.html)|*.html", FileName = Path.GetFileName(Get(m, "name") ?? "Investigator_results.html"), InitialDirectory = Environment.GetFolderPath(Environment.SpecialFolder.Desktop) };
                        if (dlg.ShowDialog(this) == DialogResult.OK)
                        {
                            File.WriteAllText(dlg.FileName, Get(m, "html"), new UTF8Encoding(false));
                            Post(new Dictionary<string, object> { { "t", "saved" }, { "path", dlg.FileName } });
                        }
                    }
                    break;
                case "usbStop":
                    if (stopFile != null) File.WriteAllText(stopFile, "stop");
                    break;
                case "openReport":
                    {
                        string p = Get(m, "path");
                        if (string.IsNullOrEmpty(p) && reportBase != null) p = reportBase + ".html";
                        if (!string.IsNullOrEmpty(p)) web.CoreWebView2.Navigate(ToUrl(p));
                    }
                    break;
                case "openFile":
                    {
                        var dlg = new OpenFileDialog { Filter = "Investigator results (*.html)|*.html", InitialDirectory = ReportsDir() };
                        if (dlg.ShowDialog(this) == DialogResult.OK) web.CoreWebView2.Navigate(ToUrl(dlg.FileName));
                    }
                    break;
                case "openFolder":
                    Process.Start(new ProcessStartInfo("explorer.exe", "\"" + ReportsDir() + "\"") { UseShellExecute = true });
                    break;
                case "home":
                    web.CoreWebView2.Navigate("https://lqc.app/app/ui.html");
                    break;
                case "save":
                    {
                        string name = Path.GetFileName(Get(m, "name"));
                        if (string.IsNullOrEmpty(name)) name = "Investigator_results.html";
                        string path = Path.Combine(ReportsDir(), name);
                        File.WriteAllText(path, Get(m, "html"), new UTF8Encoding(false));
                        Post(new Dictionary<string, object> { { "t", "saved" }, { "path", path } });
                    }
                    break;
                case "external":
                    Process.Start(new ProcessStartInfo(Get(m, "url")) { UseShellExecute = true });
                    break;
            }
        }
        catch (Exception ex)
        {
            Post(new Dictionary<string, object> { { "t", "hostError" }, { "text", ex.Message } });
        }
    }

    static string Get(Dictionary<string, object> m, string k) { object v; return m != null && m.TryGetValue(k, out v) && v != null ? v.ToString() : null; }
    static string SafeArg(string v, string def) { return (v == "Quick" || v == "Standard" || v == "Thorough" || v == "InfoOnly") ? v : def; }

    string ReportsDir()
    {
        string d = Path.Combine(Program.Root, "Results");
        if (reportBase != null) d = Path.GetDirectoryName(reportBase);
        try { Directory.CreateDirectory(d); } catch { }
        return d;
    }

    string ToUrl(string path)
    {
        string full = Path.GetFullPath(path);
        string root = Path.GetFullPath(Program.Root).TrimEnd('\\') + "\\";
        if (full.StartsWith(root, StringComparison.OrdinalIgnoreCase))
            return "https://lqc.app/" + string.Join("/", Array.ConvertAll(full.Substring(root.Length).Split('\\'), Uri.EscapeDataString));
        // report saved outside the app folder (e.g. Desktop when the USB stick is read-only)
        web.CoreWebView2.SetVirtualHostNameToFolderMapping(reportsHost, Path.GetDirectoryName(full), CoreWebView2HostResourceAccessKind.Allow);
        return "https://" + reportsHost + "/" + Uri.EscapeDataString(Path.GetFileName(full));
    }

    // ------------------------------------------------------------------ engine process
    int events;            // @@LQC lines from the current engine run
    bool asBlock, stopping;
    string lastExtra;

    void StartEngine(string extra, bool scriptBlock = false)
    {
        if (engineRunning) return;
        events = 0; asBlock = scriptBlock; stopping = false; lastExtra = extra;
        string ps = Path.Combine(Environment.SystemDirectory, @"WindowsPowerShell\v1.0\powershell.exe");
        if (!File.Exists(ps)) ps = "powershell.exe";
        string script = Path.Combine(Program.AppDir, "Investigator.ps1");
        string cmdArgs = scriptBlock
            ? "-NoProfile -NonInteractive -ExecutionPolicy Bypass -Command \"& ([ScriptBlock]::Create([IO.File]::ReadAllText($env:LQC_SCRIPT))) -Gui " + extra.Replace("\"", "'") + "\""
            : "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File \"" + script + "\" -Gui " + extra;
        var psi = new ProcessStartInfo(ps, cmdArgs)
        {
            UseShellExecute = false,
            CreateNoWindow = true,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            StandardOutputEncoding = Encoding.UTF8,
            StandardErrorEncoding = Encoding.UTF8,
            WorkingDirectory = Program.Root
        };
        psi.EnvironmentVariables["LQC_SCRIPT"] = script;
        psi.EnvironmentVariables["LQC_APPDIR"] = Program.AppDir;
        engine = new Process { StartInfo = psi, EnableRaisingEvents = true };
        engine.OutputDataReceived += (s, e) =>
        {
            if (e.Data == null) return;
            if (e.Data.StartsWith("@@LQC "))
            {
                events++;
                string payload = e.Data.Substring(6);
                if (payload.Contains("\"t\":\"done\""))
                {
                    try
                    {
                        var d = json.Deserialize<Dictionary<string, object>>(payload);
                        string b = Get(d, "base");
                        if (!string.IsNullOrEmpty(b)) reportBase = Path.GetFullPath(b);
                    }
                    catch { }
                }
                PostRaw(payload);
            }
            else if (e.Data.Trim().Length > 0) Post(new Dictionary<string, object> { { "t", "log" }, { "text", e.Data } });
        };
        engine.ErrorDataReceived += (s, e) =>
        {
            if (!string.IsNullOrEmpty(e.Data)) Post(new Dictionary<string, object> { { "t", "log" }, { "text", e.Data }, { "err", true } });
        };
        var me = engine;
        engine.Exited += (s, e) =>
        {
            // Exited can fire before the last output lines (the "done" event) were read
            try { me.WaitForExit(); } catch { }
            int code = 0; try { code = me.ExitCode; } catch { }
            if (code != 0 && events == 0 && !asBlock && !stopping)
            {
                // Nothing ran: most often a group policy that blocks script files (-ExecutionPolicy
                // Bypass does not override it). Run the same file as a script block instead.
                BeginInvoke((Action)(() => { engineRunning = false; StartEngine(lastExtra, true); }));
                return;
            }
            engineRunning = false;
            Post(new Dictionary<string, object> { { "t", "exit" }, { "code", code }, { "report", reportBase } });
        };
        engine.Start();
        engineRunning = true;
        engine.BeginOutputReadLine();
        engine.BeginErrorReadLine();
        Post(new Dictionary<string, object> { { "t", "started" } });
    }

    void StopEngine()
    {
        stopping = true;
        try { if (engine != null && !engine.HasExited) engine.Kill(); } catch { }
        Program.KillHelpers();
        engineRunning = false;
    }

    void OnClosingForm(object sender, FormClosingEventArgs e)
    {
        if (engineRunning)
        {
            var r = MessageBox.Show(this, "A test is still running. Stop it and close?", "Investigator", MessageBoxButtons.YesNo, MessageBoxIcon.Question);
            if (r != DialogResult.Yes) { e.Cancel = true; return; }
        }
        StopEngine();
    }

    // ------------------------------------------------------------------ to the page
    void Post(Dictionary<string, object> obj) { PostRaw(json.Serialize(obj)); }

    void PostRaw(string jsonText)
    {
        if (IsDisposed) return;
        try
        {
            BeginInvoke((Action)(() =>
            {
                try { if (web != null && web.CoreWebView2 != null) web.CoreWebView2.PostWebMessageAsJson(jsonText); } catch { }
            }));
        }
        catch { }
    }
}
