# DMG 安装包与版本管理

## 构建产物

`bash scripts/build-and-run.sh` 会生成优化的 arm64 应用及压缩只读 DMG，并打开 DMG；`--build-only` 不打开任何窗口，`--run-app` 直接运行临时构建应用。构建测试仍会创建离线 AppKit 测试窗口，但不连接服务器。最终应用放在 `build/stage.*/Docklark.app`，安装包和 SHA-256 校验文件放在 `dist/`。

DMG 中只有两个可见项目：左侧 Docklark.app、右侧指向 `/Applications` 的 Applications 符号链接。隐藏的 Finder 布局指定 660×360 窗口、112 像素图标及左右位置，不通过 AppleScript 控制 Finder。布局是本项目生成的数据，不含个人 Finder 历史。

构建依次执行：版本检查 → 版本规则/构建副本清理/许可证收集测试 → 核心/AppKit 测试 → Release 编译 → 版本写入 → 图标生成 → 许可证收集 → 本地签名 → hdiutil 压缩镜像 → 镜像验证 → 只读挂载 → 版本/链接/布局/应用签名检查 → 模拟拖拽复制后的签名检查 → 卸载 → 输出安装包与校验值。

脚本不操作真正的 `/Applications`。退出旧版后由用户拖动并确认 Finder 的替换提示；安装完成从 Applications 打开，再推出 DMG。已安装应用的配置位于原 Application Support 目录，正常替换 `.app` 不删除这些资料。

## 每提交递增，而不是每编译递增

`VERSION` 为基础三段版本，当前 `0.2.0`；`VERSION_BASE` 为固定起算提交。计算规则：

```text
patch = VERSION 中第三段 + git rev-list --first-parent --count VERSION_BASE..HEAD
显示版本 = major.minor.patch_提交日期（Asia/Shanghai, yyyy.mm.dd）
系统构建号 = git rev-list --first-parent --count HEAD
```

普通提交（包括只改文档）不需要编辑 VERSION；同一提交今天明天编译均保持相同版本，避免重建同一代码产生新版本。first-parent 主线合并算一个新提交，FF 合并保留每个主线提交的增量。不同未合入的分支不保证版本互相唯一，正式交付只以 main 为准；完整提交 SHA 同时写入应用与构建报告。

示例：`0.2.8_2026.10.12` → 下个提交 `0.2.9_2026.10.12` → 再下个提交 `0.2.10_2026.10.12`；日期变化不重置修订号。示例不是承诺当前仓库的精确版本，实际运行 `bash scripts/version.sh`。

未来发布新 major/minor 系列时由开发者显式调整 VERSION 和起算点；禁止回写/强推已发布主线来“重置”版本。没有自动版本提交、自动 tag 或自动发布到官网。

## 系统字段与显示字段

Apple 的 `CFBundleShortVersionString` 要求纯数字三段，因此不把下划线/日期直接塞进这个字段：

| 字段 | 含义 |
| --- | --- |
| CFBundleShortVersionString | 三段数字，用于系统版本识别 |
| CFBundleVersion | 递增的纯数字构建号 |
| DocklarkDisplayVersion | 完整 `x.x.x_yyyy.mm.dd`，用于关于页与 DMG 文件名 |
| DocklarkCommit | 实际构建的完整 Git SHA |
| DocklarkVersionDate | 按北京时间取的提交日期 |

打包前后再次核对 HEAD 和构建输入；未提交的源码/资源/脚本、浅克隆、缺失起算点会失败并给出说明，不自动 commit、不强制覆盖本地文件。源码档案没有 Git 历史时不能伪造准确版本，应使用完整 Git 克隆。CI 已改用完整历史，每次 main 提交都进行检查。

## 官网图标和外观

图标来源和固定提交记录在 `Resources/Brand/README.md`。构建不访问官网，系统图标由 Xcode `actool` 编译 `Resources/Docklark.icon`，输出 `Assets.car`；ICNS 作为兼容资源保留。运行时共享矢量渲染器在内存中切换 Dock 图标，不改动已签名资源。图标编译元数据在 `build/icon-info.plist` 和 `build/icon-assets.json`，由 CI 保存作为核查证据。

## Finder 布局与依赖

`Resources/DMG/FinderLayout.dsstore.gz` 为可重现的布局模板。正常编译仅用系统 gzip 解压，不安装第三方包。需要重新生成布局时才在隔离 Python 环境安装 `ds-store==1.3.3` 和 `mac-alias==2.2.3` 并运行 `scripts/dev/make-dmg-layout.py`。生成器项目为 MIT 许可；本应用不嵌入这些 Python 库。

## 验证范围

`test-version.sh` 在临时 Git 仓库测试递增、文档/空提交、同提交重建、北京时间跨日、分离 HEAD、脏源码拒绝、9→10、浅克隆及恢复、无效版本格式。不会修改全局 Git 配置；测试提交关闭签名和 hooks。

`collect-third-party-notices.sh REPOSITORY_ROOT OUTPUT_DIRECTORY` 将项目根目录的 `LICENSE`（Docklark 的 MIT 许可）、`THIRD_PARTY.md` 和依赖根目录的 `LICENSE*`、`COPYING*`、`NOTICE*` 文件收集到应用的 `Contents/Resources/ThirdPartyNotices`。同名依赖优先使用 `Vendor`，忽略 SwiftPM 留存的旧缓存副本，避免混合不同版本的许可证。通过系统 `install -m 0644` 写入打包文件，可替换已有只读目标，不修改源文件的内容和权限；复制错误会中止打包。

`test-third-party-notices.sh` 使用临时目录覆盖只读缓存、Vendor 与缓存内容不同时的来源优先级、仅缓存/仅 Vendor、已有只读目标、重复执行、全部通知文件模式、空依赖和含中文/空格路径，并检查源文件保持不变及失败传播。统一构建入口在 Swift 编译前运行此测试，现有 macOS CI 同步覆盖。

原生打包测试会验证镜像可读、Applications 指向正确、应用和镜像版本一致、签名在复制后仍有效。Finder 实际显示和鼠标拖拽仍需用户在 macOS 27 上验收，不把读取布局数据说成已用真实鼠标安装。旧的非开放接口编译错误已修正；快捷键路由测试使用明确的 key-window 状态正/负用例，保留生产环境真实焦点检查，不要求 CI 宿主抢占桌面焦点。

## 分发边界

这是本机编译用途的 ad-hoc 签名，不包含 Developer ID 证书、Apple 公证或官网上传。DMG 只是容器形式，不会自动获得系统信任。对外发布需另行配置合规签名、公证和下载发布流程；不禁用 Gatekeeper、不偷偷清除用户下载的隔离属性。

参考：Apple CFBundleShortVersionString / CFBundleVersion 文档、macOS distribution 文档；dmgbuild/ds_store 的布局读写接口。
