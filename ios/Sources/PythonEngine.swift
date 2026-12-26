import Foundation
import JavaScriptCore

/// محرك الآيفون: yt-dlp يشتغل داخل التطبيق نفسه.
final class PythonEngine: @unchecked Sendable {
    static let shared = PythonEngine()

    private let lock = NSLock()
    private let startLock = NSLock()
    private var listeners: [String: @Sendable (String) -> Void] = [:]
    private var started = false

    func listen(_ job: String, _ f: (@Sendable (String) -> Void)?) {
        lock.lock(); listeners[job] = f; lock.unlock()
    }

    fileprivate func deliver(_ job: String, _ line: String) {
        lock.lock(); let f = listeners[job]; lock.unlock()
        f?(line)
    }

    /// ينادي دالة في engine.py ويرجع نتيجتها.
    func call(_ name: String, _ args: [String: Any] = [:]) async throws -> Any {
        let json = String(decoding: try JSONSerialization.data(withJSONObject: args), as: UTF8.self)
        let reply: String = try await withCheckedThrowingContinuation { c in
            // خيط بمكدس كبير: حل يوتيوب يحتاج عمق أكثر من الخيوط العادية
            let t = Thread {
                do {
                    try self.startIfNeeded()
                    c.resume(returning: Self.raw(name, json))
                } catch { c.resume(throwing: error) }
            }
            t.stackSize = 32 << 20
            t.qualityOfService = .userInitiated
            t.start()
        }
        guard let o = try? JSONSerialization.jsonObject(with: Data(reply.utf8)) as? [String: Any] else {
            throw EngineError(message: "ما قدرت أقرأ رد المحرك.")
        }
        if o["cancelled"] != nil { throw CancellationError() }
        if let e = o["error"] as? String { throw EngineError(message: YTDLP.explain([e])) }
        return o["ok"] ?? NSNull()
    }

    private static func raw(_ name: String, _ json: String) -> String {
        guard let p = qt_call(name, json) else { return "" }
        defer { free(p) }
        return String(cString: p)
    }

    private func startIfNeeded() throws {
        startLock.lock(); defer { startLock.unlock() }
        if started { return }
        let bundle = Bundle.main.bundlePath
        let err = qt_start(bundle + "/python", bundle + "/py",
                           { job, line in
                               guard let job, let line else { return }
                               PythonEngine.shared.deliver(String(cString: job), String(cString: line))
                           },
                           { code in code.flatMap { strdup(PythonEngine.runJS(String(cString: $0))) } })
        if let err {
            defer { free(err) }
            throw EngineError(message: "ما اشتغل المحرك: " + String(cString: err))
        }
        let data = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let arg = String(decoding: try JSONSerialization.data(withJSONObject: ["data": data.path]), as: UTF8.self)
        let reply = Self.raw("start", arg)
        guard let o = try? JSONSerialization.jsonObject(with: Data(reply.utf8)) as? [String: Any], o["ok"] != nil else {
            throw EngineError(message: "ما اشتغل المحرك: " + String(reply.prefix(300)))
        }
        started = true
    }

    /// يشغّل حل يوتيوب بمحرك JavaScript حق أبل، ويرجع اللي انطبع في console.log.
    private static func runJS(_ code: String) -> String {
        guard let ctx = JSContext() else { return "!no JavaScript" }
        var out: [String] = []
        var failure: String?
        ctx.exceptionHandler = { _, e in failure = e?.toString() ?? "unknown" }
        let log: @convention(block) (JSValue) -> Void = { out.append($0.toString() ?? "") }
        let console = JSValue(newObjectIn: ctx)
        for n in ["log", "warn", "error", "info", "debug"] {
            console?.setObject(n == "log" ? log : { _ in } as @convention(block) (JSValue) -> Void, forKeyedSubscript: n as NSString)
        }
        ctx.setObject(console, forKeyedSubscript: "console" as NSString)
        ctx.evaluateScript(code)
        if out.isEmpty { return "!" + (failure ?? "no output") }
        return out.joined(separator: "\n")
    }
}

/// نفس أوامر YTDLP في الماك، لكن للآيفون.
enum PhoneDownloader {
    static func version() async throws -> String {
        try await PythonEngine.shared.call("start", ["data": ""]) as? String ?? ""
    }

    static func update() async throws -> Bool {
        let r = try await PythonEngine.shared.call("update") as? [String: Any]
        return r?["changed"] as? Bool ?? false
    }

    static func info(_ url: String) async throws -> MediaInfo {
        guard let json = try await PythonEngine.shared.call("info", ["url": url]) as? String else {
            throw EngineError(message: "ما قدرت أقرأ معلومات المقطع.")
        }
        return try YTDLP.parseInfo(json, url: url)
    }

    static var library: URL { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0] }

    static func download(id: String, url: String, kind: MediaKind, height: Int?,
                         onEvent: @escaping @Sendable (EngineEvent) -> Void) async throws -> URL {
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("job-" + id, isDirectory: true)
        try? FileManager.default.removeItem(at: work)
        defer {
            try? FileManager.default.removeItem(at: work)
            PythonEngine.shared.listen(id, nil)
        }
        let throttle = Throttle()
        PythonEngine.shared.listen(id) { line in
            if let e = YTDLP.parse(line), throttle.allow(e) { onEvent(e) }
        }
        let args: [String: Any] = ["job": id, "url": url, "kind": kind.rawValue, "height": height ?? NSNull(), "folder": work.path]
        guard let r = try await PythonEngine.shared.call("download", args) as? [String: Any],
              let files = r["files"] as? [[String: Any]], !files.isEmpty else {
            throw EngineError(message: "ما وصل الملف كامل. جرّب مرة ثانية.")
        }
        onEvent(.processing)
        let parts = files.compactMap { f -> MediaJoiner.Part? in
            guard let p = f["path"] as? String else { return nil }
            return .init(url: URL(fileURLWithPath: p), ts: f["ts"] as? Bool ?? false)
        }
        return try await MediaJoiner.finish(parts, kind: kind, name: r["name"] as? String ?? "video", into: library)
    }

    static func cancel(_ id: String) {
        Task { _ = try? await PythonEngine.shared.call("cancel", ["job": id]) }
    }
}
