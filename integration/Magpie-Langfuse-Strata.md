# Strata API、CPA、Magpie 与 Langfuse

## 数据流与已验证范围

```text
Magpie / Agent
    │  cpa/v100-strata
    ▼
Windows CLIProxyAPI (CPA) :8317
    │  provider: v100-cloud-strata, alias: v100-strata
    ▼
SSH 本地转发 :18180  ──►  云机 Strata :8800/v1

Magpie ── OTLP ──► Langfuse :3001/api/public/otel
```

2026-12-02 的原机曾实际验证 CPA 和 Magpie 对话、Strata 认证及 Langfuse Observations 中同一 trace 下的 `chat v100-strata` Generation 与 `gateway cpa/v100-strata` Span。地址、端口、凭据和客户端版本都可能变化；下文为复用方法，不代表新机器已验证。

Strata 的 API key、CPA 客户端访问 key、Langfuse 项目的 public/secret key 与 Langfuse 网页账户密码是不同凭据。不要把实际值提交到 Git 仓库或粘贴进日志。

## 1. Strata API

云机当前历史配置：`/data/strata-v100-runtime/config-mtp.json`、模型 `qwen3.8-flash-next-iq3_xxs`、host 8800。本文离线部署示例生成 `config-compose.json`；请根据实际部署路径读取密钥。基础 URL 为 `http://<服务器>:<端口>/v1`，请求使用 Bearer 认证。历史公网映射端口不是稳定资产，按云平台实际映射核对。

```bash
curl -fsS http://127.0.0.1:8800/health
docker compose -f /data/strata-v100-runtime/docker-compose.yml ps
```

在部署目录用 [离线推理验收](../docs/离线部署.md#6-认证推理验收) 的 Python 程序验证 `/v1/chat/completions`，密钥在进程中读取。`/health` 的 `max_context` 是服务实际容量，客户端单独修改模型元数据不会扩大引擎上下文。

## 2. Windows SSH 本地转发

如果 CPA 与云机通过 SSH 连通，可使用本地转发；以下使用占位符，替换服务器、SSH 端口及私钥路径：

```powershell
ssh -N -L 127.0.0.1:18180:127.0.0.1:8800 `
  -i '<SSH私钥路径>' -p <SSH端口> <用户>@<云机地址>
```

只在已核验目标机 host key 后连接。该命令前台运行，窗口关闭则隧道停止；历史手动隧道没有验证开机自启。无隧道时，也可使用已核验的受保护公网映射，CPA 的 base URL 必须改为对应地址。

## 3. CLIProxyAPI（CPA）

示例片段对应原机观察到的 `api-keys.openai-compatibility` 结构。将条目合并到现有 YAML 列表，勿覆盖其他 provider；CPA 版本可能不同，最终以安装版本的配置模板为准。

```yaml
api-keys:
  openai-compatibility:
    - name: v100-cloud-strata
      disabled: false
      base-url: http://127.0.0.1:18180/v1
      keys:
        - api-key: "<STRATA_API_KEY>"
          proxy-url: ""
      models:
        - name: qwen3.8-flash-next-iq3_xxs
          alias: v100-strata
          max-context-length: 262144
```

通过 CPA 配置方式填写目标 Strata key，并另行配置 CPA 对客户端的访问 key。修改后在合适的空闲时间让 CPA 重载配置；原环境通过重启生效。确认模型别名和实际聊天请求都返回成功，而不仅是模型列表存在：

```powershell
$env:CPA_KEY = Read-Host 'CPA 客户端密钥'
$headers = @{ Authorization = "Bearer $env:CPA_KEY" }
Invoke-RestMethod -Uri 'http://127.0.0.1:8317/v1/models' -Headers $headers
$body = @{ model='v100-strata'; messages=@(@{role='user';content='6乘7是多少？只输出整数。'}); max_tokens=32; stream=$false } | ConvertTo-Json -Depth 8
Invoke-RestMethod -Method Post -Uri 'http://127.0.0.1:8317/v1/chat/completions' -Headers $headers -ContentType 'application/json' -Body $body
Remove-Item Env:CPA_KEY
```

交互输入在本例中可见；避免录屏或把输入复制到共享文档。预期回答 42。

## 4. Magpie 接入 CPA/Strata

1. 启动 CPA 并核对上一节的模型列表和对话。
2. 在 Magpie 的 Providers 中添加或检查 CPA，OpenAI-compatible URL 指向 `http://127.0.0.1:8317/v1`，认证使用 **CPA 客户端 key**。
3. 刷新模型并选择 `cpa/v100-strata`，上下文元数据设为 262144。原环境也使用过命令 `magpie provider models cpa +v100-strata`；不同版本请以 `magpie --help` 为准。
4. 从 Magpie 发起真实对话，核对回答、模型名称及实际上下文。原机 Magpie gateway 为本机 3425，地址仍以运行实例配置为准。

Magpie 配置通常在 Windows 用户目录下 `.config/magpie/providers.json`；该文件含密钥，不要复制进仓库。直接把 Strata 作为 provider 也是一种部署选择，但本次实际验证路径是 **Magpie → CPA → Strata**。

## 5. Magpie 接入 Langfuse

在可访问的 Langfuse 创建项目 public key 和 secret key。Magpie 的 `.config/magpie/settings.json` 中 `otel` 对象使用以下结构；认证值是 `Basic base64(public_key:secret_key)`，不包含示例空格：

```json
{
  "otel": {
    "enabled": true,
    "endpoint": "http://127.0.0.1:3001/api/public/otel",
    "headers": {
      "Authorization": "Basic <BASE64_PUBLIC_COLON_SECRET>",
      "x-langfuse-ingestion-version": "4"
    }
  }
}
```

这是结构示例，修改已有设置时应**只合并 `otel` 字段，保留其余设置**；可在 Magpie 设置界面填写。原机曾验证该 endpoint 与 header，有效值因 Langfuse 实例及部署方式变化而变化。设置文件包含敏感认证，不能提交或公开。

验证顺序：Langfuse 页面可访问 → Magpie 通过 `cpa/v100-strata` 完成一次真实推理 → 在 Langfuse 项目的 Observations/Traces 按正确时区扩大时间窗口，找到对应 Generation 和 gateway Span。OTLP 写入接口是 POST，浏览器对 `/api/public/otel/v1/traces` 做 GET 返回 405 不能单独说明配置失败；导入也可能存在延迟。官方说明：[Langfuse OpenTelemetry 集成](https://langfuse.com/integrations/native/opentelemetry)。
