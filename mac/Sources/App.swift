import SwiftUI
import AppKit
import UniformTypeIdentifiers

final class AppDelegate: NSObject, NSApplicationDelegate {
    var onQuit: (() -> Void)?
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationWillTerminate(_ notification: Notification) { onQuit?() }
}

@main
struct QatraApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var store = Store()
    @StateObject private var tools = Toolbox()

    /// اختبار آلي للبناء: يجهّز الأدوات ويحمّل مقطع تجريبي.
    @MainActor private func selfTest(_ urls: String) async {
        func say(_ s: String) { print(s); fflush(stdout) }
        do {
            await tools.install()
            guard tools.state == .ready else { say("QATRA test stopped \(tools.state)"); return }
            say("QATRA engine " + tools.version)
            for u in urls.components(separatedBy: " ") {
                let i = try await YTDLP.info(u, paths: tools.paths, box: ProcessBox())
                say("QATRA info \(i.title) \(i.heights)")
                guard u.hasPrefix("http://127.") else { continue }
                for k in [MediaKind.video, .audio] {
                    let f = try await YTDLP.download(url: u, kind: k, height: 1080, folder: FileManager.default.temporaryDirectory,
                                                     paths: tools.paths, box: ProcessBox()) { _ in }
                    say("QATRA file " + f.lastPathComponent)
                }
                say("QATRA test passed")
                store.link = u
                store.find(tools.paths)
            }
        } catch { say("QATRA test stopped \(error.localizedDescription)") }
    }

    var body: some Scene {
        Window("قطرة", id: "main") {
            RootView()
                .environmentObject(store)
                .environmentObject(tools)
                .environment(\.layoutDirection, .rightToLeft)
                .environment(\.locale, Locale(identifier: "ar@numbers=latn"))
                .preferredColorScheme(.dark)
                .frame(minWidth: 640, minHeight: 560)
                .onAppear {
                    tools.check()
                    if let u = ProcessInfo.processInfo.environment["QATRA_TEST_URL"] { Task { await selfTest(u) } }
                    delegate.onQuit = { MainActor.assumeIsolated { store.stopAll() } }
                }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 780, height: 680)
    }
}

// MARK: - الشاشة الرئيسية

struct RootView: View {
    @EnvironmentObject var store: Store
    @EnvironmentObject var tools: Toolbox

    var body: some View {
        ZStack {
            SeaBackground()
            if tools.state == .ready {
                MainView().transition(.opacity)
            } else if tools.state != .checking {
                SetupView().transition(.opacity)
            }
        }
        .foregroundStyle(.white)
        .tint(Ink.foam)
        .animation(.easeInOut(duration: 0.4), value: tools.state == .ready)
    }
}

struct SetupView: View {
    @EnvironmentObject var tools: Toolbox

    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: "drop.fill")
                .font(.system(size: 46))
                .foregroundStyle(LinearGradient(colors: [.white, Ink.foam], startPoint: .top, endPoint: .bottom))
            Text("قطرة").font(.system(size: 34, weight: .bold, design: .rounded))

            if case .installing(let what, let p) = tools.state {
                Text("يجهّز \(what)…").font(.callout)
                WaterFill(level: p, moving: true)
                    .frame(width: 300, height: 26)
                    .clipShape(Capsule())
                    .liquid(Capsule())
                    .accessibilityElement()
                    .accessibilityLabel("تجهيز \(what)")
            } else {
                Text("أول مرة بس: ينزّل أدوات التحميل من GitHub، وحجمها حوالي 135 ميجا.")
                    .font(.callout)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 340)
                if case .failed(let m) = tools.state {
                    Label(m, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout).foregroundStyle(Ink.sun)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 380)
                }
                Button { Task { await tools.install() } } label: {
                    Text("جهّز التطبيق")
                        .font(.headline)
                        .padding(.horizontal, 28).padding(.vertical, 12)
                        .liquid(Capsule(), tint: Ink.foam.opacity(0.45), interactive: true)
                }
                .buttonStyle(PressStyle())
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(44)
        .liquid(RoundedRectangle(cornerRadius: 36, style: .continuous))
        .padding(40)
    }
}

struct MainView: View {
    @EnvironmentObject var store: Store
    @EnvironmentObject var tools: Toolbox

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                HeaderBar()
                LinkBar()
                LookupPanel()
                if !store.jobs.isEmpty { JobsList() }
            }
            .frame(maxWidth: 720)
            .padding(.horizontal, 28)
            .padding(.top, 20)
            .padding(.bottom, 28)
            .frame(maxWidth: .infinity)
        }
        .scrollIndicators(.never)
        // سحب رابط من المتصفح وإفلاته في أي مكان
        .onDrop(of: [UTType.url, UTType.plainText], isTargeted: nil) { providers in
            guard let p = providers.first else { return false }
            if p.canLoadObject(ofClass: URL.self) {
                _ = p.loadObject(ofClass: URL.self) { u, _ in Task { @MainActor in accept(u?.absoluteString) } }
            } else {
                _ = p.loadObject(ofClass: String.self) { s, _ in Task { @MainActor in accept(s) } }
            }
            return true
        }
    }

    private func accept(_ text: String?) {
        guard let text, let l = LinkParser.firstLink(in: text) else { return }
        store.link = l
        store.find(tools.paths)
    }
}

struct HeaderBar: View {
    @EnvironmentObject var store: Store
    @EnvironmentObject var tools: Toolbox

    var body: some View {
        HStack(spacing: 10) {
            Text("قطرة").font(.system(size: 26, weight: .bold, design: .rounded))
            Spacer()
            if let n = tools.updateNote { Text(n).font(.caption).foregroundStyle(.white.opacity(0.8)) }
            Button { store.chooseFolder() } label: {
                Label(store.folder.lastPathComponent, systemImage: "folder.fill")
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                    .frame(maxWidth: 180)
                    .fixedSize()
                    .padding(.horizontal, 14).frame(height: 34)
                    .liquid(Capsule(), interactive: true)
            }
            .buttonStyle(PressStyle())
            .help("مجلد الحفظ: \(store.folder.path)")

            if tools.updating {
                ProgressView().controlSize(.small).frame(width: 34, height: 34)
            } else {
                GlassIconButton(icon: "arrow.triangle.2.circlepath", help: "تحديث المحرك (\(tools.version))") {
                    Task { await tools.update() }
                }
            }
        }
    }
}

// MARK: - خانة الرابط

struct LinkBar: View {
    @EnvironmentObject var store: Store
    @EnvironmentObject var tools: Toolbox
    @FocusState private var focused: Bool

    var body: some View {
        GlassGroup {
            HStack(spacing: 12) {
                HStack(spacing: 10) {
                    Image(systemName: "link").foregroundStyle(.white.opacity(0.7))
                    TextField("", text: $store.link, prompt: Text("الصق رابط المقطع هنا").foregroundStyle(.white.opacity(0.65)))
                        .textFieldStyle(.plain)
                        .font(.system(size: 17))
                        .focused($focused)
                        .onSubmit { store.find(tools.paths) }
                        .accessibilityLabel("رابط المقطع")
                    if !store.link.isEmpty {
                        Button { store.reset(); focused = true } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.white.opacity(0.7))
                        }
                        .buttonStyle(.plain)
                        .help("مسح")
                        .accessibilityLabel("مسح الرابط")
                    }
                }
                .padding(.horizontal, 20)
                .frame(height: 56)
                .liquid(Capsule())

                Button {
                    if store.link.isEmpty { store.paste(tools.paths) } else { store.find(tools.paths) }
                } label: {
                    Label(store.link.isEmpty ? "لصق" : "بحث", systemImage: store.link.isEmpty ? "doc.on.clipboard" : "magnifyingglass")
                        .font(.headline)
                        .padding(.horizontal, 22).frame(height: 56)
                        .liquid(Capsule(), tint: Ink.sun.opacity(0.55), interactive: true)
                }
                .buttonStyle(PressStyle())
            }
        }
        .onAppear { focused = true }
    }
}

// MARK: - نتيجة الرابط

struct LookupPanel: View {
    @EnvironmentObject var store: Store

    var body: some View {
        Group {
            switch store.lookup {
            case .idle:
                if store.jobs.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "drop").font(.system(size: 40, weight: .light))
                        Text("انسخ رابط من أي موقع واضغط لصق").font(.title3.weight(.medium))
                        Text("أو اسحب الرابط وأفلته في النافذة").font(.callout).foregroundStyle(.white.opacity(0.75))
                    }
                    .padding(.top, 90)
                }
            case .loading:
                HStack(spacing: 12) {
                    ProgressView().controlSize(.small)
                    Text("يقرأ الرابط…").font(.callout)
                }
                .padding(.horizontal, 22).padding(.vertical, 14)
                .liquid(Capsule())
            case .failed(let m):
                Label(m, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .textSelection(.enabled)
                    .padding(.horizontal, 20).padding(.vertical, 14)
                    .liquid(RoundedRectangle(cornerRadius: 22, style: .continuous), tint: Ink.coral.opacity(0.35))
            case .found(let info):
                PreviewCard(info: info)
            }
        }
        .transition(.opacity)
    }
}

struct Thumb: View {
    let url: URL?
    let audio: Bool

    var body: some View {
        Color.black.opacity(0.25)
            .overlay {
                AsyncImage(url: url) { img in
                    img.resizable().scaledToFill()
                } placeholder: {
                    Image(systemName: audio ? "music.note" : "play.rectangle.fill").font(.title2).foregroundStyle(.white.opacity(0.6))
                }
            }
            .clipped()
            .accessibilityHidden(true)
    }
}

struct PreviewCard: View {
    let info: MediaInfo
    @EnvironmentObject var store: Store
    @EnvironmentObject var tools: Toolbox

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .top, spacing: 18) {
                Thumb(url: info.thumbnail, audio: !info.hasVideo)
                    .frame(width: 208, height: 117)
                    .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                VStack(alignment: .leading, spacing: 8) {
                    Text(info.title).font(.title3.weight(.semibold)).lineLimit(3)
                    Text([info.site, info.duration.map(Fmt.time)].compactMap { $0 }.joined(separator: "  ·  "))
                        .font(.callout).foregroundStyle(.white.opacity(0.8))
                    if info.playlistCount > 1 {
                        Text("هذا رابط قائمة، وبينزل أول مقطع بس.").font(.caption).foregroundStyle(Ink.sun)
                    }
                }
                Spacer(minLength: 0)
            }

            HStack(spacing: 8) {
                if info.hasVideo {
                    let options = YTDLP.choices(info.heights)
                    if options.isEmpty {
                        chip("فيديو", on: store.kind == .video) { store.kind = .video; store.height = nil }
                    }
                    ForEach(options, id: \.self) { h in
                        chip(h == 2160 ? "4K" : h == 4320 ? "8K" : "\(h)p", on: store.kind == .video && store.height == h) {
                            store.kind = .video
                            store.height = h
                        }
                    }
                }
                chip("MP3", icon: "music.note", on: store.kind == .audio) { store.kind = .audio }
                Spacer(minLength: 8)
                Button { store.start(tools.paths) } label: {
                    Label("حمّل", systemImage: "arrow.down")
                        .font(.headline)
                        .padding(.horizontal, 22).frame(height: 42)
                        .background(Capsule().fill(Ink.sun))
                        .foregroundStyle(Ink.deep)
                }
                .buttonStyle(PressStyle())
                .keyboardShortcut("d")
            }

            if store.kind == .video, (store.height ?? 0) > 1080 {
                Text("بعض مقاطع أعلى من 1080p ما تشتغل في QuickTime. استخدم VLC أو IINA.")
                    .font(.caption).foregroundStyle(.white.opacity(0.8))
            }
        }
        .padding(20)
        .liquid(RoundedRectangle(cornerRadius: 30, style: .continuous))
    }

    private func chip(_ text: String, icon: String? = nil, on: Bool, _ tap: @escaping () -> Void) -> some View {
        Button(action: tap) {
            HStack(spacing: 5) {
                if let icon { Image(systemName: icon).font(.caption) }
                Text(text).font(.callout.weight(.semibold))
            }
            .fixedSize()
            .padding(.horizontal, 13).frame(height: 34)
            .foregroundStyle(on ? Ink.deep : .white)
            .background(Capsule().fill(on ? Color.white.opacity(0.92) : Color.white.opacity(0.12)))
        }
        .buttonStyle(PressStyle())
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

// MARK: - قائمة التحميلات

struct JobsList: View {
    @EnvironmentObject var store: Store

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("التحميلات").font(.headline)
                Spacer()
                if store.jobs.contains(where: { !$0.isActive }) {
                    Button("امسح المنتهي") { store.clearFinished() }
                        .buttonStyle(.plain).font(.callout).foregroundStyle(.white.opacity(0.85))
                        .help("يمسحها من القائمة بس، والملفات تبقى")
                }
            }
            .padding(.horizontal, 6)
            ForEach(store.jobs) { JobCard(job: $0) }
        }
        .animation(.spring(response: 0.45, dampingFraction: 0.8), value: store.jobs.map(\.id))
    }
}

struct JobCard: View {
    @ObservedObject var job: Job
    @EnvironmentObject var store: Store
    @EnvironmentObject var tools: Toolbox
    private let shape = RoundedRectangle(cornerRadius: 24, style: .continuous)

    var body: some View {
        HStack(spacing: 14) {
            Thumb(url: job.info.thumbnail, audio: job.kind == .audio)
                .frame(width: 92, height: 54)
                .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
            VStack(alignment: .leading, spacing: 5) {
                Text(job.info.title).font(.callout.weight(.semibold)).lineLimit(1)
                Text(status).font(.caption).monospacedDigit().foregroundStyle(.white.opacity(0.85)).lineLimit(2)
            }
            Spacer(minLength: 8)
            if job.state == .running || job.state == .processing {
                Text("\(Int(job.progress * 100))%")
                    .font(.system(size: 20, weight: .bold, design: .rounded)).monospacedDigit()
            }
            buttons
        }
        .padding(12)
        .background { WaterFill(level: job.isActive ? job.progress : 0, moving: job.state == .running || job.state == .processing).clipShape(shape) }
        .liquid(shape, tint: failed ? Ink.coral.opacity(0.28) : nil)
        .onTapGesture(count: 2) { if let f = job.file { NSWorkspace.shared.open(f) } }
    }

    private var failed: Bool { if case .failed = job.state { return true } else { return false } }

    private var status: String {
        switch job.state {
        case .waiting: return "\(job.label)  ·  في الانتظار"
        case .running, .processing: return "\(job.label)  ·  \(job.detail)"
        case .done: return "\(job.label)  ·  اكتمل"
        case .cancelled: return "ملغي"
        case .failed(let m): return m
        }
    }

    @ViewBuilder private var buttons: some View {
        HStack(spacing: 8) {
            switch job.state {
            case .waiting, .running, .processing:
                small("xmark", "إلغاء") { store.cancel(job) }
            case .done:
                small("play.fill", "تشغيل") { if let f = job.file { NSWorkspace.shared.open(f) } }
                small("magnifyingglass", "إظهار في Finder") { if let f = job.file { NSWorkspace.shared.activateFileViewerSelecting([f]) } }
            case .failed, .cancelled:
                small("arrow.clockwise", "إعادة المحاولة") { store.retry(job, tools.paths) }
                small("xmark", "إزالة من القائمة") { store.remove(job) }
            }
        }
    }

    private func small(_ icon: String, _ help: String, _ tap: @escaping () -> Void) -> some View {
        Button(action: tap) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .bold))
                .frame(width: 30, height: 30)
                .background(Circle().fill(.white.opacity(0.16)))
        }
        .buttonStyle(PressStyle())
        .help(help)
        .accessibilityLabel(help)
    }
}
