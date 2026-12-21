import Foundation

/// 推荐页详情里点「自己选版本」时，把这部剧（TMDB 识别结果）先存在这里，
/// 搜索页下一次刷新时取走：用它当已识别的剧名，并且不自动挑第一条，
/// 等用户在链接列表里自己点。
enum ManualPickStore {
    private final class Box: @unchecked Sendable {
        var item: TmdbItem?
    }
    private static let box = Box()
    private static let lock = NSLock()

    static func put(_ item: TmdbItem) {
        lock.lock(); box.item = item; lock.unlock()
    }

    static func take() -> TmdbItem? {
        lock.lock(); defer { lock.unlock() }
        guard let it = box.item else { return nil }
        box.item = nil
        return it
    }
}
