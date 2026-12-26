import AVFoundation

/// يدمج الصورة والصوت، ويستخرج الصوت، بأدوات أبل بدون إعادة ضغط.
enum MediaJoiner {
    struct Part { var url: URL; var ts: Bool }

    static func finish(_ parts: [Part], kind: MediaKind, name: String, into folder: URL) async throws -> URL {
        if let ts = parts.first(where: \.ts) {
            // بث بصيغة MPEG-TS: أدوات أبل ما تفتحها، فنحفظها مثل ما هي لو كانت كاملة
            guard parts.count == 1, kind == .video else { throw EngineError(message: "صيغة هذا المقطع ما يدعمها الآيفون. حمّله من نسخة الكمبيوتر.") }
            return try move(ts.url, to: folder, name, "ts")
        }
        if kind == .audio {
            let src = parts[0].url
            if ["mp3", "m4a"].contains(src.pathExtension.lowercased()) { return try move(src, to: folder, name, src.pathExtension.lowercased()) }
            return try await export(AVURLAsset(url: src), AVAssetExportPresetAppleM4A, .m4a, to: free(folder, name, "m4a"))
        }
        if parts.count == 1 { return try move(parts[0].url, to: folder, name, parts[0].url.pathExtension) }

        let mix = AVMutableComposition()
        for (i, type) in [AVMediaType.video, .audio].enumerated() {
            let asset = AVURLAsset(url: parts[i].url)
            guard let track = try await asset.loadTracks(withMediaType: type).first,
                  let into = mix.addMutableTrack(withMediaType: type, preferredTrackID: kCMPersistentTrackID_Invalid) else {
                throw EngineError(message: "ما قدرت أدمج الصوت والصورة.")
            }
            let range = try await track.load(.timeRange)
            try into.insertTimeRange(range, of: track, at: .zero)
            if type == .video { into.preferredTransform = try await track.load(.preferredTransform) }
        }
        return try await export(mix, AVAssetExportPresetPassthrough, .mp4, to: free(folder, name, "mp4"))
    }

    private static func export(_ asset: AVAsset, _ preset: String, _ type: AVFileType, to dest: URL) async throws -> URL {
        guard let s = AVAssetExportSession(asset: asset, presetName: preset) else {
            throw EngineError(message: "ما قدرت أجهّز الملف.")
        }
        s.outputURL = dest
        s.outputFileType = type
        s.shouldOptimizeForNetworkUse = true
        await s.export()
        guard s.status == .completed else {
            try? FileManager.default.removeItem(at: dest)
            throw EngineError(message: "ما قدرت أجهّز الملف. " + (s.error?.localizedDescription ?? ""))
        }
        return dest
    }

    private static func free(_ folder: URL, _ name: String, _ ext: String) -> URL {
        var u = folder.appendingPathComponent(name + "." + ext), n = 2
        while FileManager.default.fileExists(atPath: u.path) {
            u = folder.appendingPathComponent("\(name) \(n).\(ext)"); n += 1
        }
        return u
    }

    private static func move(_ from: URL, to folder: URL, _ name: String, _ ext: String) throws -> URL {
        let d = free(folder, name, ext)
        try FileManager.default.moveItem(at: from, to: d)
        return d
    }
}
