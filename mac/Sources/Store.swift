import SwiftUI
import AppKit

enum JobState: Equatable {
    case waiting, running, processing, done, cancelled
    case failed(String)
}

@MainActor
final class Job: ObservableObject, Identifiable {
    let id = UUID()
    let info: MediaInfo
    let kind: MediaKind
    let height: Int?
    let folder: URL
    @Published var state: JobState = .waiting
    @Published var progress: Double = 0
    @Published var detail = ""
    @Published var file: URL?
    var box = ProcessBox()
    var tracker = ProgressTracker()

    init(info: MediaInfo, kind: MediaKind, height: Int?, folder: URL) {
        self.info = info; self.kind = kind; self.height = height; self.folder = folder
    }

    var isActive: Bool { state == .waiting || state == .running || state == .processing }

    var label: String {
        if kind == .audio { return "MP3" }
        return height.map { "\($0)p" } ?? "أفضل جودة"
    }

    func handle(_ e: EngineEvent) {
        guard state == .running || state == .processing else { return }
        tracker.apply(e)
        progress = tracker.value
        switch e {
        case .progress(_, _, let done, let speed, let eta):
            state = .running
            var bits = [Fmt.size(done)]
            if let speed, speed > 0 { bits.append(Fmt.size(speed) + "/ث") }
            if let eta, eta > 0 { bits.append("باقي " + Fmt.time(eta)) }
            detail = bits.joined(separator: "  ·  ")
        case .processing:
            state = .processing
            detail = kind == .audio ? "يحوّل إلى MP3" : "يدمج الصوت والصورة"
        default: break
        }
    }
}

@MainActor
final class Store: ObservableObject {
    enum Lookup {
        case idle, loading
        case found(MediaInfo)
        case failed(String)
    }

    @Published var link = ""
    @Published var lookup: Lookup = .idle
    @Published var kind: MediaKind = .video
    @Published var height: Int?
    @Published var jobs: [Job] = []
    @Published var folder: URL {
        didSet { UserDefaults.standard.set(folder.path, forKey: "folder") }
    }

    private var lookupBox = ProcessBox()
    private var lookupID = UUID()
    private let limit = 2

    init() {
        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
        if let p = UserDefaults.standard.string(forKey: "folder"), FileManager.default.fileExists(atPath: p) {
            folder = URL(fileURLWithPath: p)
        } else { folder = downloads }
    }

    // MARK: قراءة الرابط

    func paste(_ paths: EnginePaths) {
        guard let s = NSPasteboard.general.string(forType: .string), let l = LinkParser.firstLink(in: s) else {
            reset()
            lookup = .failed("ما لقيت رابط في الحافظة. انسخ رابط المقطع وجرّب.")
            return
        }
        link = l
        find(paths)
    }

    func find(_ paths: EnginePaths) {
        guard let url = LinkParser.firstLink(in: link) else {
            lookup = .failed("هذا مو رابط صحيح. لازم يبدأ بـ https")
            return
        }
        link = url
        lookupBox.stop()
        let box = ProcessBox(), id = UUID()
        lookupBox = box
        lookupID = id
        lookup = .loading
        Task {
            do {
                let info = try await YTDLP.info(url, paths: paths, box: box)
                guard lookupID == id else { return }
                if info.isLive {
                    lookup = .failed("هذا بث مباشر. انتظر لين يخلص وينزل كمقطع.")
                    return
                }
                kind = info.hasVideo ? .video : .audio
                let c = YTDLP.choices(info.heights)
                height = c.contains(1080) ? 1080 : c.first
                lookup = .found(info)
            } catch is CancellationError {
            } catch {
                guard lookupID == id else { return }
                lookup = .failed((error as? EngineError)?.message ?? "ما قدرت أشغّل المحرك.")
            }
        }
    }

    func reset() {
        lookupBox.stop()
        lookupID = UUID()
        link = ""
        lookup = .idle
    }

    // MARK: التحميلات

    func start(_ paths: EnginePaths) {
        guard case .found(let info) = lookup else { return }
        jobs.insert(Job(info: info, kind: kind, height: kind == .video ? height : nil, folder: folder), at: 0)
        reset()
        pump(paths)
    }

    func retry(_ job: Job, _ paths: EnginePaths) {
        job.box = ProcessBox()
        job.tracker = ProgressTracker()
        job.progress = 0
        job.detail = ""
        job.state = .waiting
        pump(paths)
    }

    func cancel(_ job: Job) {
        job.state = .cancelled
        job.detail = ""
        job.box.stop()
        objectWillChange.send()
    }

    func remove(_ job: Job) { jobs.removeAll { $0.id == job.id } }
    func clearFinished() { jobs.removeAll { !$0.isActive } }
    func stopAll() { lookupBox.stop(); jobs.forEach { $0.box.stop() } }

    private func pump(_ paths: EnginePaths) {
        var running = jobs.filter { $0.state == .running || $0.state == .processing }.count
        for job in jobs.reversed() where job.state == .waiting && running < limit {
            running += 1
            run(job, paths)
        }
        objectWillChange.send()
    }

    private func run(_ job: Job, _ paths: EnginePaths) {
        job.state = .running
        job.detail = "يبدأ"
        let box = job.box
        Task {
            do {
                let file = try await YTDLP.download(url: job.info.url, kind: job.kind, height: job.height,
                                                    folder: job.folder, paths: paths, box: box) { e in
                    Task { @MainActor in if job.box === box { job.handle(e) } }
                }
                if job.box === box {
                    job.file = file
                    job.progress = 1
                    job.detail = ""
                    job.state = .done
                }
            } catch is CancellationError {
            } catch {
                if job.box === box {
                    job.detail = ""
                    job.state = .failed((error as? EngineError)?.message ?? "ما قدرت أشغّل المحرك.")
                }
            }
            pump(paths)
        }
    }

    func chooseFolder() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.canCreateDirectories = true
        p.directoryURL = folder
        p.prompt = "اختيار"
        if p.runModal() == .OK, let u = p.url { folder = u }
    }
}
