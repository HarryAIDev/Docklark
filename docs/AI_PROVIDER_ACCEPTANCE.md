# 多供应商与自适应表格验收

## 配置

- OpenAI 官方连接使用 Responses；Kimi、DeepSeek 使用 Chat Completions；Gemini 使用 GenerateContent。
- Kimi K3 / K3.1 Pro 的官方模型 ID 为 `kimi-k3` / `kimi-k3.1-pro`，官方端点自动使用 `max_completion_tokens`；自定义兼容端点保留所选字段。
- DeepSeek 模型 ID 为 `deepseek-flash` / `deepseek-v4-pro`；Gemini 为 `gemini-3.8-flash` / `gemini-4-argon`。
- Google Cloud 的生成地址可以使用 `https://aiplatform.googleapis.com/v1beta1/projects/PROJECT_ID/locations/global/publishers/google`。API Key 写入本地加密库，不写在 URL 或配置 JSON 中。
- Google Cloud 的 Model Garden 目录要求 OAuth。Key 能调用模型，并不代表能读取目录；界面明确提示此限制，支持“添加模型”后逐个勾选，不伪造获取成功。AI Studio 与 Cloud 的凭据、地址和 API 限制需匹配。
- 模型容量来自列表、已知模型规格或用户覆盖；未知模型继续显示估算。工具续传保留 Kimi / DeepSeek 的推理字段与 Gemini 的签名和调用 ID。

官方参考：[Kimi K3.1 Pro](https://platform.kimi.com/docs/guide/kimi-k3-1-pro-quickstart)、[DeepSeek 模型](https://api-docs.deepseek.com/zh-cn/quick_start/pricing/)、[Gemini Cloud](https://docs.cloud.google.com/gemini-enterprise-agent-platform/models/guides/gemini-4-argon)。

## 自动回归

```sh
xcrun swift test --arch arm64 --filter 'AI(AdaptiveTable|ProviderCompatibility|ExperienceRefresh|StreamingExperience|QueryInterface)Tests'
```

覆盖内容比例、2 / 3 列、窄窗口、整点宽度、不产生空白列或多余横向滚动条、完整末行、外层滚动、流式列宽稳定、手动模型添加、Kimi 参数兼容、Google Cloud 目录错误及 Google Key 遮盖。

真实 API 专项需要显式启用。测试读取本机现有供应商配置和本地加密库，不从环境变量接收 Key。以下命令产生真实 API 用量：

```sh
DOCKLARK_MULTI_PROVIDER_LIVE=1 \
DOCKLARK_MULTI_PROVIDER_MODELS=kimi-k3,kimi-k3.1-pro,deepseek-flash,deepseek-v4-pro,gemini-3.8-flash,gemini-4-argon,gpt-6.1-terra \
xcrun swift test --arch arm64 --filter AIMultiProviderAcceptanceTests
```

该专项验证普通 / 流式回答、工具批次与多轮续传。工具结果是明确标注的合成数据，不作为真实 SSH 证据；普通测试跳过真实请求。

## 安装版实机验收

1. 四家供应商的已启用模型可切换，每家只配置一次 Key。
2. 使用内置助手和默认的“替我判断”，询问当前目录、操作系统及磁盘，核对终端可见的实际命令、退出码与汇总。
3. 继续查询 CPU、内存、进程或服务；多条工具调用串行执行，逐条回传，任务完成后给出实际结果。
4. 两列表格短标签占较少宽度，长内容获得更多空间；缩放窗口、在表格内滚动、复制 Markdown / CSV、放大查看，末行完整可见。
5. 在隔离测试目录验证审批。“逐条批准”下查询也应弹窗。“替我判断”下查询应直接执行，拒绝写入后应无文件生成。“完全信任”下同一写入无需二次批准，核对文件内容。切换到新连接后应回到“替我判断”。验证取消任务、手动上翻和返回最新消息。
6. 正式打包通过完整测试后覆盖安装；核对安装应用、源码与远端提交一致。报告记录具体版本与实机证据；不能将模拟或合成工具结果写成实机通过。
