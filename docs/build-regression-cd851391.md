# cd851391 构建测试失败修复记录

## 现场证据

用户提供的 2026-10-14 构建日志，版本 `0.2.38_2026.10.14`、提交 `cd851391`：
测试目标编译成功；`XShellMacTests` 执行 136 个用例，3 个用例累计产生 6 处断言失败。
脚本随后以退出码 1 停止，尚未执行 Release 编译和 DMG 制作。

| 用例 | 日志中的失败 | 本轮处理 |
| --- | --- | --- |
| `SFTPFileIconTests.testIconStaysBeforeNameInNarrowColumn` | 文件名右边界 302 超出单元格宽度 130 | 文件名单元格内部改用受当前 bounds 限制的布局；保留原有边界断言 |
| `SearchAndLayoutTests.testLiveFinderKeepsNavigationWhileIdleAndRefreshesNewOutput` | 追加日志后旧断言要求 `currentMatch == nil` | 与实时搜索新规则对齐：保持原命中，下一项/上一项连续；改变查询才重置 |
| `TerminalLifecycleTests.testTransferCancellationNeverWritesToLocalAndNextConnectionHasFreshEngine` | 已批准 Ctrl+C 取消后，仍要求传输活跃并再次取消成功；两轮共产生 4 处失败 | 先验证拒绝取消保留批次及代次，再验证 Ctrl+C 确认取消、恢复本地输入、重复取消无效及重连 |

同一份用户日志中，7 个 `InterruptRoutingRegressionTests` 和 8 个
`LiveSearchRegressionTests` 均通过。这是用户机器上旧提交的运行证据，不是本轮新代码的运行结果。

## 修改边界

- 文件名布局保持图标在前、正常尺寸为 16 点、文本中间省略和完整名称提示；重算缩放及复用后的 frame，零尺寸不产生负宽高，不修改共享图标。
- 新增脱离表格时的零尺寸/窄尺寸/复用检查，以及真实 NSTableView 列宽变化检查。
- 不回退已实现的实时高亮和中断路由，不放宽传输期间的普通输入保护。
- 不修改构建脚本，不跳过、过滤或忽略失败测试，不改变签名和 DMG 校验规则。
- 日志中的连接编辑器约束警告、SFTP 面板初始化几何警告不在本轮修复范围内；不将它们误称为本次停止打包的原因。

## 验证记录与限制

本轮执行环境：Linux x86_64、Swift 6.2.1。

- 修改前核对 4 个完整文件的 Git blob SHA，均与 GitHub 上 `cd851391` 一致。
- 修改的 4 个 Swift 文件，以 `arm64-apple-macosx27.0` 目标进行 Swift 6 语法解析通过。
- 直接抽取修改后的布局计算代码，使用 Foundation 几何模型验证 576 组尺寸、原点和文本高度组合；Debug 和优化构建各通过，警告视为错误。
- 差异空白检查通过。

以上语法解析不是 macOS SDK 类型检查。几何模型不包含 AppKit 布局生命周期、原生表格、窗口或字体渲染。
本轮未执行修改后的 `XShellMacTests`、完整仓库测试、真实 SSH/PTY 集成、Release 应用构建或 DMG 制作；未生成安装包。

## macOS 复验

拉取包含本轮修复的 `main` 后，在仓库根目录执行：

```bash
git pull --ff-only origin main
bash scripts/build-and-run.sh --build-only
```

完整流程应先通过所有测试，再完成 Release 编译、签名、DMG 制作及 SHA-256 校验。
成功后按脚本打印的精确路径获取 `dist/` 中的新包，不能以旧文件仍存在判断成功。
失败时查看 `build/build.log` 和该次 `build/steps/<时间戳>/` 下对应阶段的日志。
