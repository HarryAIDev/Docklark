# 第三方依赖与构建说明

原型不内置第三方二进制或字体文件。Swift Package Manager 在用户本地解析并构建依赖。

## SwiftTerm

- 上游：https://github.com/migueldeicaza/SwiftTerm
- 固定提交：`2dad6a1e516f755bed77cf9bbd09455062f54758`
- 对应标签：`v1.99.0`，上游发布标题为 “Preview before 2.0.”
- 许可：MIT，具体以该提交的上游 LICENSE 为准。
- 使用目的：终端模拟、AppKit TerminalView、LocalProcess / PTY。不是 ZMODEM 实现。
- 主程序直接实现 TerminalViewDelegate，不采用默认会读写剪贴板的 LocalProcessTerminalView。

构建脚本将已下载依赖根目录里的 LICENSE / COPYING / NOTICE 文件收集到本地 app 的 ThirdPartyNotices 目录。本源码包不复制第三方实现。正式再分发前需要进一步核对完整依赖图、实际链接产物和许可义务。

上游 Package.swift 还声明 swift-argument-parser、swift-docc-plugin、swift-png 等包；不把“被解析下载”与“实际链接进 Mac 程序”混为一谈。间接版本以首次 Mac 解析生成的 Package.resolved 为准，后续审查并提交锁定文件。

## 系统组件

使用目标 Mac 自带的 `/usr/bin/ssh` 和 Apple 框架，不把它们复制到源码包或单独打包。

项目自身的对外分发许可尚未确定；本文件不是为整个项目擅自选定开源许可。
