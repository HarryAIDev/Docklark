# 0.1.0 联合验收版：已执行检查

日期：2026-10-12。结果基于 GitHub Actions 实际作业和下载检查的构建日志，不把实现状态等同于用户实机验收。

## 最终源码基线

- 已验证源码提交：`7b8b5f10922436a18a100eca606892210b302c4f`。
- Actions 工作流：Native macOS build and core tests。
- 成功运行：https://github.com/13361663234/xshell_for_mac/actions/runs/38230719035
- mac 作业：`114749228436`，completed / success。
- interop 作业：`114749227914`，completed / success。
- `native-build-evidence` 工件：`11738706522`；包含原始构建日志、离线界面缓存和 Package.resolved。工件有保留期限，以 workflow 配置为准。

发布到 main 时，应用源码、测试、Package.swift / Package.resolved、构建脚本与上述已验证提交一致；验收说明提交仅修改文档与本地锁定文件备份的忽略规则。

前序整合提交 `f16ff381b78640e2e0c6e03aa993b82b7e129085` 的运行 https://github.com/13361663234/xshell_for_mac/actions/runs/38229917717 也成功。最终修复了原生标签栏被拉散的问题，以及配置能保存却因大于读取上限而在重启后无法加载的问题；两项均增加回归测试。

## 原生 Mac 检查

构建日志显示 Xcode 27.0 / Build 27A266a。脚本指定 arm64、部署目标 macOS 27.0，并在原生 macOS runner 执行：

| 检查 | 结果 |
| --- | --- |
| SessionCoreTests | 43 项通过，0 失败：原 16 项 SSH 参数测试、26 项批量功能测试、1 项配置大小回归测试 |
| XShellMacTests | 4 项通过，0 失败：3 项离线 AppKit 测试、1 项横向标签布局/溢出回归测试 |
| Release 构建 | 成功，实际编译并链接 AppKit / SwiftTerm 应用，不是 Linux 语法解析 |
| Info.plist | plutil 检查通过 |
| 开发签名 | codesign ad-hoc 签名及 --verify --strict 通过 |
| 二进制架构 | file 输出 Mach-O 64-bit executable arm64 |
| 依赖锁定 | 最终工件的 Package.resolved 与已提交锁定内容一致 |

原生总计 **47 项 XCTest**。日志中 Swift Testing 随后输出的“0 tests”是另一个未使用的测试框架，不抵消前面的 XCTest 结果。Linux 会重复执行可移植的 43 项核心测试，不把跨平台重复运行累加成独立用例数量。

AppKit 测试实际创建原生窗口、管理器和离线会话对象，检查三个标签切换后保留同一终端对象、窗口对象隔离、关闭离线标签不移除其他对象、管理搜索及配置回读、标签紧凑排列与溢出可滚动。测试连接使用 example.invalid 且 `startImmediately: false`，不启动 SSH。

界面缓存用于检查原生区域排列；缓存含透明区域，不完整捕获 Metal 合成终端层。它不是生产连接截图，也不作为全部字体、终端绘制或输入法表现的证明。标签空隙问题在几何回归测试及缓存复查中已修正。

## 独立 lrzsz 互通

Linux 工作流使用 Swift 6.2.1 容器、Ubuntu 的独立 lrzsz 工具和本仓库 ZModemProbe，通过本机字节通道测试协议核心；不是仅让本项目自身收发端互测，也没有连接用户服务器。

| 检查 | 结果 |
| --- | --- |
| 上传批次 | 5 个文件：空文件、二进制、UTF-8 中文与空格名、多数据窗口；SHA-256 一致 |
| 下载批次 | 同类 5 个文件；SHA-256 一致 |
| 100 MiB 上传 | 成功，SHA-256 一致 |
| 100 MiB 下载 | 成功，SHA-256 一致 |
| 远端 rz -E 重名保护 | 原同名文件保留，新文件不静默覆盖 |
| 本地下载重名保护 | 原文件保留，完整新文件安全改名 |

作业运行 `swift test`、Release `ZModemProbe` 和 `INTEROP_LARGE_MIB=100 python3 scripts/test-zmodem-interop.py`；任何断言失败会令作业失败。前序运行日志记录了 CI lrzsz 包版本 0.12.21-10。lrzsz 仅用作测试对端，不随 Mac 应用分发，不由用户构建脚本安装。

## 已覆盖的安全与回归点

核心测试涵盖协议 CRC 金向量、不同帧格式、任意字节切分、误识别时普通数据回放、空/二进制/多文件、路径穿越拒绝、符号链接拒绝、下载完整性与取消清理、ZCOMMAND 拒绝、超时失败关闭、配置重复 ID/版本检查、损坏配置保护、应用副本文件锁、命令模式与危险标记持久化、禁止“不回车模式”含换行或隐藏控制字符。新增测试证明超大配置保存失败时原始文件仍可读。

产品策略：取消、协议错误或超时会停止并断开对应 SSH 会话，不尝试把残留协议数据交给 shell。成功传输恢复原会话交互。此策略不等于已验证所有网络异常或无损恢复。

## 必须由用户统一验收的部分

- 当前整合版本在用户实际 JumpServer 版本/认证方式/上传下载策略下的全链路行为。
- 拖入文件、弹出文件/目录选择、进度显示、取消、错误后的重连；不能把协议核心测试当成这些真实交互已通过。
- 多个真实 SSH 连接下的焦点切换、关闭互不影响、传输时输入隔离、网络波动和睡眠唤醒。
- 用户实际的中文输入法、Karabiner 键位、vim/tmux 等工作场景和长时间资源占用。
- 当时客户端 512 MiB 单文件/2 GiB 批次的完整边界负载尚未实测，服务端可能有更严格限制。当时已执行独立大文件测试为 100 MiB，不以配置上限冒充已实测最大值。2026-10-15 的新边界及后续结果见本文对应记录。
- Developer ID 正式签名、公证、公开发布与跨 macOS 版本支持不在本次已通过范围。

0.0.1 基础直连和 JumpServer-to-asset 的用户确认保留在 PROTOTYPE.md；不把历史确认套用于尚未在用户服务器验证的新传输模块。统一操作清单见 V1_ACCEPTANCE.md。

## 2026-10-13：查找增强与标签拖拽分屏（本地增量验证）

以下结果针对本轮工作区代码，不沿用上文历史 CI 结论。环境为 Apple Silicon、macOS 27、Xcode 27 / Swift 6.4。

| 检查 | 结果 |
| --- | --- |
| `xcrun swift test --arch arm64` | 110 项 XCTest 通过：SessionCore 68 项、XShellMac 42 项；0 失败 |
| Debug / Release `XShellMac` 构建 | 均成功；最终构建无新增编译警告 |
| `bash scripts/test-version.sh` | 通过，包含未提交 Vendor 源码拒绝打包的回归 |
| `bash scripts/test-build-cleanup.sh` | 通过，保留运行中副本和非生成目录的保护 |
| `git diff --check` | 通过 |
| 原生离线窗口交互 | 已检查输入不自动定位、回车定位、全部/当前匹配两种颜色、整个窗口检索计数、关闭保留高亮、标签绿色圆点、左右及嵌套上下分屏、分隔线调整、中央合并与空组收起、拖出独立窗口、浅深色外观 |

新增 16 项回归：5 项纯布局测试及 11 项 AppKit 搜索/布局测试。覆盖超过 1000 个匹配、中文/emoji 软换行、快照失效、剪贴板与鼠标选区不变、颜色持久化与色域边界、普通查找窗口、实时输出刷新、各分屏搜索范围、原会话对象迁移、回调归属、取消/无效落点、最小尺寸、原生分隔线命中及比例保留。原有单实例重新打开等回归继续通过。

原生交互使用隔离的 Debug 预览应用：不同 Bundle ID、临时 catalog、禁止启动 SSH。真实界面截图已在本轮交付对话展示。测试生成的 AppKit 位图缓存仍有 macOS 合成层局限，不替代真实窗口截图；单独的终端像素测试确认两种搜索背景确实被绘制。

复现离线预览：在仓库根目录运行 `bash scripts/dev/preview-workspace.sh`，再打开输出的 `build/preview.noindex/Docklark Preview.app`。预览入口仅存在于 Debug 构建，不修改已安装应用或正式 catalog；退出时清理临时 catalog。

待人工验收：真实 SSH / JumpServer 认证与运行中命令、ZMODEM 上传下载中迁移、实际多显示器与全屏空间之间拖拽、持续高速输出下的长期资源占用。本轮未连接用户服务器；本机没有独立 lrzsz 对端，因此没有重新运行互通脚本，历史互通结果不能代替本次端到端验收。

本轮未生成安装 DMG，也未提交、安装或发布。正式打包仍需先提交全部构建输入，再执行 `bash scripts/build-and-run.sh --build-only`；不手动递增 VERSION。

## 2026-10-13：快速连接首页、独立终端配色与传输窗口

本节是后续增量验证，保留上节搜索、分屏的既有实现。新增首页/SSH 标签内容区分、SSH 地址解析与最近记录、全局及连接配色、会话绑定的传输状态与独立窗口。ZMODEM 核心仅增加当前上传文件 URL 的只读访问器，供远端跳过文件后正确打开本地目录；没有修改线协议。

| 检查 | 本轮结果 |
| --- | --- |
| `xcrun swift build --arch arm64 --product XShellMac` | Debug 构建通过，无新增编译警告 |
| `xcrun swift test --arch arm64` | 124 项 XCTest 通过：SessionCore 75 项、XShellMac 49 项；0 失败 |
| 最终小幅修正后的针对性回归 | `--filter QuickStart` 共 14 项通过，覆盖关闭取消弹窗和超长临时连接名称 |
| 独立 ZMODEM 互操作 | 本机 Debug ZModemProbe 与独立 lrzsz 0.13.1 对端；双向 5 文件批次、双向 100 MiB 文件 SHA-256 一致；远端与本地同名保护通过 |
| 原生离线界面 | 已用真实窗口检查首页、⌘T 新标签、临时地址替换首页、浅色界面黑底终端、两个连接分别使用黑底/浅色、上传及下载窗口、关闭传输时拒绝/确认取消 |
| 差异与脚本 | `git diff --check`、`bash -n scripts/dev/preview-workspace.sh` 通过 |

新增回归覆盖 IPv6、缺少用户名、URI 内嵌密码/控制字符/命令拒绝、最近记录去重和 50 项上限、收藏补足、删除/改名、损坏 catalog 不清除历史、旧配置配色字段缺省、配色即时更新与终端对象/内容保留、首页跨窗口移动，以及传输速率按文件重置、空文件、取消/失败/断线/完成告警和自动关闭不触发取消。自动化使用临时 catalog、隔离的偏好存储及离线会话；未读取实际登录凭据。

独立测试对端从 [lrzsz 官方发布页](https://ohse.de/uwe/software/lrzsz.html) 的 `lrzsz-0.13.1.tar.gz` 编译，源包 SHA-256 为 `112f91059fbd118e016d800c1a5c5a1702e965d8b9bfbda6015e44e20bfb93c9`。编译和测试工具位于 `/tmp/docklark-interop-peer`，没有安装进系统或随应用打包。本次互操作通过本机进程管道完成，没有连接用户服务器。

复现新的离线界面预览：运行 `bash scripts/dev/preview-workspace.sh --home`，打开输出的 `build/preview.noindex/Docklark Preview.app`。预览菜单支持 ⌘T 新标签、⌘1 终端配色示例、⌘2 上传窗口、⌘3 下载窗口；传输数值为离线界面样本，不是真实传输。入口只在 Debug 预览包中启用，不修改正式配置、不启动 SSH。真实窗口截图已在交付对话展示；`test-artifacts/home-feature/` 中的 AppKit 缓存仍受透明区域和 Metal 合成层限制，不当作完整窗口截图。

待真实环境验收：临时连接的 OpenSSH 图形认证、实际 JumpServer 登录；真实上传/下载触发的选择面板、取消后断线、后台多会话与跨窗口移动、断网及睡眠唤醒。协议互操作和离线窗口检查不代替这些验收。本轮没有生成 DMG、修改版本、提交、安装或发布。

## 2026-10-13：许可证打包权限修复与完整 DMG 验证

构建失败发生在第三方许可证收集：旧 `.build/checkouts/SwiftTerm/LICENSE` 为 0444，第一次 `cp` 使打包目标继承只读权限，随后复制 `Vendor/SwiftTerm/LICENSE` 到同一路径时失败。已独立复现，并将收集逻辑改为 Vendor 优先、同名依赖只选一个来源，通过系统 `install -m 0644` 写入打包副本。

验证基于已提交源码 `339a25a3dfb693142d0eda83db4e900f6098bf48`，在保留完整历史的临时 Git 副本纳入本次修复，创建验证提交 `3b8677064c951575edee9cee676856d28142193c`。副本特意保留只读的旧 SwiftTerm 缓存许可证和缓存独有的通知文件，以覆盖升级后残留缓存的真实触发条件。

| 检查 | 结果 |
| --- | --- |
| 新增许可证收集回归 | 通过：Vendor 优先、来源内容不同、只读缓存及目标、重复执行、文件模式、中文/空格路径、源文件不变及失败传播 |
| 版本规则与构建副本清理回归 | 通过 |
| 完整 XCTest | 124 项通过：SessionCore 75 项、XShellMac 49 项；0 失败 |
| Release 编译、图标及应用签名 | 通过，arm64 应用 |
| `build-and-run.sh --build-only` | 完整运行成功，生成验证用 `Docklark_0.2.9_2026.10.13_arm64.dmg` 和 SHA-256 |
| DMG 校验、只读挂载及复制后签名 | 通过 |
| 安装包内许可证复查 | 7 个通知文件均为 0644；SwiftTerm 内容与 Vendor 完全一致；缓存独有通知未混入；缓存源仍为 0444 |
| Shell 语法及差异空白检查 | 通过 |

本地证据保存在 `test-artifacts/license-packaging-verification/`：构建日志、打包元数据、文件哈希与权限检查记录，以及标记为仅验证用途的 DMG。临时副本已卸载镜像并清理。主工作区没有自动提交，也没有安装或发布验证包；正式打包应提交修复后使用原构建命令。

## 2026-10-13 终端配色、窗口透明度与选项卡外观

本轮在原有 AppKit / SwiftTerm 上增加七套完整配色、可保存的自定义方案、全局窗口不透明度，以及内嵌关闭按钮和颜色继承的一体化标签。方案数据放在 SessionCore，旧 schema-1 配置和旧 `terminalColorScheme` 保持可读，未修改凭据存储或 SSH 认证流程。

| 验证 | 结果 |
| --- | --- |
| `xcrun swift build --arch arm64 --product XShellMac` | 通过，macOS 27 / Xcode 27 / Apple Swift 6.4 |
| `xcrun swift test --arch arm64` | 179 项 XCTest 通过：SessionCore 103 项、XShellMac 76 项；0 失败 |
| 配置与持久化 | 旧配置、新颜色字段和自定义方案往返保存；未知方案回退；无效颜色与重复 ID 拒绝；保存失败保留原配置；方案引用删除保护通过 |
| 终端渲染 | ANSI 普通/亮色及真彩色像素验证、XTerm 扩展色表、光标与选中颜色、远端 OSC 颜色保留、跨窗口实时更新，以及缓冲区/选择/滚动位置保留通过 |
| 标签 | 临时覆盖与连接默认、右键目标绑定、跨窗口移动/重排、关闭命中区域、首页颜色沿用、深浅主题与分屏背景通过 |
| 标签溢出 | 强制模拟系统切换至 legacy 滚动样式，并在分屏后核对完整标签高度；两个原生操作区域分别负责选择和关闭 |
| 窗口透明度 | 20%～100% 限制、即时更新、恢复默认、重启读取及新窗口继承通过；独立设置窗口保持不透明 |
| 原生离线界面 | 验证复制/编辑/保存配色、十六进制输入校验、非当前标签右键改色、关闭非当前标签、分屏标签完整显示、60% 整窗变淡及恢复默认 |
| 深浅界面证据 | 原生窗口截图保存在 `test-artifacts/appearance/native/`：`workspace-dark.png`、`workspace-light.png`、`palette-manager-light.png` |
| `git diff --check` | 通过 |

测试和构建日志保存在 `test-artifacts/appearance/swift-test.log`、`swift-build.log`；同目录其他图片为 AppKit 测试缓存，不能替代原生窗口或桌面合成截图。原生预览使用临时 catalog，不启动 SSH，不操作正式连接资料或钥匙串，验证完成后退出。

待用户环境人工验收：真实 SSH / JumpServer 中的 `ls`、Vim 等应用配色，以及透明窗口叠放于其他应用时的桌面穿透合成。窗口捕获工具只能显示单个窗口，60% 设置和整窗变淡的检查不能代替桌面透视验收。本轮未执行 Release / DMG 打包或安装，构建输入提交后再按现有打包流程验证。

## 2026-10-15：终端中断与 ZMODEM 恢复修复

实现与人工验收步骤见 [ZMODEM 与终端中断修复](transfer-and-interrupt-fixes.md)。本轮仅修改中断事件路由、传输协议/大小边界、诊断和对应文档测试；未修改 SwiftTerm 缩放实现，也未提交、打包或替换安装版。

| 检查 | 结果 |
| --- | --- |
| 当前功能针对性测试 | 102 项通过，零失败：AppKit 26 项、SessionCore 76 项；包含最终的应用入口 Command+C 释放事件处理 |
| SessionCore 全量 | 418 项，5 项按环境条件跳过，零失败 |
| AppKit 全量末次运行 | 194 项中，193 项通过；已有 `testFilledColoredPromptHistorySurvivesInteractiveResizeAndInput` 间歇超时，一个用例产生两条失败记录 |
| 本地终端与临时回环 SSH | Ctrl+C / Command+C 丢弃未提交命令、中断 sleep / tail -f、继续执行命令，以及两种按键的传输取消确认均通过 |
| 独立 lrzsz 0.13.1 | 双向五文件批次及双向 513 MiB（537,919,488 字节）文件，SHA-256 一致；双向故障恢复、CRC16/CRC32 下载、8 MiB 文件损坏后延迟请求 1.2 秒、两端同名保护均通过 |
| 稀疏文件与协议边界 | 超过 512 MiB、跨越 2 GiB、4 GiB − 1 字节接受、4 GiB 拒绝、整批 10 GiB 接受及超限拒绝、256 文件边界通过；不等于实传完整 4 GiB 或 10 GiB 文件 |
| 中英文资源与静态检查 | 两个 strings 文件格式正确，932 个完整静态文案键在两种语言中均存在；Python 语法及 `git diff --check` 通过 |
| Karabiner 本机配置 | 备份后只为三条映射添加 Docklark 例外，持久化内容与备份的结构差异检查通过；配置不进入 Git |

**保留的测试波动：**曾完成一轮 611 项全量测试（5 项跳过、零失败）；补上应用入口释放事件后的 AppKit 末次重跑再次遇到上述缩放用例超时。该超时在补丁前后均出现，修改前 HEAD `d42b0186f342cc48798c4e154f10f712b1b1c701` 的临时副本和当前代码单独运行此用例又均通过，暂未确定时序原因。没有删除用例、放宽断言或将其跳过，不将最后一轮 AppKit 全量结果描述为全部通过。

本地检查记录保存在忽略目录 `.build/`：`transfer-interrupt-final-tests.log`、`transfer-interrupt-appkit-final.log`、`transfer-interrupt-targeted-final.log`、`transfer-interrupt-baseline.log` 和 `transfer-interrupt-resize-isolated.log`。临时基线副本已清理。

待人工验收：安装新版后的实体键盘与 Karabiner、真实 SSH / 堡垒机原 47 MB 文件、超过 512 MiB 下载，以及对应资产 SFTP 的 10 GiB 文件。原始 CRC 错误来自哪一层仍需真实链路对照；本地恢复测试通过不等于原堡垒机已修复。安装版尚未更新，仓库打包脚本要求构建输入先提交。
