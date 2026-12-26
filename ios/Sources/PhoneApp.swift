import SwiftUI
import UniformTypeIdentifiers

@main
struct QatraPhoneApp: App {
    @StateObject private var store = PhoneStore()

    var body: some Scene {
        WindowGroup {
            PhoneRoot()
                .environmentObject(store)
                .environment(\.layoutDirection, .rightToLeft)
                .environment(\.locale, Locale(identifier: "ar@numbers=latn"))
                .preferredColorScheme(.dark)
                .foregroundStyle(.white)
                .tint(Ink.foam)
                .task {
                    // يشغّل المحرك بدري، وللاختبار الآلي: رابط من متغير البيئة
                    let v = try? await PhoneDownloader.version()
                    print("QATRA engine", v ?? "failed")
                    if let u = ProcessInfo.processInfo.environment["QATRA_TEST_URL"] { await selfTest(u) }
                }
        }
    }

    private func selfTest(_ urls: String) async {
        let all = urls.components(separatedBy: " ")
        await sample(all[0])
        for u in all.dropFirst() {
            do { let i = try await PhoneDownloader.info(u); print("QATRA info", i.title, i.heights) }
            catch { print("QATRA site failed", PhoneStore.text(error)) }
        }
        print("QATRA end")
    }

    private func sample(_ url: String) async {
        do {
            let i = try await PhoneDownloader.info(url)
            print("QATRA info", i.title, i.heights)
            for kind in [MediaKind.video, .audio] {
                let f = try await PhoneDownloader.download(id: UUID().uuidString, url: url, kind: kind, height: 1080) { _ in }
                let size = (try? FileManager.default.attributesOfItem(atPath: f.path)[.size] as? Int) ?? 0
                print("QATRA file", f.lastPathComponent, size)
            }
            store.link = url
            store.find()
            print("QATRA test passed")
        } catch { print("QATRA test failed", PhoneStore.text(error)) }
    }
}

struct PhoneRoot: View {
    @EnvironmentObject var store: PhoneStore

    var body: some View {
        ZStack {
            SeaBackground()
            ScrollView {
                VStack(spacing: 18) {
                    header
                    PhoneLinkBar()
                    PhoneLookup()
                    if !store.jobs.isEmpty { jobs }
                }
                .frame(maxWidth: 720)
                .padding(.horizontal, 18)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity)
            }
            .scrollIndicators(.hidden)
            .scrollDismissesKeyboard(.interactively)
        }
        .overlay(alignment: .bottom) {
            if let n = store.note {
                Text(n).font(.callout.weight(.medium))
                    .padding(.horizontal, 20).padding(.vertical, 13)
                    .liquid(Capsule())
                    .padding(.bottom, 14)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.4, dampingFraction: 0.8), value: store.note)
        .onDrop(of: [UTType.url, UTType.plainText], isTargeted: nil) { providers in
            guard let p = providers.first else { return false }
            if p.canLoadObject(ofClass: URL.self) {
                _ = p.loadObject(ofClass: URL.self) { u, _ in Task { @MainActor in if let u { store.paste(u.absoluteString) } } }
            } else {
                _ = p.loadObject(ofClass: String.self) { s, _ in Task { @MainActor in if let s { store.paste(s) } } }
            }
            return true
        }
    }

    private var header: some View {
        HStack {
            Text("قطرة").font(.system(size: 32, weight: .bold, design: .rounded))
            Spacer()
            if store.updating {
                ProgressView().frame(width: 44, height: 44)
            } else {
                Button { store.update() } label: {
                    Image(systemName: "arrow.triangle.2.circlepath").font(.system(size: 16, weight: .semibold))
                        .frame(width: 44, height: 44)
                        .liquid(Circle(), interactive: true)
                }
                .buttonStyle(PressStyle())
                .accessibilityLabel("تحديث المحرك")
            }
        }
    }

    private var jobs: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("التحميلات").font(.headline)
                Spacer()
                if store.jobs.contains(where: { !$0.isActive }) {
                    Button("امسح المنتهي") { store.clearFinished() }.font(.callout).foregroundStyle(.white)
                }
            }
            .padding(.horizontal, 6)
            ForEach(store.jobs) { PhoneJobCard(job: $0) }
            if store.jobs.contains(where: { $0.isActive }) {
                Text("خل التطبيق مفتوح لين يخلص التحميل.").font(.footnote).foregroundStyle(.white.opacity(0.8)).padding(.horizontal, 6)
            }
        }
        .animation(.spring(response: 0.45, dampingFraction: 0.8), value: store.jobs.map(\.id))
    }
}

struct PhoneLinkBar: View {
    @EnvironmentObject var store: PhoneStore

    var body: some View {
        GlassGroup {
            HStack(spacing: 10) {
                HStack(spacing: 10) {
                    TextField("", text: $store.link, prompt: Text("رابط المقطع").foregroundStyle(.white.opacity(0.7)))
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.search)
                        .onSubmit { store.find() }
                        .accessibilityLabel("رابط المقطع")
                    if !store.link.isEmpty {
                        Button { store.reset() } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.white.opacity(0.75)).frame(width: 32, height: 44)
                        }
                        .accessibilityLabel("مسح الرابط")
                    }
                }
                .padding(.horizontal, 20)
                .frame(height: 56)
                .liquid(Capsule())

                if store.link.isEmpty {
                    // زر أبل للصق: ما يطلع معه سؤال الإذن كل مرة
                    PasteButton(payloadType: String.self) { s in
                        Task { @MainActor in store.paste(s.first ?? "") }
                    }
                    .buttonBorderShape(.capsule)
                    .controlSize(.large)
                    .tint(Ink.sun)
                } else {
                    Button { store.find() } label: {
                        Image(systemName: "magnifyingglass").font(.system(size: 19, weight: .bold))
                            .frame(width: 56, height: 56)
                            .liquid(Circle(), tint: Ink.sun.opacity(0.6), interactive: true)
                    }
                    .buttonStyle(PressStyle())
                    .accessibilityLabel("بحث")
                }
            }
        }
    }
}

struct PhoneThumb: View {
    let url: URL?
    let audio: Bool

    var body: some View {
        Color.black.opacity(0.25)
            .overlay {
                AsyncImage(url: url) { $0.resizable().scaledToFill() } placeholder: {
                    Image(systemName: audio ? "music.note" : "play.rectangle.fill").font(.title2).foregroundStyle(.white.opacity(0.6))
                }
            }
            .clipped()
            .accessibilityHidden(true)
    }
}

struct PhoneLookup: View {
    @EnvironmentObject var store: PhoneStore

    var body: some View {
        switch store.lookup {
        case .idle:
            if store.jobs.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "drop").font(.system(size: 46, weight: .light))
                    Text("انسخ رابط من أي موقع والصقه هنا").font(.title3.weight(.medium)).multilineTextAlignment(.center)
                }
                .padding(.top, 110)
            }
        case .loading:
            HStack(spacing: 12) { ProgressView(); Text("يقرأ الرابط…") }
                .padding(.horizontal, 22).padding(.vertical, 14)
                .liquid(Capsule())
        case .failed(let m):
            Label(m, systemImage: "exclamationmark.triangle.fill")
                .font(.callout)
                .padding(18)
                .liquid(RoundedRectangle(cornerRadius: 22, style: .continuous), tint: Ink.coral.opacity(0.35))
        case .found(let info):
            card(info)
        }
    }

    private func card(_ info: MediaInfo) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            PhoneThumb(url: info.thumbnail, audio: !info.hasVideo)
                .aspectRatio(16 / 9, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
            VStack(alignment: .leading, spacing: 5) {
                Text(info.title).font(.title3.weight(.semibold)).lineLimit(3)
                Text([info.site, info.duration.map(Fmt.time)].compactMap { $0 }.joined(separator: "  ·  "))
                    .font(.callout).foregroundStyle(.white.opacity(0.8))
                if info.playlistCount > 1 {
                    Text("هذا رابط قائمة، وبينزل أول مقطع بس.").font(.footnote).foregroundStyle(Ink.sun)
                }
            }
            ScrollView(.horizontal) {
                HStack(spacing: 8) {
                    if info.hasVideo {
                        let options = YTDLP.choices(info.heights)
                        if options.isEmpty { chip("فيديو", store.kind == .video) { store.kind = .video; store.height = nil } }
                        ForEach(options, id: \.self) { h in
                            chip(h == 2160 ? "4K" : "\(h)p", store.kind == .video && store.height == h) { store.kind = .video; store.height = h }
                        }
                    }
                    chip("صوت", store.kind == .audio) { store.kind = .audio }
                }
            }
            .scrollIndicators(.hidden)
            Button { store.start() } label: {
                Label("حمّل", systemImage: "arrow.down").font(.headline)
                    .frame(maxWidth: .infinity).frame(height: 52)
                    .background(Capsule().fill(Ink.sun))
                    .foregroundStyle(Ink.deep)
            }
            .buttonStyle(PressStyle())
        }
        .padding(16)
        .liquid(RoundedRectangle(cornerRadius: 34, style: .continuous))
    }

    private func chip(_ t: String, _ on: Bool, _ tap: @escaping () -> Void) -> some View {
        Button(action: tap) {
            Text(t).font(.callout.weight(.semibold))
                .padding(.horizontal, 17).frame(height: 44)
                .foregroundStyle(on ? Ink.deep : .white)
                .background(Capsule().fill(Color.white.opacity(on ? 0.92 : 0.13)))
        }
        .buttonStyle(PressStyle())
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

struct PhoneJobCard: View {
    @ObservedObject var job: Job
    @EnvironmentObject var store: PhoneStore
    private let shape = RoundedRectangle(cornerRadius: 26, style: .continuous)

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 13) {
                PhoneThumb(url: job.info.thumbnail, audio: job.kind == .audio)
                    .frame(width: 84, height: 52)
                    .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
                VStack(alignment: .leading, spacing: 4) {
                    Text(job.info.title).font(.callout.weight(.semibold)).lineLimit(1)
                    Text(status).font(.caption).monospacedDigit().foregroundStyle(.white.opacity(0.85)).lineLimit(3)
                }
                Spacer(minLength: 4)
                if job.state == .running || job.state == .processing {
                    Text("\(Int(job.progress * 100))%").font(.system(size: 20, weight: .bold, design: .rounded)).monospacedDigit()
                }
                if job.isActive { round("xmark", "إلغاء") { store.cancel(job) } }
                if case .failed = job.state { round("arrow.clockwise", "إعادة المحاولة") { store.retry(job) } }
                if job.state == .cancelled { round("arrow.clockwise", "إعادة المحاولة") { store.retry(job) } }
            }
            if job.state == .done, let f = job.file {
                HStack(spacing: 8) {
                    if job.kind == .video, f.pathExtension != "ts" {
                        Button { store.saveToPhotos(job) } label: {
                            action(job.inPhotos ? "في الصور" : "احفظ في الصور", job.inPhotos ? "checkmark" : "photo.badge.arrow.down")
                        }
                        .disabled(job.inPhotos)
                    }
                    ShareLink(item: f) { action("مشاركة", "square.and.arrow.up") }
                }
                .buttonStyle(PressStyle())
            }
        }
        .padding(13)
        .background { WaterFill(level: job.isActive ? job.progress : 0, moving: job.state == .running || job.state == .processing).clipShape(shape) }
        .liquid(shape, tint: failed ? Ink.coral.opacity(0.28) : nil)
    }

    private var failed: Bool { if case .failed = job.state { return true } else { return false } }

    private var status: String {
        switch job.state {
        case .waiting: return "\(job.label)  ·  في الانتظار"
        case .running, .processing: return "\(job.label)  ·  \(job.detail)"
        case .done: return job.file?.pathExtension == "ts" ? "انحفظ في الملفات، وافتحه بـ VLC" : "\(job.label)  ·  انحفظ في الملفات"
        case .cancelled: return "ملغي"
        case .failed(let m): return m
        }
    }

    private func action(_ t: String, _ icon: String) -> some View {
        Label(t, systemImage: icon).font(.callout.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.8)
            .frame(maxWidth: .infinity).frame(height: 44)
            .background(Capsule().fill(.white.opacity(0.17)))
    }

    private func round(_ icon: String, _ label: String, _ tap: @escaping () -> Void) -> some View {
        Button(action: tap) {
            Image(systemName: icon).font(.system(size: 13, weight: .bold))
                .frame(width: 44, height: 44)
                .background(Circle().fill(.white.opacity(0.16)).padding(4))
        }
        .buttonStyle(PressStyle())
        .accessibilityLabel(label)
    }
}
