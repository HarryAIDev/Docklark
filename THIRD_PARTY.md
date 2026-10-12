# 第三方依赖与构建说明

本仓库不内置第三方预编译终端或传输二进制，也不包含字体文件。Swift Package Manager 依据 Package.swift / Package.resolved 在本机下载并构建所需依赖。

## SwiftTerm

- 上游：https://github.com/migueldeicaza/SwiftTerm
- 固定提交：`2dad6a1e516f755bed77cf9bbd09455062f54758`
- 对应标签：`v1.99.0`，上游发布标题为 “Preview before 2.0.”，不将其称为稳定 2.0。
- 许可：MIT，具体以该提交的上游 LICENSE 为准。
- 使用目的：终端模拟、AppKit TerminalView、LocalProcess / PTY；不是 ZMODEM 实现。
- 主程序自己实现 TerminalViewDelegate，拒绝远端剪贴板读写及自动打开链接；用户主动复制粘贴与远端协议请求分别处理。

已将成功的 Xcode 27 CI 构建所生成的 `Package.resolved` 提交：SwiftTerm 固定提交，以及解析图中的 h 1.0.1、swift-argument-parser 1.8.2、swift-png 4.5.1。锁定文件记录完整提交；解析下载不代表每一个包都链接进 macOS 应用。

构建脚本将实际下载的依赖根目录中 LICENSE / COPYING / NOTICE 收集到本地 app 的 ThirdPartyNotices。正式再分发前仍需核对完整依赖图、链接产物、供应链更新和对应许可义务。依赖更新是后续维护工作，不在未测试时自动追踪上游 main。

## ZMODEM

`ZModemCodec.swift` / `ZModemTransfer.swift` 是本仓库的 Swift 协议模块；文件安全操作通过 `CSafeFiles` 接口实现。它不调用、静态链接或随应用打包 lrzsz，也不需要用户在 Mac 上安装 lrzsz、Node.js 或额外的传输插件。

协议参考包含 lrzsz 仓库中的 ZMODEM 文档及 zmodemjs 的公开协议行为。仓库没有引入这两个项目的实现源文件。最初规格中的“优先评估现成组件”在本次落地为独立 Swift 模块，并以实际外部工具互通测试检验，不能仅凭自发自收就认定兼容。

CI 中的 Ubuntu lrzsz 包是独立测试对端；只安装在临时测试环境中，不作为产品依赖或发布产物。其测试版本与边界记录在 docs/TEST_REPORT.md。

## 系统组件与项目许可

使用目标 Mac 自带的 `/usr/bin/ssh` 与 Apple 框架，不把它们复制进仓库或单独打包。构建脚本使用本地 ad-hoc 签名，并不代表完成 Developer ID 公证。

项目自身的对外分发许可尚未确定；本文件不擅自为整个项目选择开源许可。
