# 已停用的 GitHub Actions 工作流

按项目维护者要求，原 `native-build.yml` 已移出 `.github/workflows/`，并使用 `.disabled` 扩展名保存，便于以后恢复。当前 `main` 不再包含启用的工作流；本地构建和测试脚本保持不变。

这不是仓库级 Actions 权限开关。当前 GitHub 连接未提供管理该开关的接口；仓库管理员可在 Settings → Actions → General → Actions permissions 中选择 Disable actions 并保存，以阻止其他分支和将来新增的工作流。已有运行记录不会因此被删除。

恢复自动构建需要管理员明确决定：先检查仓库权限，再将该文件放回 `.github/workflows/native-build.yml`。请不要在普通功能提交中擅自恢复。
