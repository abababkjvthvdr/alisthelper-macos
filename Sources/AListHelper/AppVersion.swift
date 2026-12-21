import Foundation

/// 版本开关：决定「搜剧 / 自动追剧」与原有「定时改名」是否融合。
///
/// 目前只做 **standalone（独立版）**：
///   - 原有定时改名、Infuse 改名窗口、Bark 推送等逻辑一行不动
///   - 资源中心只负责：搜索、转存夸克、追更巡检、日报
///   - 改名不跟随资源中心触发，两条线各跑各的
///
/// 等用户明确说「融合」后，再把 `mode` 改成 `.fused` 并接上联动：
///   资源中心转存完成 → 对新落盘目录立即执行一次改名（同「立即改名」）。
enum AppVersion {
    /// 当前版本形态。
    static let mode: Mode = .standalone

    /// 是否允许改名与资源中心联动（融合版才为 true）。
    static var fuseRenameWithResourceCenter: Bool { mode == .fused }

    enum Mode: String {
        /// 只加搜剧 + 自动追剧，旧功能完全不受影响。
        case standalone
        /// 搜剧转存完成后顺带改名，追更落盘后也顺带改名。
        case fused

        var label: String {
            switch self {
            case .standalone: return "独立版（搜剧 / 追剧）"
            case .fused: return "融合版（搜剧 + 改名）"
            }
        }
    }
}
