using System;
using System.Collections;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Text;
using System.Threading.Tasks;
using System.Web.Script.Serialization;

namespace Qatra
{
    public class EngineException : Exception { public EngineException(string m) : base(m) { } }

    public class MediaInfo
    {
        public string url, title, site, thumb;
        public double? duration;
        public List<int> heights;
        public bool hasVideo, isLive;
        public int playlistCount;
    }

    /// Holds a running process so it (and its children, e.g. ffmpeg) can be stopped.
    public class ProcessBox
    {
        Process p; bool stopped; readonly object gate = new object();
        public bool Stopped { get { lock (gate) return stopped; } }
        public void Start(Process proc)
        {
            lock (gate)
            {
                if (stopped) throw new OperationCanceledException();
                proc.Start(); p = proc;
            }
        }
        public void Stop()
        {
            Process t;
            lock (gate) { if (stopped) return; stopped = true; t = p; }
            if (t == null) return;
            try
            {
                if (t.HasExited) return;
                if (Path.DirectorySeparatorChar == '\\')
                {
                    var k = new ProcessStartInfo("taskkill", "/T /F /PID " + t.Id) { CreateNoWindow = true, UseShellExecute = false };
                    using (var kp = Process.Start(k)) kp.WaitForExit(4000);
                }
                if (!t.HasExited) t.Kill();
            }
            catch (InvalidOperationException) { }
            catch (System.ComponentModel.Win32Exception) { }
        }
    }

    public static class Runner
    {
        /// Quotes one argument by the CommandLineToArgvW rules.
        public static string Quote(string a)
        {
            if (a.Length > 0 && a.IndexOfAny(new[] { ' ', '\t', '\n', '\v', '"' }) < 0) return a;
            var sb = new StringBuilder("\"");
            for (int i = 0; ; i++)
            {
                int n = 0;
                while (i < a.Length && a[i] == '\\') { i++; n++; }
                if (i == a.Length) { sb.Append('\\', n * 2); break; }
                if (a[i] == '"') sb.Append('\\', n * 2 + 1).Append('"');
                else sb.Append('\\', n).Append(a[i]);
            }
            return sb.Append('"').ToString();
        }

        public static async Task<Tuple<int, List<string>>> Run(string exe, IEnumerable<string> args, ProcessBox box, Action<string> onLine)
        {
            var si = new ProcessStartInfo(exe, string.Join(" ", args.Select(Quote)))
            {
                UseShellExecute = false, CreateNoWindow = true,
                RedirectStandardOutput = true, RedirectStandardError = true, RedirectStandardInput = true,
                StandardOutputEncoding = new UTF8Encoding(false), StandardErrorEncoding = new UTF8Encoding(false)
            };
            var errors = new List<string>();
            using (var p = new Process { StartInfo = si })
            {
                box.Start(p);
                p.StandardInput.Close();
                var a = Task.Run(() => { string l; while ((l = p.StandardOutput.ReadLine()) != null) if (l.Length > 0) onLine(l); });
                var b = Task.Run(() => { string l; while ((l = p.StandardError.ReadLine()) != null) if (l.Length > 0) errors.Add(l); });
                await Task.WhenAll(a, b).ConfigureAwait(false);
                await Task.Run(() => p.WaitForExit()).ConfigureAwait(false);
                if (box.Stopped) throw new OperationCanceledException();
                return Tuple.Create(p.ExitCode, errors);
            }
        }
    }

    /// Video and audio arrive as two files; this turns them into one number that never goes backwards.
    public class ProgressTracker
    {
        public double Value; int parts = 1; readonly List<string> seen = new List<string>();
        public void Plan(int n) { parts = Math.Max(n, 1); }
        public void Step(string part, double? f)
        {
            if (!seen.Contains(part)) seen.Add(part);
            if (f == null) return;
            double t = parts < 2 ? f.Value * 0.97 : seen.Count < 2 ? f.Value * 0.88 : 0.88 + f.Value * 0.09;
            Value = Math.Max(Value, t);
        }
        public void Processing() { if (Value > 0.8) Value = Math.Max(Value, 0.98); }
    }

    public class ProgressEvent
    {
        public string state = "running";
        public double progress, done;
        public double? speed, eta;
    }

    public class EnginePaths { public string ytdlp, ffmpegDir, deno; }

    public static class YtDlp
    {
        static List<string> Common(EnginePaths p)
        {
            var a = new List<string> { "--ignore-config", "--encoding", "utf-8", "--no-playlist", "--playlist-items", "1",
                "--no-warnings", "--socket-timeout", "20", "--ffmpeg-location", p.ffmpegDir };
            if (p.deno != null) { a.Add("--js-runtimes"); a.Add("deno:" + p.deno); }
            return a;
        }

        public static string FirstLink(string text)
        {
            if (string.IsNullOrWhiteSpace(text)) return null;
            Uri u;
            foreach (var raw in text.Split((char[])null, StringSplitOptions.RemoveEmptyEntries))
            {
                int i = raw.IndexOf("http", StringComparison.OrdinalIgnoreCase);
                if (i < 0) continue;
                var s = raw.Substring(i).Trim('<', '>', '"', '\'', '،', '؛');
                if (Uri.TryCreate(s, UriKind.Absolute, out u) && (u.Scheme == "http" || u.Scheme == "https") && u.Host != "") return s;
            }
            var t = text.Trim();
            if (!t.Contains(" ") && !t.Contains("://") && t.Contains(".") && t.Contains("/")
                && Uri.TryCreate("https://" + t, UriKind.Absolute, out u)) return "https://" + t;
            return null;
        }

        // ---- Info

        public static async Task<MediaInfo> Info(string url, EnginePaths paths, ProcessBox box)
        {
            string json = null;
            var args = Common(paths); args.AddRange(new[] { "--dump-json", "--", url });
            var r = await Runner.Run(paths.ytdlp, args, box, l => { if (json == null && l[0] == '{') json = l; }).ConfigureAwait(false);
            if (r.Item1 != 0 || json == null) throw new EngineException(Explain(r.Item2));
            return ParseInfo(json, url);
        }

        static double? Num(IDictionary<string, object> o, string k)
        {
            object v;
            if (!o.TryGetValue(k, out v) || v == null || v is string || v is bool) return null;
            try { return Convert.ToDouble(v, CultureInfo.InvariantCulture); } catch { return null; }
        }
        static string Str(IDictionary<string, object> o, string k) { object v; return o.TryGetValue(k, out v) ? v as string : null; }

        public static MediaInfo ParseInfo(string json, string url)
        {
            var o = (IDictionary<string, object>)new JavaScriptSerializer { MaxJsonLength = int.MaxValue, RecursionLimit = 200 }.DeserializeObject(json);
            object fs; o.TryGetValue("formats", out fs);
            var formats = (fs as IEnumerable ?? new object[0]).OfType<IDictionary<string, object>>().ToList();
            var exts = new[] { "mp4", "webm", "mov", "mkv", "m3u8", "flv" };
            var videos = formats.Where(f =>
            {
                var v = Str(f, "vcodec");
                return v != null ? v != "none" : Num(f, "height") != null || exts.Contains(Str(f, "ext"));
            }).ToList();
            // Shorter side, so a vertical clip shows as 1080p rather than 1920p
            var heights = videos.Select(f =>
            {
                var h = Num(f, "height"); var w = Num(f, "width");
                return h == null ? 0 : (int)(w > 0 ? Math.Min(w.Value, h.Value) : h.Value);
            }).Where(h => h >= 144).Distinct().OrderByDescending(h => h).ToList();
            var thumb = Str(o, "thumbnail");
            if (thumb != null && thumb.StartsWith("http://")) thumb = "https://" + thumb.Substring(7);
            object live; o.TryGetValue("is_live", out live);
            Uri u;
            return new MediaInfo
            {
                url = url, title = Str(o, "title") ?? "بدون عنوان",
                site = Str(o, "webpage_url_domain") ?? (Uri.TryCreate(url, UriKind.Absolute, out u) ? u.Host : ""),
                duration = Num(o, "duration"), thumb = thumb, heights = Choices(heights),
                hasVideo = videos.Count > 0, isLive = live is bool && (bool)live,
                playlistCount = (int)(Num(o, "playlist_count") ?? 0)
            };
        }

        public static List<int> Choices(List<int> heights)
        {
            var r = new[] { 4320, 2160, 1440, 1080, 720, 480, 360 }.Where(s => heights.Any(h => h <= s && h > s * 0.76)).Take(5).ToList();
            if (r.Count == 0 && heights.Count > 0) r.Add(heights[0]);
            return r;
        }

        // ---- Download

        static List<string> DownloadArgs(string url, bool audio, int? height, string folder, EnginePaths paths)
        {
            var a = Common(paths);
            a.AddRange(new[] { "--newline", "--progress", "--no-mtime", "--windows-filenames", "--trim-filenames", "180",
                "--progress-template", "download:QP|%(info.format_id)s|%(progress.downloaded_bytes)s|%(progress.total_bytes)s|%(progress.total_bytes_estimate)s|%(progress.speed)s|%(progress.eta)s|%(progress.fragment_index)s|%(progress.fragment_count)s",
                "--progress-template", "postprocess:QW|%(progress.status)s",
                "--print", "before_dl:QN|%(format_id)s", "--print", "after_move:QF|%(filepath)s", "--embed-metadata" });
            if (audio)
                a.AddRange(new[] { "-f", "ba/b", "-x", "--audio-format", "mp3", "--audio-quality", "0", "-o", "%(title).90B [%(id).40B].%(ext)s" });
            else
                // H.264 + AAC first: plays in the built-in Windows player
                a.AddRange(new[] { "-f", "bv*+ba/b", "-S", (height == null ? "res," : "res:" + height + ",") + "vcodec:h264,acodec:aac",
                    "--merge-output-format", "mp4", "--remux-video", "mp4", "-o", "%(title).90B [%(id).40B]%(height& {}p|)s.%(ext)s" });
            a.AddRange(new[] { "-P", folder, "--", url });
            return a;
        }

        static double? D(string s)
        {
            double d;
            return double.TryParse(s, NumberStyles.Float, CultureInfo.InvariantCulture, out d) ? d : (double?)null;
        }

        public static async Task<string> Download(string url, bool audio, int? height, string folder, EnginePaths paths, ProcessBox box, Action<ProgressEvent> on)
        {
            string file = null, lastPart = null;
            var track = new ProgressTracker();
            var clock = Stopwatch.StartNew(); long last = -1000;
            var r = await Runner.Run(paths.ytdlp, DownloadArgs(url, audio, height, folder, paths), box, line =>
            {
                if (line.StartsWith("QF|")) { file = line.Substring(3); return; }
                if (line.StartsWith("QN|")) { track.Plan(line.Split('+').Length); return; }
                if (line.StartsWith("QW|")) { track.Processing(); on(new ProgressEvent { state = "processing", progress = track.Value }); return; }
                if (!line.StartsWith("QP|")) return;
                var p = line.Split('|');
                if (p.Length < 9) return;
                int k = p.Length - 7;                       // a format id may contain '|'
                var part = string.Join("|", p.Skip(1).Take(k - 1));
                double done = D(p[k]) ?? 0; double? total = D(p[k + 1]) ?? D(p[k + 2]), f = null;
                if (total > 0) f = done / total;
                else if (D(p[k + 6]) > 0 && D(p[k + 5]) != null) f = D(p[k + 5]) / D(p[k + 6]);
                if (f != null) f = Math.Min(Math.Max(f.Value, 0), 1);
                track.Step(part, f);
                if (part == lastPart && (f ?? 0) < 1 && clock.ElapsedMilliseconds - last < 150) return;
                lastPart = part; last = clock.ElapsedMilliseconds;
                on(new ProgressEvent { progress = track.Value, done = done, speed = D(p[k + 3]), eta = D(p[k + 4]) });
            }).ConfigureAwait(false);
            if (r.Item1 != 0 || file == null) throw new EngineException(Explain(r.Item2));
            return file;
        }

        // ---- Errors

        public static string Explain(List<string> err)
        {
            var raw = err.LastOrDefault(l => l.Contains("ERROR")) ?? err.LastOrDefault() ?? "";
            var s = raw.ToLowerInvariant();
            Func<string[], bool> has = w => w.Any(s.Contains);
            if (has(new[] { "drm" })) return "المقطع محمي بتشفير DRM، وما ينحمّل.";
            if (has(new[] { "unsupported url" })) return "ما لقيت فيديو في هذا الرابط، أو الموقع مو مدعوم.";
            if (has(new[] { "not a bot", "http error 429", "too many requests" })) return "الموقع حظر الطلبات مؤقتًا. انتظر شوي وجرّب مرة ثانية.";
            if (has(new[] { "private video", "is private" })) return "المقطع خاص.";
            if (has(new[] { "log in", "login", "sign in", "cookies", "members-only", "authentication" })) return "المقطع يحتاج تسجيل دخول.";
            if (has(new[] { "not available in your", "geo restrict", "geo-restrict", "from your location" })) return "المقطع غير متاح في بلدك.";
            if (has(new[] { "no space left", "not enough space" })) return "مساحة القرص ممتلئة.";
            if (has(new[] { "permission denied", "access is denied" })) return "ما عندي صلاحية أحفظ في هذا المجلد. اختر مجلد ثاني.";
            if (has(new[] { "getaddrinfo", "name resolution", "timed out", "connection refused", "actively refused", "unreachable", "failed to resolve", "unable to connect" }))
                return "ما قدرت أوصل للموقع. تأكد من النت والرابط.";
            if (has(new[] { "unavailable", "http error 404", "has been removed", "does not exist" })) return "المقطع محذوف أو غير متاح.";
            if (has(new[] { "requested format" })) return "ما لقيت صيغة مناسبة لهذا المقطع.";
            var c = raw.Replace("ERROR: ", "");
            return c == "" ? "صار خطأ غير متوقع." : "فشل: " + c.Substring(0, Math.Min(180, c.Length)) + "\nجرّب تحديث المحرك من الأعلى.";
        }
    }
}
