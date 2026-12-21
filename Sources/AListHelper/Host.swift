import AppKit
import SwiftUI
import Combine
import CoreGraphics
import ServiceManagement

@main
final class AListHelperIntegrated: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var coreProcess: Process?
    private var coreApplication: NSRunningApplication?
    private var renameWindow: NSWindow?
    private var restoredCoreCleanupTimer: Timer?
    private var coreLaunchHasBeenScheduled = false


    /// 调试开关：`ALISTHELPER_DEBUG_ANIME=1 ./AListHelper` 启动 2 秒后把国内动漫榜
    /// （B 站海报元数据）解析结果写进日志，然后退出。用来在真 App 进程里验证接口，
    /// 不依赖界面点击。平时不带这个环境变量就什么都不做。
    private static func debugAnimeRankIfRequested() {
        guard ProcessInfo.processInfo.environment["ALISTHELPER_DEBUG_ANIME"] != nil else { return }
        Task { @MainActor in
            let stamp = "\n===== DEBUG-ANIME 开始 \(Date()) env=\(ProcessInfo.processInfo.environment["ALISTHELPER_DEBUG_ANIME"] ?? "-") =====\n"
            try? stamp.write(toFile: "/tmp/alisthelper-anime-probe.log", atomically: true, encoding: .utf8)
            DistLog.write("DEBUG-ANIME 开始")
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            let page = Int(ProcessInfo.processInfo.environment["ALISTHELPER_DEBUG_ANIME_PAGE"] ?? "1") ?? 1
            let bili = await ResourceSearch.animeItems(ranking: .popular, page: page)
            var lines: [String] = []
            lines.append("animeItems 来源=\(bili.fromBilibili ? bili.sources.map(\.rawValue).joined(separator: "+") : "TMDB兜底") 条数=\(bili.items.count) page=\(page)")
            for it in bili.items {
                lines.append("· \(it.title) | \(it.updated) | \(it.score) | \(it.type) | sid=\(it.biliSeasonId) | \(it.cover)")
            }
            if let first = bili.items.first, first.biliSeasonId > 0 {
                let d = await AnimePoster.detail(seasonId: first.biliSeasonId)
                lines.append("详情 \(first.title)：总集数=\(d?.total ?? 0) 简介=\(d?.evaluate.prefix(40) ?? "")")
            }
            for line in lines { DistLog.write("DEBUG-ANIME " + line) }
            if let h = FileHandle(forWritingAtPath: "/tmp/alisthelper-anime-probe.log") {
                h.seekToEndOfFile()
                h.write((lines.joined(separator: "\n") + "\n").data(using: .utf8) ?? Data())
                try? h.close()
            }
            print(lines.joined(separator: "\n"))
            fflush(stdout)
            NSApplication.shared.terminate(nil)
        }
    }

    static func main() {
        let app = NSApplication.shared
        let delegate = AListHelperIntegrated()
        app.delegate = delegate
        // This outer shell is the only user-facing app. The embedded core is
        // a managed child process, never a separately restored application.
        app.setActivationPolicy(.regular)
        app.run()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        DistLog.write("wrapper-launch pid=\(ProcessInfo.processInfo.processIdentifier)")
        // 只允许存在一个实例：从访达/程序坞重复点开时，激活已有实例并退出。
        if let running = Self.otherInstance() {
            running.activate(options: [.activateAllWindows])
            NSApp.terminate(nil)
            return
        }

        TimedScheduler.shared.start()
        WatchScheduler.shared.startIfEnabled()
        // 榜单抓取自检：每天一次，失效就发 Bark，并在推荐页写明「HTML 失效，建议重新抓取」
        RankHealth.shared.start()
        Self.debugAnimeRankIfRequested()
        // 启动瞬间主菜单往往还没建好，延迟几次再装；再加一个兜底，
        // 10 秒后菜单仍然没有就直接补装，避免「点了没反应」。
        for delay in [0.5, 1.5, 3.0, 5.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.installResourceMenu()
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
            self?.installResourceMenu()
        }
        registerLaunchAtLoginIfNeeded()

        // The original core registers *itself* as a login item. That bypasses
        // this integration shell at the next login, so its injected toolbar
        // control is necessarily absent. Login is instead owned by the outer
        // app's LaunchAgent; switch the core's legacy registration off before
        // it starts so it unregisters its stale login item on this run.
        let coreSettings = UserDefaults(suiteName: "com.local.AListHelper")
        if coreSettings?.bool(forKey: "launchAtLogin") == true {
            coreSettings?.set(false, forKey: "launchAtLogin")
        }
        // macOS can restore an old AListCore.app separately after login. That
        // instance has no injected rename control and adds its own Dock tile.
        // Claim ownership before creating ours and keep watching for late
        // saved-window restoration events.
        observeUnmanagedCoreApplications()
        removeRestoredCoreInstances()
        restoredCoreCleanupTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            self.removeRestoredCoreInstances()
        }
        // Allow one run-loop turn for macOS to announce a restored process,
        // then start the one managed core that receives the toolbar injection.
        coreLaunchHasBeenScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self, self.coreLaunchHasBeenScheduled else { return }
            self.removeRestoredCoreInstances()
            self.launchOriginalHelper()
            self.bringCoreWindowForwardUntilReady()
        }
        // The embedded core posts this only when its native toolbar button is
        // clicked. There is deliberately no overlay window in this process.
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(openRenameNotification(_:)),
            name: Notification.Name("com.local.AListHelper.openInfuseRename"),
            object: nil
        )
        // 结果窗口里点「先去连接夸克」：同进程直接叫开资源中心
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(openResourceCenterFromResults(_:)),
            name: .rcOpenResourceCenter,
            object: nil
        )
        // 资源中心入口：同一个工具栏按钮体系，另开一个通知名
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(openResourceNotification(_:)),
            name: Notification.Name("com.local.AListHelper.openResourceCenter"),
            object: nil
        )
        // 内核窗口里那排「重启 / 停止」按钮：改由外壳处理内核进程，
        // 不再让内核自己去点它自己的按钮（那条路径在内核 0.2.5 上会递归崩溃）。
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(kernelRestartNotification(_:)),
            name: Notification.Name("com.local.AListHelper.kernelRestart"),
            object: nil
        )
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(kernelStopNotification(_:)),
            name: Notification.Name("com.local.AListHelper.kernelStop"),
            object: nil
        )
        // 设置入口：内核的齿轮按钮 / 菜单「设置」→ 资源中心的设置页
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(openResourceSettingsNotification(_:)),
            name: Notification.Name("com.local.AListHelper.openResourceSettings"),
            object: nil
        )
        // 内核搜索完成：结果文件路径通过通知送过来，这里弹结果窗口
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(showSearchResultsNotification(_:)),
            name: Notification.Name("com.local.AListHelper.showSearchResults"),
            object: nil
        )
        // 内核开始搜 / 搜完：搜索页据此清空旧卡片、搜完再弹海报详情
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(searchStartedNotification(_:)),
            name: Notification.Name("com.local.AListHelper.searchStarted"),
            object: nil
        )
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(searchFinishedNotification(_:)),
            name: Notification.Name("com.local.AListHelper.searchFinished"),
            object: nil
        )
    }

    @objc private func searchStartedNotification(_ notification: Notification) {
        let kw = (notification.object as? String) ?? ""
        Task { @MainActor in TransferService.beginSearch(kw) }
    }

    @objc private func searchFinishedNotification(_ notification: Notification) {
        let kw = (notification.object as? String) ?? ""
        Task { @MainActor in TransferService.finishSearch(kw) }
    }

    // The wrapper recreates its managed core on login, so it must not restore
    // an old application state that can point at an unmanaged core window.
    func applicationShouldRestoreApplicationState(_ app: NSApplication) -> Bool { false }

    // The Dock belongs to this wrapper.  Reopening it must therefore restore
    // the embedded helper window instead of leaving the user with a Dock-only
    // application.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // 资源中心开着的时候，Dock 点击只应把资源中心叫回前台，
        // 不能把刚藏起来的内核窗口重新放出来。
        if let hubWindow, isHubVisible {
            NSApp.activate(ignoringOtherApps: true)
            hubWindow.makeKeyAndOrderFront(nil)
            return true
        }
        if let renameWindow, renameWindow.isVisible {
            NSApp.activate(ignoringOtherApps: true)
            renameWindow.makeKeyAndOrderFront(nil)
            return true
        }
        // 内核窗口被关掉后内核可能已经退出；这时从程序坞/访达再点一次，
        // 需要把内核重新拉起来，而不是什么都不发生。
        if coreApplication?.isTerminated != false && coreProcess?.isRunning != true {
            launchOriginalHelper()
            bringCoreWindowForwardUntilReady()
        } else {
            showOriginalHelper()
        }
        return true
    }

    private static func otherInstance() -> NSRunningApplication? {
        // 隔离调试用：ALH_ALLOW_MULTI=1 时允许多开（不影响正常运行时的单实例保护）
        if ProcessInfo.processInfo.environment["ALH_ALLOW_MULTI"] == "1" { return nil }
        let me = ProcessInfo.processInfo.processIdentifier
        return NSWorkspace.shared.runningApplications.first {
            $0.bundleIdentifier == "com.local.AListHelper.InfuseIntegrated" && $0.processIdentifier != me
        }
    }

    private func registerLaunchAtLoginIfNeeded() {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: "wrapperLaunchAtLogin") == nil {
            defaults.set(true, forKey: "wrapperLaunchAtLogin")
        }
        let want = defaults.bool(forKey: "wrapperLaunchAtLogin")
        let service = SMAppService.mainApp
        if want {
            if service.status != .enabled {
                try? service.register()
            }
        } else if service.status == .enabled {
            try? service.unregister()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        coreLaunchHasBeenScheduled = false
        restoredCoreCleanupTimer?.invalidate()
        hubSizeWatchdog?.invalidate()
        hubSizeWatchdog = nil
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        DistributedNotificationCenter.default().removeObserver(self)
        coreProcess?.terminate()
        coreApplication?.terminate()
    }

    /// 内核二进制以 tar.xz 压缩随包发布，首次启动时解压到内核 bundle 里，
    /// 这样安装包能控制在 100MB 以内，功能一个不少。
    /// 如果 .app 所在位置不可写（例如安装在只读卷），自动复制一份到
    /// ~/Library/Application Support/AListHelper 再解压运行。
    private lazy var resolvedCoreBundle: URL = resolveCoreBundle()

    private func resolveCoreBundle() -> URL {
        // 内核永远放在 ~/Library/Application Support 里运行，
        // 不要把解压出来的 200MB+ 二进制写回 .app，否则应用体积会从 60MB 涨到 280MB。
        let bundled = Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/AListCore.app")
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AListHelper", isDirectory: true)
        let target = support.appendingPathComponent("AListCore.app")
        do {
            try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
            let executable = target.appendingPathComponent("Contents/MacOS/AListHelper")
            if !FileManager.default.fileExists(atPath: executable.path) {
                try? FileManager.default.removeItem(at: target)
                try FileManager.default.copyItem(at: bundled, to: target)
            }
            extractCoreIfNeeded(in: target)
            if FileManager.default.fileExists(atPath: target.appendingPathComponent("Contents/Resources/openlist").path) {
                return target
            }
        } catch {
            NSLog("prepare core bundle failed: %@", error.localizedDescription)
        }
        extractCoreIfNeeded(in: bundled)
        return bundled
    }

    private func extractCoreIfNeeded(in coreBundle: URL) {
        let resources = coreBundle.appendingPathComponent("Contents/Resources")
        let openlist = resources.appendingPathComponent("openlist")
        let alist = resources.appendingPathComponent("alist")
        if FileManager.default.fileExists(atPath: openlist.path) && FileManager.default.fileExists(atPath: alist.path) {
            return
        }
        let archive = Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/core.tar.xz")
        guard FileManager.default.fileExists(atPath: archive.path) else { return }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        process.arguments = ["-xJf", archive.path, "-C", resources.path]
        do {
            try process.run()
            process.waitUntilExit()
            for binary in ["alist", "openlist"] {
                let path = resources.appendingPathComponent(binary).path
                if FileManager.default.fileExists(atPath: path) {
                    try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
                }
            }
        } catch {
            NSLog("extract core failed: %@", error.localizedDescription)
        }
    }

    private func launchOriginalHelper() {
        // Run the embedded helper executable directly. Launching its nested
        // .app would register a second Dock application; the wrapper owns the
        // only Dock icon and forwards activation to this process.
        let embeddedBundle = resolvedCoreBundle
        let executable = embeddedBundle.appendingPathComponent("Contents/MacOS/AListHelper")
        // 压缩包/网盘解压后经常丢掉可执行位，这里兜底修复一次。
        if !FileManager.default.isExecutableFile(atPath: executable.path) {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        }
        let injector = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Resources/InfuseToolbar.dylib")
        let process = Process()
        process.executableURL = executable
        var environment = ProcessInfo.processInfo.environment
        environment["DYLD_INSERT_LIBRARIES"] = injector.path
        process.environment = environment
        do {
            try process.run()
            coreProcess = process
            coreApplication = NSRunningApplication(processIdentifier: process.processIdentifier)
        } catch {
            let alert = NSAlert()
            alert.messageText = "无法启动内嵌内核"
            alert.informativeText = "\(error.localizedDescription)\n路径：\(executable.path)"
            alert.alertStyle = .critical
            alert.runModal()
        }
    }

    private func removeRestoredCoreInstances() {
        // 隔离调试用：ALH_NO_KILL_CORE=1 时不清理其它内核实例，避免影响用户正在跑的 App。
        if ProcessInfo.processInfo.environment["ALH_NO_KILL_CORE"] == "1" { return }
        let managedPID = coreProcess?.processIdentifier
        for app in NSWorkspace.shared.runningApplications {
            if isUnmanagedCore(app, managedPID: managedPID) { app.terminate() }
        }
    }

    private func observeUnmanagedCoreApplications() {
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(self, selector: #selector(coreApplicationLifecycleChanged(_:)), name: NSWorkspace.didLaunchApplicationNotification, object: nil)
        center.addObserver(self, selector: #selector(coreApplicationLifecycleChanged(_:)), name: NSWorkspace.didActivateApplicationNotification, object: nil)
    }

    @objc private func coreApplicationLifecycleChanged(_ notification: Notification) {
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
        if isUnmanagedCore(app, managedPID: coreProcess?.processIdentifier) {
            app.terminate()
        } else if app.processIdentifier == coreProcess?.processIdentifier {
            // The core creates its main window asynchronously after launch.
            // A short retry sequence makes login startup behave like a normal
            // user launch rather than leaving the app hidden until Dock click.
            bringCoreWindowForwardUntilReady()
        }
    }

    private func isUnmanagedCore(_ app: NSRunningApplication, managedPID: pid_t?) -> Bool {
        if let managedPID, app.processIdentifier == managedPID { return false }
        // Previous builds exist both as AListCore.app (some have no bundle
        // identifier after state restoration) and direct AListHelper executables.
        let identifier = app.bundleIdentifier ?? ""
        let name = app.localizedName ?? ""
        let executable = app.executableURL?.lastPathComponent ?? ""
        let isOurWrapper = identifier == "com.local.AListHelper.InfuseIntegrated"
        return !isOurWrapper && (identifier == "com.local.AListHelper"
            || name == "AListCore"
            || (name == "AList Helper" && executable == "AListHelper"))
    }

    /// 补一个标准的「编辑」菜单。
    ///
    /// 用户反馈：「手动写剧集/电影的框里面不能用键盘的快捷粘贴功能，必须要用鼠标右键」。
    /// 根因不是输入框，而是这个外壳 app 自己**从来没有 Edit 菜单**：
    /// macOS 的 ⌘V / ⌘C / ⌘A 是靠菜单项 `paste:` / `copy:` / `selectAll:` 的
    /// key equivalent 转发的，没有这个菜单，键盘快捷键就没有落脚点，
    /// 只有右键菜单能直接调 AppKit 的 `paste:`。
    /// 这里补上系统标准的两组命令（撤销/重做 + 剪切/复制/粘贴/全选）。
    private func installEditMenu(_ mainMenu: NSMenu) {
        guard !mainMenu.items.contains(where: { $0.title == "编辑" }) else { return }
        let edit = NSMenu(title: "编辑")
        edit.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = edit.addItem(withTitle: "重做", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let item = NSMenuItem(title: "编辑", action: nil, keyEquivalent: "")
        item.submenu = edit
        // 放在「文件」之后、原有的资源菜单之前
        let index = min(2, mainMenu.items.count)
        mainMenu.insertItem(item, at: index)
    }

    /// 菜单项标题：用来判断「已经装过了」。
    private static let searchMenuItemTitle = "搜索资源…"
    private static let settingsMenuItemTitle = "资源中心设置…"

    /// 在「文件」菜单里装两个入口：
    ///   ⌘⇧F 搜索资源  —— 把内核窗口顶部的搜索框聚焦
    ///   ⌘⇧R 资源中心设置 —— 夸克登录 / 资源站 / 追更
    /// 菜单装不上（mainMenu 为空或结构特殊）时，下面 5 秒内会反复重试，
    /// 并且最后一定会在应用菜单里兜底建一个，不会再出现「点了没反应」。
    private func installResourceMenu() {
        guard let mainMenu = NSApp.mainMenu else { return }
        guard mainMenu.items.count > 0 else { return }
        installEditMenu(mainMenu)

        // 已经有就不重复加（但要让 target 指向当前实例）
        let existing = mainMenu.items.compactMap(\.submenu).flatMap(\.items)
        if existing.contains(where: { $0.title == Self.settingsMenuItemTitle }) {
            existing.forEach { if $0.tag == 0x5252 { $0.target = self } }
            return
        }

        let search = NSMenuItem(title: Self.searchMenuItemTitle,
                                action: #selector(menuSearchResources), keyEquivalent: "f")
        search.keyEquivalentModifierMask = [.command, .shift]
        search.target = self
        search.tag = 0x5252

        // 顶上搜索条里的「资源中心」/ 齿轮：内核用分布式通知叫进来
        let hubItem = NSMenuItem(title: "资源中心", action: #selector(menuOpenResourceCenter), keyEquivalent: "")
        hubItem.target = self
        hubItem.tag = 0x5253
        let setItem = NSMenuItem(title: "资源中心设置", action: #selector(menuOpenResourceSettings), keyEquivalent: "")
        setItem.target = self
        setItem.tag = 0x5253

        let settings = NSMenuItem(title: Self.settingsMenuItemTitle,
                                  action: #selector(menuOpenResourceSettings), keyEquivalent: "r")
        settings.keyEquivalentModifierMask = [.command, .shift]
        settings.target = self
        settings.tag = 0x5252

        // 内核搜索条上的按钮会把 action 名指到这两个菜单项上（不走分布式通知，
        // 之前通知在外壳里收不到，点了完全没反应）。
        hubItem.isHidden = true
        setItem.isHidden = true

        // 优先插到「文件/File」菜单
        let fileTitle = ["文件", "File"]
        if let file = mainMenu.items.first(where: { fileTitle.contains($0.title) }), let sub = file.submenu {
            sub.insertItem(.separator(), at: 0)
            sub.insertItem(hubItem, at: 0)
            sub.insertItem(setItem, at: 0)
            sub.insertItem(settings, at: 0)
            sub.insertItem(search, at: 0)
            return
        }
        if mainMenu.items.count > 1, let sub = mainMenu.items[1].submenu {
            sub.insertItem(.separator(), at: 0)
            sub.insertItem(hubItem, at: 0)
            sub.insertItem(setItem, at: 0)
            sub.insertItem(settings, at: 0)
            sub.insertItem(search, at: 0)
            return
        }
        // 实在没有子菜单，自己在主菜单末尾建一份，保证入口一定存在
        let newItem = NSMenuItem()
        let sub = NSMenu(title: "资源")
        sub.addItem(search)
        sub.addItem(settings)
        sub.addItem(hubItem)
        sub.addItem(setItem)
        newItem.submenu = sub
        mainMenu.addItem(newItem)
    }

    @objc private func openRenameNotification(_ notification: Notification) { openRename() }
    @objc private func openResourceNotification(_ notification: Notification) {
        DistLog.write("rc-notification")
        // 顶上那个按钮只负责进资源中心，落在推荐页；搜索走的是另一条通知
        reopenHub(page: .hot)
    }

    /// 普通（进程内）通知版本：窗口里点「先去连接夸克」时用，
    /// 同进程直接调用，不依赖分布式通知的投递时序。
    @objc func openResourceCenterFromResults(_ note: Notification) {
        openResourceNotification(note)
    }

    /// 内核搜完一批资源后发来结果文件路径，这里开窗口显示。
    @objc private func showSearchResultsNotification(_ notification: Notification) {
        DistLog.write("results-notification")
        guard let path = notification.object as? String else {
            DistLog.write("results-load-failed")
            return
        }
        // 内核那边的结果文件：有内容 = 搜完了；文件没了 = 正在搜（先把「搜完了」状态清掉）
        guard let payload = SearchResultsLoader.load(path: path) else {
            DistLog.write("results-cleared")
            TransferService.searchRunning.send(true)
            return
        }
        DistLog.write("results-loaded \(payload.results.count)")
        showSearchResults(payload)
    }

    /// 资源中心主窗口（搜索 / 追更 / 推荐 / 设置 都在里面）
    private var hubWindow: NSWindow?
    /// SwiftUI 会在首帧和后续刷新时再次抢窗口尺寸；用常驻看门狗持续钉回固定尺寸，
    /// 避免长时间运行后又缩成 119×127 的小方块。
    private var hubSizeWatchdog: Timer?
    /// 资源中心正确显示时的整窗尺寸（含标题栏），供看门狗比对。
    private var hubTargetFrameSize: NSSize = .zero
    /// 资源中心是否正在显示。显示期间内核窗口必须完全隐藏，
    /// 否则用户会同时看到「设置页」和内核主界面那块小页面残留。
    private var isHubVisible: Bool { hubWindow?.isVisible == true }
    /// 资源中心窗口的固定尺寸。
    private let hubFixedSize = NSSize(width: 1120, height: 720)
    /// 标题栏/边框在 macOS 上约 28pt，整窗目标尺寸不能再从被 SwiftUI 压小的 frame 里取。
    private static func hubTargetWindowSize(for content: NSSize) -> NSSize {
        NSSize(width: content.width, height: content.height + 28)
    }
    private let hubState = ResourceHubState()
    private var pendingKeyword: String?

    /// 固定尺寸的 hosting 视图。普通 NSHostingView 会把 SwiftUI 的「理想尺寸」
    /// 当成可自由伸缩的约束，一旦内容变化（侧边栏换页、列表刷新）
    /// 窗口就被压成 120×140 的小方块。
    private final class SizedHostingView: NSHostingView<AnyView> {
        var fixedSize: NSSize = .zero {
            didSet { invalidateIntrinsicContentSize() }
        }
        override var intrinsicContentSize: NSSize {
            fixedSize == .zero ? super.intrinsicContentSize : fixedSize
        }
    }

    /// 内核搜完一批资源：把结果交给资源中心窗口的「搜索」页。
    private func showSearchResults(_ payload: SearchResultsLoader.Payload) {
        DistLog.write("hub-apply \(payload.keyword) \(payload.results.count)")
        hubState.apply(keyword: payload.keyword, folder: payload.folder, results: payload.results)
        showHub(page: .search)
    }

    /// 打开资源中心主窗口。
    /// 关键修复：窗口去掉 `.resizable`，SwiftUI 就不能把窗口缩成 130×140 的小方块；
    /// 同时把内核窗口整个隐藏，保证用户只看到当前这一个页面。
    private func showHub(page: ResourceHubView.Page?) {
        // 打开任何外壳页面前都把内核让位清零，避免旧状态把内容顶出去。
        resetKernelTopInset()
        // 改名窗口和内核窗口都不应该留在资源中心底下。
        if let renameWindow {
            renameWindow.orderOut(nil)
            self.renameWindow = nil
        }
        hideKernelWindow()

        if let existing = hubWindow, existing.isVisible {
            if let page { hubState.request(page) }
            NSApp.activate(ignoringOtherApps: true)
            existing.makeKeyAndOrderFront(nil)
            if hubTargetFrameSize == .zero { hubTargetFrameSize = Self.hubTargetWindowSize(for: hubFixedSize) }
            startHubSizeWatchdog(existing)
            DistLog.write("hub-reuse \(NSStringFromRect(existing.frame))")
            return
        }
        if let stale = hubWindow {
            stale.orderOut(nil)
            stale.delegate = nil
            stale.contentView = nil
            hubWindow = nil
        }

        let root = ResourceHubView(state: hubState, onClose: { [weak self] in
            self?.hideHub()
        })
        let fixedSize = hubFixedSize
        let hosting = SizedHostingView(rootView: AnyView(root))
        hosting.fixedSize = fixedSize
        hosting.translatesAutoresizingMaskIntoConstraints = true
        hosting.autoresizingMask = [.width, .height]
        hosting.frame = NSRect(origin: .zero, size: fixedSize)

        // 普通 NSWindow + 不可调整尺寸，是阻止 SwiftUI 抢窗口尺寸最可靠的办法。
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: fixedSize),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered, defer: false
        )
        window.title = "AList Helper — 资源中心"
        window.contentView = hosting
        window.setContentSize(fixedSize)
        window.center()
        window.delegate = self
        window.isReleasedWhenClosed = false
        hubWindow = window
        if let page { hubState.request(page) }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(hosting)
        hubTargetFrameSize = Self.hubTargetWindowSize(for: fixedSize)
        startHubSizeWatchdog(window)
        DistLog.write("hub-show \(NSStringFromRect(window.frame))")
    }

    /// 常驻看门狗：只要资源中心还开着，就持续把内容尺寸钉回 1120×720。
    /// 只在窗口隐藏时停止，避免长期运行后 SwiftUI 再次把窗口压缩。
    private func startHubSizeWatchdog(_ window: NSWindow) {
        hubSizeWatchdog?.invalidate()
        let target = hubTargetFrameSize
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self, weak window] _ in
            guard let self, let window, target != .zero else { return }
            let current = window.frame.size
            guard abs(current.width - target.width) > 2 || abs(current.height - target.height) > 2 else { return }
            window.setContentSize(self.hubFixedSize)
            window.setFrame(NSRect(origin: window.frame.origin, size: target), display: true)
            window.contentView?.frame = NSRect(origin: .zero, size: self.hubFixedSize)
            DistLog.write("hub-watchdog-fix \(NSStringFromRect(window.frame))")
        }
        RunLoop.main.add(timer, forMode: .common)
        hubSizeWatchdog = timer
    }

    /// 资源中心显示期间把内核彻底藏起来；隐藏内核不会停掉 OpenList 服务。
    private func hideKernelWindow() {
        coreApplication?.hide()
        if let pid = coreProcess?.processIdentifier {
            NSRunningApplication(processIdentifier: pid)?.hide()
        }
    }

    private func hideHub() {
        hubSizeWatchdog?.invalidate()
        hubSizeWatchdog = nil
        // 彻底丢掉这扇窗口：系统会把窗口尺寸/位置记进恢复状态，下次 showHub
        // 建新窗口时会先套上旧 frame（甚至缩成 118×117），钉尺寸又打一轮架。
        if let w = hubWindow {
            w.orderOut(nil)
            w.delegate = nil
            w.contentView = nil
            w.isReleasedWhenClosed = false
        }
        hubWindow = nil
        // 返回主界面 = 复位到开始页：不然后下次打开资源中心会继承上一次停留的页面
        // （用户反馈：回主界面后再打开，不是最开始那页，内核首页顶部入口也不见了）。
        hubState.current = .search
        hubState.clearRequest()
        resetKernelTopInset()
        // 关掉资源中心后把 AListHelper 主界面叫到前面，不然用户点完
        // 「返回 AListHelper」看到的还是桌面
        showOriginalHelper()
    }

    /// 让内核首页恢复完整布局：把「资源中心让出的顶部高度」清零。
    /// 以前只在 ResourceHubView.closeHub() 里发，窗口从别处关掉（菜单关闭、
    /// 内核自己的返回）时不会发，内核顶部就一直空着，Infuse 改名 / 资源中心入口被顶出去。
    private func resetKernelTopInset() {
        DistributedNotificationCenter.default().postNotificationName(
            Notification.Name("com.local.AListHelper.resultsWindowRect"),
            object: "0", userInfo: nil, deliverImmediately: true
        )
    }

    /// 内核/菜单里「资源中心」「设置」。
    ///
    /// 关键修复（用户反馈「设置和资源中心点好几下、还闪」）：
    /// 旧实现是「先 hideHub() 关窗 → 再 showHub() 重建」，每点一次都要
    /// 把内核窗口叫回来又藏起来、销毁并重建整扇 NSWindow，于是屏幕闪一下、
    /// 而且点第一下常常只是把旧窗口关掉，用户以为没反应，得连点好几下。
    /// 日志里 40 秒内 hub-show 出现十几次就是这么来的。
    ///
    /// 现在改成复用：窗口已经开着就直接切页并提到前面，不关不重建。
    /// 尺寸由 SizedHostingView.fixedSize + startHubSizeWatchdog 钉住，
    /// 复用不会再被 SwiftUI 缩成小方块（日志显示尺寸一直是 1120×748）。
    private func reopenHub(page: ResourceHubView.Page) {
        // 先把当前页写成目标页：视图首帧还没 onReceive 到 pageRequest 时，
        // 外观/重叠计算会拿 current 做判断，残留旧页会让内核首页顶部错位。
        hubState.current = page
        // showHub 内部已有复用分支：窗口可见时只 request(page) + makeKeyAndOrderFront，
        // 不会重建，也就不会闪、不会要点好几下。
        showHub(page: page)
    }

    /// ⌘⇧F：把焦点送进内核窗口顶部的搜索框。搜索框是注入进内核窗口的，
    /// 只有内核活着且窗口在时才有效；没有窗口就先把内核窗口叫出来。
    @objc private func menuSearchResources() {
        // 从资源中心/改名页按快捷键搜索：先把外壳页面收掉，避免两层页面同时存在。
        if isHubVisible { hideHub() }
        if renameWindow != nil { returnToHelper() }
        showOriginalHelper()
        // 内核把自己的窗口提上来需要一瞬间，稍等再聚焦搜索框
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            DistributedNotificationCenter.default().postNotificationName(
                Notification.Name("com.local.AListHelper.focusKernelSearch"),
                object: nil, userInfo: nil, deliverImmediately: true
            )
        }
    }

    /// 打开资源中心窗口。每次都从「搜索」开始页打开——
    /// 之前用 hubState.current，等于把上次停的页继承过来，用户会觉得「不是最开始那页」。
    @objc func openResourceCenter() { reopenHub(page: .search) }

    /// 搜索条上的「资源中心」按钮（不走通知，直接调）：同样从开始页打开。
    @objc func menuOpenResourceCenter() { reopenHub(page: .search) }

    /// 资源中心的设置页（菜单「设置」和内核上的齿轮都走这里）
    @objc func menuOpenResourceSettings() { reopenHub(page: .settings) }

    /// 内核窗口「重启」：杀掉内嵌内核进程，稍后重新拉起（会重新注入工具栏）。
    @objc private func kernelRestartNotification(_ note: Notification) {
        DistLog.write("kernel-restart (from kernel toolbar)")
        coreApplication?.terminate()
        coreProcess?.terminate()
        coreApplication = nil
        coreProcess = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self else { return }
            self.launchOriginalHelper()
            self.bringCoreWindowForwardUntilReady()
        }
    }

    /// 内核窗口「停止」：只停内核进程，不动外壳。
    @objc private func kernelStopNotification(_ note: Notification) {
        DistLog.write("kernel-stop (from kernel toolbar)")
        coreApplication?.terminate()
        coreProcess?.terminate()
        coreApplication = nil
        coreProcess = nil
    }

    @objc private func openResourceSettingsNotification(_ note: Notification) {
        reopenHub(page: .settings)
    }

    @objc private func openRename() {
        // 一次只保留一个改名窗口：旧代码每次点击都新建并覆盖引用，
        // 于是旧窗口再也收不掉，用户点「返回」后它仍留在屏幕上。
        if isHubVisible { hideHub() }
        if let existing = renameWindow {
            NSApp.activate(ignoringOtherApps: true)
            existing.makeKeyAndOrderFront(nil)
            return
        }
        // This is an in-process screen switch, not a second application.
        // The original AList Helper window is hidden while the integrated
        // Infuse screen occupies the front, and restored on return/close.
        hideKernelWindow()
        let view = ContentView(onReturn: { [weak self] in self?.returnToHelper() })
        // 和 resource center 一样：去掉 .resizable 并固定 hosting 尺寸，
        // 否则 SwiftUI 首帧布局会把改名窗口压成 130×149 的小方块。
        let renameSize = NSSize(width: 1360, height: 840)
        let host = SizedHostingView(rootView: AnyView(view))
        host.fixedSize = renameSize
        host.translatesAutoresizingMaskIntoConstraints = true
        host.autoresizingMask = [.width, .height]
        host.frame = NSRect(origin: .zero, size: renameSize)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: renameSize), styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        window.title = "AList Helper — Infuse 改名"
        window.contentView = host
        window.setContentSize(renameSize)
        window.center()
        window.delegate = self
        window.isReleasedWhenClosed = false
        renameWindow = window
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    private func returnToHelper() {
        // 不只看 renameWindow 引用：把历史上残留的同名窗口一次性全收掉。
        for window in NSApp.windows where window.title.hasPrefix("AList Helper — Infuse 改名") {
            window.orderOut(nil)
        }
        renameWindow = nil
        showOriginalHelper()
    }

    /// 只把内核窗口提到最前，不动外壳自己的前台状态。
    /// 内核是 accessory 进程，自己 orderFront 之后操作系统仍会回到上一个前台 App
    /// （比如别的编辑器/浏览器），在「其它 App 是前台」的情况下点内核窗口里的按钮，
    /// 第一下就只是激活内核、按钮本身收不到点击。
    private func winActivate(_ app: NSRunningApplication) {
        app.unhide()
        if #available(macOS 14.0, *) {
            app.activate(from: .current, options: [.activateAllWindows])
        } else {
            app.activate(options: [.activateAllWindows, .activateIgnoringOtherApps])
        }
    }

    /// 启动 / 从程序坞重开时，把内核窗口稳定地送到最前。
    /// 之前只发三次 0.25s 的激活 / showWindow 通知；窗口一多，内核的
    /// orderFrontRegardless 花在别的窗口上的时间就超过这个窗口，结果用户看到
    /// 的还是别的 App。现在改成持续补推，直到内核窗口前后两次都排在最前面。
    private func bringCoreWindowForwardUntilReady() {
        // 外壳页面正在显示时不要抢前台，否则刚隐藏的内核窗口会被重新拉出来。
        if isHubVisible || renameWindow?.isVisible == true { return }
        let myPID = ProcessInfo.processInfo.processIdentifier
        var attempts = 0
        func step() {
            attempts += 1
            showOriginalHelper()
            let deadline = DispatchTime.now() + 0.4
            DispatchQueue.main.asyncAfter(deadline: deadline) { [weak self] in
                guard let self else { return }
                // 资源中心 / 改名页在搜索途中打开了：立即停止把内核窗口往前推，
                // 并再隐藏一次。否则这个 0.4s 的异步递归会把刚藏起来的内核小窗
                // 又弹到前台，盖在资源中心搜索结果上（用户反馈的「搜索时那个小窗」）。
                if self.isHubVisible || self.renameWindow?.isVisible == true {
                    self.hideKernelWindow()
                    return
                }
                let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
                let front = list.first {
                    let layer = ($0[kCGWindowLayer as String] as? Int) ?? -1
                    let pid = ($0[kCGWindowOwnerPID as String] as? Int) ?? 0
                    return layer == 0 && pid != myPID
                }
                let kernelPID = self.coreProcess?.processIdentifier ?? 0
                let kernelIsFront = (front?[kCGWindowOwnerPID as String] as? Int) == Int(kernelPID)
                if (kernelIsFront && attempts >= 2) || attempts >= 12 { return }
                step()
            }
        }
        step()
    }


    private func showOriginalHelper(force: Bool = false) {
        // 资源中心/改名页打开期间，内核必须保持隐藏；关闭页面时会以 force 调用恢复。
        if !force && (isHubVisible || renameWindow?.isVisible == true) { return }
        if let app = coreApplication {
            app.unhide()
            app.activate(options: [.activateAllWindows])
        } else if let pid = coreProcess?.processIdentifier, let app = NSRunningApplication(processIdentifier: pid) {
            app.unhide()
            app.activate(options: [.activateAllWindows, .activateIgnoringOtherApps])
        }
        // 内核被降级为辅助程序后，NSRunningApplication.activate 不一定能把
        // 它的窗口提到前面，所以再发一个通知让内核自己 orderFront。
        DistributedNotificationCenter.default().postNotificationName(
            Notification.Name("com.local.AListHelper.integrated.showWindow"),
            object: nil,
            userInfo: nil,
            deliverImmediately: true
        )
    }

    /// 窗口一靠近就成为 key：搜索结果窗口是不激活 App 的浮层，
    /// key 状态要靠它自己抢，否则 SwiftUI 的点击没有窗口承载。
    func windowDidBecomeKey(_ notification: Notification) {
        DistLog.write("window-did-become-key \((notification.object as? NSWindow)?.title ?? "-")")
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if sender == renameWindow { returnToHelper(); return false }
        if sender == hubWindow {
            // 点窗口左上角红灯关闭：和「返回 AListHelper」走同一套收尾，
            // 否则 current 停在上次那页、内核顶部留白也不会收回。
            hideHub()
            return true
        }
        return true
    }
}


/// 外壳进程的轻量日志。NSLog 在外壳进程里不出现在统一日志中，
/// 排查窗口问题时只能靠自己写文件。
enum DistLog {
    static let path = "/tmp/alisthelper-wrapper.log"
    static let queue = DispatchQueue(label: "distlog")
    static func write(_ line: String) {
        queue.sync {
            let f = DateFormatter()
            f.dateFormat = "HH:mm:ss"
            let text = "[\(f.string(from: Date()))] \(line)\n"
            if let data = text.data(using: .utf8) {
                if let handle = FileHandle(forWritingAtPath: path) {
                    handle.seekToEndOfFile()
                    handle.write(data)
                    try? handle.close()
                } else {
                    try? data.write(to: URL(fileURLWithPath: path))
                    if let h = FileHandle(forWritingAtPath: path) { h.closeFile() }
                }
            }
        }
    }
}
