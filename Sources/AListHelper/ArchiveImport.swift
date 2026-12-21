import Foundation

/// 方案 B：下载压缩包 → 本机解压 → 平铺重命名 → 上传回同一目录
enum ArchiveImport {
    static func freeSpaceGB() -> Double {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
        guard let v = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
              let bytes = v.volumeAvailableCapacityForImportantUsage else { return 0 }
        return Double(bytes) / 1_000_000_000
    }

    /// 处理某个目录下的所有 .zip
    @MainActor
    static func run(dirURL: URL, show: String, season: Int,
                     username: String, password: String,
                     deleteZip: Bool,
                     progress: @escaping (String) -> Void) async -> String {
        guard let entries = try? await WebDAV.list(url: dirURL, username: username, password: password) else {
            return "读取目录失败"
        }
        let zips = entries.filter { !$0.isDirectory && $0.name.lowercased().hasSuffix(".zip") }
        guard !zips.isEmpty else { return "没有压缩包" }

        var uploaded = 0, failed = 0
        let fm = FileManager.default
        let workRoot = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("alisthelper-import")
        try? fm.createDirectory(at: workRoot, withIntermediateDirectories: true)

        for zip in zips {
            // 本机可用空间不足 100GB 时排队等待，避免把磁盘写满
            while freeSpaceGB() < 100 {
                progress("磁盘可用空间不足 100GB，等待中…（当前 \(Int(freeSpaceGB()))GB）")
                try? await Task.sleep(nanoseconds: 30 * 1_000_000_000)
            }
            progress("下载 \(zip.name)…")
            let local = workRoot.appendingPathComponent(zip.name)
            try? fm.removeItem(at: local)
            do {
                let (data, resp) = try await WebDAV.request(zip.url, method: "GET", username: username, password: password)
                guard (resp.statusCode / 100) == 2 else { throw NSError(domain: "dl", code: resp.statusCode) }
                try data.write(to: local)
            } catch {
                failed += 1
                progress("下载失败：\(zip.name)")
                continue
            }

            let outDir = workRoot.appendingPathComponent(UUID().uuidString)
            try? fm.createDirectory(at: outDir, withIntermediateDirectories: true)
            progress("解压 \(zip.name)…")
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            p.arguments = ["-x", "-k", local.path, outDir.path]
            try? p.run(); p.waitUntilExit()
            try? fm.removeItem(at: local)
            guard p.terminationStatus == 0 else { failed += 1; continue }

            // 递归收集视频（用 nextObject 手动遍历，避开 async 上下文里 for-in 迭代器不可用）
            var videos: [URL] = []
            if let en = fm.enumerator(at: outDir, includingPropertiesForKeys: nil) {
                while let u = en.nextObject() as? URL {
                    if AppModel.isVideo(u.lastPathComponent) { videos.append(u) }
                }
            }
            videos.sort { a, b in
                let ka = AppModel.episodeKey(a.lastPathComponent), kb = AppModel.episodeKey(b.lastPathComponent)
                if ka.0 != kb.0 { return ka.0 < kb.0 }
                if ka.1 != kb.1 { return ka.1 < kb.1 }
                return a.lastPathComponent < b.lastPathComponent
            }

            for (idx, v) in videos.enumerated() {
                let ep = AppModel.episodeNumber(v.lastPathComponent) ?? (idx + 1)
                let ext = v.pathExtension
                let name = "\(show) s\(season)e\(String(format: "%02d", ep))" + (ext.isEmpty ? "" : ".\(ext)")
                let target = dirURL.appendingPathComponent(name)
                progress("上传 \(name)…")
                do {
                    let body = try Data(contentsOf: v)
                    let (_, resp) = try await WebDAV.request(target, method: "PUT", username: username, password: password, body: body)
                    if (resp.statusCode / 100) == 2 { uploaded += 1 } else { failed += 1 }
                } catch { failed += 1 }
            }
            try? fm.removeItem(at: outDir)
            try? fm.removeItem(at: local)
            if deleteZip {
                _ = try? await WebDAV.request(zip.url, method: "DELETE", username: username, password: password)
            }
        }
        return "完成：上传 \(uploaded)，失败 \(failed)"
    }
}
