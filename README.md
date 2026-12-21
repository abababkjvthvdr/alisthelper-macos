# AListHelper for macOS

<div align="center">

**一个运行在 macOS 上的 OpenList / AList 桌面增强外壳**

把网盘挂载、Infuse 智能改名、全网搜剧追剧、定时巡检与推送整合进一个原生 SwiftUI 应用。

[![macOS](https://img.shields.io/badge/macOS-14%2B-blue?logo=apple)](https://www.apple.com/macos/)
[![Swift](https://img.shields.io/badge/Swift-5.9-orange?logo=swift)](https://swift.org)
[![License](https://img.shields.io/badge/license-MIT-green)](LICENSE)

</div>

---

## 界面预览

> 下图为根据界面源码绘制的示意图（非真实运行截图）。

| 资源中心 · 推荐 | 搜剧 · 追更 |
| :---: | :---: |
| ![资源中心推荐页](docs/interface-recommend.svg) | ![搜剧追更页](docs/interface-watch.svg) |

---

## 这是什么

AListHelper 是 OpenList / AList 网盘服务的一个 **macOS 桌面外壳**。它本身并不重写网盘内核，而是在内核外面包了一层原生界面与自动化能力，让"挂载网盘 → 搜资源 → 转存 → 改名 → 推送通知"这条链路可以在一个 App 里完成。

本项目是 **macOS 版本（v1.1.16）的外壳层源码**：负责启动内核、注入工具栏，以及「资源中心 / 搜剧追剧 / Infuse 改名 / 设置」等全部 SwiftUI 界面。内核本体（OpenList 服务端）为上游二进制，不在本仓库中。

## 功能特性

### 资源中心
- **推荐榜单**：国内（爱奇艺 / 优酷 / 腾讯视频 / bilibili）与海外（HBO Max / Prime Video / Hulu / Paramount+ / Peacock / Crunchyroll / Viki）两大类，各分电影 / 剧集 / 动漫。
- **智能排序**：热度 / 评分 / 更新时间 / 上映时间，每个小类各自记住自己的排序；国内动漫自动过滤儿童向内容。
- **TMDB 元数据**：海报、年份、类型、评分、剧情简介、演员 / 导演，集数核对（集号超过总集数自动降级到备选链接）。
- **两种收片方式**：点海报右上角「＋追踪」一键收下并转存最新一集；或点海报看详情，选「自己选版本」手动挑资源。

### 搜剧 + 自动追剧
- 顶部搜索框回车即搜资源站，直接带出搜索结果。
- 推荐区按 TMDB 集数核对，备选区收录标题对不上或集号可疑的分享。
- 一键转存到「剧集/剧名 (年份)」或「电影/剧名 (年份)」，按 Quark 网盘目录组织。

### 定时巡检 + 推送
- 自定义任意多个时间点，自动对所有启用中的追更跑一遍：搜资源 → 失效链接自动换新的 → 最多试 5 条 → 回读网盘按真实新增文件计算。
- 错过时间点（App 未启动）下次启动 90 秒后自动补跑。
- Bark 推送汇总新增集数与体积。

### Infuse 智能改名
- 剧名自动取挂载路径下的剧名层，清理资源站尾巴（季数 / 分辨率 / 字幕 / 语言等）。
- 子文件夹识别为「第几季」，视频改名为 `剧名 s01e01.mkv`，字幕同步改成同集名。
- 支持定时改名，开关状态持久化，取消后不会自动重启。

### 其他
- 夸克网盘扫码 / Cookie 登录、WebDAV、内核切换。
- 已保存链接管理、资源站自定义（模板 `{kw}` 占位、结果按链接去重）。

## 快速开始

环境要求：macOS 14+、Xcode 命令行工具（`xcode-select -p` 有输出即可）。

```bash
cd AListHelper-source
./build_app.sh                      # 使用包内 TemplateResources 构建
# 或：./build_app.sh <模板App> <输出路径>   # 指定外部内核资源
```

产物默认输出到上一级目录 `AListHelper-fixed.app`。构建脚本会独立编译 Swift 源码、复制内核资源、套用修复版 dylib、ad-hoc 重签名，产出完整可运行的 `.app`。

> 说明：本仓库为自包含外壳源码，内核二进制（`core.tar.xz` / `AListCore.app`）与注入库 `InfuseToolbar.dylib` 属于上游项目，仅以二进制形式随包提供，其源码不包含在此处。

## 项目结构

```
.
├── Package.swift                 # SwiftPM 工程（macOS 14+，单可执行 target）
├── Sources/AListHelper/          # 36 个 Swift 文件，全部界面与业务逻辑
├── Tools/                        # 辅助预览工具
├── USAGE-搜剧追剧.md              # 功能使用说明
├── build_app.sh                  # 一键构建脚本（自包含）
└── docs/                         # 界面示意图
```

## 使用说明

完整的搜剧 / 追剧 / 设置 / 常见问题说明见 [USAGE-搜剧追剧.md](USAGE-搜剧追剧.md)。

## 免责声明

本项目为技术学习与个人使用而整理。网盘转存、资源站检索等功能请遵守当地法律法规与对应平台的服务条款；TMDB 等第三方数据源的使用须遵循其 API 规范。作者不对使用本项目产生的任何后果负责。

## License

MIT
