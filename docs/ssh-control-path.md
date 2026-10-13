# SSH 复用套接字路径过长导致连接退出

## 原因

资源监控为应用管理的 SSH 连接启用了 `ControlMaster=yes`。原路径由带连字符的会话 UUID 和连接代次 UUID 组成：

```text
/tmp/docklark-<36 字符 UUID>/m-<36 字符 UUID>
```

这个路径是 89 个 ASCII 字节。OpenSSH 的 `muxserver_listen` 先追加 `.` 和 16 个随机字符，在临时路径上绑定，再用硬链接发布最终路径。因此实际绑定路径为 106 字节。

Darwin 的 `sockaddr_un.sun_path` 容量是 104 字节，还必须容纳结尾的 NUL；路径正文最多 103 字节。OpenSSH 报 `unix_listener: path ... too long for Unix domain socket` 后以 255 退出。Docklark 随后返回本地终端，并非已保存连接配置被删除。后量子密钥交换警告是另一件事，不是这次退出的原因。

源码依据：
- Apple `sun_path`：https://developer.apple.com/documentation/kernel/sockaddr_un/1541426-sun_path
- OpenSSH `muxserver_listen`：https://github.com/openssh/openssh-portable/blob/master/mux.c
- OpenSSH `unix_listener`：https://github.com/openssh/openssh-portable/blob/master/misc.c
- 后量子密钥交换提示：https://www.openssh.org/pq.html

## 修复范围

`SSHControlPath.sessionDirectory` 只去掉目录 UUID 的 4 个连字符，保留全部 UUID 位，不截断随机标识。目录仍由 `SessionBridge` 创建，权限仍是 0700；创建、控制回调、本地 shell 和关闭清理均使用同一目录。

```text
/tmp/docklark-<32 字符 UUID>/m-<36 字符 UUID>
```

最终路径为 85 字节；加临时后缀为 102 字节，加 NUL 为 103 字节，满足 Darwin 容量限制。仍使用 `/tmp`，不使用可能过长的 macOS `TMPDIR`，也不把它展开为 `/private/tmp`。

主连接参数和监控目标现在共享路径校验：路径正文最多 86 字节，为 OpenSSH 后缀和 NUL 留出空间；同时拒绝路径穿越、额外子目录、配置展开符、空白及控制字符。若路径不合法，主连接明确使用 `ControlMaster=no`、`ControlPath=none`、`ControlPersist=no`，监控目标不成立；不能让无效监控路径阻断正常 SSH 登录，也不能误用其他主连接。

每个标签的目录仍不同，重连仍使用新的连接代次 UUID。监控的 `ProxyCommand=/usr/bin/false`、非交互认证和主机校验策略不变，防止复用失败后新建 TCP 连接或反复索要凭据。没有修改连接配置、钥匙串、密钥交换算法、监控默认 5 秒间隔、终端/文件传输流程、版本规则、构建脚本或 GitHub Actions 停用状态。

## 验证与验收

本轮 Linux Swift 6.2.1 隔离验证使用两个真实核心源码文件、原有 8 项 `RemoteMetricsTests` 及新增 14 项 `SSHControlPathTests`：21 项通过，1 项因缺少 `/usr/bin/ssh` 跳过，0 失败。覆盖原长度回归、86/87 字节边界、路径拒绝与降级、标签和重连隔离、1000 次路径生成，以及真实 Linux Unix socket 的绑定、硬链接发布和连接。Linux 验证不等同于 macOS SSH 联调。

新增 1 项 macOS `SSHControlPathIntegrationTests`，验证真正的 `SessionBridge` 目录、权限、控制回调路径及关闭清理；本轮未执行。原生 macOS 编译、完整 XCTest、真实 OpenSSH 登录/监控/堡垒机与 ZMODEM 联调、DMG 打包也未执行。源码语法解析不能替代这些验证。

在 macOS 上拉取并构建后验收：

1. 完全退出旧 Docklark，安装并启动新构建；不需要删除或重新创建原有连接。
2. 使用原密码连接、私钥连接及堡垒机入口登录，确认不再出现套接字路径过长和退出码 255。
3. 同时打开多个标签并重连，确认互不串用监控通道；默认每 5 秒采集，非 Linux 或不允许 exec 的入口不应影响终端登录。
4. 验证断开返回本地终端、手动 SSH、Vim、拖拽上传及 `sz` 下载没有回归。
