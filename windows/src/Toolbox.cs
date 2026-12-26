using System;
using System.IO;
using System.IO.Compression;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Security.Cryptography;
using System.Threading.Tasks;

namespace Qatra
{
    /// Downloads the engine tools on first run and keeps yt-dlp up to date.
    /// Everything lives in %LocalAppData%\Qatra.
    public class Toolbox
    {
        const string YtBase = "https://github.com/yt-dlp/yt-dlp/releases/";
        const string DenoBase = "https://github.com/denoland/deno/releases/latest/download/";
        const string DenoZip = "deno-x86_64-pc-windows-msvc.zip";
        const string FfBase = "https://github.com/eugeneware/ffmpeg-static/releases/download/b6.1.1/";
        static readonly string[][] Ff = {
            new[] { "ffmpeg", "8883a3dffbd0a16cf4ef95206ea05283f78908dbfb118f73c83f4951dcc06d77" },
            new[] { "ffprobe", "f309e6223ad89d2fe54bccd420a7709b66fd27540674e92309578ed491a43c8d" } };

        readonly string root;
        readonly HttpClient http = new HttpClient { Timeout = TimeSpan.FromMinutes(20) };
        public Toolbox(string root) { this.root = root; http.DefaultRequestHeaders.UserAgent.ParseAdd("Qatra/1.0"); }

        string Bin { get { return Path.Combine(root, "bin"); } }
        string YtDir { get { return Path.Combine(root, "yt-dlp"); } }
        string VersionFile { get { return Path.Combine(YtDir, "qatra-version.txt"); } }
        string In(string n) { return Path.Combine(Bin, n); }

        public EnginePaths Paths { get { return new EnginePaths { ytdlp = Path.Combine(YtDir, "yt-dlp.exe"), ffmpegDir = Bin, deno = In("deno.exe") }; } }
        public bool Ready { get { return new[] { Paths.ytdlp, In("ffmpeg.exe"), In("ffprobe.exe"), In("deno.exe") }.All(File.Exists); } }
        public string Version { get { try { return File.ReadAllText(VersionFile).Trim(); } catch (IOException) { return ""; } } }

        public async Task Install(Action<string, double> on)
        {
            Directory.CreateDirectory(Bin);
            if (!File.Exists(Paths.ytdlp))
            {
                on("محرك التحميل", 0.02);
                await InstallYt(await LatestTag(), p => on("محرك التحميل", 0.02 + p * 0.16));
            }
            for (int i = 0; i < 2; i++)
            {
                var dest = In(Ff[i][0] + ".exe"); double at = 0.18 + i * 0.23;
                if (File.Exists(dest)) continue;
                var gz = await Fetch(FfBase + Ff[i][0] + "-win32-x64.gz", p => on("أدوات دمج الصوت والصورة", at + p * 0.23));
                try
                {
                    Verify(gz, Ff[i][1]);
                    await Task.Run(() =>
                    {
                        using (var a = File.OpenRead(gz)) using (var z = new GZipStream(a, CompressionMode.Decompress))
                        using (var o = File.Create(dest + ".new")) z.CopyTo(o);
                        Retry(() => File.Move(dest + ".new", dest));
                    });
                }
                finally { File.Delete(gz); }
            }
            if (!File.Exists(In("deno.exe")))
            {
                var sum = await http.GetStringAsync(DenoBase + DenoZip + ".sha256sum");
                var zip = await Fetch(DenoBase + DenoZip, p => on("مشغّل يوتيوب", 0.64 + p * 0.33));
                try
                {
                    Verify(zip, sum);
                    await Task.Run(() =>
                    {
                        using (var z = ZipFile.OpenRead(zip)) z.GetEntry("deno.exe").ExtractToFile(In("deno.new"), true);
                        Retry(() => File.Move(In("deno.new"), In("deno.exe")));
                    });
                }
                finally { File.Delete(zip); }
            }
            on("", 1);
        }

        /// Returns true when a newer engine was installed.
        public async Task<bool> Update()
        {
            var tag = await LatestTag();
            if (tag == Version) return false;
            await InstallYt(tag, p => { });
            return true;
        }

        async Task<string> LatestTag()
        {
            using (var r = await http.SendAsync(new HttpRequestMessage(HttpMethod.Head, YtBase + "latest")))
            {
                var path = r.RequestMessage.RequestUri.AbsolutePath;
                if (!path.Contains("/tag/")) throw new EngineException("ما قدرت أوصل لـ GitHub.");
                return path.Substring(path.LastIndexOf('/') + 1);
            }
        }

        async Task InstallYt(string tag, Action<double> on)
        {
            var url = YtBase + "download/" + tag + "/";
            var line = (await http.GetStringAsync(url + "SHA2-256SUMS")).Split('\n').FirstOrDefault(l => l.TrimEnd().EndsWith(" yt-dlp_win.zip"));
            if (line == null) throw new EngineException("ما قدرت أتحقق من ملفات المحرك.");
            var zip = await Fetch(url + "yt-dlp_win.zip", on);
            var fresh = YtDir + ".new"; var old = YtDir + ".old";
            try
            {
                Verify(zip, line);
                await Task.Run(() => { Wipe(fresh); ZipFile.ExtractToDirectory(zip, fresh); });
            }
            finally { File.Delete(zip); }
            // Only swap the old engine out once the new one is known to start
            var t = await Runner.Run(Path.Combine(fresh, "yt-dlp.exe"), new[] { "--ignore-config", "--version" }, new ProcessBox(), l => { });
            if (t.Item1 != 0) throw new EngineException("النسخة الجديدة ما اشتغلت، فخليت القديمة.");
            File.WriteAllText(Path.Combine(fresh, "qatra-version.txt"), tag);
            await Task.Run(() =>
            {
                Retry(() => Wipe(old));
                if (Directory.Exists(YtDir)) Retry(() => Directory.Move(YtDir, old));
                try { Retry(() => Directory.Move(fresh, YtDir)); }
                catch { if (Directory.Exists(old)) Retry(() => Directory.Move(old, YtDir)); throw; }
            });
            try { Wipe(old); } catch (IOException) { } catch (UnauthorizedAccessException) { }
        }

        /// Windows Security holds new files for a moment while it scans them, so moves may need a few tries.
        static void Retry(Action a)
        {
            for (int n = 0; ; n++)
            {
                try { a(); return; }
                catch (Exception e) when (n < 40 && (e is IOException || e is UnauthorizedAccessException)) { System.Threading.Thread.Sleep(500); }
            }
        }

        static void Wipe(string d) { if (Directory.Exists(d)) Directory.Delete(d, true); }

        async Task<string> Fetch(string url, Action<double> on)
        {
            var tmp = Path.Combine(root, "dl-" + Guid.NewGuid().ToString("N"));
            try
            {
                using (var r = await http.GetAsync(url, HttpCompletionOption.ResponseHeadersRead))
                {
                    if (r.StatusCode != HttpStatusCode.OK) throw new EngineException("ملف من ملفات المحرك مو متوفر حاليًا.");
                    double total = r.Content.Headers.ContentLength ?? 0; long n = 0; int c, shown = -1;
                    var buf = new byte[1 << 17];
                    using (var i = await r.Content.ReadAsStreamAsync()) using (var o = File.Create(tmp))
                        while ((c = await i.ReadAsync(buf, 0, buf.Length)) > 0)
                        {
                            await o.WriteAsync(buf, 0, c); n += c;
                            int pct = total > 0 ? (int)(n / total * 100) : 0;
                            if (pct != shown) { shown = pct; on(pct / 100.0); }
                        }
                }
                return tmp;
            }
            catch { File.Delete(tmp); throw; }
        }

        static void Verify(string file, string expected)
        {
            string hash;
            using (var s = File.OpenRead(file)) using (var h = SHA256.Create())
                hash = BitConverter.ToString(h.ComputeHash(s)).Replace("-", "").ToLowerInvariant();
            if (!expected.ToLowerInvariant().Contains(hash))
                throw new EngineException("ملف المحرك وصل ناقص أو متغيّر، فما ركّبته. جرّب مرة ثانية.");
        }
    }
}
