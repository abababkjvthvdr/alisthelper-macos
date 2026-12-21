import SwiftUI
import Combine
import CoreImage
import CoreImage.CIFilterBuiltins

/// 设置页：夸克扫码登录、手动粘贴 Cookie、转存目录说明。
struct ResourceSettingsView: View {
    @StateObject private var center = ResourceCenter.shared

    @State private var session: QuarkQRLogin.Session?
    @State private var qrImage: NSImage?
    @State private var phaseText = ""
    @State private var polling = false
    @State private var pollTask: Task<Void, Never>?

    @State private var manualCookie = ""
    @State private var showManual = false
    @State private var errorText = ""

    @StateObject private var sites = SiteStore.shared
    @State private var newSiteName = ""
    @State private var newSiteTemplate = ""
    @State private var siteError = ""

    @State private var tmdbKey = TmdbClient.currentKey
    @FocusState private var tmdbFocused: Bool
    @State private var tmdbTesting = false
    @State private var tmdbState = ""
    /// 是否已经存过 key（@State 才能在保存后立刻刷新右上角的角标）
    @State private var tmdbSaved = TmdbClient.hasKey
    /// 公共 TMDB 通道（别人的 Key + 别人的服务器）：默认关，由用户自己决定
    @State private var tmdbProxyOn = TmdbClient.usesPublicProxy
    @State private var tmdbProxyURL = (UserDefaults(suiteName: "com.local.AListHelper") ?? .standard)
        .string(forKey: "rc.tmdb.proxy") ?? ""

    // 定时巡检
    @StateObject private var scheduler = WatchScheduler.shared
    @State private var newPatrolTime = Date()
    @State private var patrolStatus = ""
    @State private var patrolRunning = false

    // AI 语义判定（学 mediary-scout：转存后读真实文件、用模型判断哪些是别的作品）
    @State private var judgeOn = SemanticJudge.Config.load() != nil
    @State private var judgeBase = (UserDefaults(suiteName: "com.local.AListHelper") ?? .standard)
        .dictionary(forKey: SemanticJudge.Config.userDefaultsKey)?["baseURL"] as? String ?? "https://aizfz.xyz/v1"
    @State private var judgeModel = (UserDefaults(suiteName: "com.local.AListHelper") ?? .standard)
        .dictionary(forKey: SemanticJudge.Config.userDefaultsKey)?["model"] as? String ?? ""
    @State private var judgeKey = (UserDefaults(suiteName: "com.local.AListHelper") ?? .standard)
        .dictionary(forKey: SemanticJudge.Config.userDefaultsKey)?["apiKey"] as? String ?? ""
    @State private var judgeModels: [String] = []
    @State private var judgeLoadingModels = false
    @State private var judgeState = ""
    @State private var judgeTesting = false
    @State private var modelLoadTask: Task<Void, Never>?

    // Bark 推送
    @State private var barkKeys: [TimedRename.BarkKey] = TimedRename.loadBarkKeys()
    @State private var newBarkKey = ""
    @State private var barkNote = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                quarkSection
                patrolSection
                tmdbSection
                judgeSection
                barkSection
                sitesSection
                archiveSection
                folderSection
            }
            .padding(20)
        }
        .onDisappear {
            pollTask?.cancel()
            modelLoadTask?.cancel()
        }
        .onAppear {
            if !judgeBase.isEmpty, !judgeKey.isEmpty, judgeModels.isEmpty {
                scheduleJudgeModelRefresh()
            }
        }
    }

    // MARK: - 压缩包

    /// 资源中心自己的压缩包开关（和 Infuse 改名工具互不影响）。
    /// 用户原话：「zip 不管是在 Infuse 改名里面的，资源中心里没设置 zip 跳过」。
    @State private var skipArchives: Bool = TransferService.skipArchivesInResourceCenter

    private var archiveSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("压缩包", systemImage: "archivebox")
                .font(.system(size: 14, weight: .semibold))
            Toggle("资源中心不存压缩包（zip / rar / 7z 跳过）", isOn: $skipArchives)
                .onChange(of: skipArchives) { _, _ in
                    TransferService.skipArchivesInResourceCenter = skipArchives
                }
            Text("搜剧 / 追踪 / 定时巡检时，分享里的 `.zip`、`.rar`、`.7z` 不转存、也不进目录；\n已经存进来的压缩包在「整理」时也会被清掉。Infuse 改名工具里的解压开关是另一套，不受影响。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - 夸克

    private var quarkSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("夸克网盘", systemImage: "externaldrive.connected.to.line.below")
                    .font(.system(size: 14, weight: .semibold))
                Spacer()
                if center.isQuarkConnected {
                    Button("断开连接") {
                        center.clearQuark()
                        resetQR()
                    }
                    .controlSize(.small)
                }
            }

            if center.isQuarkConnected {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.seal.fill").foregroundStyle(.green)
                    Text("已连接")
                    if !center.quarkUid.isEmpty {
                        Text("账号 \(center.quarkUid.prefix(10))…")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Text("Cookie 已保存，转存时会自动使用。如果提示登录失效，重新扫码即可。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text("用手机夸克 App 扫码登录，登录后会自动保存 Cookie 用于转存。")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                HStack(alignment: .top, spacing: 20) {
                    qrBox
                    VStack(alignment: .leading, spacing: 10) {
                        if !phaseText.isEmpty {
                            Text(phaseText)
                                .font(.caption)
                                .foregroundStyle(polling ? .secondary : .primary)
                        }
                        Button(session == nil ? "生成二维码" : "重新生成") {
                            Task { await startQR() }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)

                        Button(showManual ? "收起手动输入" : "扫码不行？手动粘贴 Cookie") {
                            showManual.toggle()
                        }
                        .buttonStyle(.link)
                        .font(.caption)
                    }
                }

                if showManual {
                    manualBox
                }
            }

            if !errorText.isEmpty {
                Text(errorText)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.secondary.opacity(0.06)))
    }

    private var qrBox: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 10)
                .fill(Color.white)
                .frame(width: 200, height: 200)
            if let qrImage {
                Image(nsImage: qrImage)
                    .interpolation(.none)
                    .resizable()
                    .frame(width: 180, height: 180)
            } else {
                VStack(spacing: 6) {
                    Image(systemName: "qrcode")
                        .font(.system(size: 40))
                        .foregroundStyle(.tertiary)
                    Text("点左侧「生成二维码」")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .overlay(
            RoundedRectangle(cornerRadius: 10).stroke(Color.secondary.opacity(0.2))
        )
    }

    private var manualBox: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("浏览器登录 pan.quark.cn → F12 → Network → 任一请求 → 复制 Cookie 整段")
                .font(.caption2)
                .foregroundStyle(.secondary)
            TextEditor(text: $manualCookie)
                .font(.system(size: 11, design: .monospaced))
                .frame(height: 70)
                .padding(6)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .textBackgroundColor)))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.secondary.opacity(0.2)))
            HStack {
                Button("保存 Cookie") {
                    let c = manualCookie.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !c.isEmpty else { return }
                    let uid = QuarkClient.accountUid(from: c) ?? "unknown"
                    center.setQuark(cookie: c, uid: uid)
                    manualCookie = ""
                    showManual = false
                    phaseText = "已保存 Cookie"
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                Spacer()
            }
        }
    }

    // MARK: - TMDB

    // MARK: - 定时巡检

    private var patrolSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Label("定时巡检", systemImage: "clock.arrow.circlepath")
                    .font(.system(size: 14, weight: .semibold))
                Spacer()
                Toggle("", isOn: Binding(
                    get: { scheduler.enabled },
                    set: { scheduler.enabled = $0; scheduler.startIfEnabled() }
                ))
                .toggleStyle(.switch)
                .labelsHidden()
                .controlSize(.small)
            }
            Text("到点自动把「追更」里所有启用的剧/电影查一遍：搜资源站 → 有新集就转存到夸克 → 紧接着改成 Infuse 认的名字 → 推一条 Bark。时间点想加几个加几个，不限制个数（北京时间）。")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            // 手动链接优先：先看手动链接，失效/没新集就自动全局搜索兜底
            HStack(spacing: 8) {
                Toggle("", isOn: Binding(
                    get: { scheduler.manualOnly },
                    set: { scheduler.manualOnly = $0; patrolStatus = $0 ? "手动链接优先，失效自动搜全网" : "每次都全局搜索" }
                ))
                .toggleStyle(.checkbox)
                .labelsHidden()
                .controlSize(.small)
                Text("手动链接优先")
                    .font(.system(size: 12))
                Spacer()
            }
            Text(scheduler.manualOnly
                 ? "开着：巡检先查你保存的分享；一旦失效或不再更新，自动去资源站全局搜索换一条能更新的，保证追到最新集。"
                 : "关着：巡检每次都直接去资源站全局搜索最新分享（手动链接也照常查）。")
                .font(.caption2).foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)

            // 改名并进巡检：保存完立刻改名，不再等独立的时间点
            HStack(spacing: 8) {
                Toggle("", isOn: Binding(
                    get: { scheduler.renameTogether },
                    set: { scheduler.renameTogether = $0; patrolStatus = $0 ? "转存完立刻改名（独立定时改名已停用）" : "改回独立定时改名（按改名窗口里的时间点）" }
                ))
                .toggleStyle(.checkbox)
                .labelsHidden()
                .controlSize(.small)
                Text("保存完紧接着改名（所有来源）")
                    .font(.system(size: 12))
                Spacer()
            }
            Text(scheduler.renameTogether
                 ? "开着：不管是搜索页、推荐页、手动链接，还是巡检发现新集，文件存进 剧集/电影 之后立刻按 Infuse 规则改名。"
                 : "关着：所有保存都只存不改名，全部交给「Infuse 改名」里你自己设的定时任务去改。")
                .font(.caption2).foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)

            // 已设的时间点
            if scheduler.dailyTimes.isEmpty {
                Text("还没有时间点：先在下面加一个，不然开了开关也不会巡检")
                    .font(.caption).foregroundStyle(.orange)
            } else {
                FlowRow(spacing: 6, lineSpacing: 6) {
                    ForEach(scheduler.dailyTimes.sorted()) { t in
                        HStack(spacing: 5) {
                            Text(t.text).font(.system(size: 12, design: .monospaced))
                            Button {
                                scheduler.dailyTimes.removeAll { $0 == t }
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 9))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(Capsule().fill(Color.accentColor.opacity(0.15)))
                    }
                }
            }

            HStack(spacing: 8) {
                DatePicker("", selection: $newPatrolTime, displayedComponents: .hourAndMinute)
                    .labelsHidden()
                    .frame(width: 90)
                Button("加这个时间点") {
                    let c = Calendar.current.dateComponents([.hour, .minute], from: newPatrolTime)
                    let t = WatchScheduler.TimeOfDay(hour: c.hour ?? 10, minute: c.minute ?? 0)
                    if !scheduler.dailyTimes.contains(t) { scheduler.dailyTimes.append(t) }
                    scheduler.dailyTimes.sort()
                    patrolStatus = "已加上 \(t.text)"
                }
                .controlSize(.small)
                Button("恢复默认（10:00 / 20:00）") {
                    scheduler.dailyTimes = WatchScheduler.TimeOfDay.defaults
                    patrolStatus = "已恢复默认时间点"
                }
                .controlSize(.small)
                Button {
                    scheduler.dailyTimes = []
                    patrolStatus = "已清空时间点（停了开关就不会巡检）"
                } label: {
                    Image(systemName: "trash")
                }
                .controlSize(.small)
                .disabled(scheduler.dailyTimes.isEmpty)
            }

            HStack(spacing: 10) {
                Button {
                    patrolRunning = true
                    Task {
                        let msg = await scheduler.checkAll()
                        patrolStatus = msg
                        patrolRunning = false
                    }
                } label: {
                    HStack(spacing: 5) {
                        if patrolRunning { ProgressView().controlSize(.mini) }
                        Text(patrolRunning ? "巡检中…" : "立即巡检")
                    }
                }
                .controlSize(.small)
                .disabled(patrolRunning)

                if let last = scheduler.lastRunText {
                    Text(last).font(.caption).foregroundStyle(.tertiary)
                }
                if let next = scheduler.nextRunText {
                    Text("· \(next)").font(.caption).foregroundStyle(.tertiary)
                } else if scheduler.enabled {
                    Text("· 还没有下一个时间点").font(.caption).foregroundStyle(.orange)
                }
                Spacer()
            }

            if !patrolStatus.isEmpty {
                Text(patrolStatus).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.secondary.opacity(0.06)))
    }

    private var tmdbSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("TMDB 元数据", systemImage: "photo.on.rectangle.angled")
                    .font(.system(size: 14, weight: .semibold))
                Spacer()
                if tmdbSaved {
                    Label("已配置", systemImage: "checkmark.seal.fill")
                        .font(.caption).foregroundStyle(.green)
                } else {
                    Label("未配置", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption).foregroundStyle(.orange)
                }
            }

            Text("填一个 TMDB API Key（v3），搜索时就能按海报选剧，剧名目录也会自动带上年份，首页推荐也用它出图。不填也行：国内动漫 / 剧集 / 电影会用 B 站 · 腾讯 · 爱奇艺 · 优酷 的海报和简介。")
                .font(.caption).foregroundStyle(.secondary)

            HStack(spacing: 8) {
                Image(systemName: tmdbKey.isEmpty ? "key" : "key.fill")
                    .foregroundStyle(tmdbSaved ? .green : .secondary)
                // 用普通 TextField + 等宽字体：SecureField 在 SwiftUI 里
                // 点不进去也看不到输入内容，粘 Key 时会以为没反应。
                TextField("粘贴 API Key (v3) 或 API Read Access Token (v4)", text: $tmdbKey)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11, design: .monospaced))
                    .focused($tmdbFocused)
                    .onAppear { tmdbFocused = false }
                Button("保存") {
                    saveTmdbKey()
                }
                .disabled(tmdbKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                Button {
                    Task { await testTmdb() }
                } label: {
                    if tmdbTesting { ProgressView().controlSize(.small) } else { Text("测试") }
                }
                .disabled(tmdbKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || tmdbTesting)
            }

            if !tmdbState.isEmpty {
                Text(tmdbState).font(.caption).foregroundStyle(tmdbState.contains("失败") ? .red : .green)
            }

            // ---- 公共 TMDB 通道（没有自己的 Key 时用）----
            Divider().padding(.vertical, 4)
            Toggle("没有 Key 时使用公共 TMDB 通道（第三方）", isOn: $tmdbProxyOn)
                .font(.caption)
                .onChange(of: tmdbProxyOn) { _, on in
                    let d = UserDefaults(suiteName: "com.local.AListHelper") ?? .standard
                    d.set(on, forKey: "rc.tmdb.proxy.enabled")
                }
            Text("打开后，没填 Key 时海报 / 简介 / 演员 / 集数会走这个地址（默认是开源项目 mediary-scout 作者公开的 TMDB 代理）。请求经过他的服务器、用的是他的 Key，他会做缓存和限流；服务随时可能失效。有自己的 Key 时永远优先用你自己的，不受这里影响。")
                .font(.caption2).foregroundStyle(.tertiary)
            HStack(spacing: 8) {
                TextField(TmdbClient.defaultProxyURL, text: $tmdbProxyURL)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11, design: .monospaced))
                Button("保存地址") {
                    let d = UserDefaults(suiteName: "com.local.AListHelper") ?? .standard
                    let v = tmdbProxyURL.trimmingCharacters(in: .whitespacesAndNewlines)
                    if v.isEmpty { d.removeObject(forKey: "rc.tmdb.proxy") } else { d.set(v, forKey: "rc.tmdb.proxy") }
                    tmdbState = "公共通道地址已保存"
                }
                .disabled(tmdbProxyURL == ((UserDefaults(suiteName: "com.local.AListHelper"))?.string(forKey: "rc.tmdb.proxy") ?? ""))
            }

            VStack(alignment: .leading, spacing: 3) {
                Text("怎么拿 Key：")
                    .font(.caption2).fontWeight(.medium)
                Text("1. 用浏览器打开 themoviedb.org，注册并登录（免费）")
                Text("2. 右上头像 → 设置（Settings）→ 左侧 API")
                Text("3. 点「Create」或「Request an API Key」→ 选 Developer → 用途随便填（个人使用）")
                Text("4. 通过后页面上有两个值：")
                Text("   · API Key (v3 auth)：32 位字母数字，最省事，直接粘这个")
                Text("   · API Read Access Token (v4 auth)：很长的一串 eyJ 开头，也支持")
                Text("5. 粘到上面的输入框 → 点「保存」→ 点「测试」看到绿色就成功了")
            }
            .font(.caption2)
            .foregroundStyle(.tertiary)
            .padding(.top, 2)
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.secondary.opacity(0.06)))
    }

    /// 保存 Key：先清洗（去空白/引号/多余的 api_key= 前缀），
    /// 再写 UserDefaults，然后立刻校验一次，给一句明确的反馈。
    /// 之前这里保存后什么都不显示，用户会以为按钮没反应。
    private func saveTmdbKey() {
        let k = TmdbClient.normalizeKey(tmdbKey)
        guard !k.isEmpty else {
            tmdbState = "保存失败：输入是空的"
            return
        }
        tmdbKey = k
        let d = UserDefaults(suiteName: "com.local.AListHelper") ?? .standard
        d.set(k, forKey: "rc.tmdb.key")
        d.synchronize()
        tmdbSaved = true
        tmdbState = "已保存（\(k.count) 位），正在验证…"
        Task { await testTmdb(saving: false) }
    }

    private func testTmdb(saving: Bool = true) async {
        tmdbTesting = true
        defer { tmdbTesting = false }
        let k = TmdbClient.normalizeKey(tmdbKey)
        if saving {
            let d = UserDefaults(suiteName: "com.local.AListHelper") ?? .standard
            d.set(k, forKey: "rc.tmdb.key")
            d.synchronize()
            tmdbSaved = !k.isEmpty
        }
        let status = await TmdbClient.shared.verifyStatus()
        switch status {
        case 200:
            let one = await TmdbClient.shared.best("完美世界")
            tmdbState = one == nil ? "Key 有效（但没搜到测试条目）" : "Key 有效，测试匹配到《\(one!.name)》\(one!.year)"
        case 401:
            tmdbState = "测试失败：Key 不对（401）。检查是不是漏复制、带了空格，或用了 v3/v4 混了"
        case -1:
            tmdbState = "测试失败：输入框是空的"
        case -3:
            tmdbState = "测试失败：连不上 TMDB（网络/代理问题）"
        default:
            tmdbState = "测试失败：TMDB 返回 \(status)"
        }
    }

    // MARK: - 资源站

    // MARK: - 推送（Bark）

    // MARK: - AI 语义判定

    /// 学 mediary-scout 的核心做法：转存后读**真实文件**，交给模型判断
    /// 「这是本剧的集 / 这是别的作品 / 这是重复」。
    ///
    /// 为什么需要它：资源站的分享是一锅乱炖，正则判不准。
    /// 实测踩的坑——外面标题写「仙逆」，里面夹着《剧场版：弑仙之战》《一斩苍穹》《成也萧何》，
    /// 文件名全被改成 `仙逆 s1eNN` 或纯数字，靠名字根本看不出内容是什么。
    private var judgeSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("AI 语义判定", systemImage: "brain")
                    .font(.system(size: 14, weight: .semibold))
                Spacer()
                if judgeOn, !judgeBase.isEmpty, !judgeModel.isEmpty {
                    Label("已启用", systemImage: "checkmark.seal.fill")
                        .font(.caption).foregroundStyle(.green)
                } else {
                    Label("未启用", systemImage: "circle.dashed")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }

            Text("转存后把分享里的**真实文件清单**交给模型，逐条判断「这是本剧的集 / 这是别的作品 / 这是重复版本」。合集包里夹带的别的剧、同名不同年的作品、短剧冒充电影，都靠它挡掉。不填也能用，只是退回按文件名规则筛。")
                .font(.caption).foregroundStyle(.secondary)

            Toggle("启用 AI 判定", isOn: $judgeOn)
                .font(.caption)

            HStack(spacing: 8) {
                Text("接口")
                    .font(.caption).frame(width: 34, alignment: .leading)
                TextField("https://aizfz.xyz/v1", text: $judgeBase)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11, design: .monospaced))
                    .onSubmit { refreshJudgeModels() }
            }
            .onChange(of: judgeBase) { _, _ in scheduleJudgeModelRefresh() }
            HStack(spacing: 8) {
                Text("密钥")
                    .font(.caption).frame(width: 34, alignment: .leading)
                TextField("API Key / Bearer Token", text: $judgeKey)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11, design: .monospaced))
                    .onSubmit { refreshJudgeModels() }
                    .onChange(of: judgeKey) { _, _ in scheduleJudgeModelRefresh() }
                    .onChange(of: judgeKey) { _, _ in scheduleJudgeModelRefresh() }
                    .onChange(of: judgeKey) { _, _ in scheduleJudgeModelRefresh() }
            }
            HStack(spacing: 8) {
                Text("模型")
                    .font(.caption).frame(width: 34, alignment: .leading)
                if judgeModels.isEmpty {
                    Text("输入接口和密钥后自动获取模型")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Picker("模型", selection: $judgeModel) {
                        ForEach(judgeModels, id: \.self) { model in
                            Text(model).tag(model)
                        }
                    }
                    .labelsHidden()
                    .frame(minWidth: 260, alignment: .leading)
                    .onChange(of: judgeModel) { _, _ in saveJudge() }
                }
                if judgeLoadingModels { ProgressView().controlSize(.small) }
                Button("刷新模型") { refreshJudgeModels() }
                    .disabled(judgeLoadingModels || judgeBase.isEmpty)
                Button("保存") { saveJudge() }
                    .disabled(judgeModel.isEmpty)
                Button {
                    Task { await testJudge() }
                } label: {
                    if judgeTesting { ProgressView().controlSize(.small) } else { Text("测试") }
                }
                .disabled(judgeTesting || judgeBase.isEmpty || judgeModel.isEmpty)
            }

            if !judgeState.isEmpty {
                Text(judgeState)
                    .font(.caption)
                    .foregroundStyle(judgeState.contains("失败") || judgeState.contains("不可用") ? .red : .green)
            }

            Text("任何 OpenAI 兼容接口都行：DeepSeek、OpenAI、智谱、通义，或本地 ollama（接口填 http://127.0.0.1:11434/v1，密钥留空）。")
                .font(.caption2).foregroundStyle(.tertiary)
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .controlBackgroundColor)))
    }

    private func scheduleJudgeModelRefresh() {
        modelLoadTask?.cancel()
        judgeState = ""
        guard !judgeBase.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !judgeKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            judgeModels = []
            judgeModel = ""
            return
        }
        judgeLoadingModels = true
        judgeState = "接口或密钥已变化，正在准备读取模型列表…"
        modelLoadTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 700_000_000)
            guard !Task.isCancelled else { return }
            await loadJudgeModels()
        }
    }

    private func refreshJudgeModels() {
        modelLoadTask?.cancel()
        judgeLoadingModels = true
        modelLoadTask = Task { @MainActor in await loadJudgeModels() }
    }

    @MainActor
    private func loadJudgeModels() async {
        let endpoint = judgeBase.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = judgeKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !endpoint.isEmpty, !key.isEmpty else {
            judgeState = "请输入接口地址和 API Key 后自动获取模型"
            return
        }
        judgeLoadingModels = true
        defer { judgeLoadingModels = false }
        let previous = judgeModel
        judgeState = "正在读取模型列表…"
        guard let models = await SemanticJudge.Config.fetchModels(baseURL: endpoint, apiKey: key) else {
            judgeLoadingModels = false
            judgeModels = []
            judgeModel = ""
            judgeState = SemanticJudge.Config.modelsFailure(baseURL: endpoint, apiKey: key)
                ?? "获取模型失败：请检查 API 地址、密钥和网络。"
            return
        }
        judgeLoadingModels = false
        guard !models.isEmpty else {
            judgeModels = []
            judgeState = "接口连通，但 /models 没有返回模型列表；请确认服务支持 OpenAI 兼容的 GET /v1/models。"
            return
        }
        judgeModels = models
        if models.contains(previous) {
            judgeModel = previous
        } else if let preferred = models.first(where: { $0.localizedCaseInsensitiveContains("deepseek") }) {
            judgeModel = preferred
        } else {
            judgeModel = models[0]
        }
        judgeState = "✅ 获取到 \(models.count) 个模型，请从列表中选择"
        // 先保存 endpoint/key/model，但保持用户当前开关状态。
        SemanticJudge.Config.save(.init(baseURL: endpoint, model: judgeModel,
                                        apiKey: key, enabled: judgeOn))
    }

    private func saveJudge() {
        guard !judgeModel.isEmpty else {
            judgeState = "请先输入接口和密钥并从接口返回的模型列表中选择模型"
            return
        }
        let c = SemanticJudge.Config(baseURL: judgeBase, model: judgeModel,
                                     apiKey: judgeKey, enabled: judgeOn)
        SemanticJudge.Config.save(c)
        judgeState = judgeOn ? "已保存：\(judgeModel)" : "已保存（AI 判定未启用）"
    }

    private func testJudge() async {
        judgeTesting = true
        defer { judgeTesting = false }
        // 先把当前填的存下来再测，否则测的是旧配置
        SemanticJudge.Config.save(.init(baseURL: judgeBase, model: judgeModel,
                                        apiKey: judgeKey, enabled: judgeOn))
        // 用一组真实踩过坑的样本测：能不能把「别的作品」挑出来
        let sample = [
            SemanticJudge.FileItem(name: "仙逆 s1e01.mp4", sizeMB: 420, isVideo: true),
            SemanticJudge.FileItem(name: "仙逆 s1e02.mp4", sizeMB: 410, isVideo: true),
            SemanticJudge.FileItem(name: "仙逆剧场版：弑仙之战 (2026).mkv", sizeMB: 580, isVideo: true),
            SemanticJudge.FileItem(name: "1.mp4", sizeMB: 12, isVideo: true),
            SemanticJudge.FileItem(name: "2.mp4", sizeMB: 11, isVideo: true),
        ]
        let r = await SemanticJudge.classify(
            showName: "仙逆", year: "2023", kind: "tv",
            outerTitle: "仙逆 4K 国漫 年番 更新166集", files: sample, timeout: 60,
            bypassCooldown: true)
        if let r {
            let others = r.filter { $0.kind == .otherWork }.map(\.name)
            let targets = r.filter { $0.kind == .target }.count
            if others.isEmpty {
                judgeState = "✅ 接口通，但模型没认出样本里的别的作品（判出 \(targets) 个正片）"
            } else {
                judgeState = "✅ 接口通，能识别别的作品：\(others.joined(separator: "、"))"
            }
        } else {
            // 把具体原因说清楚：密钥错 / 模型名错 / 网络不通，三种情况提示不一样
            judgeState = "❌ 测试失败：" + (SemanticJudge.lastChatFailure ?? "接口不可用或返回格式不对（先确认接口地址能打开）")
        }
    }

    private var barkSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("推送通知（Bark）", systemImage: "bell.badge")
                .font(.system(size: 14, weight: .semibold))
            Text("定时巡检发现新集会推送一条「每日巡检」，写明哪部剧/电影更新了哪几集、多大、还缺哪些集。不填 Key 就只入库不推送。")
                .font(.caption).foregroundStyle(.secondary)

            if barkKeys.isEmpty {
                Text("还没有配置推送 Key")
                    .font(.caption).foregroundStyle(.tertiary)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(barkKeys) { k in
                        HStack(spacing: 8) {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(.green).font(.system(size: 11))
                            Text(maskedKey(k.key))
                                .font(.system(size: 12, design: .monospaced))
                                .textSelection(.enabled)
                            Spacer()
                            Button("测试") { testBark(k.key) }
                                .controlSize(.small)
                            Button(role: .destructive) {
                                TimedRename.saveBarkKeys(barkKeys.filter { $0.id != k.id })
                                barkKeys = TimedRename.loadBarkKeys()
                                barkNote = "已删除"
                            } label: { Image(systemName: "trash") }
                                .buttonStyle(.borderless)
                                .controlSize(.small)
                        }
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .textBackgroundColor)))
            }

            HStack(spacing: 8) {
                TextField("Bark Key 或 完整推送地址（https://api.day.app/xxxx）", text: $newBarkKey)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12, design: .monospaced))
                    .onSubmit { addBarkKey() }
                Button("添加 Key") { addBarkKey() }
                    .disabled(newBarkKey.trimmingCharacters(in: .whitespaces).isEmpty)
                Button("推送一条试试") { testBark(barkKeys.first?.key ?? newBarkKey) }
                    .disabled(barkKeys.isEmpty && newBarkKey.trimmingCharacters(in: .whitespaces).isEmpty)
            }

            if !barkNote.isEmpty {
                Text(barkNote).font(.caption2).foregroundStyle(.secondary)
            }

            Text("怎么拿 Key：App Store 装 Bark → 打开 App 首页的那串地址（形如 https://api.day.app/你的Key/）→ 复制最后那段，或整段地址直接粘进来。可以加多个。")
                .font(.caption2).foregroundStyle(.tertiary)
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.secondary.opacity(0.06)))
    }

    private func maskedKey(_ k: String) -> String {
        if k.count <= 10 { return k }
        return k.prefix(6) + "…" + k.suffix(4)
    }

    private func addBarkKey() {
        var v = newBarkKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !v.isEmpty else { return }
        // 允许整段地址：只留 token 部分也能用，但保留原样最稳
        if v.hasSuffix("/") { v = String(v.dropLast()) }
        guard !barkKeys.contains(where: { $0.key == v }) else {
            barkNote = "这个 Key 已经加过了"
            return
        }
        var list = TimedRename.loadBarkKeys()
        list.append(.init(key: v))
        TimedRename.saveBarkKeys(list)
        barkKeys = TimedRename.loadBarkKeys()
        newBarkKey = ""
        barkNote = "已保存，点「推送一条试试」验证"
    }

    private func testBark(_ key: String) {
        guard !key.isEmpty else { barkNote = "先填 Key"; return }
        let saved = TimedRename.loadBarkKeys()
        switch Bark.sendTest(to: key) {
        case .ok: barkNote = "已发送，看看手机有没有收到"
        case .queued: barkNote = "已排队发送（网络慢），几秒后没收到就是 Key 不对"
        case .badKey: barkNote = "这个 Key 格式不对"
        }
        TimedRename.saveBarkKeys(saved)
    }

    private var sitesSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("资源站", systemImage: "globe")
                .font(.system(size: 14, weight: .semibold))

            Text("搜索和自动追剧会并发查下面所有启用的站点，只收夸克链接，结果按链接去重。全部可增可删。")
                .font(.caption).foregroundStyle(.secondary)

            // 所有站点（默认写入的和自己加的完全一样，都能改、能删、能停用）
            ForEach(sites.customs) { c in
                HStack(spacing: 8) {
                    Toggle("", isOn: Binding(
                        get: { c.enabled },
                        set: { sites.setEnabled(id: c.id, $0) }
                    ))
                    .toggleStyle(.checkbox)
                    .labelsHidden()
                    Text(c.name).font(.system(size: 12, weight: .medium))
                    Text(c.template)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Button {
                        sites.remove(id: c.id)
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                }
            }

            HStack(spacing: 8) {
                TextField("站点名称，例如 我的盘搜", text: $newSiteName)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 170)
                TextField("接口模板，用 {kw} 占位：https://example.com/api/search?q={kw}", text: $newSiteTemplate)
                    .textFieldStyle(.roundedBorder)
                Button("添加资源站") {
                    if let err = sites.add(name: newSiteName, template: newSiteTemplate) {
                        siteError = err
                    } else {
                        newSiteName = ""
                        newSiteTemplate = ""
                        siteError = ""
                    }
                }
                .disabled(newSiteName.isEmpty || newSiteTemplate.isEmpty)
            }

            if !siteError.isEmpty {
                Text(siteError).font(.caption).foregroundStyle(.red)
            }

            Text("接口返回支持两种格式：{\"data\":{\"merged_by_type\":{网盘:[{url,password,note,datetime}]}}}，或 data 直接是数组（每项含 url/title）。没有写网盘类型时会从链接域名自动判断。")
                .font(.caption2).foregroundStyle(.tertiary)
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.secondary.opacity(0.06)))
    }

    // MARK: - 目录说明

    private var folderSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("转存目录结构", systemImage: "folder")
                .font(.system(size: 14, weight: .semibold))
            Text("自动巡检存资源直接放在挂载路径下的「剧集」「电影」两个文件夹里（动漫并入剧集，改名规则一样，不再多套一层）：")
                .font(.caption).foregroundStyle(.secondary)
            Text("「Infuse 改名」窗口里的根目录由你自己选（可多选），下一层文件夹就是剧名/片名。")
                .font(.caption2).foregroundStyle(.tertiary)

            VStack(alignment: .leading, spacing: 3) {
                Text("dav/kauke/（挂载路径）").font(.system(size: 12, design: .monospaced))
                Text("├── 你自己选的根目录/").font(.system(size: 12, design: .monospaced))
                Text("├── 剧集/").font(.system(size: 12, design: .monospaced))
                Text("│   └── 遮天 (2023)/  ← 剧名文件夹，里面直接是视频").font(.system(size: 12, design: .monospaced))
                Text("└── 电影/").font(.system(size: 12, design: .monospaced))
                Text("    └── 七宗罪 (1995)/  ← 片名文件夹，里面直接是视频").font(.system(size: 12, design: .monospaced))
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .textBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.secondary.opacity(0.15)))

            Text("目录名会自动去掉 {tmdb-xxx} 标记，保留年份。")
                .font(.caption2).foregroundStyle(.tertiary)
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.secondary.opacity(0.06)))
    }

    // MARK: - 扫码流程

    private func startQR() async {
        resetQR()
        errorText = ""
        polling = true
        phaseText = "正在获取登录二维码…"

        let session = URLSession(configuration: .ephemeral)
        do {
            let s = try await QuarkQRLogin.requestToken(session: session)
            self.session = s
            qrImage = Self.makeQR(s.qrContent)
            phaseText = "请用夸克 App 扫码，扫码后在手机上点确认"

            pollTask = Task {
                // 最多轮询 90 秒
                for _ in 0..<90 {
                    if Task.isCancelled { return }
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    if Task.isCancelled { return }
                    do {
                        let st = try await QuarkQRLogin.poll(token: s.token, session: session)
                        switch st {
                        case .waiting:
                            continue
                        case .expired:
                            await MainActor.run {
                                phaseText = "二维码已过期，点「重新生成」"
                                polling = false
                            }
                            return
                        case .confirmed(let ticket):
                            await MainActor.run { phaseText = "已确认，正在获取登录凭证…" }
                            let result = try await QuarkQRLogin.exchangeCookie(ticket: ticket, session: session)
                            await MainActor.run {
                                center.setQuark(cookie: result.cookie, uid: result.uid)
                                phaseText = "登录成功"
                                polling = false
                                self.session = nil
                                qrImage = nil
                            }
                            return
                        }
                    } catch {
                        await MainActor.run {
                            errorText = error.localizedDescription
                            polling = false
                        }
                        return
                    }
                }
                await MainActor.run {
                    phaseText = "超时了，点「重新生成」再试"
                    polling = false
                }
            }
        } catch {
            errorText = error.localizedDescription
            phaseText = ""
            polling = false
        }
    }

    private func resetQR() {
        pollTask?.cancel()
        pollTask = nil
        session = nil
        qrImage = nil
        phaseText = ""
        polling = false
    }

    /// 用 CoreImage 生成二维码位图。
    private static func makeQR(_ content: String) -> NSImage? {
        guard let data = content.data(using: .utf8) else { return nil }
        let filter = CIFilter.qrCodeGenerator()
        filter.message = data
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        let ctx = CIContext()
        guard let cg = ctx.createCGImage(scaled, from: scaled.extent) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: 180, height: 180))
    }
}
