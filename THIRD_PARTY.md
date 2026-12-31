# 第三方依赖与构建说明

本仓库不内置第三方预编译终端或传输二进制，也不包含字体文件。SwiftTerm 的固定源码保存在 Vendor/SwiftTerm；其余依赖由 Swift Package Manager 依据 Package.swift / Package.resolved 在本机下载并构建。

## SwiftTerm

- 上游：https://github.com/migueldeicaza/SwiftTerm
- 固定提交：`2dad6a1e516f755bed77cf9bbd09455062f54758`
- 对应标签：`v1.99.0`，上游发布标题为 “Preview before 2.0.”，不将其称为稳定 2.0。
- 许可：MIT，具体以该提交的上游 LICENSE 为准。
- 使用目的：终端模拟、AppKit TerminalView、LocalProcess / PTY；不是 ZMODEM 实现。
- 本地修改：增加独立搜索结果快照和双层搜索着色，修复宽字符跨行检索、普通缓冲区宽度重排及光标映射；保留鼠标选区。来源、改动范围与更新方式见 `Vendor/SwiftTerm/DOCKLARK_PATCHES.md`。
- 主程序自己实现 TerminalViewDelegate，拒绝远端剪贴板读写及自动打开链接；用户主动复制粘贴与远端协议请求分别处理。

SwiftTerm 使用本地固定源码，因此不再占用远端依赖锁条目。`Package.resolved` 保留解析图中的 h 1.0.1、swift-argument-parser 1.8.2、swift-png 4.5.1。锁定文件记录完整提交；解析下载不代表每一个包都链接进 macOS 应用。

构建脚本将实际下载及 Vendor 中依赖根目录的 LICENSE / COPYING / NOTICE 收集到本地 app 的 ThirdPartyNotices。同名依赖优先采用 Vendor，忽略缓存中的旧副本；打包副本统一使用 0644 权限，不修改依赖源文件。正式再分发前仍需核对完整依赖图、链接产物、供应链更新和对应许可义务。依赖更新是后续维护工作，不在未测试时自动追踪上游 main。

## ZMODEM

`ZModemCodec.swift` / `ZModemTransfer.swift` 是本仓库的 Swift 协议模块；文件安全操作通过 `CSafeFiles` 接口实现。它不调用、静态链接或随应用打包 lrzsz，也不需要用户在 Mac 上安装 lrzsz、Node.js 或额外的传输插件。

协议参考包含 lrzsz 仓库中的 ZMODEM 文档及 zmodemjs 的公开协议行为。仓库没有引入这两个项目的实现源文件。最初规格中的“优先评估现成组件”在本次落地为独立 Swift 模块，并以实际外部工具互通测试检验，不能仅凭自发自收就认定兼容。

CI 中的 Ubuntu lrzsz 包是独立测试对端；只安装在临时测试环境中，不作为产品依赖或发布产物。其测试版本与边界记录在 docs/TEST_REPORT.md。

## 系统组件与项目许可

使用目标 Mac 自带的 `/usr/bin/ssh` 与 Apple 框架，不把它们复制进仓库或单独打包。构建脚本使用本地 ad-hoc 签名，并不代表完成 Developer ID 公证。

Docklark 自研代码采用 [MIT License](LICENSE)，允许免费商用、修改、闭源分发和销售。请保留版权和许可声明。本文件列出的第三方组件与素材沿用各自的许可条款。

## DMG Finder 布局生成器（仅开发工具）

固定布局数据由 `ds-store 1.3.3` / `mac-alias 2.2.3` 生成并读回验证；这些 MIT 项目不作为应用运行时或普通构建依赖打包。重现脚本：`scripts/dev/make-dmg-layout.py`，元数据：`Resources/DMG/layout.json`。普通构建只使用 macOS 系统工具解压模板、制作镜像。

## Docklark 官网品牌资源

应用图标复用同一用户的 `13361663234/Docklark_site` 仓库，固定提交 `16cb495528dc738750bc9b6ca36eefc334af97e2` 的 `src/components.ts` 和 `scripts/favicons.ts`。保留原始路径与颜色，不引入第三方图标或字体。详见 `Resources/Brand/README.md`。构建仅调用 Apple 随 Xcode 提供的图标工具，不在运行时下载资源。

## 终端配色数据

新增 Nord、Dracula、Solarized Dark/Light 和 Tokyo Night Night/Day，仅包含 RGB 配色数据，不引入上游可执行代码或字体。来源为 nordtheme/iterm2、dracula/iterm、altercation/solarized、folke/tokyonight.nvim；上游许可全文保存在 `Sources/SessionCore/Resources/ThemeLicenses.txt`，随 SessionCore 资源包和应用 ThirdPartyNotices 一同分发。Tokyo Night 使用 Apache-2.0，其余方案使用对应上游 MIT 许可。

## AI 供应商与 Agent 品牌图标

使用 LobeHub `@lobehub/icons-static-png` 2.6.0 中的品牌 PNG，按深浅主题分别随应用打包，不在运行时下载。来源与 MIT 许可全文保存在 `Sources/SessionCore/Resources/AIProviderIcons/ProviderIconSources.json`、`ProviderIconLicenses.txt`，并复制到应用 ThirdPartyNotices。品牌标志用于识别所连接服务，不表示服务商背书。

Codex 集成调用用户本机的独立官方 CLI，并依据公开的 app-server 协议实现 Swift 客户端；不复制或随应用分发 Codex、Netcatty 的实现代码。
