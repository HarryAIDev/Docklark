# 0.0.1 连接原型与验收记录

日期：2026-10-12。此文件描述源码状态，不构成可运行性或兼容性认证。

## 已确认的基线

用户提供的只读检查：macOS 27.0 / arm64，完整 Xcode 27.0 (27A266a)，SDK 27.0，Swift 6.4，默认 target arm64-apple-macosx27.0.0。基础检查通过，不需要继续重复环境安装。
用户确认：Windows Xshell 经其 JumpServer 进入目标资产后，`rz -E` 和 `sz` 已能正常使用。它是后续客户端传输测试的对照基线，不等于 Mac 原型已经支持传输。

## 本次实现范围

- AppKit 原生应用入口、连接表单和终端容器；默认没有任何真实服务器配置。
- 自定义入口地址、SSH 端口、用户名，选择本机私钥或在 PTY 里进行密码/交互认证。
- 一个 SSHSession 对应一个 OpenSSH 子进程和一个稳定 SessionID。
- `⌘N` 新建独立连接窗口，窗口菜单切换，关闭和退出时确认断开。
- 保留原始字节回调，后续在绘制前接入 ZMODEM；本次没有协议检测器或传输实现。
- 禁止终端拖拽文件，避免把粘贴本机路径冒充上传。
- 拒绝远端 OSC 52 / Kitty clipboard 的读写请求，不自动打开远端链接。
- 不持久化密码、验证码或输入输出日志；不读取用户 SSH config。

这不是完整首版；会话保存/分组/搜索、多标签、快捷命令及 rz/sz 全部仍在后续范围内。

## 构建

执行 `bash scripts/build-and-run.sh`。需要 Mac 能访问 GitHub 以解析 Swift 包。不要关闭 TLS 校验来绕过下载失败。
脚本运行测试、构建 arm64 debug 程序，创建 `build/stage.XXXXXX/XShellMac.app`，本地 ad-hoc 签名后打开。构建日志为 `build/build.log`。不覆盖已有应用；每次成功构建保留一个独立 stage 目录。

当前使用 SwiftPM，不需要 npm、pnpm、Homebrew、CocoaPods 或手动配置 Xcode 工程。将来正式发布的 Developer ID 签名、公证与安装包不在这次交付内。

应用暂定部署目标 27.0，仅针对本次已确认的用户环境；未来降低部署目标需要另行验证，不代表更早的 M 系列 Mac 不可能支持。

第一轮 Mac 解析包后会生成 `Package.resolved`。目前只固定 SwiftTerm 直接依赖的提交；间接依赖尚未在本执行环境解析锁定。请保留该文件供后续检查与提交，不要把“固定一个提交”理解为整个依赖图均已锁定。

## 手动测试顺序（待用户执行）

1. 脚本是否成功编译、生成 `.app` 并打开窗口。失败时先提供 `build/build.log` 末尾错误；无需发送密码或私钥。
2. 填写与 Windows Xshell 相同的 JumpServer SSH 入口。端口填 SSH 端口，不是 Web 管理页面端口。
3. 首次主机密钥提示需按运维流程核对；用户名/密码/MFA 只在自己的 Mac 输入。不要把凭据发进对话或仓库。
4. 登录后是否能看到资产菜单、搜索并进入授权测试资产。输入 `whoami`、`hostname`、`pwd` 确认实际落点。
5. 使用 `top`、`less`、中文输入、方向键、Tab、Ctrl+C；检查 Cmd+C/Cmd+V 和窗口缩放。
6. `⌘N` 打开第二窗口，分别操作，确认输入不串线，关闭其中一个不影响另一个。
7. 从目标主机 `exit` 返回 JumpServer 菜单，再退出入口；确认界面显示退出状态，重新连接可用。
8. 断开连接、关闭窗口和退出应用时，检查本应用创建的 SSH 进程被回收。

**不要在该原型中运行 rz/sz 或拖拽上传。** 当前没有 ZMODEM，执行这些命令可能让远端等待协议握手。发生时先 Ctrl+C 中断，无法恢复则使用本应用“断开”并重新连接。

## 安全与已知限制

- status 显示进程/退出情况，不根据菜单文本猜测登录成功或最终资产身份。
- 默认不自动连接，不自动执行服务器命令，不发起 JumpServer 管理员 API 请求。
- 启动 SSH 使用独立参数，不使用 `sh -c`；关闭 forwarding、连接复用和 SSH 转义字符，保留 host-key 确认。
- `-F /dev/null` 故意隔离 SSH config；使用自定义 ProxyCommand / Host 配置的连接暂不支持。JumpServer 交互入口不等同于 ProxyJump。
- 本原型允许用户主动粘贴；多行粘贴的产品级确认策略、快捷命令发送保护和 ZMODEM 输入隔离尚待后续实现。只在授权测试资产使用。
- 没有自动恢复远端工作现场，不保存窗口配置，也没有无损拆分标签到窗口功能。
- SwiftTerm 使用 v1.99.0 的固定提交；上游将它描述为 2.0 前预览，不把它描述为稳定 2.0。接口与兼容性需要真机验证。
- AppKit、SwiftTerm、PTY 和 macOS 运行时不能通过 Linux 的核心测试来验证。

## 已执行测试记录

| 检查 | 执行环境 | 结果 |
| --- | --- | --- |
| SessionCore 单元测试 | Linux x86_64，Swift 6.2.1 | 16 项，0 失败 |
| GUI 源文件语法解析 | 同上，swiftc -frontend -parse | 通过；不是 AppKit 类型检查 |
| 两个 Bash 脚本语法 | Linux，bash -n | 通过 |
| Info.plist XML / 必需字段 | Python plistlib | 通过；不是 macOS plutil |
| 非 Mac 构建保护 | Linux，调用构建脚本 | 返回 2，未执行构建 |
| macOS GUI 构建/启动 | 尚无执行结果 | 待验收 |
| JumpServer 连接/退出/多窗口 | 尚无执行结果 | 待验收 |
| ZMODEM | 尚未实现 | 未测试 |
