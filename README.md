# V100 部署 SC117 Qwen4-35B-A3B

在 Tesla V100-SXM2-32GB 云服务器上，通过 Strata 部署 `Qwen4-35B-A3B SC117 Abliterated UD-Q4_K_M`，使用 Docker Compose 提供 OpenAI 兼容接口。

模型来源：[SC117/Qwen4-35B-A3B-abliterated-UD-GGUF](https://huggingface.co/SC117/Qwen4-35B-A3B-abliterated-UD-GGUF)。完整的离线文件校验、解压和启动步骤见 [SC117 离线部署手册](docs/Qwen4-35B-A3B-SC117-UD-Q4_K_M-离线部署.md)。

## 部署配置

下表为 2026-12-05 的云机核验记录。2026-12-06 复查时 SSH 被远端关闭，当前运行状态需要在机器恢复连接后重新确认。

| 项目 | 配置 |
|---|---|
| 系统 | CentOS 7.9 x86_64 |
| GPU / 驱动 | Tesla V100-SXM2-32GB / NVIDIA 550.78 |
| Strata / 引擎 | Strata 0.2.27 / 0.1.74.2 |
| Docker 镜像 | `local/strata-qwen4-runtime:cuda12.6` |
| 模型 ID | `qwen4-35b-a3b-sc117-abliterated-ud-q4-k-m` |
| API 兼容别名 | `qwen4-35b-a3b-ud-q4-k-m` |
| 最大上下文 | 229376 tokens |
| 服务并行槽位 | 3 |
| API 端口 | 8801，Compose 使用 host 网络 |
| HBM 档位 | 1053 MHz |

## 模型和运行文件

两个 SC117 GGUF 模型分片位于 `/data/models/Qwen4-35B-A3B-SC117-UD-Q4_K_M/`，合计 35,184,587,040 字节。运行时使用预生成的 trunk、pack 和 tokenizer，并复用对应的 PLE 分片：

```text
/data/strata-qwen4/
├── docker-compose.yml
├── .env                         # API 密钥
└── runtime/
    ├── config.json              # Strata 服务配置
    └── sc117-ud-q4-k-m-20261205/artifacts/
        ├── trunk40.gguf
        └── pack-trunk40/        # pack 和 tokenizer

/data/models/Qwen4-35B-A3B-GGUF/UD-Q4_K_M/
└── Qwen4-35B-A3B-UD-Q4_K_M-00002-of-00002.gguf  # PLE
```

本仓库保存文档，不包含模型权重、离线镜像或运行密钥。离线部署所需文件为 `strata-qwen4.tgz`、`strata-qwen4-ple.tar`、`strata-qwen4-image.tar` 和校验清单 `SHA256SUMS`。其中 `strata-qwen4.tgz` 使用 XZ 格式，按手册用 `tar -xJpf` 解压；归档在完整写入后校验。

## 启动与检查

准备好运行目录、镜像和目标机的 `.env` 后，在服务器执行：

```bash
cd /data/strata-qwen4
docker compose config --quiet
docker compose up --pull never -d qwen4
docker compose ps qwen4
docker compose logs --tail 100 qwen4
curl -fsS http://127.0.0.1:8801/health
```

健康检查应显示 `loaded: true` 和 SC117 模型 ID。OpenAI 兼容 API 根地址为 `http://<主机>:8801/v1`；认证推理示例和 API 密钥设置方式见离线部署手册。

查看显存频率、温度和 ECC：

```bash
/opt/v100-strata/FBR-RAM-Downloader/target/release/v100-unlock status
nvidia-smi --query-gpu=clocks.current.memory,temperature.gpu,temperature.memory,ecc.errors.corrected.volatile.total,ecc.errors.uncorrected.volatile.total --format=csv
```

## 验收结果

2026-12-05 健康检查显示 SC117 模型已加载，认证推理返回 HTTP 200，输出 `DEPLOY_OK`，共 4 个输出 tokens。当时 GPU/HBM 温度为 36/34°C，易失性不可纠错 ECC 为 0。

该次验收确认了短请求可以生成内容。SC117 模型的 1/2/4/6/8 并发速度和 229376-token 长输入尚无实测结果；229376 是配置的上下文上限。
