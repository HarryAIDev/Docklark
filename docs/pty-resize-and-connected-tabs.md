# 选中标签连接造型与交互式 PTY 缩放

## 范围与原因

本轮仅调整选中标签造型、终端缓冲区和尺寸提交链路，保留已有 SFTP、底部悬停及固定底部栏行为。

首轮直接重排光标所在逻辑段解决了静态内容截断，但会与 Shell 在 SIGWINCH 后自行清行重绘的行为相互干扰。单纯写入后缩放的测试没有覆盖这种交错。此次将独立终端和 PTY 两种策略分开，并补充满屏、彩色提示符和连续拖动的真实进程回归。

## 标签

- 选中标签保留顶部 6 pt 圆角，底边填至横线；标签栏专属 `SessionTabRow` 将主体和两侧外扩部分合成一个闭合轮廓，一次填充，避免分片抗锯齿留下接缝。
- 底角保持 4 pt 水平外扩，纵向过渡增至 6 pt；弧线分别与标签竖边、横线相切，转弯更舒展。键盘焦点描边使用同一轮廓，并随焦点切换重绘。
- 外扩部分在滚动内容中绘制，跟随滚动并由视口裁剪。标签尺寸、文字、关闭按钮及命中区域保持原样，未选中标签和加号不改造型。
- 横线与选中标签共用最终颜色，默认灰色也一致；标签栏仍为 30 pt、横线仍为 3 pt。

## PTY 缓冲区策略

- `TerminalOptions.reflowCursorLine` 默认 true；Docklark 创建终端时设为 false。历史继续自动换行，当前输入段保持物理行，服从 Shell 自己的重绘。
- 缩窄时保留超出窗口的单元格，并记录原列宽、行身份和版本；窗口内按当前网格显示。没有重绘的内容在放宽时可恢复，包括当前和保存光标的位置。
- 每个解析批次结束时核对保留记录。`BufferLine.contentGeneration` 独立于渲染版本，颜色及 OSC 133 提示符标记等不改变单元格的操作保留原内容；实际改写的行废弃过时的隐藏尾部，回收的行解除引用，避免旧提示符复活。
- 输入段转为历史时，按各物理行真实源列宽重排，保留 Unicode 宽字符、组合字符、属性及逻辑换行关系。已有滚动历史时保留光标下方空白行，避免擅自将光标移至屏幕底部。
- 备用屏幕保留原网格行为；返回普通屏幕继续处理保存的缓冲区。重排不发送按键或命令，也不自动清除用户旧历史。

## 分屏手势与尺寸提交

- 分隔线通过 `mouseDown/mouseDragged/mouseUp` 状态机处理，主事件循环可以继续接收 PTY 输出。
- `beginInteractiveResize/endInteractiveResize` 为可见终端启用尺寸合并。连续手势每 50 ms 发布最新尺寸，再由渲染帧消费，给 SSH 重绘保留处理间隔；鼠标释放、Escape、窗口失焦及视图移除都会取消待发定时器并立即提交最终尺寸，撤销时恢复起始分隔位置。
- 尺寸请求带单调递增序号。终端锁内校验提交次序，主线程校验通知次序；旧帧不能覆盖最终尺寸或向 PTY 发送过期通知。
- 网格已经更新、PTY 尚未收到通知的状态单独保存。最终提交或同单元格范围内的新请求仍会完成必要通知，随后相同网格不重复通知。

## 验证

- 仓库完整 XCTest：AppKit 189 项通过；SessionCore 407 项中 402 项通过、5 项跳过；合计 591 项通过、零失败。跳过项仍为 4 项 Linux 专用检查及默认关闭的吞吐基准。
- SwiftTerm 重排、缓冲区、语义提示符、搜索、渲染快照、宿主 API 和尺寸合并专项：156 项 Swift Testing、2 项 XCTest 通过，合计 158 项。
- 原生本地 zsh、bash，以及本机 SSH 回环中的 bash：可见窗口生成 61 行彩色提示符，连续缩窄到 280 pt 再放宽至 1280 pt。断言手势中实际提交超过 8 个不同列数；缩放前后逐行比较完整历史，确认没有丢行、重复提示符或额外碎片。可见窗口交互用例连续复测通过。
- 同一回归在拖动尚未结束时提交草稿，检查实际文件内容，并比较“原历史＋执行行＋新提示符”的完整尾部。原有草稿缩放、`stty size`、less／Vim 及键鼠测试继续通过。
- 最终还比较当前视口中的每行文字、光标列及光标下方空白行；真实 PTY 窗口截图位于 `build/verification-pty-resize/native/`。Metal 截图使用其原生同步绘制接口，避免截到尚未呈现完毕的帧。
- 分隔线测试覆盖输出处理、鼠标结束、Escape、失焦取消和双击均分；原上下／嵌套分屏底部位置检查继续通过。
- 中英文、深浅主题、默认与自定义颜色、多标签、横向滚动和视口裁剪已生成原生窗口截图。截图为离线界面验收，不代表连接到用户服务器。

日志与新截图位于忽略目录 `build/verification-pty-resize/`；首轮对照截图位于 `build/verification-workspace-sftp/`。主要命令：

```sh
xcrun swift test --arch arm64
xcrun swift build --arch arm64 --product XShellMac
RUN_APPKIT_TESTS=1 xcrun swift test --package-path Vendor/SwiftTerm --arch arm64 \
  --filter 'PTYCursorResizeTests|CursorReflowTests|ResizeCoalescingTests|ReflowPortedTests|ReflowTests|ReflowWideRowsAtTopTests|DeferredNormalBufferReflowTests|BufferTests|BufferLineTests|Search|TerminalSnapshotTests|TerminalViewHostAPITests|Semantic'
DOCKLARK_UI_LANGUAGE=zh-Hans XSHELL_UI_EVIDENCE="$PWD/build/verification-pty-resize/zh" \
  xcrun swift test --arch arm64 --filter 'testConnectedSelectedTabColorsAndScrollingScreenshots|testVerticalAndNestedSplitFillWorkspaceAndKeepComposerAtBottom'
```

本轮未打包 DMG、未替换已安装应用。用户实际 SSH／JumpServer、网络延迟及实体鼠标场景仍需新版本实机验收；已混乱旧会话的内容不保证自动恢复，应使用新会话验证修复。

## 底角衔接细化验收（2026-10-15）

此次仅细化标签绘制，不改终端和传输逻辑。`WorkspaceInteractionTests` 共 14 项通过，开发构建与 `git diff --check` 通过。
已检查原生窗口截图中的深浅主题、默认／蓝色标签、横向滚动裁剪、标签切换及嵌套分屏。修正前后截图和日志位于 `build/verification-tab-curves/`。
此次未重跑全仓库及 SwiftTerm 测试，也未打包或替换已安装应用。

## 缩放集成测试同步与 Bash 兼容性修正（2026-10-15）

打包门禁中的 `testFilledColoredPromptHistorySurvivesInteractiveResizeAndInput` 曾间歇性失败：命令结果文件已经正确写入，但历史中的 `printf` 被分成 `pr` 与 `intf` 两行，最终历史匹配超时。单独运行同一用例也可复现，并非初始化引导用例之间的依赖。

诊断时，准备提交命令的终端已是 77 列，SSH 内 Shell 却仍保留此前 40 列的输入行，光标也仍在上一行宽下的位置。原用例固定等待 60 ms，只能表达拖动事件间隔，不能证明异步尺寸通知与 Shell 重绘已经完成。

逐个尺寸核对还定位到本机 Bash 3.2.57／Readline 的测试兼容性问题：在 35 列下，它实际发出了 `ESC [ CR [ 0 m`，把提示符尾部的颜色控制序列拆坏；即便仅保留前置颜色控制符，包装在 PS1 内的不可打印字符仍会干扰它对多行提示符的计算。因此 Bash 夹具改由 `PROMPT_COMMAND` 输出颜色，PS1 只包含相同的可见文字，保留彩色长提示符；zsh 继续验证混合内嵌配色。新增前景色与缩放前后属性一致性断言，确认没有把彩色用例退化为普通文本。

同步点改为：每次尺寸变化后等待实际列数、物理提示符／输入行（含窄窗口换行）和光标一致，且最近一次输出更新后稳定 80 ms；输入草稿后等待完整回显；手势中回到较宽尺寸时再发送回车；继续保持手势激活，确认文件结果、完整历史及新提示符后，再继续后续缩放。完整历史、实际执行结果、视口内容、空白行和光标断言均保留，超时上限不变。连续尺寸事件合并仍由 `ResizeCoalescingTests` 的受控帧专项覆盖。应用及 SwiftTerm 的运行逻辑未修改，也没有增加用户终端内容日志。

最终验证：修正后的真实 PTY 用例连续运行 5 次通过，每次包含本地 zsh、本地 Bash 和 SSH 回环 Bash；全量 AppKit XCTest 209 项通过；SessionCore XCTest 418 项中 413 项通过、5 项按原平台／显式启用条件跳过；SwiftTerm 尺寸合并与 PTY 缓冲区专项 16 项 Swift Testing 通过。Release 产品编译、`git diff --check` 均通过。日志位于 `build/resize-final-*.log`。

本次未重新打包 DMG。现有 `scripts/version.sh` 要求包括 Tests 在内的构建输入已提交；提交本轮测试修正后，再运行 `bash scripts/build-and-run.sh --build-only`。日志中的连接编辑器布局约束警告仍存在，但全部相关用例通过，该警告不是本次打包门禁失败的原因。
