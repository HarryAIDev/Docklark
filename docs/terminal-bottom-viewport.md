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

本轮不打包 DMG、不替换已安装应用；自动化、本机回环与离线截图不等同于用户远端环境验收。
