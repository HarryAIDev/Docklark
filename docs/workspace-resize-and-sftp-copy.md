# 工作区、终端重排与 SFTP 自动副本

本文记录首轮修改（`d7e75e7`）。标签连接造型及交互式 PTY 重绘的后续修正见 [后续验收记录](pty-resize-and-connected-tabs.md)；SFTP 与悬停功能延续本轮行为。

## 界面行为

- 字体工具按钮使用固定英文 locale 的 SF Symbols，中英文均显示小号 A、大号 A、Aa；说明和快捷键提示仍本地化。
- 标签栏为 30 pt，标签底部对齐、底部内边距为零，原 3 pt 色线紧邻标签。
- 工作区和面板的纵向 stack 使用 fill。拖动上下分屏线时，下方面板吸收空间，底部监控、快捷命令及输入栏保持贴底；各面板继续独立监控。
- 底部按钮及下拉框复用顶部的悬停反馈（5 pt 圆角、labelColor 13% 底色、0.12 秒过渡），遵循减少动态效果设置。命令按钮、管理命令、详情、监控、发送范围、选择目标、临时目标、发送按钮均覆盖；动作、右键菜单及焦点逻辑保留。

## 终端重排

原逻辑跳过光标所在段的重排，之后却按新宽度裁剪所有行，因此历史提示符可以恢复，当前提示符及草稿会永久丢失后半段。修复在普通缓冲区内完成，不发送任何补救按键。

缩放前追踪光标、保存光标及滚动位置，按原单元格偏移映射到新行对象；保留中文宽字符、组合字符、行尾待换行状态以及空白光标列。缩窄只消耗实际空闲尾行，避免光标移到输出上方后丢弃下方内容。备用屏幕和尺寸通知路径保留。

## SFTP 行为

### 平均速度

平均速度为累计已确认／已写入字节数除以任务耗时。使用 systemUptime 单调时钟，从调度开始处理任务计时，包含准备与收尾、不包含入队等待。结束时间只记录一次，完成、部分失败或取消后统计不再随时间下降；重试生成新任务，重新计时。

等待显示 `—`；成功的零字节任务显示 `0 B/s`。离线截图中的速度为示例数据，不是吞吐基准结果。

### 同名目标

上传和下载统一自动另存：`file.txt` → `file(1).txt` → `file(2).txt`。已有数字后缀继续递增；`.tar.gz`、`.tar.bz2`、`.tar.xz`、`.tar.zst`、`.tar.lz4`、`.tar.lz`、`.tar.Z` 作为整体扩展名保留。无扩展名、点文件及目录分别按其名称处理，例如 `.env(1)`、`目录.v1(1)`。候选名仍遵守现有 255 字节限制，越界明确报错。

源目录完整预检后才开始创建目标。源 components 和目标 components 分离，重命名目录会传递到所有子项的目标路径。文件与目录类型不同但路径已占用时，也生成下一个编号。

调度器预留实际目标路径；同一目录的预留保护其子树，计划内文件另有锁保护的路径归属表。发布时发生冲突会复用已写好的 `.part` 文件重试下一名称。远端 SFTP v3 的通用失败仅在能确认目标已被占用时转为冲突重试，其他错误保持失败。保留本地排他发布、远端非覆盖 RENAME、固定目录描述符、源文件不变检查及取消清理。

`SFTPProgress.destinationPath` 为默认 nil 的可选字段，原初始化方式兼容；完成前的最终进度携带实际保存路径，队列结果列展示该路径。手动创建目录和重命名操作继续使用用户明确输入的名称。

## 验证记录（2026-10-15）

- macOS 27.0／Apple Silicon／Xcode 27.0 环境检查通过。
- 完整 XCTest：AppKit 186 项通过；SessionCore 407 项中 402 项通过、5 项跳过；合计 588 项通过、零失败。跳过项为 4 项 Linux 专用检查和默认关闭的吞吐基准。
- SwiftTerm 重排、缓冲区、尺寸合并及搜索相关测试：92 项 Swift Testing 和 2 项 XCTest 通过。
- 最终 arm64 开发构建、`git diff --check` 通过；编号命名、临发布竞争、本地化和调度器的最终补充回归 20 项通过。
- 新增的真实 PTY 用例分别验证 zsh、bash 在未提交草稿时经历窄→宽变化，提示符与草稿完整且回车后写出预期结果；原有 `stty size` 和 less 退出恢复用例通过。
- SFTP 验证涵盖双向文件／目录副本、中文及复合扩展名、源路径正确性、并发实际名称冲突、临发布竞争、不重复传输、最终路径、原内容保留、取消与清理。真实本机 SFTP 回环目录往返及通道降级用例通过。
- 中英文界面用例检查上下／嵌套分屏位置、标签间距、图标 locale、悬停时动作与焦点保持及完成后速度保持。深浅主题截图保存在忽略目录 `build/verification-workspace-sftp/{zh,en}/`。

复现命令：

```sh
xcrun swift test --arch arm64
xcrun swift build --arch arm64 --product XShellMac
RUN_APPKIT_TESTS=1 xcrun swift test --package-path Vendor/SwiftTerm --arch arm64 \
  --filter 'CursorReflowTests|ReflowPortedTests|ReflowTests|ReflowWideRowsAtTopTests|DeferredNormalBufferReflowTests|ResizeCoalescingTests|BufferTests|Search'
DOCKLARK_UI_LANGUAGE=zh-Hans XSHELL_UI_EVIDENCE="$PWD/build/verification-workspace-sftp/zh" \
  xcrun swift test --arch arm64 \
  --filter 'testFontSymbolsAndBottomHoverPreserveActionsAndFocus|testVerticalAndNestedSplitFillWorkspaceAndKeepComposerAtBottom|testCompletedPreviewKeepsAverageSpeedAndResolvedDestination'
```

日志位于 `build/verification-workspace-sftp/`。本轮不将离线截图、模拟 SFTP 对端或本机回环测试等同于用户服务器验收。

## 待用户环境验收

1. 在原有 SSH／JumpServer 会话中拖动左右和上下分屏，确认长提示符、未提交命令及光标正常，底部栏固定。
2. 在实际目标服务器重复上传／下载同名文件及文件夹，确认编号副本、内容和最终平均速度。
3. 检查用户原有主题、透明度及实体鼠标下的悬停反馈。

本轮未生成 DMG、未替换 `/Applications/Docklark.app`；源码测试和开发构建不代表已安装应用已经更新。
