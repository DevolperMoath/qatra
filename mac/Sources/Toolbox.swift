import Foundation
import Combine
import CryptoKit

/// ينزّل أدوات المحرك أول مرة، ويحدّث yt-dlp.
/// كل شي ينحفظ في ~/Library/Application Support/Qatra
@MainActor
final class Toolbox: ObservableObject {
    enum State: Equatable {
        case checking
        case missing
        case installing(String, Double)
        case ready
        case failed(String)
    }

    @Published var state: State = .checking
    @Published var version = UserDefaults.standard.string(forKey: "ytdlpVersion") ?? ""
    @Published var updating = false
    @Published var updateNote: String?

    private let fm = FileManager.default
    private let root: URL

    init() {
        root = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Qatra", isDirectory: true)
    }

    private var bin: URL { root.appendingPathComponent("bin", isDirectory: true) }
    private var ytdlpDir: URL { root.appendingPathComponent("yt-dlp", isDirectory: true) }

    var paths: EnginePaths {
        EnginePaths(ytdlp: ytdlpDir.appendingPathComponent("yt-dlp_macos"), ffmpegDir: bin, deno: bin.appendingPathComponent("deno"))
    }

    func check() {
        let p = paths
        let all = [p.ytdlp, p.deno!, bin.appendingPathComponent("ffmpeg"), bin.appendingPathComponent("ffprobe")]
        state = all.allSatisfy { fm.isExecutableFile(atPath: $0.path) } ? .ready : .missing
    }

    #if arch(arm64)
    private static let denoAsset = "deno-aarch64-apple-darwin.zip"
    private static let ffArch = "arm64"
    #else
    private static let denoAsset = "deno-x86_64-apple-darwin.zip"
    private static let ffArch = "x64"
    #endif

    private static let ytdlpBase = "https://github.com/yt-dlp/yt-dlp/releases/"
    private static let denoBase = "https://github.com/denoland/deno/releases/latest/download/"
    private static let ffBase = "https://github.com/eugeneware/ffmpeg-static/releases/latest/download/"

    func install() async {
        if case .installing = state { return }
        do {
            try fm.createDirectory(at: bin, withIntermediateDirectories: true)

            if !fm.isExecutableFile(atPath: paths.ytdlp.path) {
                state = .installing("محرك التحميل", 0.03)
                try await installYTDLP(tag: try await latestTag())
            }
            for (i, name) in ["ffmpeg", "ffprobe"].enumerated() {
                let dest = bin.appendingPathComponent(name)
                if fm.isExecutableFile(atPath: dest.path) { continue }
                state = .installing("أدوات دمج الصوت والصورة", 0.40 + Double(i) * 0.17)
                let gz = try await fetch(Self.ffBase + "\(name)-darwin-\(Self.ffArch).gz")
                defer { try? fm.removeItem(at: gz) }
                let tmp = bin.appendingPathComponent(name + ".new")
                try await shell("/bin/sh", ["-c", "/usr/bin/gunzip -c \"$1\" > \"$2\" && /bin/chmod 755 \"$2\"", "sh", gz.path, tmp.path])
                try replace(dest, with: tmp)
            }
            let deno = bin.appendingPathComponent("deno")
            if !fm.isExecutableFile(atPath: deno.path) {
                state = .installing("مشغّل يوتيوب", 0.75)
                let sums = try await text(Self.denoBase + Self.denoAsset + ".sha256sum")
                let zip = try await fetch(Self.denoBase + Self.denoAsset)
                defer { try? fm.removeItem(at: zip) }
                try verify(zip, against: sums, name: Self.denoAsset)
                let dir = root.appendingPathComponent("deno.new", isDirectory: true)
                try? fm.removeItem(at: dir)
                try await shell("/usr/bin/ditto", ["-x", "-k", zip.path, dir.path])
                try replace(deno, with: dir.appendingPathComponent("deno"))
                try? fm.removeItem(at: dir)
            }
            check()
            if state != .ready { state = .failed("ما اكتمل تجهيز الأدوات. جرّب مرة ثانية.") }
        } catch {
            state = .failed((error as? EngineError)?.message ?? "انقطع التنزيل. تأكد من النت وجرّب مرة ثانية.")
        }
    }

    func update() async {
        guard !updating, state == .ready else { return }
        updating = true
        updateNote = nil
        defer { updating = false }
        do {
            let tag = try await latestTag()
            if tag == version { updateNote = "المحرك على آخر نسخة"; return }
            try await installYTDLP(tag: tag)
            updateNote = "تحدّث المحرك"
        } catch {
            updateNote = "ما نجح التحديث، والنسخة الحالية شغالة"
        }
    }

    // MARK: -

    private func latestTag() async throws -> String {
        var r = URLRequest(url: URL(string: Self.ytdlpBase + "latest")!)
        r.httpMethod = "HEAD"
        r.cachePolicy = .reloadIgnoringLocalCacheData
        let (_, resp) = try await URLSession.shared.data(for: r)
        guard let u = resp.url, u.path.contains("/tag/") else { throw EngineError(message: "ما قدرت أوصل لـ GitHub.") }
        return u.lastPathComponent
    }

    private func installYTDLP(tag: String) async throws {
        let base = Self.ytdlpBase + "download/\(tag)/"
        let sums = try await text(base + "SHA2-256SUMS")
        let zip = try await fetch(base + "yt-dlp_macos.zip")
        defer { try? fm.removeItem(at: zip) }
        try verify(zip, against: sums, name: "yt-dlp_macos.zip")
        let fresh = root.appendingPathComponent("yt-dlp.new", isDirectory: true)
        try? fm.removeItem(at: fresh)
        try await shell("/usr/bin/ditto", ["-x", "-k", zip.path, fresh.path])
        let exe = fresh.appendingPathComponent("yt-dlp_macos")
        try await shell("/bin/chmod", ["755", exe.path])
        try await shell(exe.path, ["--ignore-config", "--version"])   // ما نبدّل القديم إلا إذا الجديد يشتغل
        try replace(ytdlpDir, with: fresh)
        version = tag
        UserDefaults.standard.set(tag, forKey: "ytdlpVersion")
    }

    private func replace(_ dest: URL, with new: URL) throws {
        if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
        try fm.moveItem(at: new, to: dest)
    }

    private func fetch(_ url: String) async throws -> URL {
        let (tmp, resp) = try await URLSession.shared.download(from: URL(string: url)!)
        let keep = fm.temporaryDirectory.appendingPathComponent("qatra-" + UUID().uuidString)
        try fm.moveItem(at: tmp, to: keep)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
            try? fm.removeItem(at: keep)
            throw EngineError(message: "ملف من ملفات المحرك مو متوفر حاليًا.")
        }
        return keep
    }

    private func text(_ url: String) async throws -> String {
        let (d, resp) = try await URLSession.shared.data(from: URL(string: url)!)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw EngineError(message: "ما قدرت أتحقق من ملفات المحرك.") }
        return String(decoding: d, as: UTF8.self)
    }

    private func verify(_ file: URL, against sums: String, name: String) throws {
        let hash = SHA256.hash(data: try Data(contentsOf: file, options: .mappedIfSafe)).map { String(format: "%02x", $0) }.joined()
        let ok = sums.split(whereSeparator: \.isNewline).contains { l in
            let f = l.split(whereSeparator: \.isWhitespace)
            return f.count >= 2 && f[0].lowercased() == hash && f[1].hasSuffix(name)
        }
        if !ok { throw EngineError(message: "ملف المحرك وصل ناقص أو متغيّر، فما ركّبته. جرّب مرة ثانية.") }
    }

    private func shell(_ exe: String, _ args: [String]) async throws {
        let (code, _) = try await Runner.run(URL(fileURLWithPath: exe), args, box: ProcessBox()) { _ in }
        if code != 0 { throw EngineError(message: "ما قدرت أجهّز ملفات المحرك.") }
    }
}
