# 旧版统一 SSH 密码库

> 当前运行时已切换至 [本地加密凭据库](LOCAL_CREDENTIAL_VAULT.md)。以下记录迁移来源、v1 格式及旧版验收历史，不代表当前运行时仍依赖钥匙串。

## 存储和授权

Docklark 使用本机登录钥匙串中的一个通用密码条目：

- service：`com.docklark.ssh-password-vault`
- account：`default`
- label：`Docklark SSH 密码库`
- 数据：版本为 1 的二进制 Property List；包含端点绑定的密码映射、已处理账户和待清理账户。
- 不启用 iCloud 同步，不将密码写入 `catalog.json`、日志或独立缓存文件。

新增、修改、删除连接密码都更新这个条目。删除最后一个密码时保留空库及迁移状态，避免旧条目重新成为有效密码。

第一次需要密码时，主进程通过串行后台队列读取整个库。多个窗口和连接共用成功读取后的内存缓存；退出进程后失效。SSH askpass 子进程仍只能通过已验证的主进程请求它所属连接的一次密码尝试，不能直接读取整个库。

现有 ad-hoc 签名方式不变。更新后的代码身份可能仍需重新获得一次密码库访问授权。“始终允许”由 macOS 保存当前应用身份的权限；只点“允许”、写操作和钥匙串锁定等情形仍可能再次提示，不能保证所有场景恰好一次。

## 首次迁移与恢复

启动工作区时只读取旧服务 `com.docklark.ssh-password` 的属性，检查当前密码连接引用的条目。有旧密码时显示迁移说明；也可从 **Docklark → 迁移已保存密码…** 手动启动、续传或重试清理。

迁移按当前连接目录逐条执行：

1. 读取旧密码；不存在计为缺失，拒绝访问或其他错误暂停迁移。
2. 将密码和检查点写入新库；已有新密码优先，不被旧密码覆盖。
3. 重新读取新库并核验整个载荷。
4. 核验成功后才删除旧条目，再保存清理结果。

停止操作不会强行关闭 macOS 的授权窗口；用户关闭当前系统窗口后，不再启动下一条迁移。已成功保存的进度保留。清理失败的密码可继续从新库读取，手动重试只核验、清理旧项，不重新读取旧密码。未迁移连接提示继续集中迁移，不在 SSH 认证过程中悄悄回退到逐台读取。

核验失败会使缓存失效；损坏或未知版本的数据不会被空库覆盖。删除密码先写入删除状态；即使旧条目清理失败，后续启动也不会恢复已删除的密码。

旧条目清理后，回退到不支持统一密码库的旧版 Docklark 需要重新保存密码。与当前连接无关的孤立旧条目不自动迁移或删除。

## 用户主动导出的加密备份

运行时密码仍仅保存在钥匙串。用户在连接导出窗口勾选“导出密码（加密备份）”时，允许创建独立的加密备份文件；明文载荷只在内存中编码，不写入 JSON、临时文件、日志、参数或环境变量。备份口令只用于本次操作，不保存到偏好设置或钥匙串。

`.docklark` v1 的二进制布局依次为：

| 字段 | 长度 / 值 |
| --- | --- |
| 格式标识 | UTF-8 `Docklark.connection-backup`，末尾一个 NUL 字节 |
| 格式版本 | 1 字节，值 1 |
| KDF 编号 | 1 字节，值 1，PBKDF2-HMAC-SHA256 |
| 迭代次数 | 4 字节大端，固定 600,000 |
| 随机盐 | 16 字节，每次独立生成 |
| AES-GCM nonce | 12 字节，每次独立生成 |
| 密文 | AES-256-GCM；明文为二进制 Property List |
| 认证标签 | 16 字节 |

从格式标识到 nonce 的整个头部作为 GCM 的附加认证数据。v1 只接受上述固定参数，未知版本、算法、迭代次数、超限和截断文件直接拒绝；口令错误与认证失败共用提示。口令按原始 UTF-8 字节派生密钥，不去除空格、不做 Unicode 归一化；两次确认按字节比较，避免视觉相同但实际密钥不同。盐及 nonce 使用系统安全随机源。文件总大小不超过 8 MiB，复用受保护导出接口创建 `0600` 文件，禁止覆盖现有文件或跟随目标符号链接。

解密后的载荷包含原有脱敏 `ConnectionArchive` 和以源连接 UUID 关联的密码记录；校验连接、数量、重复关联、未知关联和密码格式后才允许导入。导入为每条连接生成新 UUID，密码重新绑定到新凭据账户。只导出当前选定连接保存的 SSH 登录密码，不备份整个钥匙串。

导入在 `CatalogStore` 的凭据操作锁内预检最终配置大小，再用一次钥匙串写入批量新增密码，最后原子替换配置文件。新凭据账户若与已有或历史账户冲突，整批拒绝。失败补偿只移除本次插入的记录及对应迁移标记，保留其他账户；补偿不因调用者取消而中断。配置文件在替换前完成权限设置与写入刷新，替换后没有会触发凭据误回滚的权限设置步骤。进程或机器在两次提交之间崩溃仍可能留下孤立密码，不宣称跨资源崩溃原子性。

加解密在后台执行，UI 禁止重复启动本窗口的导入导出；窗口关闭后丢弃未提交结果。普通 JSON 导入导出完全不访问钥匙串。旧版 Docklark 继续使用 JSON 交换配置，不能打开新增加密格式；本格式不兼容 Xshell 专有会话文件。

## 验证

常规测试使用可注入替身，覆盖共享读取、并发写入、失败回滚、迁移续传、清理重试、删除防恢复以及授权等待期间关闭连接：

```sh
xcrun swift test --arch arm64 --no-parallel
```

加密备份回归使用测试密码库和一次性目录，覆盖普通 JSON 无钥匙串访问、所选连接过滤、缺失密码、旧密码迁移、跨密码库恢复、新 ID 绑定、批量失败补偿、取消及容量预检。加密测试包含独立 Python Property List / Node crypto 生成的固定样例、错误口令和篡改校验：

```sh
xcrun swift test --arch arm64 --no-parallel --filter 'ConnectionBackup|ConnectionManagementTests|CatalogSizeTests|PasswordVault'
```

保存窗口预览只使用空口令字段，不导出文件、不访问登录钥匙串。分别以 `zh-Hans` 和 `en` 运行以下命令可生成深浅主题截图：

```sh
DOCKLARK_UI_LANGUAGE=zh-Hans DOCKLARK_BACKUP_PREVIEW_DIR="$PWD/build/connection-backup-preview" \
  DOCKLARK_BACKUP_NATIVE_PREVIEW_DIR="$PWD/build/connection-backup-preview" \
  xcrun swift test --arch arm64 --no-parallel --filter ConnectionBackupUITests
```

换机验收另行使用专用测试连接：分别备份全部和所选连接，核对缺失密码提示；在另一台电脑先尝试错误口令和取消，再正确导入并完成真实 SSH 登录。检查同一主机的多条连接密码互不混用、已有连接未被覆盖，以及主机指纹确认仍保留。真实系统授权窗口、跨机恢复和安装包运行不由替身或窗口截图测试代替。

真实 Security API 测试需主动启用。它创建一次性钥匙串并限制全部查询范围，创建后立即恢复原钥匙串搜索列表，结束后删除测试钥匙串；不读取或修改登录钥匙串条目：

```sh
DOCKLARK_TEST_ISOLATED_KEYCHAIN=1 xcrun swift test --arch arm64 --no-parallel \
  --filter PasswordKeychainSystemTests
```

迁移进度窗口可在使用测试替身时生成截图：

```sh
DOCKLARK_UI_LANGUAGE=zh-Hans DOCKLARK_VAULT_PREVIEW_DIR="$PWD/build/password-vault-preview" \
  xcrun swift test --arch arm64 --no-parallel \
  --filter PasswordVaultIntegrationTests/testMigrationProgressWindowFitsLabelsAndControls
```

以下验收需要独立 macOS 测试账户和两份代码哈希不同的 ad-hoc 应用，不能由替身或同一测试进程的 API 测试代替：

- 用旧版保存至少三个测试连接，升级后集中迁移；核对实际系统授权、停止和继续操作。
- 再升级一次，授权“Docklark SSH 密码库”后依次连接全部机器，确认不再逐台要求钥匙串授权。
- 分别选择“允许”和“始终允许”，退出并重启应用，记录系统实际行为。
- 新增机器、修改密码、删除连接后重启，检查密码与连接对应关系。
- 锁定测试钥匙串后重启应用，检查取消授权、重新解锁和重试；不得覆盖原密码库。
- 使用测试 SSH 服务验证真实登录、重连和关闭标签；主机指纹确认仍须保留。

官方依据：[代码身份与 ad-hoc 签名](https://developer.apple.com/documentation/technotes/tn3127-inside-code-signing-requirements)、[钥匙串查询](https://developer.apple.com/documentation/security/secitemcopymatching(_:_:))、[macOS 钥匙串实现](https://developer.apple.com/documentation/technotes/tn3137-on-mac-keychains)。

## 2026-10-18 验证记录

- Apple Silicon、macOS 27、Xcode 27：环境检查及应用编译通过。
- 全量 XCTest：XShellMac 308 项通过；SessionCore 425 项通过、6 项按原有条件跳过，共 733 项通过。
- 后续修改完成后的相关回归：57 项全部通过，包含真实临时钥匙串迁移与更新测试。
- 中英文迁移进度窗口的浅色、深色截图已检查；临时钥匙串测试夹具已清理。
- 跨版本安装的 macOS 授权弹窗、真实 SSH 登录与锁定钥匙串后的交互仍待人工验收；上述自动化结果不代表这些场景已经验证。

## 2026-10-25 加密备份验证记录

- Apple Silicon / macOS 27：最终 arm64 Debug 产品编译通过。
- 最终全量 XCTest 共 986 项：XShellMac 480 项通过、2 项按条件跳过；SessionCore 496 项通过、8 项按条件跳过。合计 976 项通过、10 项跳过，无失败。
- 加密文件往返、独立 Python / Node 加密样例、篡改与错误口令、旧 JSON 无钥匙串访问、所选连接、缺失密码、迁移、跨测试密码库恢复、新 ID 绑定及失败补偿均通过。
- 原生保存窗口预览已在中英文下单独启用并通过，深浅主题截图已检查；全量测试中的该预览默认按条件跳过。双语资源语法和差异空白检查通过。
- 未打包或安装 DMG；真实换机恢复、系统钥匙串授权交互和真实 SSH 登录仍待人工验收。
