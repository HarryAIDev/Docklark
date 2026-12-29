# Docklark 本地补丁

来源：<https://github.com/migueldeicaza/SwiftTerm>，固定提交 `2dad6a1e516f755bed77cf9bbd09455062f54758`（v1.99.0 preview），保留原 MIT LICENSE。该目录是固定源码依赖，不是 SwiftPM 下载缓存；不跟随上游 main 自动更新。

保留构建所需的上游 Sources、Plugins、Tests、清单和许可证；不打包上游示例应用、网站或 CI 配置。

搜索与搜索着色相关本地修改：

- 多关键词查找在 `SearchService` 中为每个输入框保留独立索引。`TerminalViewSearchHighlights.swift` 在同一次终端锁内更新各层，期间有输出时仅复用仍有效的行。`Apple/TerminalSnapshot.swift` 按当前关键词、其他关键词、工作台常驻规则的优先级交给原有渲染器，鼠标选区优先级最高。清空查找时不影响常驻规则。
- `SearchHighlights.swift`、`TerminalViewSearchHighlights.swift`：可复制、带所属终端及版本校验的全部匹配快照；独立搜索装饰、颜色、当前命中及定位接口。不修改 SelectionService，也不触发剪贴板或输入。
- `SearchService.swift`：输出和尺寸改变立即使旧坐标快照失效，但保留实时搜索意图；在渲染快照读取装饰时、持有同一终端锁重新计算并原子替换，不再先清空高亮后等待上层 250 毫秒任务。
- `SearchHighlightIndex.swift`、`SearchEngine.swift`：按完整逻辑行缓存匹配，检查行身份、变更代数和回收代数；只对变化的逻辑行重新转换文本并匹配。移动或淘汰历史行时重建坐标，释放已移除行的身份引用；首个保留行是软换行片段时仍可搜索。
- `SearchHighlights.swift`、`SearchOptions.swift`：快照保留值类型搜索条件；当前命中以不可变行身份、回收代数、列宽、位置及匹配文本跟踪。追加无关输出不重置当前命中；回收、内容不再匹配或列宽重排时不复用旧锚点。搜索选项显式遵守 Sendable。
- `TerminalViewSearch.swift`：复用现有按行定位逻辑。
- `Apple/TerminalSnapshot.swift`、`Apple/TerminalRenderOwner.swift`：在持有终端锁时复制搜索装饰，在渲染快照中传递，不从绘制线程读取可变主线程状态。
- `Apple/SnapshotTextBuilder.swift`：可见字符使用普通/当前匹配背景和前景色；真实鼠标选区优先；Core Graphics 和 Metal 共用属性构建。
- `SearchLineCache.swift`：宽字符尾格不能作为换行填充空格删除，避免中文恰好占满上一行时漏匹配。

回归测试位于宿主 `Tests/DocklarkTests/SearchAndLayoutTests.swift` 和 `Tests/DocklarkTests/LiveSearchRegressionTests.swift`，同时覆盖实际像素着色、鼠标选区、Unicode 软换行、失效快照及超过 1000 个匹配。更新依赖时先将以上文件与固定提交比较，再重放补丁并运行宿主完整测试。不要直接替换为未验证的上游最新版本。

打包脚本收集本目录 LICENSE；版本脚本将整个 Vendor 目录作为构建输入检查，拒绝未提交的依赖修改。

Docklark 的可选浅色高亮偏好由 `TerminalView.setPrefersLightAlternateScreen(_:)` 传入。仅在备用屏幕中改写 OSC 11 的查询回复（含 OSC 10 的连续查询）和 CSI 996 / 2031 的明暗报告。普通屏幕、实际调色板和远端设色操作仍使用原来的处理。协议和实际 Vim 回归位于宿主 `FullScreenColorTests`。

2026-10-14 的实现边界及验证记录见 `docs/terminal-interrupt-and-live-search.md`。独立缓冲区模型测试不是 macOS 原生渲染验收。

## 2026-10-15：普通缓冲区尺寸重排

本节描述独立终端的默认重排；Docklark 的交互式 PTY 使用下节的兼容策略。

- `Buffer.swift`：光标所在软换行段参与缩窄／加宽重排，取消跳过该段后仍裁剪字符的旧路径。当前光标、保存光标及滚动视口通过实际行对象和逻辑单元格偏移映射到新布局，保留行尾待换行状态及光标前的空白列。
- 缩窄时只回收光标之后真正空闲的尾行，保留光标下方已有输出；宽字符重排支持一次跨过多条旧行的加宽。
- `Terminal.swift`：宽度重排使用 Buffer 映射后的保存光标；仅行数变化继续保留原相对偏移。备用屏幕继续使用原有网格行为，返回普通屏幕时仍延迟重排。
- `CursorReflowTests.swift`：长提示符／草稿、行中和保存光标、Unicode、待换行、空白列、历史视口、备用屏幕、光标下方输出及反复宽度变化。
- 原生 zsh、bash 的 PTY 草稿与 `stty size` 验证位于宿主 `TerminalLifecycleTests`。实现与本轮验收记录见 `docs/workspace-resize-and-sftp-copy.md`。

## 2026-10-15 后续：PTY 重绘兼容与尺寸时序

- `TerminalOptions.reflowCursorLine` 默认 true，保留独立终端行为；Docklark 显式设为 false，光标所在逻辑段由 Shell 负责重绘。
- `PTYBufferResize.swift`：历史按逻辑段重排，活动段保留物理行。超宽内容绑定行身份、版本和原列宽；未修改时放宽恢复，发生写入或擦除的行丢弃过时的隐藏尾部。活动段成为历史后，按每行真实源列宽重排，并刷新显示及滚动信息。
- `BufferLine.contentGeneration` 区分单元格修改和渲染／提示符元数据；只更新 OSC 133 提示符标记时不会错误丢弃保留的正文。
- `MacTerminalView` 增加成对的 `beginInteractiveResize/endInteractiveResize`，分屏手势共享每帧尺寸合并，结束时同步提交最终尺寸。
- macOS 连续手势每 50 ms 发布最新尺寸，再由渲染帧消费，避免高频网格变化抢在 SSH 重绘之前；结束、撤销及显式尺寸操作取消待发定时器并立即提交最终尺寸。
- `TerminalRenderMailbox` 为尺寸请求分配递增序号；终端锁内拒绝过期提交，主线程拒绝过期通知。单独跟踪“已更新网格但尚未通知 PTY”，避免同单元格大小更新或结束手势时漏通知。
- `PTYCursorResizeTests` 和 `ResizeCoalescingTests` 覆盖保留状态、历史转换、备用屏幕、延迟回调、最终尺寸及待通知状态；宿主回归比较满屏彩色提示符缩放前后的完整历史，并验证手势中执行命令。
- 详细记录见 `docs/pty-resize-and-connected-tabs.md`。

## 2026-11-06：AI 上下文的有界文本快照

- `Apple/AppleTerminalView.swift`、`Apple/TerminalRenderOwner.swift` 增加 `recentOutputText(maximumLines:maximumBytes:)`。在终端锁内复制当前显示缓冲区的尾部文本，最多 200 行／32 KiB；读取工作量限于请求尾部及一屏尾随空行，不遍历整个滚动历史。
- 保留行首缩进，按 UTF-8 字符边界截断，不暴露可变缓冲区，不触发输入、剪贴板或网络请求。只有用户在宿主 AI 面板主动添加输出时使用。
- 宿主 `AIAssistantTests` 验证尾部范围、行数／字节限制，并联测独立右侧面板。AI 协议、密钥和历史逻辑均留在宿主工程，未加入 SwiftTerm。
