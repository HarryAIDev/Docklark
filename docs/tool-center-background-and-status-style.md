# 工具中心背景与状态栏边框微调

## 改动

- 连接与快捷命令共用的目录树保留 `.sourceList` 行布局，显式覆盖为不透明的系统底色；滚动容器和裁剪区域使用相同底色，随深浅主题切换。
- 移除资源状态栏和右侧流量／会话区域外层容器的圆角与描边，保留现有背景色及背景透明度。
- 状态栏的高度、间距、字段、信息收纳、按钮样式与交互保持原样；没有新增配置或数据迁移。

## 自动验证（2026-10-26）

- `bash scripts/check-environment.sh`：通过；macOS 27.0、Apple Silicon、Xcode 27.1、Swift 6.4。
- `bash scripts/dev/preview-workspace.sh --tools`：通过，包含 `xcrun swift build --arch arm64 --product XShellMac`、隔离 Debug 预览应用构建及本地签名。
- `xcrun swift test --arch arm64 --filter 'ConnectionManagerUITests|ToolCenterNavigationTests|ResourceMonitorUITests|WorkspaceActivityTests|WorkspaceInteractionTests'`：37 项测试通过，0 失败。
- 修改前另运行两项既有截图测试，保存基线；420／1180 pt 状态栏在深浅主题下的前后截图对比中，文字与按钮所在内部区域像素一致，变化限于容器边缘。
- `git diff --check`：通过。

## 原生界面检查

使用独立的 Docklark Tools Preview 和离线示例数据，通过原生界面切换设置并保存截图：

- 连接及快捷命令页面：深色和浅色主题下均显示实色目录背景；分别验证不透明度 0%／模糊强度 100% 和不透明度 100%／模糊强度 0%，目录背景保持一致。
- 状态栏：检查正常窗口、窄窗与分屏截图，两块外层容器均无圆角描边，文字和操作按钮仍位于原有位置。
- 验证后恢复预览的背景默认设置并退出预览应用。

截图和日志位于本地忽略目录 `build/preview.noindex/evidence/2026-10-26-style/`：`before/` 保存基线，`after/` 保存修改后截图，`pixel-comparison.json` 保存像素对照结果。构建产物与截图不提交到仓库。

本轮未执行完整 XCTest、真实 SSH 验收或正式 DMG 打包／安装；离线预览结果不代表这些验收已通过。
