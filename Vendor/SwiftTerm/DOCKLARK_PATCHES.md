# Docklark 本地补丁

来源：<https://github.com/migueldeicaza/SwiftTerm>，固定提交 `2dad6a1e516f755bed77cf9bbd09455062f54758`（v1.99.0 preview），保留原 MIT LICENSE。该目录是固定源码依赖，不是 SwiftPM 下载缓存；不跟随上游 main 自动更新。

保留构建所需的上游 Sources、Plugins、Tests、清单和许可证；不打包上游示例应用、网站或 CI 配置。

本地修改限于搜索与搜索着色：

- `SearchHighlights.swift`、`TerminalViewSearchHighlights.swift`：可复制、带所属终端及版本校验的全部匹配快照；独立搜索装饰、颜色、当前命中及定位接口。不修改 SelectionService，也不触发剪贴板或输入。
- `SearchService.swift`：缓存全部匹配；输出和尺寸改变时使快照失效并清除过期装饰。
- `TerminalViewSearch.swift`：复用现有按行定位逻辑。
- `Apple/TerminalSnapshot.swift`、`Apple/TerminalRenderOwner.swift`：在持有终端锁时复制搜索装饰，在渲染快照中传递，不从绘制线程读取可变主线程状态。
- `Apple/SnapshotTextBuilder.swift`：可见字符使用普通/当前匹配背景和前景色；真实鼠标选区优先；Core Graphics 和 Metal 共用属性构建。
- `SearchLineCache.swift`：宽字符尾格不能作为换行填充空格删除，避免中文恰好占满上一行时漏匹配。

回归测试位于宿主 `Tests/XShellMacTests/SearchAndLayoutTests.swift`，同时覆盖实际像素着色、鼠标选区、Unicode 软换行、失效快照及超过 1000 个匹配。更新依赖时先将以上文件与固定提交比较，再重放补丁并运行宿主完整测试。不要直接替换为未验证的上游最新版本。

打包脚本收集本目录 LICENSE；版本脚本将整个 Vendor 目录作为构建输入检查，拒绝未提交的依赖修改。
