# V100 Strata 离线部署、调频与压测记录

记录一台 Tesla V100-SXM2-32GB 云机上以 FBR 工具调整 HBM 频率、部署 Strata 与 Qwen 模型、制作离线包、运行单路和并发测试，并接入 CPA、Magpie 与 Langfuse 的过程。文档覆盖 Strata 0.1.45、0.2.25 和 0.2.27 等不同阶段。

> 最近一次模型部署和认证推理验收记录于 2026-12-05。2026-12-06 复查时 SSH 被远端关闭，本文中的现场状态均注明测量日期，不代表 12 月 6 日实时状态。

## 最近部署：SC117 Qwen4-35B-A3B

2026-12-05 在云端 V100 上核验了 SC117 的 Qwen4 UD-Q4_K_M 部署。健康检查报告模型已加载、最大上下文为 229376；认证 API 请求返回 HTTP 200 并生成 `DEPLOY_OK`。该冒烟请求只输出 4 tokens，不能当作速度或并发压测结果。

| 项目 | 最近现场核验值 |
|---|---|
| 系统与 GPU | CentOS 7.9 x86_64，Tesla V100-SXM2-32GB，NVIDIA 驱动 550.78 |
| Strata / 引擎 | Strata 0.2.27 / metrics 报告引擎 0.1.74.2 |
| 模型 ID | `qwen4-35b-a3b-sc117-abliterated-ud-q4-k-m` |
| API 兼容别名 | `qwen4-35b-a3b-ud-q4-k-m` |
| 上下文 / 服务并行 | 229376 tokens / 3 路 |
| 服务地址 | `http://<主机>:8801/v1`；健康检查 `http://<主机>:8801/health` |
| HBM 与硬件状态 | 1053 MHz；GPU/HBM 36/34°C；易失性不可纠错 ECC 0 |

模型文件在 `/data/models/Qwen4-35B-A3B-SC117-UD-Q4_K_M/`，两个 GGUF 分片合计 35,184,587,040 bytes。Strata 使用 `/data/strata-qwen4/runtime/sc117-ud-q4-k-m-20261205/artifacts/` 下的 trunk、pack 和 tokenizer，并复用标准 Qwen4 UD-Q4_K_M 的 PLE 第二分片。模型来源和离线部署命令见[部署手册](docs/Qwen4-35B-A3B-SC117-UD-Q4_K_M-离线部署.md)。截至最近一次记录，SC117 版本尚无 1/2/4/6/8 并发实测。

## Qwen4 标准版并发结果（2026-12-05）

下表来自标准 Qwen4 UD-Q4_K_M，而不是上面的 SC117 变体。Strata 引擎 0.1.74.2，配置上下文上限 229376，实际 4 个引擎槽位；客户端并发 1/2/4/6/8，每档 3 轮，共 63/63 请求成功。每个请求使用约 800 词提示词、最多生成 256 tokens，关闭 reasoning，流式读取 usage，并使用不同 nonce。TTFT 从请求发出计到首个内容，因此包括排队时间。

| 客户端并发 | 成功/请求 | 整批吞吐 P50 (tok/s) | 每请求解码 P50 (tok/s) | TTFT P50 / P95 (s) | TPOT P50 (ms/token) | 延迟 P50 / P95 (s) |
|---:|---:|---:|---:|---:|---:|---:|
| 1 | 3/3 | 82.16 | 87.95 | 0.215 / 0.230 | 11.37 | 3.12 / 3.34 |
| 2 | 6/6 | 122.10 | 69.64 | 0.333 / 0.496 | 14.36 | 3.88 / 4.18 |
| 4 | 12/12 | 187.98 | 54.07 | 0.569 / 0.879 | 18.50 | 5.14 / 5.44 |
| 6 | 18/18 | 173.17 | 55.13 | 0.757 / 5.377 | 18.14 | 5.56 / 8.51 |
| 8 | 24/24 | 200.19 | 54.61 | 3.086 / 5.940 | 18.31 | 7.79 / 10.32 |

8 路的整批吞吐最高；客户端超过 4 个实际槽位后会排队，TTFT 和整体延迟上升。压测采样最高显存占用 28,947 MiB，GPU 利用率最高 98%，GPU 温度最高 52°C，主机可用内存最低 12,286 MiB，易失性不可纠错 ECC 为 0。229376 是服务配置的容量上限，不是本次提示词长度。结果归档：`/data/strata-qwen4/runtime/benchmarks/2026-12-05/qwen4-v100-229376-concurrency-1405/`。

### 1080 MHz 的完整测试未完成

FBR 已锁定 NDIV 80。短请求在负载期间观测到 HBM 实频 1080 MHz，GPU/HBM 峰值约 43°C，易失性 ECC 计数为 0；但完整并发压测的预热请求返回 HTTP 200 后没有生成 token，Strata 日志出现 `non-finite logits`。因此没有 1080 MHz 的有效并发速度对照。监控脚本停止测试并回退至 1053 MHz，服务重新加载后 ECC 仍为 0。记录目录：`/data/strata-qwen4/runtime/benchmarks/2026-12-05/qwen4-v100-229376-1080mhz-run-063233/`。

最近一次核查中，V100 解锁状态为 1053 MHz（NDIV 78），Strata 健康检查通过。公开仓库不保存 API 密钥、root 密码或模型权重。

### 云机日志与状态复核

```bash
cd /data/strata-qwen4
docker compose ps qwen4
docker compose logs --tail 100 qwen4
curl -fsS http://127.0.0.1:8801/health
/opt/v100-strata/FBR-RAM-Downloader/target/release/v100-unlock status
nvidia-smi --query-gpu=clocks.current.memory,temperature.gpu,temperature.memory,ecc.errors.corrected.volatile.total,ecc.errors.uncorrected.volatile.total --format=csv
find runtime/benchmarks/2026-12-05 -maxdepth 2 -name summary.json -o -name REPORT.md
```

## 先看结论

- 云机：CentOS 7、V100-SXM2 32GB、NVIDIA 驱动 550.78；后续测试时内存约 46 GiB。离线部署及历史并发测试使用 Strata 0.1.45、CUDA 12.2 镜像和 sm_70 引擎；2026-12-04 单槽优化使用 Strata 0.2.25、引擎 0.1.73。
- V100 HBM 工具实测：原厂约 877.5 MHz；1053、1080 MHz 的 6 分钟拷贝带宽中位数分别为 **931.33、955.14 GB/s**，按读写合计。本卡 1134 MHz 出现不可纠正 ECC、Xid 48/63 和 1 页退役；这不是稳定档位。
- 1053 与 1080 的同配置单路对照：四条共 640 输出 token，按 token 总数 / 解码时间合计为 **66.69 → 68.24 tok/s**，仅为一次小样本对照。
- 单次最高记录为 **84.9 tok/s**，来自 1080 MHz、8192 上下文的一条 707 输入 / 512 输出请求，按引擎 `timings.predicted_per_second` 统计。峰值不等于稳定速度；不能声称该配置全局最优。长请求还出现过非有限 logits 失败。
- 2026-12-04 在 262144 上下文、IQ3_XXS、单槽、1053 MHz 下，将 MTP 调为 4 并启用 `--suffix-draft 3`；7 请求候选组 P50 为 90.77 tok/s，正式配置上线后的 3 请求复核为 **85.41 tok/s**，相比同轮基线 59.67 tok/s 高 43.1%。样本较少，见[优化记录](docs/单槽优化-2026-12-04.md)及[原始证据](evidence/optimization-20261204/)。
- 两种模型在 229376 上下文**容量上限**、实际 8 槽下的 2/4/6/8 并发各测 3 轮，每种模型 60/60 请求成功；IQ3_XXS 的 8 并发每路解码 P50 **4.71 tok/s**，整批吞吐 P50 **27.38 tok/s**。短请求不等于验证 229376 token 实际输入。
- 一轮计划 24 小时的测试按用户要求于 **23 小时 6 分**提前结束，4880 成功、632 最终失败；不能称作 24 小时稳定通过。

频率、吞吐和安全边界均只适用于这张卡、这次负载和测试时的环境，不能据此推断所有 V100 的物理上限。

## 文档导航

1. [离线包清单和部署步骤](docs/离线部署.md)
2. [V100 调频与故障回退](docs/V100解锁与故障.md)
3. [压测、日志和结果解释](docs/压测与性能.md)
4. [并发测试明细](benchmarks/并发测试报告.md)
5. [Strata API、CPA、Magpie 和 Langfuse 接入](integration/Magpie-Langfuse-Strata.md)
6. [云机手工操作记录](docs/手工操作记录.md)
7. [2026-12-04 单槽优化与证据](docs/单槽优化-2026-12-04.md)
8. [优化版 Strata 启动 JSON 示例](deploy/strata-v100-iq3-xxs-optimized.example.json)
9. [精简四件套（Strata 0.2.25 / IQ3_XXS）部署手册](docs/部署手册.md)
10. [SC117 Qwen4-35B-A3B 离线部署手册](docs/Qwen4-35B-A3B-SC117-UD-Q4_K_M-离线部署.md)

## 离线包在哪里

本地工作区先后制作了两套离线归档（本 Git 仓库包含校验清单、配置示例与文档，**不包含模型、镜像和大文件归档**；目标机无法仅凭 `git clone` 完成部署）：

- **2026-12-04 精简四件套（Strata 0.2.25 / 引擎 0.1.73，约 8.06 GiB）**：位于 `E:\project\v100-unlock\离线包\`，包含 `strata-v100-toolchain.tar`、`v100-strata-opt.tar.gz`、`strata-upgrade-0225.tar.gz`、`strata-v100-runtime.tar.gz`，配合目标机 `/data/models/IQ3_XXS` 两片 GGUF（70.63 GiB）使用；解压后通过包内脚本离线生成 `tokenizer/` 与 39.97 GiB `experts.bin`，已在云机完成恢复启动验证，详见 [部署手册](docs/部署手册.md) 与 [离线部署第 8 章](docs/离线部署.md#8-2026-12-04-精简四件套strata-0225--iq3_xxs恢复与排障实录)。
- **2026-12-01 完整分卷包（Strata 0.1.45，约 220.62 GiB）**：包含 IQ3_XXS、IQ3_S、两套预生成专家包、MTP、镜像、FBR 源码/离线 Rust 依赖与历史证据；异机 GPU 推理仍须在目标机现场验收，详见 [离线部署第 1–7 章](docs/离线部署.md)。

## 项目结构

```text
deploy/       Compose 和离线包配置生成工具
offline/      归档清单、SHA-256 与原包 deploy.sh
fbr/          V100 频率封装脚本
benchmarks/   可复核的测试方法和结果
evidence/    脱敏配置、逐请求记录、硬件采样及日志
docs/         部署、性能与操作过程
integration/  Magpie、CPA、Langfuse 接入
```

上游项目：[FBR-RAM-Downloader](https://github.com/FBR-ROM/FBR-RAM-Downloader)；NVIDIA 诊断命令：[NVIDIA SMI 文档](https://docs.nvidia.com/deploy/nvidia-smi/index.html)。
