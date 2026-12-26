using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.Linq;
using System.Net;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using System.Web.Script.Serialization;
using System.Windows.Forms;
using Microsoft.Web.WebView2.Core;
using Microsoft.Web.WebView2.WinForms;

[assembly: AssemblyTitle("Qatra")]
[assembly: AssemblyProduct("Qatra")]
[assembly: AssemblyVersion("1.0.0.0")]
[assembly: AssemblyFileVersion("1.0.0.0")]
[assembly: System.Runtime.Versioning.TargetFramework(".NETFramework,Version=v4.8")]

namespace Qatra
{
    static class Program
    {
        public static readonly string Root = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Qatra");

        [STAThread]
        static void Main()
        {
            // The WebView2 libraries are packed inside this exe
            AppDomain.CurrentDomain.AssemblyResolve += (s, e) =>
            {
                var b = Resource(new AssemblyName(e.Name).Name + ".dll");
                return b == null ? null : Assembly.Load(b);
            };
            ServicePointManager.SecurityProtocol |= SecurityProtocolType.Tls12;
            bool first;
            using (new Mutex(true, "Qatra.SingleInstance", out first))
            {
                if (!first) { MessageBox.Show("قطرة مفتوح من قبل.", "قطرة"); return; }
                Start();
            }
        }

        [MethodImpl(MethodImplOptions.NoInlining)]
        static void Start()
        {
            Application.EnableVisualStyles();
            Application.SetCompatibleTextRenderingDefault(false);
            Application.Run(new MainForm());
        }

        public static byte[] Resource(string name)
        {
            using (var s = Assembly.GetExecutingAssembly().GetManifestResourceStream(name))
            {
                if (s == null) return null;
                var m = new MemoryStream(); s.CopyTo(m); return m.ToArray();
            }
        }
    }

    class Job
    {
        public string id, url, folder, file; public bool audio; public int? height; public ProcessBox box = new ProcessBox();
    }

    class MainForm : Form
    {
        [DllImport("dwmapi.dll")] static extern int DwmSetWindowAttribute(IntPtr h, int attr, ref int v, int size);

        readonly WebView2 web = new WebView2();
        readonly Toolbox tools = new Toolbox(Program.Root);
        readonly JavaScriptSerializer json = new JavaScriptSerializer { MaxJsonLength = int.MaxValue };
        readonly Dictionary<string, Job> jobs = new Dictionary<string, Job>();
        readonly List<Job> waiting = new List<Job>(), running = new List<Job>();
        readonly string folderFile = Path.Combine(Program.Root, "folder.txt");
        ProcessBox lookup = new ProcessBox();
        string folder; bool busy;

        public MainForm()
        {
            Text = "قطرة";
            AutoScaleMode = AutoScaleMode.Dpi;
            BackColor = Color.FromArgb(5, 26, 41);
            StartPosition = FormStartPosition.CenterScreen;
            using (var g = Graphics.FromHwnd(IntPtr.Zero))
            {
                float k = g.DpiX / 96f;
                var area = Screen.PrimaryScreen.WorkingArea;
                ClientSize = new Size(Math.Min((int)(860 * k), area.Width - 40), Math.Min((int)(740 * k), area.Height - 60));
                MinimumSize = new Size((int)(560 * k), (int)(480 * k));
            }
            Icon = new Icon(new MemoryStream(Program.Resource("qatra.ico")));
            web.Dock = DockStyle.Fill;
            web.DefaultBackgroundColor = BackColor;
            Controls.Add(web);

            folder = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "Downloads");
            try { var f = File.ReadAllText(folderFile).Trim(); if (Directory.Exists(f)) folder = f; } catch (IOException) { }

            Load += async (s, e) => await Boot();
            FormClosing += (s, e) => { waiting.Clear(); lookup.Stop(); foreach (var j in running.ToArray()) j.box.Stop(); };
        }

        protected override void OnHandleCreated(EventArgs e)
        {
            base.OnHandleCreated(e);
            int on = 1, caption = 0x003D2E08;               // dark title bar, sea colour (BGR)
            DwmSetWindowAttribute(Handle, 20, ref on, 4);
            DwmSetWindowAttribute(Handle, 35, ref caption, 4);
        }

        async Task Boot()
        {
            try
            {
                Directory.CreateDirectory(Program.Root);
                var native = Path.Combine(Program.Root, "native");
                Directory.CreateDirectory(native);
                var loader = Path.Combine(native, "WebView2Loader.dll"); var bytes = Program.Resource("WebView2Loader.dll");
                if (!File.Exists(loader) || new FileInfo(loader).Length != bytes.Length) File.WriteAllBytes(loader, bytes);
                CoreWebView2Environment.SetLoaderDllFolderPath(native);
                var env = await CoreWebView2Environment.CreateAsync(null, Path.Combine(Program.Root, "WebView"));
                await web.EnsureCoreWebView2Async(env);
            }
            catch (Exception ex)
            {
                MessageBox.Show("ما قدرت أفتح الواجهة. ثبّت Microsoft Edge WebView2 Runtime وجرّب مرة ثانية.\n\n" + ex.Message, "قطرة");
                Close(); return;
            }
            var st = web.CoreWebView2.Settings;
            st.AreDevToolsEnabled = false; st.AreDefaultContextMenusEnabled = false; st.IsStatusBarEnabled = false; st.IsZoomControlEnabled = false;
            bool loaded = false;
            // The page is ours and never navigates anywhere else
            web.CoreWebView2.NavigationStarting += (s, e) => { if (loaded) e.Cancel = true; loaded = true; };
            web.CoreWebView2.NewWindowRequested += (s, e) => e.Handled = true;
            web.CoreWebView2.WebMessageReceived += async (s, e) =>
            {
                try { await Handle_((Dictionary<string, object>)json.DeserializeObject(e.WebMessageAsJson)); }
                catch (Exception ex) { Send(new { t = "note", text = "صار خطأ: " + ex.Message }); }
            };
            var test = Environment.GetEnvironmentVariable("QATRA_TEST_URL");
            if (test != null) web.CoreWebView2.NavigationCompleted += async (s, e) => await SelfTest(test);
            web.CoreWebView2.NavigateToString(Encoding.UTF8.GetString(Program.Resource("ui.html")));
        }

        /// Automated check used by the build: installs the tools, then downloads a sample.
        async Task SelfTest(string urls)
        {
            var log = Path.Combine(Program.Root, "test.txt");
            Action<string> say = l => File.AppendAllText(log, l + "\r\n");
            try
            {
                await tools.Install((w, p) => SendTools("installing", w, p));
                SendTools("ready"); say("QATRA engine " + tools.Version);
                foreach (var u in urls.Split(' '))
                {
                    var i = await YtDlp.Info(u, tools.Paths, new ProcessBox());
                    say("QATRA info " + i.title + " [" + string.Join(",", i.heights) + "]");
                    if (!u.StartsWith("http://127.")) continue;
                    foreach (var audio in new[] { false, true })
                    {
                        var f = await YtDlp.Download(u, audio, 1080, Program.Root, tools.Paths, new ProcessBox(), e => { });
                        say("QATRA file " + Path.GetFileName(f) + " " + new FileInfo(f).Length);
                    }
                    say("QATRA test passed");
                    await web.CoreWebView2.ExecuteScriptAsync("find(" + json.Serialize(u) + ")");
                }
            }
            catch (Exception ex) { say("QATRA test stopped " + ex.Message); }
        }

        void Send(object o)
        {
            if (IsDisposed) return;
            if (InvokeRequired) { try { BeginInvoke((Action)(() => Send(o))); } catch (InvalidOperationException) { } return; }
            if (web.CoreWebView2 != null) web.CoreWebView2.PostWebMessageAsJson(json.Serialize(o));
        }

        void SendTools(string state, string what = "", double p = 0, string msg = "")
        { Send(new { t = "tools", state, what, p, msg, version = tools.Version }); }

        void SendFolder() { Send(new { t = "folder", name = Path.GetFileName(folder.TrimEnd('\\')) is string n && n != "" ? n : folder, path = folder }); }

        static string Message(Exception ex)
        {
            if (ex is EngineException) return ex.Message;
            if (ex is System.ComponentModel.Win32Exception) return "ما قدرت أشغّل المحرك. ممكن برنامج الحماية حذفه أو منعه.";
            if (ex is System.Net.Http.HttpRequestException || ex is WebException || ex is TaskCanceledException || ex is IOException)
                return "انقطع التنزيل. تأكد من النت ومساحة القرص وجرّب مرة ثانية.";
            return "صار خطأ: " + ex.Message;
        }

        async Task Handle_(Dictionary<string, object> m)
        {
            Func<string, string> str = k => { object v; return m.TryGetValue(k, out v) ? v as string : null; };
            Job job;
            switch (str("t"))
            {
                case "ready":
                    SendFolder(); SendTools(tools.Ready ? "ready" : "missing"); break;

                case "install":
                    if (busy) break;
                    busy = true;
                    try { await tools.Install((w, p) => SendTools("installing", w, p)); SendTools("ready"); }
                    catch (Exception ex) { SendTools("failed", msg: Message(ex)); }
                    finally { busy = false; }
                    break;

                case "update":
                    if (busy) break;
                    if (running.Count > 0) { Send(new { t = "note", text = "انتظر لين تخلص التحميلات", done = true }); break; }
                    busy = true;
                    try
                    {
                        bool fresh = await tools.Update();
                        SendTools("ready");
                        Send(new { t = "note", text = fresh ? "تحدّث المحرك" : "المحرك على آخر نسخة", done = true });
                    }
                    catch (Exception) { Send(new { t = "note", text = "ما نجح التحديث، والنسخة الحالية شغالة", done = true }); }
                    finally { busy = false; Pump(); }
                    break;

                case "clipboard":
                    string clip = "";
                    try { clip = Clipboard.GetText(); } catch (ExternalException) { }
                    Send(new { t = "clip", url = YtDlp.FirstLink(clip) }); break;

                case "info":
                    var req = str("req"); lookup.Stop();
                    var box = lookup = new ProcessBox();
                    var link = YtDlp.FirstLink(str("url"));
                    if (link == null) { Send(new { t = "info", req, error = "هذا مو رابط صحيح. لازم يبدأ بـ https" }); break; }
                    try
                    {
                        var i = await YtDlp.Info(link, tools.Paths, box);
                        if (i.isLive) Send(new { t = "info", req, error = "هذا بث مباشر. انتظر لين يخلص وينزل كمقطع." });
                        else Send(new { t = "info", req, info = i });
                    }
                    catch (OperationCanceledException) { }
                    catch (Exception ex) { Send(new { t = "info", req, error = Message(ex) }); }
                    break;

                case "cancelInfo": lookup.Stop(); break;

                case "start":
                    var url = YtDlp.FirstLink(str("url"));
                    if (url == null || str("id") == null) break;
                    object h; m.TryGetValue("height", out h);
                    Job old; if (jobs.TryGetValue(str("id"), out old)) { old.box.Stop(); waiting.Remove(old); }
                    job = new Job { id = str("id"), url = url, audio = str("kind") == "audio", height = h as int?, folder = old != null ? old.folder : folder };
                    jobs[job.id] = job; waiting.Add(job); Pump();
                    break;

                case "cancel":
                    if (jobs.TryGetValue(str("id") ?? "", out job)) { waiting.Remove(job); await Task.Run(() => job.box.Stop()); }
                    break;

                case "open":
                    if (jobs.TryGetValue(str("id") ?? "", out job) && job.file != null)
                        if (File.Exists(job.file)) Process.Start(new ProcessStartInfo(job.file) { UseShellExecute = true });
                        else Send(new { t = "note", text = "الملف انحذف أو انتقل من مكانه" });
                    break;

                case "reveal":
                    if (jobs.TryGetValue(str("id") ?? "", out job) && job.file != null)
                        Process.Start("explorer.exe", "/select,\"" + job.file + "\"");
                    break;

                case "folder":
                    using (var d = new FolderBrowserDialog { SelectedPath = folder, Description = "اختر مجلد الحفظ" })
                        if (d.ShowDialog(this) == DialogResult.OK) { folder = d.SelectedPath; File.WriteAllText(folderFile, folder); SendFolder(); }
                    break;
            }
        }

        void Pump()
        {
            while (!busy && running.Count < 2 && waiting.Count > 0) { var j = waiting[0]; waiting.RemoveAt(0); running.Add(j); var _ = RunJob(j); }
        }

        async Task RunJob(Job j)
        {
            Send(new { t = "job", id = j.id, state = "running", progress = 0 });
            try
            {
                j.file = await YtDlp.Download(j.url, j.audio, j.height, j.folder, tools.Paths, j.box, e =>
                {
                    if (!j.box.Stopped) Send(new { t = "job", id = j.id, e.state, e.progress, e.done, e.speed, e.eta });
                });
                Send(new { t = "job", id = j.id, state = "done", progress = 1 });
            }
            catch (OperationCanceledException) { }
            catch (Exception ex) { Send(new { t = "job", id = j.id, state = "failed", msg = Message(ex) }); }
            running.Remove(j);
            Pump();
        }
    }
}
