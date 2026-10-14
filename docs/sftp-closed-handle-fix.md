# SFTP 关闭后读取导致构建在测试阶段停止

## 用户日志确认的现象（2026-10-14）

出错基线为 `4816e2d1afb9e5b61daa7a2c7168c834865238b6`，显示版本 `0.2.26_2026.10.14`。日志中的 `Build complete!` 表示测试所需的 Debug 编译完成，不表示 Release 应用或 DMG 打包完成。

- `XShellMacTests`：94 项，0 失败；其中工作台菜单测试 12 项通过。
- `SessionCoreTests`：217 项，1 项跳过、1 项失败。跳过的是只适用于 Linux `/proc` 的采集测试。
- 唯一失败是 `SFTPProcessTests.testMissingExecutableFailsAndCloseIsIdempotent`，基线测试源码第 50 行的 `XCTAssertThrowsError(try child.receive())`。
- 异常为 `NSFileHandleOperationException`，报错位置是 `-[NSConcreteFileHandle fileDescriptor]`；日志最后明确输出 `Build stopped`。

`scripts/build-and-run.sh` 开启 `set -euo pipefail`，顺序执行 `swift test`、Release 编译、签名和 `package-dmg.sh`。此次测试失败使脚本在 Release 编译和 DMG 阶段之前退出，因此 `dist` 中没有本次的新包。日志末尾 Swift Testing 的零测试成功信息，不抵消 XCTest 的失败。弃用及布局警告不是此次打包停止的直接原因，本修复不处理这些警告。

## 根因

测试名称同时包含“可执行文件不存在”和“重复关闭”，但实际失败的并非故意构造的缺失可执行文件路径，而是随后 `close()` 两次之后的 `receive()`。

`SFTPProcessTransport.read(_:deadline:)` 原先先读取 `output.fileHandleForReading.fileDescriptor`，然后才进入 `wait()` 检查 `closed`。macOS Foundation 在已关闭的 FileHandle 上访问这个属性会抛出 Objective-C 异常，来不及执行预期的 Swift `SFTPError.cancelled`。不能通过添加 `try?` 或忽略测试解决这类生命周期错误。

异常文本中的 `Operation timed out` 不能据此解释为真实 SSH 服务器连接超时：该失败点使用本机 `/bin/sh` 测试进程，没有连接服务器。也不需要重新安装 SSH 或修改服务器配置。

Apple 文档：
- [FileHandle.fileDescriptor](https://developer.apple.com/documentation/foundation/filehandle/filedescriptor)
- [FileHandle.close()](https://developer.apple.com/documentation/foundation/filehandle/close())
- [Handling Cocoa Errors in Swift](https://developer.apple.com/documentation/swift/handling-cocoa-errors-in-swift)

## 修复范围

在 `read(_:deadline:)` 入口先执行现有的 `check(deadline)`，再访问句柄和分配读取缓冲区。该检查同时覆盖关闭、取消和过期请求，保留 `wait()` 内的循环检查。关闭后的接收返回既有的 `SFTPError.cancelled`，不再访问已关闭的 FileHandle。

保留原有 11 个进程测试，并加强缺失可执行文件及关闭后读取的错误类型断言；新增 5 个用例，覆盖重复关闭后反复收发、EOF 后关闭、超时后关闭、取消后关闭和两个通道的关闭隔离。没有删掉或跳过失败用例。

本次不改变构建脚本、版本规则、依赖、工具栏、文件浏览界面、SSH 登录、ZMODEM 或 GitHub Actions 停用状态。进程通道继续在单一工作线程内使用；跨线程操作仍只使用已有取消标记，不宣称新增了并发 close/read 支持。

## 本轮验证

在 Linux / Swift 6.2.1 的隔离 Swift 包中，使用仓库原始 `SFTPProcess.swift`、`SFTPProtocol.swift`、`SSHControlPath.swift` 及进程测试，原始文件 Git blob 已与远端核对。

- 修改前的 11 项测试在 Linux 全部通过；这明确说明该环境没有复现用户 macOS 的 Objective-C 异常，不能把 Linux 通过当作 macOS 通过。
- 修复后的全部 16 项进程测试在 Debug 和 Release 均通过，0 失败、0 跳过。
- 随后 Debug、Release 各额外重复运行 5 次同一组 16 项测试，均通过。
- 两个修改后的 Swift 文件通过 `arm64-apple-macosx27.0` 目标语法解析；差异空白检查和检查顺序核对通过。语法解析不等同于 macOS 类型检查。
- 当前环境没有 macOS SDK；修复后的 macOS 完整 XCTest、Release 原生构建、DMG 打包和真实 SSH/SFTP 互操作尚未执行。隔离测试使用本地进程和字节流，不连接用户服务器。

## 本机复测

保留本地未提交修改；在工作区可快进更新时执行：

```bash
git switch main &&
git pull --ff-only origin main &&
bash scripts/build-and-run.sh
```

仍使用完整测试门禁，不使用跳过测试参数。成功完成整个流程后才会输出 `DMG: .../dist/Docklark_..._arm64.dmg`。新一轮完整日志仍在 `build/build.log`。
