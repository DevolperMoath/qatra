import Foundation

// محرك التحميل: كل التعامل مع yt-dlp هنا، بدون أي واجهة.

enum MediaKind: String, Codable { case video, audio }

struct MediaInfo {
    var url: String
    var title: String
    var site: String
    var duration: Double?
    var thumbnail: URL?
    var heights: [Int]      // من الأعلى للأقل
    var hasVideo: Bool
    var isLive: Bool
    var playlistCount: Int
}

struct EngineError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

enum EngineEvent: Equatable {
    case plan(parts: Int)
    case progress(part: String, fraction: Double?, downloaded: Double, speed: Double?, eta: Double?)
    case processing
    case finished(path: String)
}

struct EnginePaths {
    var ytdlp: URL
    var ffmpegDir: URL
    var deno: URL?
}

// MARK: - الروابط

enum LinkParser {
    /// يطلع أول رابط http/https من أي نص (رسالة منسوخة مثلًا).
    static func firstLink(in text: String) -> String? {
        for raw in text.components(separatedBy: .whitespacesAndNewlines) {
            guard let r = raw.range(of: "http", options: .caseInsensitive) else { continue }
            let s = String(raw[r.lowerBound...]).trimmingCharacters(in: CharacterSet(charactersIn: "<>\"'،؛"))
            if let u = URL(string: s), let scheme = u.scheme?.lowercased(),
               scheme == "http" || scheme == "https", let h = u.host, !h.isEmpty { return s }
        }
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // رابط بدون https
        if !t.contains(" "), !t.contains("://"), t.contains("."), t.contains("/"),
           let u = URL(string: "https://" + t), u.host != nil { return "https://" + t }
        return nil
    }
}

// MARK: - تشغيل الأوامر

/// يجمع البيانات ويطلعها سطر سطر، آمن بين الخيوط.
final class LineBuffer: @unchecked Sendable {
    private var data = Data()
    private let lock = NSLock()

    func append(_ chunk: Data) -> [String] {
        lock.lock(); defer { lock.unlock() }
        data.append(chunk)
        var lines: [String] = []
        while let i = data.firstIndex(where: { $0 == 10 || $0 == 13 }) {
            let line = data[data.startIndex..<i]
            if !line.isEmpty { lines.append(String(decoding: line, as: UTF8.self)) }
            data = Data(data[data.index(after: i)...])
        }
        return lines
    }

    func rest() -> String {
        lock.lock(); defer { lock.unlock() }
        let s = String(decoding: data, as: UTF8.self)
        data = Data()
        return s
    }
}

final class Collector: @unchecked Sendable {
    private var items: [String] = []
    private let lock = NSLock()
    func add(_ s: String) { lock.lock(); items.append(s); lock.unlock() }
    var all: [String] { lock.lock(); defer { lock.unlock() }; return items }
}

#if !os(iOS)   // الآيفون ما يسمح بتشغيل برامج ثانية، وله محركه في ios/
final class ProcessBox: @unchecked Sendable {
    private var process: Process?
    private var stopped = false
    private let lock = NSLock()

    var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }

    func start(_ p: Process) throws {
        lock.lock(); defer { lock.unlock() }
        if stopped { throw CancellationError() }
        try p.run()
        process = p
    }

    func stop() {
        lock.lock(); defer { lock.unlock() }
        stopped = true
        guard let p = process, p.isRunning else { return }
        p.interrupt()
        // لو ما استجاب، نوقفه بالقوة
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) { if p.isRunning { kill(p.processIdentifier, SIGKILL) } }
    }
}

/// يخفف تحديثات التقدم إلى حوالي 6 في الثانية عشان الواجهة تبقى سلسة.
final class Throttle: @unchecked Sendable {
    private var last = Date.distantPast
    private var part = ""
    private let lock = NSLock()

    func allow(_ e: EngineEvent) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard case .progress(let p, let f, _, _, _) = e else { return true }
        let now = Date()
        if p != part || (f ?? 0) >= 1 || now.timeIntervalSince(last) > 0.15 {
            part = p; last = now
            return true
        }
        return false
    }
}

enum Runner {
    /// يشغل برنامج ويرجع (كود الخروج، سطور الأخطاء). كل سطر من المخرجات يروح لـ onLine.
    static func run(_ exe: URL, _ args: [String], box: ProcessBox, env: [String: String] = [:],
                    onLine: @escaping @Sendable (String) -> Void) async throws -> (Int32, [String]) {
        let p = Process()
        p.executableURL = exe
        p.arguments = args
        var e = ProcessInfo.processInfo.environment
        e["PYTHONIOENCODING"] = "utf-8"
        e["PYTHONUTF8"] = "1"
        for (k, v) in env { e[k] = v }
        p.environment = e
        p.standardInput = FileHandle.nullDevice
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        let errors = Collector()

        return try await withTaskCancellationHandler {
            // من الخيط الرئيسي: خيوط الخلفية تحجب إشارات الإيقاف، والبرنامج يرث الحجب
            try await MainActor.run { try box.start(p) }
            // قراءة الأنبوبين كل واحد بخيط عشان ما يمتلي واحد ويوقف البرنامج
            async let a: Void = drain(out.fileHandleForReading, onLine)
            async let b: Void = drain(err.fileHandleForReading) { errors.add($0) }
            _ = await (a, b)
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                DispatchQueue.global().async { p.waitUntilExit(); c.resume() }
            }
            if box.isStopped { throw CancellationError() }
            return (p.terminationStatus, errors.all)
        } onCancel: {
            box.stop()
        }
    }

    private static func drain(_ h: FileHandle, _ onLine: @escaping @Sendable (String) -> Void) async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let buf = LineBuffer()
                while true {
                    let d = h.availableData
                    if d.isEmpty { break }
                    for l in buf.append(d) { onLine(l) }
                }
                let r = buf.rest()
                if !r.isEmpty { onLine(r) }
                c.resume()
            }
        }
    }
}

#endif

enum Fmt {
    static func size(_ b: Double) -> String {
        let mb = b / 1_000_000
        if mb >= 1000 { return String(format: "%.2f GB", mb / 1000) }
        if mb >= 1 { return String(format: "%.1f MB", mb) }
        return String(format: "%.0f KB", b / 1000)
    }
    static func time(_ s: Double) -> String {
        let t = Int(s.rounded())
        return t >= 3600 ? String(format: "%d:%02d:%02d", t / 3600, t / 60 % 60, t % 60) : String(format: "%d:%02d", t / 60, t % 60)
    }
}

// MARK: - yt-dlp

enum YTDLP {
    static func common(_ paths: EnginePaths) -> [String] {
        var a = ["--ignore-config", "--no-playlist", "--playlist-items", "1", "--no-warnings",
                 "--socket-timeout", "20", "--ffmpeg-location", paths.ffmpegDir.path]
        if let d = paths.deno { a += ["--js-runtimes", "deno:" + d.path] }
        return a
    }

    // MARK: معلومات المقطع

    #if !os(iOS)
    static func info(_ url: String, paths: EnginePaths, box: ProcessBox) async throws -> MediaInfo {
        let out = Collector()
        let (code, err) = try await Runner.run(paths.ytdlp, common(paths) + ["--dump-json", "--", url], box: box) { out.add($0) }
        guard code == 0, let line = out.all.first(where: { $0.hasPrefix("{") }) else {
            throw EngineError(message: explain(err))
        }
        return try parseInfo(line, url: url)
    }

    #endif

    static func parseInfo(_ json: String, url: String) throws -> MediaInfo {
        guard let o = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] else {
            throw EngineError(message: "ما قدرت أقرأ معلومات المقطع.")
        }
        let formats = o["formats"] as? [[String: Any]] ?? []
        let hasCodec: ([String: Any]) -> Bool = { f in
            if let v = f["vcodec"] as? String { return v != "none" }
            return f["height"] is NSNumber || (f["ext"] as? String).map { ["mp4", "webm", "mov", "mkv", "m3u8", "flv"].contains($0) } ?? false
        }
        let videos = formats.filter(hasCodec)
        // نرتب حسب البعد الأصغر عشان المقاطع الطولية تطلع 1080 مو 1920
        let heights = Set(videos.compactMap { f -> Int? in
            guard let h = (f["height"] as? NSNumber)?.intValue, h > 0 else { return nil }
            if let w = (f["width"] as? NSNumber)?.intValue, w > 0 { return min(w, h) }
            return h
        }).filter { $0 >= 144 }.sorted(by: >)
        var thumb = (o["thumbnail"] as? String).flatMap { URL(string: $0) }
        if let t = thumb, t.scheme == "http", var c = URLComponents(url: t, resolvingAgainstBaseURL: false) {
            c.scheme = "https"; thumb = c.url
        }
        return MediaInfo(
            url: url,
            title: (o["title"] as? String) ?? "بدون عنوان",
            site: (o["webpage_url_domain"] as? String) ?? URL(string: url)?.host ?? "",
            duration: (o["duration"] as? NSNumber)?.doubleValue,
            thumbnail: thumb,
            heights: heights,
            hasVideo: !videos.isEmpty,
            isLive: (o["is_live"] as? NSNumber)?.boolValue ?? false,
            playlistCount: (o["playlist_count"] as? NSNumber)?.intValue ?? 0)
    }

    /// خيارات الجودة المعروضة: المتوفر فعلًا، بحد أقصى خمسة.
    static func choices(_ heights: [Int]) -> [Int] {
        let std = [4320, 2160, 1440, 1080, 720, 480, 360]
        var r: [Int] = []
        for s in std where heights.contains(where: { $0 <= s && Double($0) > Double(s) * 0.76 }) { r.append(s) }
        if r.isEmpty, let h = heights.first { r = [h] }
        return Array(r.prefix(5))
    }

    // MARK: التحميل

    static func downloadArgs(url: String, kind: MediaKind, height: Int?, folder: URL, paths: EnginePaths) -> [String] {
        var a = common(paths)
        a += ["--newline", "--progress", "--no-mtime", "--trim-filenames", "180",
              "--progress-template",
              "download:QP|%(info.format_id)s|%(progress.downloaded_bytes)s|%(progress.total_bytes)s|%(progress.total_bytes_estimate)s|%(progress.speed)s|%(progress.eta)s|%(progress.fragment_index)s|%(progress.fragment_count)s",
              "--progress-template", "postprocess:QW|%(progress.status)s",
              "--print", "before_dl:QN|%(format_id)s",
              "--print", "after_move:QF|%(filepath)s"]
        switch kind {
        case .audio:
            a += ["-f", "ba/b", "-x", "--audio-format", "mp3", "--audio-quality", "0", "--embed-metadata",
                  "-o", "%(title).90B [%(id).40B].%(ext)s"]
        case .video:
            // نفضّل H.264 و AAC عشان يشتغل في QuickTime مباشرة
            let res = height.map { "res:\($0)," } ?? "res,"
            a += ["-f", "bv*+ba/b", "-S", res + "vcodec:h264,acodec:aac", "--merge-output-format", "mp4",
                  "--remux-video", "mp4", "--embed-metadata",
                  "-o", "%(title).90B [%(id).40B]%(height& {}p|)s.%(ext)s"]
        }
        a += ["-P", folder.path, "--", url]
        return a
    }

    static func parse(_ line: String) -> EngineEvent? {
        if line.hasPrefix("QF|") { return .finished(path: String(line.dropFirst(3))) }
        if line.hasPrefix("QN|") { return .plan(parts: line.dropFirst(3).split(separator: "+").count) }
        if line.hasPrefix("QW|") { return .processing }
        guard line.hasPrefix("QP|") else { return nil }
        let p = line.components(separatedBy: "|")
        guard p.count >= 9 else { return nil }
        // معرف الصيغة ممكن يحتوي | فنقرأ من الآخر
        let n = Array(p.suffix(7))
        let part = p[1..<(p.count - 7)].joined(separator: "|")
        let done = Double(n[0]) ?? 0
        var f: Double?
        if let t = Double(n[1]) ?? Double(n[2]), t > 0 { f = done / t }
        else if let i = Double(n[5]), let c = Double(n[6]), c > 0 { f = i / c }
        return .progress(part: part, fraction: f.map { min(max($0, 0), 1) }, downloaded: done,
                         speed: Double(n[3]), eta: Double(n[4]))
    }

    #if !os(iOS)
    static func download(url: String, kind: MediaKind, height: Int?, folder: URL, paths: EnginePaths, box: ProcessBox,
                         onEvent: @escaping @Sendable (EngineEvent) -> Void) async throws -> URL {
        let last = Collector()
        let throttle = Throttle()
        let args = downloadArgs(url: url, kind: kind, height: height, folder: folder, paths: paths)
        let (code, err) = try await Runner.run(paths.ytdlp, args, box: box) { line in
            guard let e = parse(line) else { return }
            if case .finished(let path) = e { last.add(path) }
            if throttle.allow(e) { onEvent(e) }
        }
        guard code == 0, let path = last.all.last else { throw EngineError(message: explain(err)) }
        return URL(fileURLWithPath: path)
    }

    #endif

    // MARK: شرح الأخطاء

    static func explain(_ err: [String]) -> String {
        let raw = err.last(where: { $0.contains("ERROR") }) ?? err.last ?? ""
        let s = raw.lowercased()
        func has(_ w: String...) -> Bool { w.contains { s.contains($0) } }
        if has("drm") { return "المقطع محمي بتشفير DRM، وما ينحمّل." }
        if has("unsupported url") { return "ما لقيت فيديو في هذا الرابط، أو الموقع مو مدعوم." }
        if has("not a bot", "http error 429", "too many requests") { return "الموقع حظر الطلبات مؤقتًا. انتظر شوي وجرّب مرة ثانية." }
        if has("private video", "is private") { return "المقطع خاص." }
        if has("log in", "login", "sign in", "cookies", "members-only", "authentication") { return "المقطع يحتاج تسجيل دخول." }
        if has("not available in your", "geo restrict", "geo-restrict", "from your location") { return "المقطع غير متاح في بلدك." }
        if has("no space left") { return "مساحة القرص ممتلئة." }
        if has("permission denied", "operation not permitted") { return "ما عندي صلاحية أحفظ في هذا المجلد. اختر مجلد ثاني." }
        if has("getaddrinfo", "nodename nor servname", "name resolution", "timed out", "connection refused", "network is unreachable", "failed to resolve", "unable to connect") {
            return "ما قدرت أوصل للموقع. تأكد من النت والرابط."
        }
        if has("unavailable", "http error 404", "has been removed", "does not exist") { return "المقطع محذوف أو غير متاح." }
        if has("requested format") { return "ما لقيت صيغة مناسبة لهذا المقطع." }
        let clean = raw.replacingOccurrences(of: "ERROR: ", with: "")
        return clean.isEmpty ? "صار خطأ غير متوقع." : "فشل: \(String(clean.prefix(180)))\nجرّب تحديث المحرك من الأعلى."
    }
}

// MARK: - حساب نسبة التقدم الكلية

/// الفيديو والصوت ينزلون ملفين، فنجمعهم في نسبة وحدة ما ترجع للوراء.
struct ProgressTracker {
    private(set) var value: Double = 0
    private var parts = 1
    private var seen: [String] = []

    mutating func apply(_ e: EngineEvent) {
        switch e {
        case .plan(let n): parts = max(n, 1)
        case .progress(let part, let f, _, _, _):
            if !seen.contains(part) { seen.append(part) }
            guard let f else { return }
            let total: Double
            if parts < 2 { total = f * 0.97 }
            else if seen.count < 2 { total = f * 0.88 }
            else { total = 0.88 + f * 0.09 }
            value = max(value, total)
        case .processing: value = max(value, value > 0.8 ? 0.98 : value)
        case .finished: value = 1
        }
    }
}
