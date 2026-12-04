# V100 Strata 离线部署、调频与压测记录

记录一台 Tesla V100-SXM2-32GB 云机上，以 FBR 工具调节 HBM 显存频率，部署 Strata 0.1.45 和 Qwen3.8-Flash-Next IQ3 模型，进行单路、并发与长时间运行测试，并通过 CPA、Magpie 接入 Langfuse 的过程。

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

## 离线包在哪里

实物离线包位于原 Windows 工作区 `E:\project\v100-unlock\离线包\V100-Strata-0.1.45-20261201`，总归档约 **220.62 GiB**，需通过移动硬盘或其他受控存储传输。本 Git 仓库包含校验清单和脚本，**不包含模型、镜像和大文件分卷**；目标机无法仅凭 `git clone` 完成部署。

包内含 IQ3_XXS、IQ3_S、专家包、MTP、Strata 镜像、FBR 源码/已编译工具、离线 Rust 依赖和历史证据。目标机上的 GPU 推理尚未进行离线部署验收。详细版本、校验、容量和执行顺序见 [离线部署](docs/离线部署.md)。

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
