# SFTP 辅助入口校验与文件列表图标

## 本轮日志证据（2026-10-14）

上传的运行日志包含旧版本与新版本的多个运行周期，必须按 `run`、`source_commit` 和 `generation` 区分，不能把旧记录中的 `control_path_invalid` 当作最新版本的失败点。

在 `0.2.36_2026.10.14` / 构建 46 / `3ac85dd` 的运行周期中：

1. `control_path_validated` / `control_directory_created` 已成功；路径为 48 字节。
2. SSH 登录后，套接字检查为 `ready`，目录权限 0700、套接字权限 0600，归属检查通过。
3. 打开 SFTP 时，`sftp_endpoint_failed` 报 `SessionCore.SSHConnectionChannelError`，错误码 2，对应 `invalidEndpoint`。
4. 此时监控配置中 `has_target=false`，没有启动监控 SSH 子进程，也没有开始 SFTP 协议握手。

源码链条是 `SSHSession.prepareConnectionChannel()` → `SSHConnectionChannel.init` → `RemoteMonitorTarget.init`。后者拒绝参数后，被包装为 `invalidEndpoint`；SFTP 和监控共用该入口，所以两者一起不可用。上一次短路径调整已经越过了原先的阻塞点，本次属于后续参数校验失败，不是远端目录为空，也不是日志证明了服务器没有 SFTP 或 exec 权限。

日志没有记录当时主机/用户名的原文及各个旧校验谓词，无法进一步证明究竟是哪一个谓词或某个特定 macOS/Foundation 实现异常。截图中看起来正常的主机和用户名，也不能代替对实际运行字符串的检查。

## 本次代码调整

新增 `SSHEntryValidation`，让 `RemoteMonitorTarget` 和 `SFTPEndpoint` 使用同一套判定和诊断结果，移除两处重复的 `CharacterSet` 主机校验块及其绑定方法引用。主机通过显式 ASCII 字节规则验证，用户名使用 Swift Unicode 属性拒绝空白、控制和格式字符，保留合法 Unicode 登录名。

保留原来的主机字符白名单、主机 253 字节/用户名 256 字节上限、端口 1～65535、禁止以 `-` 开头和应用专用控制路径规则。不自动裁剪或改写已经认证的主机/用户名，不修改主终端认证方式和启动参数。Linux/macOS 指标主机名的控制字符检查也改用同一个标准库标量判定，避免在后续解析阶段继续依赖绑定的 `CharacterSet.contains`。

校验成功时 DEBUG 记录 `endpoint_validated`；拒绝时 INFO 等级也保留 ERROR `endpoint_validation_failed`。新增字段包括：

- `endpoint_validator=endpoint-ascii-v1`、`consumer`、`generation`。
- `control_path_ok`、`host_present`、`host_length_ok`、`host_prefix_ok`、`host_ascii_ok`。
- `port_ok`、`user_present`、`user_length_ok`、`user_prefix_ok`、`user_characters_ok`。
- `failed_checks`、输入字节数和首个非法字符的位置；不包含主机/用户名原文、具体非法字符、密码或命令。

通道包装失败还记录 `connection_channel_failed` 及原始安全错误元数据，不再只留下最外层错误码。界面文案加入 `DL-SSH-ENDPOINT`，不再直接暗示一定是用户填错参数。

辅助进程原有 `ProxyCommand=/usr/bin/false`、`BatchMode=yes`、主机指纹校验、连接代次隔离全部保留。校验通过只是取得入口元数据，不等于远端接受了 SFTP/exec；不会回退到另一次 TCP 连接或重新索取密码。

## 文件名称前的图标

本地和远端文件列表的名称列统一使用可复用的 `NSTableCellView`，在文件名左侧显示 16×16 图标；不增加新列，不改变现有排序、选择、双击和拖放操作。原有目录前的 `▸` 字符被真正的文件夹图标替代。

- 本地普通文件和目录通过 `NSWorkspace.icon(forFile:)` 取得系统图标，包括应用和有自定义图标的目录。
- 远端文件仅按条目类型和扩展名通过 `NSWorkspace.icon(for:)` 选择系统图标，不把远端路径当成本地路径，也不为图标下载远端文件。
- 文件夹、符号链接、无扩展名可执行文件和未知文件有对应的类型图标或通用回退。已标记为符号链接和特殊文件的条目不进入本地文件图标查询。
- 图标按可见行延迟查询，使用最多 512 项的缓存；刷新目录时清空缓存。只读取图标，不修改系统返回的共享图片对象。

远端图标不是服务器文件的缩略图或自定义 Finder 图标。图标变更不放宽符号链接、特殊文件及覆盖目标的传输限制。

## 验证结果与限制

Linux x86_64 / Swift 6.2.1，使用通过 GitHub 连接读取并核对 Git blob 的相关源码构建独立验证包；验证包不替代仓库原有 `Package.swift`，不提交生成物或用户日志。

- Debug 与 Release 在警告视为错误下，各运行新增 26 项可移植测试，26 通过、0 失败、0 跳过。
- 覆盖主终端配置到通道、监控与 SFTP 的完整元数据构造链，IPv4、域名、IPv6、Unicode 用户名、ASCII 白名单、非法输入、字节长度及端口边界、代次隔离、安全启动参数和诊断脱敏。
- 覆盖 1,000 个新生成入口，以及本地 Linux 实际指标脚本、旧内核无 MemAvailable 样本和 Darwin 指标样本解析。
- 图标选择策略覆盖本地/远端隔离、文件夹、扩展名、可执行权限、链接和特殊文件、路径越界、未知类型回退。
- 用上传日志中的 4 个已就绪套接字路径及截图中的两组入口形态，执行 8 组本地构造检查；新旧源码在 Linux 均可通过。这不是在 macOS 复现旧异常，也不是连接用户目标服务器。
- 两份 AppKit 源码及新增 6 项原生图标/名称列测试通过 Apple arm64 目标语法解析。6 项原生测试未运行；语法解析不等于 macOS SDK 类型检查、链接或界面运行。

未执行仓库全量测试、macOS 原生构建、DMG 打包及用户目标机器的 SSH/SFTP/资源监控联调。不能据此宣称真实连接已经恢复，也不能把 Linux 构造成功当成旧校验错误机制已被复现。

更新后在 Mac 运行 `bash scripts/build-and-run.sh --build-only`，退出旧应用并替换安装。选择“帮助 → 日志等级 → DEBUG”，新建或重新连接 SSH 标签，再打开 SFTP 并等待两个监控周期；发生问题后导出诊断日志。当前入口若能正常解析，下一步应出现 `connection_channel_ready`、SFTP `protocol_ready` / `directory_listed` 或监控 `sample_ready`；若失败，按新日志中的失败阶段继续排查。
