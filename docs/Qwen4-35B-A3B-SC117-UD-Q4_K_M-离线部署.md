# Qwen4-35B-A3B SC117 UD-Q4_K_M 离线部署手册

本文对应 2026-12-05 在 Tesla V100-SXM2-32GB 上运行并验收的 Strata 部署。模型来自 [SC117/Qwen4-35B-A3B-abliterated-UD-GGUF](https://huggingface.co/SC117/Qwen4-35B-A3B-abliterated-UD-GGUF)，使用 UD-Q4_K_M 量化。

## 1. 部署基线

| 项目 | 当前已核对值 |
|---|---|
| 系统与架构 | CentOS 7.9 x86_64 |
| GPU / 驱动 | Tesla V100-SXM2-32GB / NVIDIA 550.78 |
| Docker / Compose | Docker 20.10.17 / Compose 2.24.7 |
| Strata / 引擎 | Strata 0.2.27 / 引擎 0.1.74.2 |
| 离线镜像 | local/strata-qwen4-runtime:cuda12.6 |
| 活跃模型 ID | qwen4-35b-a3b-sc117-abliterated-ud-q4-k-m |
| 兼容别名 | qwen4-35b-a3b-ud-q4-k-m |
| 端口 / 网络 | TCP 8801，Compose 使用 host 网络 |
| 运行配置 | 最大上下文 229376，KV resident 20480，3 路并行（2026-12-05 现场配置核验） |

离线机必须已有可用的 NVIDIA 驱动、Docker Engine 和 NVIDIA Container Runtime。下面的模型归档和镜像归档不包含宿主机驱动、Docker 安装包或 NVIDIA Container Toolkit。若归档和解压目录都放在 /data，建议至少预留 150 GiB；若归档保存在外部介质，/data 仍应留出约 80 GiB 放运行目录、PLE 权重和导入后的镜像。

## 2. 离线文件

把以下文件放在同一目录，例如 /data/offline/：

| 文件 | 内容 / 用途 |
|---|---|
| strata-qwen4.tgz | /data/strata-qwen4/ 运行目录快照，含 Strata 源码、配置、预生成 trunk 与 pack |
| strata-qwen4-ple.tar | Compose 运行时所需的 PLE GGUF 分片，解压后放在 /data/models/... |
| strata-qwen4-image.tar | local/strata-qwen4-runtime:cuda12.6 的 docker save 归档 |
| SHA256SUMS | 三个离线归档的完整性清单，在打包完成后生成 |

### 2.1 压缩格式与密钥

当前 strata-qwen4.tgz 的生成命令使用 tar cJf，实际压缩格式是 **XZ**，虽然扩展名是 .tgz。应使用 tar -xJf 解压，不能使用 tar -xzf。打包进程退出后，先检查归档：

~~~bash
file /data/offline/strata-qwen4.tgz
tar -tJf /data/offline/strata-qwen4.tgz >/dev/null
~~~

主归档来自完整运行目录，包含 .env 文件及配置备份。.env 有 STRATA_API_KEY，请按敏感文件保管；部署到新主机时按第 5 节生成新密钥并覆盖它。不要把现有 .env 密钥复制进部署文档或公开仓库。

### 2.2 生成并核对 SHA-256

在打包端等 strata-qwen4.tgz 完整写入，并确认 tar -tJf 成功后生成统一清单：

~~~bash
cd /data
sha256sum strata-qwen4.tgz strata-qwen4-ple.tar strata-qwen4-image.tar > SHA256SUMS
sha256sum -c SHA256SUMS
~~~

在离线目标机上，对收到的文件执行同一条 sha256sum -c SHA256SUMS。PLE GGUF 本体应为 11520258240 字节，SHA-256 为：

~~~text
419b93856e79a6f2338160d98d3b6b75042c57786af92c3010405b7b808dc4b4
~~~

PLE 离线 tar 当前大小为 11520266240 字节，SHA-256 为：

~~~text
e8c305fbd876947c8197ff71457f7e66c10f3aee376eb46b448c5870297d6cda
~~~

Docker 镜像导出文件约 7.09 GiB；镜像 ID 应为：

~~~text
sha256:4e984d459acfb8f95bf1a34ab97fab0d68e4b6093d8c4f5f55afc9dfedf0c38c
~~~

本次镜像归档 SHA-256：

~~~text
ec169351cf8cd78a15bc662573a3b23750be12c52558d842105056725ee9adc6
~~~

## 3. 目标机预检

以 root 执行。确认目标机与当前验证基线兼容、/data 已挂载，并且 Docker 可访问 GPU：

~~~bash
uname -m
cat /etc/centos-release
nvidia-smi
docker version --format 'Server: {{.Server.Version}}'
docker compose version
docker info --format '{{json .Runtimes}}' | grep -q '"nvidia"' && echo 'NVIDIA runtime OK'
df -h /data
~~~

目标机应为 Linux x86_64，具备 32 GiB 级别的 V100 显存。复制三个归档和 SHA256SUMS 到 /data/offline/，先校验再解压。不要在离线目标机运行 docker pull。

## 4. 导入镜像和模型文件

~~~bash
cd /data/offline
sha256sum -c SHA256SUMS

# 导入已保存的容器镜像；命令不访问网络。
docker load -i strata-qwen4-image.tar
docker image inspect local/strata-qwen4-runtime:cuda12.6 \
  --format 'ID={{.Id}} size={{.Size}}'

# 主归档实际为 XZ，解压后会恢复 /data/strata-qwen4。
tar -xJpf strata-qwen4.tgz -C /data

# PLE 包内路径从 Qwen4-35B-A3B-GGUF 开始，解压到 /data/models。
mkdir -p /data/models
tar -xpf strata-qwen4-ple.tar -C /data/models
~~~

确认配置依赖的 PLE 文件存在且哈希正确：

~~~bash
PLE=/data/models/Qwen4-35B-A3B-GGUF/UD-Q4_K_M/Qwen4-35B-A3B-UD-Q4_K_M-00002-of-00002.gguf
test "$(stat -c %s "$PLE")" = 11520258240
echo '419b93856e79a6f2338160d98d3b6b75042c57786af92c3010405b7b808dc4b4  '"$PLE" | sha256sum -c -
~~~

确认 Compose 配置中的 --ple-gguf 指向上面的文件，并且新模型 trunk、pack 和 tokenizer 已解压：

~~~bash
grep -n -A1 -- '--ple-gguf' /data/strata-qwen4/runtime/config.json
test -s /data/strata-qwen4/runtime/sc117-ud-q4-k-m-20261205/artifacts/trunk40.gguf
test -s /data/strata-qwen4/runtime/sc117-ud-q4-k-m-20261205/artifacts/pack-trunk40/dense.bin
test -s /data/strata-qwen4/runtime/sc117-ud-q4-k-m-20261205/artifacts/pack-trunk40/tokenizer/vocab.json
~~~

运行服务只需要预生成的 trunk40.gguf、pack/tokenizer 和 PLE 分片；重新打包模型时才需要原始第一片 GGUF。

## 5. 设置目标机 API 密钥

Compose 会从 /data/strata-qwen4/.env 读取 STRATA_API_KEY。覆盖归档中的 .env，为目标机设置新密钥：

~~~bash
cd /data/strata-qwen4
umask 077
read -r -s -p '输入目标机 STRATA_API_KEY: ' STRATA_API_KEY
printf '\n'
printf 'STRATA_API_KEY=%s\n' "$STRATA_API_KEY" > .env
unset STRATA_API_KEY
chmod 600 .env
~~~

密钥不会回显到终端。不要把它写进 shell 命令参数、部署文档或版本库。

## 6. 离线启动

先校验 Compose 文件，再使用 --pull never 明确禁止拉取镜像：

~~~bash
cd /data/strata-qwen4
docker compose config --quiet
docker compose up --pull never -d qwen4
docker compose ps qwen4
docker compose logs --tail 100 qwen4
~~~

首次加载可能需要几分钟。健康检查显示 loaded: true 且模型 ID 为 SC117 版本后再发推理请求：

~~~bash
curl -fsS --max-time 5 http://127.0.0.1:8801/health
~~~

Compose 使用 host 网络，服务端口由配置中的 8801 决定；若需从其他主机访问，请在目标机防火墙中仅放行所需来源到 TCP 8801。

## 7. 认证推理验收

下面的验收脚本从 .env 读取密钥，不会打印密钥；分别请求新模型 ID 和兼容别名：

~~~bash
python3 - <<'PY'
import json
from pathlib import Path
from urllib.request import Request, urlopen

env = {}
for line in Path('/data/strata-qwen4/.env').read_text().splitlines():
    if '=' in line and not line.lstrip().startswith('#'):
        k, v = line.split('=', 1)
        env[k.strip()] = v.strip()
key = env['STRATA_API_KEY']
url = 'http://127.0.0.1:8801/v1/chat/completions'
for model in (
    'qwen4-35b-a3b-sc117-abliterated-ud-q4-k-m',
    'qwen4-35b-a3b-ud-q4-k-m',
):
    body = {
        'model': model,
        'messages': [{'role': 'user', 'content': '把全角字母 ＡＢＣ 转成半角，只输出结果。'}],
        'temperature': 0,
        'max_tokens': 16,
        'stream': False,
    }
    req = Request(url, data=json.dumps(body).encode(), headers={
        'Content-Type': 'application/json', 'Authorization': 'Bearer ' + key,
    })
    with urlopen(req, timeout=180) as response:
        result = json.load(response)
        answer = result['choices'][0]['message']['content'].strip()
        print(response.status, model, repr(answer))
        assert response.status == 200 and 'ABC' in answer
PY
~~~

当前配置下健康接口为 http://<目标机地址>:8801/health，OpenAI 兼容 API 根地址为 http://<目标机地址>:8801/v1。模型最大上下文配置为 229376 tokens；离线部署完成不等于已验证该最大长度，长上下文应按实际输入另行验收。

## 8. 日常检查与停止

~~~bash
cd /data/strata-qwen4
docker compose ps qwen4
docker compose logs --tail 100 qwen4
curl -fsS http://127.0.0.1:8801/health
docker compose stop qwen4
~~~

归档和镜像文件可在确认部署成功后移至离线介质保存。保留 SHA256SUMS，并单独保管目标机 .env。
