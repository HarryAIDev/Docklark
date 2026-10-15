# 终端兼容性与监控详情验收

日期：2026-10-15。验证对象为本机 Apple Silicon / macOS 27 的开发构建。

## 本轮行为

- 详情小气泡直接显示内存、Swap 的百分比及已用／总容量，保留采集主机、时间、无数据、估算、未启用和过期状态。删除详情中的重复入口限制说明和嵌套长提示框；底栏维持原有高度。
- 普通终端协议下，AppKit 的左右行端操作使用 Home/End 编码；Shift 版本使用带 Shift 的 Home/End 编码。普通光标模式发送 `ESC[H` / `ESC[F`，应用光标模式发送 `ESCOH` / `ESCOF`。增强键盘协议保留真实 Command 组合键的身份及释放事件。
- 终端程序请求鼠标报告时，左／中／右键、拖动和滚轮交给程序；Shift 固定用于本地选择、菜单和粘贴。未请求报告时沿用本地行为。一次手势按最初归属处理，失焦、连接切换时取消，停止选择自动滚动，不向新会话补发释放事件。
- SwiftTerm 增加 `reportsMouseInput(for:)`、`shiftAlwaysSelectsText` 和 `cancelMouseInteraction()` 宿主接口。它们不暴露可变终端对象，不改变连接配置格式。

## Home / End 复现与修复依据

独立探针在原实现中观察到：直接 Home/End 编码正确，Command＋左右方向键分别发送 `1B 62` 和 `1B 66`，即 `Esc+b` / `Esc+f`。Vim 中会将它们当作退出插入模式后执行单词移动／字符查找，而不是行首行尾。

本机当前 Karabiner 配置将 Home/End 重映射为 Command＋左右方向键，其终端排除名单原本包含 Terminal、iTerm 等，却未包含 Docklark。经用户授权，备份原配置后，仅为 8 个相关导航映射条件追加 `^dev\.harry\.xshellmac\.prototype$`。读取活动配置并与备份进行结构对比，确认其他规则未变。这属于本机配置维护，不进入 Git 提交，也不会由应用自动改写其他用户的配置。

## 验证覆盖

| 范围 | 验证内容 |
| --- | --- |
| 详情气泡 | 中英文、深浅主题、窄状态条、容量显示、无 Swap、估算、过期、暂停和清空数据；截取真实 NSPopover 窗口并检查布局 |
| Home/End | 独立按键、Fn 导航、Command 导航；普通／应用光标模式；Shift、Control、长按以及增强协议释放 |
| 真实 Vim | 本地与回环 SSH；三种导航输入路径；普通和插入模式；含缩进、多单词、中文及自动折行的长行；验证保存后的完整文本 |
| 常用输入 | 四向键、翻页、Insert/Delete、Backspace、Tab/Shift+Tab、F1–F12、小键盘、Control/Option 组合；输入法提交与括号粘贴 |
| 鼠标 | 三个按钮、拖动、滚轮、移动报告、Shift 绕过、手势中改变 Shift、旧连接释放和焦点往返；中键粘贴一次且不追加回车 |
| 显示和生命周期 | 原有 ANSI／真彩色、Unicode／软换行、选择与历史、分屏及跨窗口回归；真实 PTY `stty size` 同步；less 翻页和退出恢复 Shell |

执行命令：

```sh
xcrun swift test --arch arm64
xcrun swift build --arch arm64 --product XShellMac
RUN_APPKIT_TESTS=1 xcrun swift test --package-path Vendor/SwiftTerm --arch arm64 \
  --filter 'KittyKeyboardAppKitReproductionTests|TerminalMouseEventTests|AlternateScrollModeTests|TerminalViewKeyboardEnhancementTests|MouseTrackingTests|SelectionScrollTests|TerminalHostInputTests'
```

截图使用 `XSHELL_UI_EVIDENCE` 指向本机 `build/terminal-compatibility/` 下的语言目录；`DOCKLARK_UI_LANGUAGE=en` 或 `zh-Hans` 分别验证两个启动语言。生成截图和测试日志保留在忽略的构建目录中。

最终结果：

- 仓库完整测试：AppKit 169 项通过；SessionCore 397 项中 392 项通过、5 项跳过；合计 561 项通过，零失败。
- 跳过项为 4 项仅适用 Linux `/proc` 的用例，以及 1 项需显式启用的 SFTP 吞吐基准，不计入通过数。
- SwiftTerm 针对性回归：137 项通过，零失败，包含新增 Command 导航、增强协议释放及 Shift 鼠标策略用例。
- 中英文详情用例与四张深浅主题截图已验证；开发构建通过，差异空白检查通过。
- 对应日志：`build/terminal-compatibility/swift-test.log`、`swiftterm-test.log`、`build.log`、`details-zh.log`、`details-en.log`。

## 实机验收边界

实体键盘产生的真实事件、用户个人 Vim 配置、生产直连和堡垒机仍需实机验收。回环 SSH 是临时测试服务，不能替代生产服务器验证。尚未制作 DMG 或替换 `/Applications/Docklark.app`；正式打包须按仓库流程先提交构建输入。本轮没有改动 ZMODEM 协议，因此未重新运行独立 lrzsz 互操作测试，原有传输回归包含在完整测试集中。
