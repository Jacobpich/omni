import UIKit

/// App icons kept in memory and on disk, so the Apps tab shows them instantly instead of waiting on the Mac.
@MainActor
final class IconCache {
    static let shared = IconCache()
    private let mem = NSCache<NSString, UIImage>()
    private var loading: [String: Task<UIImage?, Never>] = [:]
    private let dir: URL = {
        let d = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("icons", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()

    private func file(_ key: String) -> URL {
        dir.appendingPathComponent(key.replacingOccurrences(of: "/", with: "_") + ".png")
    }

    /// Already in memory, or on disk (a small read, fine to do while drawing).
    func memory(_ key: String) -> UIImage? {
        if let i = mem.object(forKey: key as NSString) { return i }
        if let d = try? Data(contentsOf: file(key)), let i = UIImage(data: d) {
            mem.setObject(i, forKey: key as NSString)
            return i
        }
        return nil
    }

    func image(_ key: String, _ url: URL, token: String?, tries: Int = 3) async -> UIImage? {
        if let i = memory(key) { return i }
        if let t = loading[key] { return await t.value }
        let f = file(key)
        let t = Task<UIImage?, Never> {
            for attempt in 0..<tries {
                var r = URLRequest(url: url, timeoutInterval: 20)
                if let token { r.setValue(token, forHTTPHeaderField: "x-token") }
                if let (d, resp) = try? await URLSession.shared.data(for: r),
                   (resp as? HTTPURLResponse)?.statusCode == 200, let i = UIImage(data: d) {
                    try? d.write(to: f, options: .atomic)
                    return i
                }
                if attempt + 1 < tries { try? await Task.sleep(for: .seconds(1 + attempt * 2)) }
            }
            return nil
        }
        loading[key] = t
        let i = await t.value
        loading[key] = nil
        if let i { mem.setObject(i, forKey: key as NSString) }
        return i
    }

    /// A website's own icon (its home-screen icon, else its favicon), for assistants added from the catalog.
    /// No Omni token is sent: these come from the open web.
    func site(_ domain: String) async -> UIImage? {
        let key = "site-" + domain
        if let i = memory(key) { return i }
        if let u = URL(string: "https://\(domain)/apple-touch-icon.png"),
           let i = await image(key, u, token: nil, tries: 1), i.size.width >= 57 { return i }
        mem.removeObject(forKey: key as NSString)
        try? FileManager.default.removeItem(at: file(key))
        guard let u = URL(string: "https://www.google.com/s2/favicons?domain=\(domain)&sz=256") else { return nil }
        return await image(key, u, token: nil, tries: 2)
    }

    /// Fetch any icons not saved yet, in the background.
    func prefetch(_ items: [(String, URL)], token: String?) {
        for (key, url) in items where memory(key) == nil {
            Task { _ = await image(key, url, token: token) }
        }
    }
}
