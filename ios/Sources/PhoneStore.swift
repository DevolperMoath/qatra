import SwiftUI
import Photos

enum JobState: Equatable { case waiting, running, processing, done, cancelled, failed(String) }

@MainActor
final class Job: ObservableObject, Identifiable {
    let id = UUID()
    let info: MediaInfo
    let kind: MediaKind
    let height: Int?
    var run = UUID().uuidString          // يتغير مع كل محاولة
    var tracker = ProgressTracker()
    @Published var state: JobState = .waiting
    @Published var progress = 0.0
    @Published var detail = ""
    @Published var file: URL?
    @Published var inPhotos = false

    init(info: MediaInfo, kind: MediaKind, height: Int?) { self.info = info; self.kind = kind; self.height = height }

    var isActive: Bool { state == .waiting || state == .running || state == .processing }
    var label: String { kind == .audio ? "صوت" : height.map { "\($0)p" } ?? "أفضل جودة" }

    func handle(_ e: EngineEvent) {
        guard state == .running || state == .processing else { return }
        tracker.apply(e)
        progress = tracker.value
        switch e {
        case .progress(_, _, let done, let speed, let eta):
            var bits = [Fmt.size(done)]
            if let speed, speed > 0 { bits.append(Fmt.size(speed) + "/ث") }
            if let eta, eta > 0 { bits.append("باقي " + Fmt.time(eta)) }
            detail = bits.joined(separator: "  ·  ")
        case .processing:
            state = .processing
            detail = "يجهّز الملف"
        default: break
        }
    }
}

@MainActor
final class PhoneStore: ObservableObject {
    enum Lookup { case idle, loading, found(MediaInfo), failed(String) }

    @Published var link = ""
    @Published var lookup: Lookup = .idle
    @Published var kind: MediaKind = .video
    @Published var height: Int?
    @Published var jobs: [Job] = [] { didSet { stayAwake() } }
    @Published var note: String?
    @Published var updating = false
    private var lookupID = UUID()

    func paste(_ text: String) {
        guard let l = LinkParser.firstLink(in: text) else { lookup = .failed("ما لقيت رابط في الحافظة. انسخ رابط المقطع وجرّب."); return }
        link = l
        find()
    }

    func find() {
        guard let url = LinkParser.firstLink(in: link) else { lookup = .failed("هذا مو رابط صحيح. لازم يبدأ بـ https"); return }
        link = url
        let id = UUID()
        lookupID = id
        lookup = .loading
        Task {
            do {
                let info = try await PhoneDownloader.info(url)
                guard lookupID == id else { return }
                if info.isLive { lookup = .failed("هذا بث مباشر. انتظر لين يخلص وينزل كمقطع."); return }
                kind = info.hasVideo ? .video : .audio
                let c = YTDLP.choices(info.heights)
                height = c.contains(1080) ? 1080 : c.first
                lookup = .found(info)
            } catch {
                guard lookupID == id else { return }
                lookup = .failed(Self.text(error))
            }
        }
    }

    func reset() { lookupID = UUID(); link = ""; lookup = .idle }

    func start() {
        guard case .found(let info) = lookup else { return }
        jobs.insert(Job(info: info, kind: kind, height: kind == .video ? height : nil), at: 0)
        reset()
        pump()
    }

    func retry(_ j: Job) {
        j.run = UUID().uuidString
        j.tracker = ProgressTracker()
        j.progress = 0; j.detail = ""; j.state = .waiting
        pump()
    }

    func cancel(_ j: Job) {
        j.state = .cancelled
        j.detail = ""
        PhoneDownloader.cancel(j.run)
        pump()
    }

    func clearFinished() { jobs.removeAll { !$0.isActive } }

    private func pump() {
        var n = jobs.filter { $0.state == .running || $0.state == .processing }.count
        for j in jobs.reversed() where j.state == .waiting && n < 2 { n += 1; run(j) }
        stayAwake()
        objectWillChange.send()
    }

    private func stayAwake() { UIApplication.shared.isIdleTimerDisabled = jobs.contains { $0.isActive } }

    private func run(_ j: Job) {
        j.state = .running
        j.detail = "يبدأ"
        let run = j.run
        // يعطي التحميل مهلة قصيرة لو طلعت من التطبيق
        var bg = UIBackgroundTaskIdentifier.invalid
        bg = UIApplication.shared.beginBackgroundTask { UIApplication.shared.endBackgroundTask(bg); bg = .invalid }
        Task {
            do {
                let f = try await PhoneDownloader.download(id: run, url: j.info.url, kind: j.kind, height: j.height) { e in
                    Task { @MainActor in if j.run == run { j.handle(e) } }
                }
                if j.run == run, j.state != .cancelled {
                    j.file = f; j.progress = 1; j.detail = ""; j.state = .done
                }
            } catch {
                if j.run == run, j.state != .cancelled { j.detail = ""; j.state = .failed(Self.text(error)) }
            }
            if bg != .invalid { UIApplication.shared.endBackgroundTask(bg) }
            pump()
        }
    }

    func saveToPhotos(_ j: Job) {
        guard let f = j.file else { return }
        Task {
            guard await PHPhotoLibrary.requestAuthorization(for: .addOnly) == .authorized else {
                show("اسمح للتطبيق يضيف للصور من الإعدادات"); return
            }
            do {
                try await PHPhotoLibrary.shared().performChanges { _ = PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: f) }
                j.inPhotos = true
                show("انحفظ في الصور")
            } catch { show("الصور ما قبلت هذا الملف. تلقاه في تطبيق الملفات.") }
        }
    }

    func update() {
        guard !updating else { return }
        updating = true
        Task {
            do { show(try await PhoneDownloader.update() ? "نزل محرك جديد. سكّر التطبيق وافتحه." : "المحرك على آخر نسخة") }
            catch { show("ما نجح التحديث، والنسخة الحالية شغالة") }
            updating = false
        }
    }

    func show(_ s: String) {
        note = s
        Task { try? await Task.sleep(nanoseconds: 5_000_000_000); if note == s { note = nil } }
    }

    static func text(_ e: Error) -> String { (e as? EngineError)?.message ?? "صار خطأ: \(e.localizedDescription)" }
}
