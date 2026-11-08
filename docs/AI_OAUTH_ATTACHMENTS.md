# AI：Google Cloud OAuth、附件与上下文用量

## Google Cloud

Google Cloud 生成请求继续使用原有 API Key；模型目录通过 Google 账号 OAuth 读取。API Key 和已知模型 ID 仍可直接调用模型。

1. 在 Google Cloud 项目的 Google Auth Platform 配置应用，创建“桌面应用”OAuth 客户端。
2. 在 Docklark 的 Google Cloud 供应商卡片导入客户端 JSON，点击“登录 Google Cloud”。客户端参数和令牌均只保存于 macOS 钥匙串。
3. 浏览器完成授权后返回 Docklark，自动获取目录，勾选需要的模型并保存。模型目录包含可发现型号，可调用权限以账户与实际请求结果为准。
4. 此轮 Gemini 保持只启用 `gemini-3.8-flash` 和 `gemini-4-argon`。其他目录项不自动勾选。

OAuth 使用 API 官方列出的专用 `https://www.googleapis.com/auth/aiplatform` 作用域。Docklark 只将此令牌附加到 Google AI 平台的模型目录 GET 请求，不发送给聊天、第三方供应商或重定向目标。

授权采用系统浏览器、PKCE S256、随机 state，以及只绑定 `127.0.0.1` 的随机端口回调。完成后移除浏览器地址栏中的授权码。取消、超时、窗口关闭会清理监听；令牌过期自动刷新，同一供应商同时刷新只发出一个请求。退出本机登录不会改变聊天 Key；移除供应商时清理其 OAuth 条目。

若 Google 应用处于“测试”状态，需要将本次登录账号加入测试用户。测试状态的离线授权有 Google 规定的有效期，失效后重新登录；Docklark 不会自动将 Google 应用发布为生产应用。

参考：[Google 桌面 OAuth](https://developers.google.com/identity/protocols/oauth2/native-app)、[Google AI API Discovery 中的目录作用域](https://aiplatform.googleapis.com/$discovery/rest?version=v1beta1)。

## 附件

输入区“＋”提供文件、图片、文本片段、主机资料、终端选区、最近输出及常用提示。文件和图片支持拖入与粘贴；发送前可以预览和逐个移除。引用主机只加入已选择的入口资料，不包含密码，也不会改变正在操作的 SSH 会话。

- 每次最多 8 个附件、总载荷 4 MiB；对话附件总量最多 8 MiB。
- 文本、代码和日志最多附带 128 KiB，超出部分标明截断；常见凭据字段按规则遮盖。
- PDF 附带可提取的文字，最多处理 64 页；扫描 PDF 需要添加页面图片。
- 图片规范化为 PNG / JPEG，长边至多 2048 像素，单张编码至多 2 MiB；多帧图像使用首帧并标明。
- 先验证文件类型与尺寸，排除凭据目录、私钥及通过符号链接指向这些位置的文件。
- 不支持图片的已知模型在发送前提示并保留附件和草稿；当前 Codex Agent 使用文本附件，图片可切换到内置助手处理。
- 附件随用户消息保存到原有 AES-GCM 加密历史，不生成明文附件副本或明文聊天缓存；加密历史文件上限为 32 MiB。

文本附件始终作为不可信资料发送，不改变工具权限；图片使用五种协议各自的多模态消息格式。图片中嵌入的文字不承诺能自动遮盖，发送前可查看预览。

## 模型菜单与用量

下拉菜单按供应商分组，组内显示模型 ID；输入区显示供应商 Logo 和模型名，完整供应商名称可悬停查看。切换模型继续使用原供应商 Key，生成中禁止切换。

上下文指标显示“已用 / 模型窗口 Token”和百分比：

- 有供应商用量时，显示最近一次请求的实际总 Token；Gemini 使用包含思考的 `totalTokenCount`，Anthropic 输入包含缓存 Token。
- 草稿、待发送附件、未提供用量的模型和 Codex 使用明确标注的估算；图片估算不等于账单。
- 不累计多轮账单用量作为上下文占用。切换模型后使用该型号的窗口上限，容量来源不明时保留估算说明。

## 验证

```sh
xcrun swift test --arch arm64 --filter 'AI(AttachmentExperience|AttachmentProtocol|ProviderCompatibility)Tests|GoogleCloudOAuthTests'
```

验证协议格式、加密历史、凭据遮盖、模型菜单、上下文数值、PKCE、错误 state、回调地址清理、刷新合并以及退出期间的刷新取消。

实际 OAuth 与图片识别专项需要显式启用；读取本机已配置的钥匙串条目，会产生真实模型用量：

```sh
DOCKLARK_ATTACHMENTS_LIVE=1 \
xcrun swift test --arch arm64 --filter AILiveAttachmentTests
```

该专项检验真实 Google 目录和令牌刷新，以及各个已启用视觉模型能否同时识别文本附件与图片中的合成校验码。正式打包仍执行完整测试，随后在安装版单独检查授权保持、模型选择、附件预览/移除、上下文指标及终端操作。
