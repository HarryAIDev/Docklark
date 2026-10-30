# 终端底部余白与缩放定位

## 原因与行为

终端行数取可用高度除以行高的整数部分。原先网格从顶部绘制，不足一行的余白留在底部；跨过整行高度时，最后一行的位置才跳变。Core Graphics 又在余白上重复填充半透明背景，叠加底层背景后形成深色条。

本次移除重复填充，并让 Docklark 的普通输出在已有滚动历史、视口位于最新输出时贴底。拖动窗口或上下分屏时，完整网格保持底部对齐，新增空间逐像素露出顶部历史；缩小时从顶部裁剪。没有额外延时动画，不移动光标下方本来存在的空行。

新会话、手动翻阅历史、备用屏幕、启用应用鼠标报告或局部滚动区时保持顶部对齐。vim/top 等备用屏幕应用继续使用原来的终端网格。

## 接口与实现

- SwiftTerm 的 macOS `TerminalView.verticalViewportAlignment` 默认为 `.top`；Docklark 初始化时选择 `.bottomWhenFollowingOutput`，不增加用户设置或配置迁移。
- `TerminalViewportGeometry` 使用已经提交的行数计算绘制位置。现有 50 ms 交互尺寸合并、最终尺寸提交和 PTY 行列通知保持原样。
- 渲染快照额外复制顶部实际露出的历史行，允许尺寸等待期间露出多行；协议行数、缓冲区内容和宿主可见整行 API 不包含这些额外显示行。
- Core Graphics、Metal、局部重绘、光标、鼠标命中、搜索和选区共用位置计算。Metal 的行缓存包含网格位置；几何失效保留到重绘帧，防止提前更新光标时丢失刷新。
- 输入法组合文字随光标重新定位。Metal 将不可变的光标几何传回主线程，拒绝尺寸或字体度量已经过时的定位消息。
- 顶部部分历史支持本地选择；贴底模式只在指针跨过实际视口边缘时自动滚动，不把负的相对网格行号当成越界。

## 自动化与截图（2026-10-30）

- 新增 11 项 SwiftTerm XCTest，覆盖透明背景像素、显式背景、逐像素增减高度、整行边界、待提交尺寸、多行历史、历史阅读、备用屏幕、鼠标报告、局部滚动区、空白尾行、字体、输入法、过期 Metal 定位、搜索高亮、选区和拖选自动滚动。
- SwiftTerm 相关回归共 164 项通过：28 项 XCTest、136 项 Swift Testing，零失败。覆盖缓冲区重排、尺寸合并、快照、搜索、鼠标和 Metal 表面／并发路径。日志：`build/terminal-viewport-final-vendor.log`。
- 新增 Docklark 窗口与分屏集成测试；逐像素调整窗口高度及分屏位置，比较完整历史、底行位置和鼠标命中。
- 本地 zsh、Bash 与本机 SSH 回环 Bash 的彩色提示符／草稿缩放测试通过；真实 PTY 尺寸通知与 less 退出恢复通过。连同窗口与分屏用例，共 4 项通过，日志：`build/terminal-viewport-pty.log`。
- 全量 XCTest 首轮共 1118 项：1107 项通过、10 项跳过、1 个后台 SSH 监控用例超时（产生 2 条失败记录）。具体为 SessionCore 557 项、8 项跳过；Docklark 561 项、2 项跳过、1 个用例超时。日志：`build/terminal-viewport-full-tests.log`，不能将该轮描述为全绿。
- 最后补充顶部历史拖选边界处理后，最终源码的 50 项应用专项全部通过，包括上述后台 SSH 监控复测，以及终端键鼠、搜索、背景、窗口和分屏测试。未修改监控实现或放宽超时；首次超时未稳定复现。日志：`build/terminal-viewport-final-app.log`。
- 最终 arm64 产品构建及 `git diff --check` 通过；构建日志：`build/terminal-viewport-final-build.log`。
- 已检查原生窗口截图：`build/verification-terminal-viewport/terminal-bottom-aligned-split.png`。两块终端底部无深色余白，顶部可显示部分历史行。该截图使用离线模拟内容。

复现专项检查：

```sh
RUN_APPKIT_TESTS=1 xcrun swift test --package-path Vendor/SwiftTerm --arch arm64 \
  --filter 'TerminalViewportTests|ResizeCoalescingTests|TerminalSnapshotTests|TerminalMouseEventTests|MetalSurfaceParityTests|MetalSurfaceOrderingTests|MetalRendererConcurrencyTests|PTYCursorResizeTests|CursorReflowTests|DeferredNormalBufferReflowTests|SelectionScrollTests|Search|ReflowTests|ReflowPortedTests|ReflowWideRowsAtTopTests|BufferTests|BufferLineTests'
DOCKLARK_UI_LANGUAGE=zh-Hans XSHELL_UI_EVIDENCE="$PWD/build/verification-terminal-viewport" \
  xcrun swift test --arch arm64 --filter TerminalViewportIntegrationTests
```

## 实机验收

实际 SSH／JumpServer、实体鼠标及中文输入法候选窗仍需安装新版本后验收：满屏输出下缓慢拉伸窗口和上下分屏，检查最后一行持续贴底、顶部历史逐步露出、拖选和搜索位置正确；再上翻历史、进入 vim/top 并退出，确认阅读位置与程序布局正常。

终端实现轮次未打包 DMG、未替换已安装应用；自动化、本机回环与离线截图不等同于用户远端环境验收。后续打包门禁问题见下节。

## 后台监控测试导致打包停止（同日后续）

用户运行打包脚本后，`SessionMonitoringServiceTests.testRealLoopbackSSHCollectsWhileWindowIsHidden` 再次在等待 3 个有效样本时超时。脚本正确停在 XCTest 门禁，尚未执行 Release 编译和 DMG 组装。

保留原 8 秒总等待并增加诊断后，独立复现得到：第 1 个样本在 2.10 秒到达，第 2 个在 5.08 秒到达；8 秒截止时已有 2 个有效样本，`collecting=true`、`collectionError=nil`。macOS 使用 `top -l 2 -s 1` 等系统命令采样；1 秒设置是调度周期，正在执行的请求会跳过后续 tick，因此不能要求 3 次串行采集都在 8 秒内结束。

修复仅调整该测试的等待逻辑：以单次请求 8 秒上限、一个调度周期和 1 秒回调余量组成每个新样本的等待预算，使用单调时钟；只有有效样本增加才重置预算。采样报错、历史意外减少或持续没有进展都会失败。仍验证至少 3 个真实样本、隐藏窗口持续采集、CPU／网络结果、传输期间继续采样及关闭后释放后台活动。运行时采集、超时和打包门禁保持原样。

4 项监控服务测试通过，故障用例又连续复测 2 次通过；三次观察到第 3 个样本分别在 8.03、5.95、6.93 秒到达。诊断与复测日志位于 `build/monitor-packaging-{repro,timing,fixed,repeat-2,repeat-3}.log`。

完整打包验证使用本机完整 Git 历史的隔离副本 `.build/monitor-package-validation-rdd04_b8`，在该副本提交相同测试修复；主仓库保留未提交修改。验证提交为 `fd41d7e3c94f42a7d62662a7bd50280e48c79dfd`，版本为 `0.2.101_2026.10.30`、build 111。打包记录：`build/monitor-packaging-validation.log`。

该副本执行原始 `bash scripts/build-and-run.sh --build-only` 全流程成功：XCTest 共 1118 项，1108 项通过、10 项按既有条件跳过、零失败；AppKit 的故障监控用例再次通过。Release 编译、本地签名、DMG 完整性、安装器布局和 SHA-256 校验均通过，未跳过测试门禁。重新只读挂载最终镜像后核对了版本、build、Bundle ID、提交标记和签名。

验证包与校验文件保存在 `dist/verification-fd41d7e3/`。该包对应隔离验证提交；主仓库中的测试修复提交后，可继续使用原打包命令生成对应主仓库提交的正式产物。本次未替换 `/Applications/Docklark.app`。
