# xshell_for_mac

Apple Silicon Mac 的原生 SSH 运维终端项目。本项目不是 NetSarang 官方产品。

## 当前交付：0.0.1 连接原型源码

**已有原生应用源代码，尚未在 macOS 编译或完成 JumpServer 实机验证；不是五项功能齐全的首版。**

本轮包含连接表单、SwiftTerm 终端接入、PTY / OpenSSH、手动密码/私钥/交互认证路径、独立连接窗口入口，以及本地构建脚本。窗口支持的实际交互效果仍待 Mac 验证。

尚未实现：ZMODEM rz/sz、拖拽上传、保存/分组管理连接、多标签和持久化快捷命令。请不要在此原型中测试文件传输，不要用于生产变更。

完整首版仍必须包含 JumpServer、同会话 rz/sz、多机器管理、多标签及独立窗口、快速命令。原来的详细规格保留在仓库 `docs/V1_SPEC.md`；原型交付不缩减该范围。

## 在 Mac 构建并启动

用户已报告通过检查的环境：macOS 27.0、arm64、Xcode 27.0 (27A266a)、SDK 27.0、Swift 6.4。之前 Swift 默认目标 28.0 与系统版本的差异在切换 Xcode 后不再出现。

在源码根目录执行：

```bash
bash scripts/build-and-run.sh
```

此命令不是只读检查：首次执行会从 GitHub 下载 Swift 包及运行依赖构建插件，运行测试、编译应用，在本项目 `build/` 下创建临时构建目录和本地 ad-hoc 签名的 `.app`，然后尝试打开。它不安装 Homebrew、不使用 sudo、不修改 SSH 配置、不自动连接服务器，也不会改动 `/Applications` 中的应用。

只构建而不打开：

```bash
bash scripts/build-and-run.sh --build-only
```

无需手动建立 Xcode 工程；当前使用 Swift Package Manager。`Package.swift` 可供 Xcode 打开浏览，首轮以脚本构建为准。编译日志位于 `build/build.log`。

## 连接测试

填写堡垒机的 SSH 地址、实际 SSH 端口和用户名，点击连接；密码和验证码在终端里手动输入。首次主机密钥确认也在终端里处理。通过 JumpServer 菜单进入授权测试资产后，先测试 `whoami`、`hostname`、`pwd` 等只读命令。

按 `⌘N` 新建独立窗口。独立窗口不是标签页，也不代表已实现完整多机器管理。

原型忽略用户和系统的 SSH config（`-F /dev/null`）；目前需填写实际地址，不能使用依赖 SSH config 的 Host 别名、ProxyCommand 或其他自定义配置。读取标准 known_hosts 和选定私钥由本机 OpenSSH 完成；主机密钥变化不会被静默忽略。密码不会保存到工程、配置文件或应用日志。

## 验证状态

- 已执行：Linux / Swift 6.2.1 下 16 项 SessionCore 单元测试，全部通过。
- 已执行：GUI Swift 源文件语法解析、Bash 语法检查、Info.plist 解析、非 Mac 构建退出保护测试。
- 未执行：macOS GUI 编译、链接、签名、启动、SSH/JumpServer 连接与窗口交互测试。
- 未执行：ZMODEM 传输测试；该模块还没有实现。

Linux 仅用于不依赖 AppKit 的单元测试，不是新增的应用支持平台。语法解析不等于 GUI 类型检查或 macOS 编译通过。

详细操作、限制及验收记录见 [原型说明](docs/PROTOTYPE.md)。依赖信息见 [第三方说明](THIRD_PARTY.md)。

默认集成分支为 `main`；原型在独立功能分支验证，未通过 Mac 验收前不合并。不提交真实服务器清单、密码、私钥或终端截图中的生产数据。
