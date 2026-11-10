# 仓库贡献指南（Repository Guidelines）

## 项目结构与模块职责

Docklark 是面向 Apple Silicon 的原生 SSH 工作台，Swift 包和可执行目标统一命名为 `Docklark`。

- `Sources/Docklark/`：AppKit 窗口、终端集成、SSH 会话、本地加密凭据库。
- `Sources/SessionCore/`：可移植的连接与快捷命令配置、认证策略、SSH 配置及 ZMODEM 逻辑；保持独立，不依赖 AppKit。
- `Sources/CSafeFiles/`：文件安全操作与认证校验的 C 辅助代码；`Sources/ZModemProbe/`：互操作测试程序。
- `Tests/SessionCoreTests/`、`Tests/DocklarkTests/`：核心模块与 macOS 专用测试。
- `Resources/`：图标、应用元数据和 DMG 布局；`scripts/`：构建与测试脚本；`docs/`：设计说明与验收清单。

## 构建、测试与本地运行

原生开发要求 macOS 27+、Apple Silicon、完整 Xcode 27，以及兼容 Swift 6.2 的工具链。

- `bash scripts/check-environment.sh`：只读检查当前工具链，不修改系统设置。
- `xcrun swift build --arch arm64 --product Docklark`：编译开发版本。
- `xcrun swift test --arch arm64`：运行核心模块与 AppKit 的 XCTest 测试。
- `bash scripts/build-and-run.sh --build-only`：测试、Release 编译、本地签名，并将 DMG 输出至 `dist/`。
- `bash scripts/build-and-run.sh --run-app`：完成同一打包流程后，在前台运行临时应用。
- `bash scripts/test-version.sh`、`bash scripts/test-build-cleanup.sh`：分别验证版本规则与构建副本清理保护。

打包要求完整 Git 历史，且源码、资源和构建脚本等构建输入已提交。不带参数的构建脚本会打开安装镜像；日志位于 `build/build.log`。普通修改无需手动递增 `VERSION`。

## 编码风格与命名

Swift/C 使用四空格缩进；类型采用 `UpperCamelCase`，Swift 成员采用 `lowerCamelCase`。Shell 脚本沿用所在文件风格。AppKit 状态置于 `@MainActor`，遵守 Swift 6 并发检查，保持现有中文界面用语。仓库未配置统一格式化或 lint 工具，避免无关重排。

## 测试要求

使用 XCTest，测试类命名为 `FeatureTests`，文件为 `FeatureTests.swift`，方法以 `test` 开头并描述行为。行为修改应补充针对性回归用例；目前没有强制覆盖率数值。Linux 下的 `swift test` 仅验证可移植代码。修改 ZMODEM 时，应使用已构建的 `ZModemProbe` 和独立 `lrzsz` 对端运行 `scripts/test-zmodem-interop.py`。自动化结果与真实 SSH、界面操作的人工验收必须分别记录。

## 提交与拉取请求

提交标题简洁描述动作；历史提交同时使用中文摘要及 `feat:`、`fix:`、`test:`、`docs:`、`chore:` 前缀。拉取请求以 `main` 为目标，说明行为变化、关联问题、已完成验证和待验证事项；界面修改附截图。

## 每次修改后的交付摘要

每轮代码修改完成后，最终回复必须附上可直接复制为 Git 提交说明的中文摘要，无需用户再次提醒。脚本、配置和文档修改同样适用。

- 使用独立的 `text` 代码块：首行写简洁提交标题，空行后用条目说明主要改动及目的。
- 只总结本轮实际修改，不将工作区已有的无关改动归入本轮摘要。
- 如实说明验证结果；未运行的测试或待人工验收项需明确标注，不把静态检查等同于运行通过。

格式示例，内容须按实际修改填写：

```text
docs: 将仓库指南改为中文并规范修改摘要

- 将贡献指南改为中文，保留项目结构、构建与测试说明
- 要求每轮修改后提供可直接复制的中文提交摘要
- 验证：文档空白检查通过；仅修改文档，未运行构建和测试
```

## 安全与兼容性

运行时密码、私钥、私钥口令和 AI 凭据统一存储在 Docklark 本地主密码加密库中，不写入明文 JSON、命令行参数、环境变量或日志。当前版本已移除 macOS 钥匙串后端与迁移、清理入口，禁止重新引入钥匙串读写、探测、回退或同步。已迁移加密库保持兼容；未迁移用户使用 0.2.134 迁移版或完整加密备份，不覆盖旧数据。用户主动导出时允许生成口令保护的加密备份；明文载荷只在内存中处理，不生成明文备份或缓存，不保存主密码或备份口令。专用 SSH agent 只通过内存管道接收私钥，锁屏、休眠和退出时清理。用户明确选择单独导出私钥时须说明文件保护状态及独立私钥口令，不能将自动生成的口令丢失。保留 SSH 主机指纹确认、现有 Bundle ID，以及旧数据的安全迁移：标准目录为 `~/Library/Application Support/Docklark/`，启动时从 `XShellMac/` 复制、校验并原子启用，旧目录只作备份；禁止覆盖冲突目录或静默丢弃损坏配置。禁止提交凭据或生成的构建产物。
