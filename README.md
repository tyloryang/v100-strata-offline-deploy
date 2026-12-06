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

Git 仓库保存文档，模型权重和离线镜像需要另行准备。SC117 离线部署所需文件为 `strata-qwen4.tgz`、`strata-qwen4-ple.tar`、`strata-qwen4-image.tar` 和校验清单 `SHA256SUMS`。其中 `strata-qwen4.tgz` 使用 XZ 格式，按手册用 `tar -xJpf` 解压；归档在完整写入后校验。

## GitHub Release 离线附件

附件上传到 [GitHub Releases](https://github.com/tyloryang/v100-strata-offline-deploy/releases)。截至 2026-12-06，Release 仍为草稿，大文件正在上传；下表列出本次准备的附件，最终以 Release 页面上传完成的文件为准。

| 附件 | 作用 |
|---|---|
| `strata-upgrade-0227.tar.gz` | Strata 0.2.27 升级目录归档，包含源码和构建产物；用于恢复该版本的引擎及工具。 |
| `strata-v100-runtime.tar.gz.part001`、`.part002`、`.part003` | V100 运行时归档的三个分卷，包含运行配置、Compose 文件及 MTP 等运行文件。合并后得到 `strata-v100-runtime.tar.gz`。这是 V100 通用运行时，部署 SC117 还需要其专用运行目录。 |
| `strata-v100-toolchain.tar.part001`、`.part002` | 工具链 Docker 镜像归档的两个分卷，合并后得到 `strata-v100-toolchain.tar`，可用 `docker load` 导入 `local/strata-v100-toolchain:cuda12.2`。SC117 手册使用的镜像另行准备。 |
| `v100-strata-opt.tar.gz` | V100 频率工具、FBR 源码与二进制、离线 Rust 工具链及带宽测试脚本，解压目标为 `/opt`。 |
| `v100-offline-deploy.md` | V100 通用工具链和运行时的离线部署手册；其中具体版本和文件名需要与实际附件核对。 |
| `qwen4-sc117-offline-deploy.md` | SC117 模型的离线部署手册，包括专用运行目录、PLE 和镜像的校验与启动步骤。 |
| `SHA256SUMS` | 上传附件及分卷的 SHA-256 清单，用于下载后检查文件是否完整。 |
| `SHA256SUMS.original` | 合并后四个归档的 SHA-256 清单；运行时对应脱敏版归档。 |

SC117 所需的 `strata-qwen4.tgz`、`strata-qwen4-ple.tar`、`strata-qwen4-image.tar` 和 GGUF 模型权重不在本次附件中，需另外准备。运行时归档的 `config-mtp.json` 和 `config-v0.2.25.json` 中的 API 密钥已替换成占位符，部署时需设置自己的密钥。

下载全部附件到同一目录后，在 Linux 上校验并合并分卷：

```bash
sha256sum -c SHA256SUMS
cat strata-v100-runtime.tar.gz.part001 strata-v100-runtime.tar.gz.part002 strata-v100-runtime.tar.gz.part003 > strata-v100-runtime.tar.gz
cat strata-v100-toolchain.tar.part001 strata-v100-toolchain.tar.part002 > strata-v100-toolchain.tar
sha256sum -c SHA256SUMS.original
```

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
