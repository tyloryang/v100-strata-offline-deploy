#!/usr/bin/env bash
# fbr-v100.sh
# Tesla V100 上从源码编译并调试 FBR-RAM-Downloader / v100-unlock。
# 默认安全：不安装仓库预编译二进制，不写 sudoers，不执行 install.sh，
# 拒绝 1107 MHz。压力测试在显存温度超过 85C 或可纠正 ECC 增加时自动恢复出厂时钟。
# 本脚本不替你安装 NVIDIA 驱动或 CUDA（见同目录 README-zh.md）。
set -euo pipefail

SCRIPT_NAME="$(basename "$0")"
FBR_REPO_URL="https://github.com/FBR-ROM/FBR-RAM-Downloader"
FBR_SRC="${FBR_SRC:-${HOME}/src/FBR-RAM-Downloader}"
FBR_BIN="${FBR_BIN:-${FBR_SRC}/target/release/v100-unlock}"
PERSIST_BIN="/usr/local/sbin/v100-unlock"
PERSIST_UNIT="/etc/systemd/system/v100-unlock.service"
HBM_TEMP_LIMIT="${HBM_TEMP_LIMIT:-85}"
STRESS_DEFAULT_MINUTES=30

# 与上游 v100-unlock/src/card.rs 中 Tesla V100 PCI 设备 ID 一致。
V100_DEVICE_IDS="1db0 1db1 1db2 1db3 1db4 1db5 1db6 1db7 1db8 1dbd 1df0 1df2 1df5 1df6"

usage() {
  cat <<EOF
用法: ${SCRIPT_NAME} <子命令> [参数]

子命令:
  preflight          检查 PCI、resource0、lockdown、驱动、ECC、温度（只读）
  install-deps       安装编译依赖和 rustup，不装 NVIDIA 驱动，不跑 install.sh
  build              从 GitHub 源码 git clone 并用 cargo 编译 v100-unlock
  dryrun             以 root 执行: v100-unlock apply --dry-run（只勘察，不写寄存器）
  unlock [1053|1080] 解锁显存时钟，默认 1053；1080 使用 apply --sprint；拒绝 1107
  verify             用 v100-unlock status（硬件计数器）核对，并提示带宽测试
  stress [分钟]      默认 ${STRESS_DEFAULT_MINUTES} 分钟；显存温度>${HBM_TEMP_LIMIT}C 或可纠正 ECC 增加则自动 restore
  watch              每秒打印温度、ECC、nvidia-smi 上报的显存时钟（上报值可能仍是 877）
  restore            执行: v100-unlock restore，回到出厂时钟
  persist-enable     安装开机 oneshot（驱动起来后执行 apply 到 1053），用的是本机源码编出的二进制
  persist-disable    关闭并移除该 systemd 单元

环境变量:
  FBR_SRC     源码目录，默认 \$HOME/src/FBR-RAM-Downloader
  FBR_BIN     v100-unlock 路径，默认 \$FBR_SRC/target/release/v100-unlock
  HBM_TEMP_LIMIT  压力测试显存温度上限，默认 85

本脚本绝不运行仓库的 install.sh，也不安装 demo/ 里的预编译文件或 sudoers 规则。
EOF
}

log()  { printf '%s\n' "$*"; }
ok()   { printf '[ok] %s\n' "$*"; }
warn() { printf '[warn] %s\n' "$*" >&2; }
err()  { printf '[error] %s\n' "$*" >&2; }

die() {
  err "$*"
  exit 1
}

have() { command -v "$1" >/dev/null 2>&1; }

is_root() { [[ "$(id -u)" -eq 0 ]]; }

run_root() {
  if is_root; then
    "$@"
  elif have sudo; then
    sudo "$@"
  else
    die "需要 root 权限才能执行: $*"
  fi
}

ensure_cargo_env() {
  if have cargo && have rustc; then
    return 0
  fi
  if [[ -f "${HOME}/.cargo/env" ]]; then
    # shellcheck disable=SC1091
    source "${HOME}/.cargo/env"
  fi
}

pkg_install() {
  local pkgs=("$@")
  if have apt-get; then
    run_root apt-get update
    run_root env DEBIAN_FRONTEND=noninteractive apt-get install -y "${pkgs[@]}"
  elif have dnf; then
    run_root dnf install -y "${pkgs[@]}"
  elif have yum; then
    run_root yum install -y "${pkgs[@]}"
  else
    die "未找到 apt-get、dnf 或 yum，请手动安装: ${pkgs[*]}"
  fi
}

list_v100_bdfs() {
  local dir vendor device bdf
  [[ -d /sys/bus/pci/devices ]] || return 0
  for dir in /sys/bus/pci/devices/*; do
    [[ -f "${dir}/vendor" && -f "${dir}/device" ]] || continue
    vendor="$(tr -d '[:space:]' < "${dir}/vendor")"
    device="$(tr -d '[:space:]' < "${dir}/device")"
    vendor="${vendor#0x}"
    device="${device#0x}"
    vendor="$(printf '%s' "${vendor}" | tr 'A-F' 'a-f')"
    device="$(printf '%s' "${device}" | tr 'A-F' 'a-f')"
    if [[ "${vendor}" == "10de" ]]; then
      for id in ${V100_DEVICE_IDS}; do
        if [[ "${device}" == "${id}" ]]; then
          bdf="$(basename "${dir}")"
          printf '%s\n' "${bdf}"
        fi
      done
    fi
  done
}

need_built_bin() {
  if [[ ! -x "${FBR_BIN}" ]]; then
    die "找不到已编译的 v100-unlock: ${FBR_BIN}。请先运行: ${SCRIPT_NAME} build"
  fi
  # 拒绝误用仓库自带的预编译 demo 二进制。
  local resolved demo
  resolved="$(readlink -f "${FBR_BIN}" 2>/dev/null || printf '%s' "${FBR_BIN}")"
  demo="$(readlink -f "${FBR_SRC}/demo/v100-unlock" 2>/dev/null || true)"
  if [[ -n "${demo}" && "${resolved}" == "${demo}" ]]; then
    die "拒绝使用仓库 demo/v100-unlock 预编译文件。请用 ${SCRIPT_NAME} build 从源码编译。"
  fi
}

v100_cmd() {
  need_built_bin
  run_root "${FBR_BIN}" "$@"
}

query_gpu() {
  local fields="$1"
  if ! have nvidia-smi; then
    return 1
  fi
  nvidia-smi --query-gpu="${fields}" --format=csv,noheader,nounits 2>/dev/null || return 1
}

is_number() {
  [[ "$1" =~ ^[0-9]+([.][0-9]+)?$ ]]
}

max_numeric_field() {
  # 从多行/逗号分隔的 nvidia-smi 输出里取最大数值；全是 N/A 则打印空。
  local raw="$1" max="" token
  raw="$(printf '%s' "${raw}" | tr ',' ' ' | tr '\n' ' ')"
  for token in ${raw}; do
    token="$(printf '%s' "${token}" | tr -d '[:space:]')"
    case "${token}" in
      ""|"N/A"|"[N/A]"|"NA") continue ;;
    esac
    if is_number "${token}"; then
      if [[ -z "${max}" ]]; then
        max="${token}"
      else
        max="$(awk -v a="${max}" -v b="${token}" 'BEGIN { print (b+0 > a+0) ? b : a }')"
      fi
    fi
  done
  printf '%s' "${max}"
}

sum_numeric_field() {
  local raw="$1" token sum=0 seen=0
  raw="$(printf '%s' "${raw}" | tr ',' ' ' | tr '\n' ' ')"
  for token in ${raw}; do
    token="$(printf '%s' "${token}" | tr -d '[:space:]')"
    case "${token}" in
      ""|"N/A"|"[N/A]"|"NA") continue ;;
    esac
    if is_number "${token}"; then
      seen=1
      sum="$(awk -v a="${sum}" -v b="${token}" 'BEGIN { printf "%.0f", a+b }')"
    fi
  done
  if [[ "${seen}" -eq 1 ]]; then
    printf '%s' "${sum}"
  fi
}

cmd_preflight() {
  local failed=0
  log "=== preflight ==="
  log "主机名: $(hostname 2>/dev/null || true)  内核: $(uname -srm)"
  if have systemd-detect-virt; then
    log "虚拟化: $(systemd-detect-virt 2>/dev/null || echo unknown)"
  elif [[ -r /sys/class/dmi/id/product_name ]]; then
    log "DMI 产品: $(tr -d '\0' < /sys/class/dmi/id/product_name)"
  fi

  log ""
  log "--- PCI (NVIDIA) ---"
  if have lspci; then
    lspci -nn | grep -i -E 'nvidia|3d controller|vga compatible' || log "lspci 未列出 NVIDIA 设备"
  else
    warn "未安装 lspci（pciutils）"
  fi

  log ""
  log "--- Tesla V100（按 PCI ID 识别，含 PG500/PG503/V100S）---"
  local bdfs bdf res
  bdfs="$(list_v100_bdfs || true)"
  if [[ -z "${bdfs}" ]]; then
    warn "sysfs 里没有匹配的 Tesla V100 PCI ID。若卡已直通，请确认客户机里 lspci 能看到该卡，且未被宿主机占用。"
    failed=1
  else
    while IFS= read -r bdf; do
      [[ -n "${bdf}" ]] || continue
      res="/sys/bus/pci/devices/${bdf}/resource0"
      if [[ -e "${res}" ]]; then
        ok "${bdf} 存在 resource0: ${res}"
      else
        warn "${bdf} 没有 resource0，客户机可能未正确直通 BAR"
        failed=1
      fi
    done <<< "${bdfs}"
  fi

  log ""
  log "--- IOMMU ---"
  if [[ -d /sys/kernel/iommu_groups ]]; then
    local ng
    ng="$(find /sys/kernel/iommu_groups -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l | tr -d ' ')"
    ok "本机可见 IOMMU 组数量: ${ng}"
    if [[ -n "${bdfs}" ]]; then
      while IFS= read -r bdf; do
        [[ -n "${bdf}" ]] || continue
        if [[ -L /sys/bus/pci/devices/${bdf}/iommu_group ]]; then
          log "  ${bdf} 组: $(readlink -f "/sys/bus/pci/devices/${bdf}/iommu_group")"
        fi
      done <<< "${bdfs}"
    fi
  else
    log "本机没有 /sys/kernel/iommu_groups。"
    log "在 VFIO 客户机里这通常正常：IOMMU 分组发生在宿主机。客户机里只要 lspci 和 resource0 可见即可。"
  fi

  log ""
  log "--- Secure Boot / lockdown ---"
  if have mokutil; then
    mokutil --sb-state 2>/dev/null || warn "mokutil --sb-state 失败"
  else
    log "未安装 mokutil，跳过 Secure Boot 查询（yum/dnf 或 apt 安装 mokutil）"
  fi
  if [[ -r /sys/kernel/security/lockdown ]]; then
    local ld
    ld="$(tr -d '\0' < /sys/kernel/security/lockdown)"
    log "lockdown: ${ld}"
    if printf '%s' "${ld}" | grep -q '\[integrity\]\|\[confidentiality\]'; then
      warn "内核 lockdown 已启用，mmap PCI BAR0 很可能返回 EPERM。解锁前需要关掉 lockdown，或不用 Secure Boot。"
      failed=1
    else
      ok "lockdown 看起来未处于 integrity/confidentiality 模式"
    fi
  else
    log "没有 /sys/kernel/security/lockdown（多半表示未启用 lockdown）"
  fi

  log ""
  log "--- 权限 ---"
  if is_root; then
    ok "当前是 root"
  else
    log "当前不是 root。勘察和写入寄存器需要: sudo ${SCRIPT_NAME} ..."
  fi

  log ""
  log "--- NVIDIA 驱动 / ECC / 温度 ---"
  if have nvidia-smi; then
    nvidia-smi -L || true
    log ""
    query_gpu "name,driver_version,pci.bus_id,persistence_mode,ecc.mode.current,ecc.mode.pending,temperature.gpu,temperature.memory,ecc.errors.corrected.volatile.total,ecc.errors.uncorrected.volatile.total,clocks.current.memory,clocks.current.sm" \
      | sed 's/^/  /' || warn "nvidia-smi 查询失败"
    local ver
    ver="$(query_gpu "driver_version" | head -n1 | tr -d ' ' || true)"
    if [[ "${ver}" =~ ^595|^620|^59[6-9]|^6[0-9] ]]; then
      warn "驱动版本 ${ver} 可能已不属于仍支持 Volta/V100 的 R580 分支。官方矩阵里 Volta 的最后驱动分支是 R580。"
    elif [[ "${ver}" =~ ^580 ]]; then
      ok "驱动 ${ver} 属于 R580 分支（官方写明是 Volta/V100 的最后支持分支）"
    elif [[ -n "${ver}" ]]; then
      log "驱动版本 ${ver}。编译 sm_70 请用 CUDA 12.x 工具包；运行侧优先 R580。"
    fi
  else
    warn "未找到 nvidia-smi。请先在客户机安装 R580 数据中心驱动后再解锁。"
  fi

  if have nvcc; then
    log ""
    log "nvcc: $(nvcc --version | tail -n1)"
    if nvcc --version 2>/dev/null | grep -q 'release 13'; then
      warn "CUDA 13 已去掉 Volta（sm_70）的离线编译。请用 CUDA 12.9 这类 12.x 工具包来编译带宽测试或推理引擎。"
    fi
  fi

  log ""
  if [[ "${failed}" -ne 0 ]]; then
    warn "preflight 发现需要处理的问题（见上方 warn）。"
    return 1
  fi
  ok "preflight 通过"
}

cmd_install_deps() {
  log "=== install-deps（只装编译工具，不安 NVIDIA 驱动，不跑 install.sh）==="
  local apt_pkgs=(build-essential git curl ca-certificates pkg-config pciutils mokutil)
  local rpm_pkgs=(gcc gcc-c++ make git curl ca-certificates pkgconfig pciutils mokutil)
  if have apt-get; then
    pkg_install "${apt_pkgs[@]}"
  else
    pkg_install "${rpm_pkgs[@]}"
  fi

  ensure_cargo_env
  if have cargo && have rustc; then
    ok "已有 Rust: $(rustc --version)"
    return 0
  fi
  if ! have curl; then
    die "需要 curl 才能安装 rustup"
  fi
  log "安装 rustup（官方 https://sh.rustup.rs ）"
  curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y --default-toolchain stable
  # shellcheck disable=SC1091
  source "${HOME}/.cargo/env"
  ok "Rust: $(rustc --version)"
}

cmd_build() {
  log "=== build（只从源码编译 v100-unlock，不执行 install.sh）==="
  ensure_cargo_env
  have git || die "需要 git，请先: ${SCRIPT_NAME} install-deps"
  have cargo || die "需要 cargo，请先: ${SCRIPT_NAME} install-deps"

  mkdir -p "$(dirname "${FBR_SRC}")"
  if [[ -d "${FBR_SRC}/.git" ]]; then
    log "更新已有仓库: ${FBR_SRC}"
    git -C "${FBR_SRC}" fetch --tags origin
    git -C "${FBR_SRC}" status -sb
  else
    if [[ -e "${FBR_SRC}" ]]; then
      die "${FBR_SRC} 已存在但不是 git 仓库"
    fi
    log "克隆 ${FBR_REPO_URL} 到 ${FBR_SRC}"
    git clone "${FBR_REPO_URL}" "${FBR_SRC}"
  fi

  if [[ -x "${FBR_SRC}/install.sh" ]]; then
    log "检测到 install.sh，本脚本不会调用它（它会安装预编译二进制并写 sudoers）。"
  fi

  log "编译: cargo build -p v100-unlock --release"
  (
    cd "${FBR_SRC}"
    cargo build -p v100-unlock --release
  )
  if [[ ! -x "${FBR_SRC}/target/release/v100-unlock" ]]; then
    die "编译完成但没有 ${FBR_SRC}/target/release/v100-unlock"
  fi
  FBR_BIN="${FBR_SRC}/target/release/v100-unlock"
  ok "二进制: ${FBR_BIN}"
  "${FBR_BIN}" --help | sed -n '1,20p' || true
}

cmd_dryrun() {
  need_built_bin
  log "=== dry-run: ${FBR_BIN} apply --dry-run ==="
  log "只勘察并报告，不写寄存器。仍需要 root 才能 mmap BAR0。"
  v100_cmd apply --dry-run
}

cmd_unlock() {
  local target="${1:-1053}"
  need_built_bin
  case "${target}" in
    1053|daily|default)
      log "=== unlock 1053 MHz: ${FBR_BIN} apply ==="
      v100_cmd apply
      ;;
    1080|sprint)
      warn "1080 MHz 对应上游的 apply --sprint，文档写明给短时间跑分用。请先在 1053 上验证稳定。"
      log "=== unlock 1080 MHz: ${FBR_BIN} apply --sprint ==="
      v100_cmd apply --sprint
      ;;
    1107|82)
      die "拒绝 1107 MHz。上游在测试用的 V100-SXM2 上写过该频率报错，本脚本不提供这个目标。"
      ;;
    *)
      die "不支持的目标 ${target}。只接受 1053 或 1080。"
      ;;
  esac
  log "可用 ${SCRIPT_NAME} verify 核对硬件计数器测到的实频。nvidia-smi 里的显存时钟可能仍显示 877。"
}

cmd_verify() {
  need_built_bin
  log "=== verify: v100-unlock status（硬件计数器，不依赖 nvidia-smi 的上报时钟）==="
  v100_cmd status || die "v100-unlock status 失败"
  log ""
  if have nvidia-smi; then
    log "nvidia-smi 上报值（解锁后 clocks.current.memory 仍可能是 877，这是预期现象）:"
    query_gpu "name,pci.bus_id,clocks.current.memory,temperature.gpu,temperature.memory,ecc.mode.current,ecc.errors.corrected.volatile.total,ecc.errors.uncorrected.volatile.total" \
      | sed 's/^/  /' || true
  fi
  log ""
  log "带宽对照请在解锁前后各跑一次，编译目标必须是 sm_70，使用 CUDA 12.x 而不是 CUDA 13:"
  log "  首选 nvbandwidth: https://github.com/NVIDIA/nvbandwidth"
  log "  或 cuda-samples v12.8 的 bandwidthTest:"
  log "  https://github.com/NVIDIA/cuda-samples/blob/v12.8/Samples/1_Utilities/bandwidthTest/bandwidthTest.cu"
  if have nvbandwidth; then
    log "检测到 nvbandwidth，开始运行（当前时钟下的一次测量）:"
    nvbandwidth || warn "nvbandwidth 退出码非 0"
  elif have bandwidthTest; then
    log "检测到 bandwidthTest，开始运行:"
    bandwidthTest || warn "bandwidthTest 退出码非 0"
  else
    log "本机 PATH 里没有 nvbandwidth 或 bandwidthTest，请按上面链接自行编译后做 A/B。"
  fi
  log "LLM 解码 A/B：同一模型、同一上下文、只改显存时钟，分别在 restore 与 unlock 后测中位 tok/s。预填充往往几乎不变。"
}

cmd_watch() {
  have nvidia-smi || die "需要 nvidia-smi"
  log "每秒采样。按 Ctrl-C 结束。clocks.current.memory 在解锁后仍可能显示 877。"
  log "time,gpu_temp_C,mem_temp_C,ecc_corr_volatile,ecc_uncorr_volatile,smi_mem_clock_MHz,smi_sm_clock_MHz"
  while true; do
    local line
    line="$(query_gpu "temperature.gpu,temperature.memory,ecc.errors.corrected.volatile.total,ecc.errors.uncorrected.volatile.total,clocks.current.memory,clocks.current.sm" | head -n1 || true)"
    printf '%s,%s\n' "$(date '+%F %T')" "${line}"
    sleep 1
  done
}

restore_safe() {
  if [[ -x "${FBR_BIN}" ]]; then
    log "正在恢复出厂显存时钟: v100-unlock restore"
    v100_cmd restore || warn "restore 失败，请手工执行: sudo ${FBR_BIN} restore，必要时重启虚拟机"
  else
    warn "找不到 ${FBR_BIN}，无法自动 restore"
  fi
}

cmd_stress() {
  local minutes="${1:-${STRESS_DEFAULT_MINUTES}}"
  [[ "${minutes}" =~ ^[1-9][0-9]*$ ]] || die "分钟数必须是正整数，收到: ${minutes}"
  have nvidia-smi || die "需要 nvidia-smi"
  need_built_bin

  local seconds=$((minutes * 60))
  log "=== stress ${minutes} 分钟 ==="
  log "阈值: 显存温度 > ${HBM_TEMP_LIMIT}C，或可纠正 ECC（volatile.total）比起步增加，则自动 restore。"
  log "建议在已经 unlock 到 1053 之后再跑。若还没有解锁，现在不会自动解锁。"

  local base_ecc="" burn_pid=""
  local ecc_raw
  ecc_raw="$(query_gpu "ecc.errors.corrected.volatile.total" || true)"
  base_ecc="$(sum_numeric_field "${ecc_raw}")"
  if [[ -z "${base_ecc}" ]]; then
    warn "读不到可纠正 ECC 计数（可能已关 ECC 或字段为 N/A）。本轮只能靠温度阈值保护。"
  else
    log "起步可纠正 ECC 合计: ${base_ecc}"
  fi

  local load_note="未找到 gpu-burn，只监控现有负载（可另开推理或 https://github.com/wilicc/gpu-burn ）"
  if have gpu-burn; then
    log "后台启动 gpu-burn ${seconds}"
    gpu-burn "${seconds}" &
    burn_pid=$!
    load_note="gpu-burn pid ${burn_pid}"
  elif have gpu_burn; then
    log "后台启动 gpu_burn ${seconds}"
    gpu_burn "${seconds}" &
    burn_pid=$!
    load_note="gpu_burn pid ${burn_pid}"
  else
    warn "${load_note}"
  fi

  local cleanup_done=0
  cleanup_stress() {
    if [[ "${cleanup_done}" -eq 1 ]]; then
      return 0
    fi
    cleanup_done=1
    if [[ -n "${burn_pid}" ]] && kill -0 "${burn_pid}" 2>/dev/null; then
      kill "${burn_pid}" 2>/dev/null || true
      wait "${burn_pid}" 2>/dev/null || true
    fi
  }
  trap 'cleanup_stress; restore_safe; exit 130' INT TERM

  local elapsed=0 rc=0
  log "time,elapsed_s,gpu_temp_C,mem_temp_C,ecc_corr,ecc_uncorr"
  while [[ "${elapsed}" -lt "${seconds}" ]]; do
    local g_raw m_raw e_raw u_raw g_val m_val e_val u_val
    g_raw="$(query_gpu "temperature.gpu" || true)"
    m_raw="$(query_gpu "temperature.memory" || true)"
    e_raw="$(query_gpu "ecc.errors.corrected.volatile.total" || true)"
    u_raw="$(query_gpu "ecc.errors.uncorrected.volatile.total" || true)"
    g_val="$(max_numeric_field "${g_raw}")"
    m_val="$(max_numeric_field "${m_raw}")"
    e_val="$(sum_numeric_field "${e_raw}")"
    u_val="$(sum_numeric_field "${u_raw}")"
    printf '%s,%s,%s,%s,%s,%s\n' "$(date '+%F %T')" "${elapsed}" "${g_val:-N/A}" "${m_val:-N/A}" "${e_val:-N/A}" "${u_val:-N/A}"

    if [[ -n "${u_val}" && "${u_val}" != "0" ]]; then
      err "出现不可纠正 ECC: ${u_val}。立即 restore。"
      rc=2
      break
    fi
    if [[ -n "${m_val}" ]] && awk -v t="${m_val}" -v lim="${HBM_TEMP_LIMIT}" 'BEGIN { exit (t+0 > lim+0) ? 0 : 1 }'; then
      err "显存温度 ${m_val}C 超过 ${HBM_TEMP_LIMIT}C。立即 restore。"
      rc=3
      break
    fi
    if [[ -z "${m_val}" && -n "${g_val}" ]] && awk -v t="${g_val}" -v lim="${HBM_TEMP_LIMIT}" 'BEGIN { exit (t+0 > lim+0) ? 0 : 1 }'; then
      err "nvidia-smi 未给出显存温度，核心温度 ${g_val}C 已超过 ${HBM_TEMP_LIMIT}C。立即 restore。"
      rc=3
      break
    fi
    if [[ -n "${base_ecc}" && -n "${e_val}" ]] && awk -v a="${base_ecc}" -v b="${e_val}" 'BEGIN { exit (b+0 > a+0) ? 0 : 1 }'; then
      err "可纠正 ECC 从 ${base_ecc} 增加到 ${e_val}。立即 restore。"
      rc=4
      break
    fi
    sleep 1
    elapsed=$((elapsed + 1))
  done

  trap - INT TERM
  cleanup_stress
  if [[ "${rc}" -ne 0 ]]; then
    restore_safe
    exit "${rc}"
  fi
  ok "压力测试完整跑完 ${minutes} 分钟，未触发温度或 ECC 阈值。时钟保持当前设置，需要回到出厂时请执行: ${SCRIPT_NAME} restore"
}

cmd_restore() {
  need_built_bin
  log "=== restore: ${FBR_BIN} restore ==="
  v100_cmd restore
  ok "已请求恢复出厂时钟。可用 ${SCRIPT_NAME} verify 再确认。"
}

cmd_persist_enable() {
  need_built_bin
  is_root || have sudo || die "需要 root 才能安装 systemd 单元"
  log "=== persist-enable：把源码编出的二进制安装到 ${PERSIST_BIN}，开机在驱动之后执行 apply（1053 MHz）==="
  log "不会写入 sudoers，也不会调用 install.sh。"
  run_root install -o root -g root -m 0755 "${FBR_BIN}" "${PERSIST_BIN}"
  local tmp
  tmp="$(mktemp)"
  cat > "${tmp}" <<EOF
[Unit]
Description=Raise Tesla V100 HBM2 memory clock to 1053 MHz
After=multi-user.target nvidia-persistenced.service systemd-modules-load.service
Wants=nvidia-persistenced.service

[Service]
Type=oneshot
RemainAfterExit=yes
# 等驱动出现后再写寄存器，避免虚拟机刚起来时 nvidia 设备未就绪。
ExecStartPre=/bin/bash -c 'for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30; do /usr/bin/nvidia-smi -L >/dev/null 2>\&1 && exit 0; sleep 1; done; echo "nvidia-smi not ready" >&2; exit 1'
ExecStart=${PERSIST_BIN} apply
ExecStop=${PERSIST_BIN} restore

[Install]
WantedBy=multi-user.target
EOF
  run_root install -o root -g root -m 0644 "${tmp}" "${PERSIST_UNIT}"
  rm -f "${tmp}"
  run_root systemctl daemon-reload
  run_root systemctl enable v100-unlock.service
  log "已 enable。现在要立刻生效可执行: sudo systemctl start v100-unlock.service"
  log "注意: 这是易失的寄存器写入，虚拟机重启会先回到出厂时钟，再由该 oneshot 重新 apply。"
  log "若客户机开启 Secure Boot 或 lockdown，开机服务同样会 mmap 失败。"
}

cmd_persist_disable() {
  is_root || have sudo || die "需要 root"
  if [[ -f "${PERSIST_UNIT}" ]]; then
    run_root systemctl disable --now v100-unlock.service 2>/dev/null || run_root systemctl disable v100-unlock.service || true
    run_root rm -f "${PERSIST_UNIT}"
    run_root systemctl daemon-reload
    ok "已禁用并删除 ${PERSIST_UNIT}"
  else
    log "没有 ${PERSIST_UNIT}"
  fi
  log "如需同时恢复出厂时钟: ${SCRIPT_NAME} restore"
}

main() {
  local cmd="${1:-}"
  if [[ -z "${cmd}" || "${cmd}" == "-h" || "${cmd}" == "--help" || "${cmd}" == "help" ]]; then
    usage
    exit 0
  fi
  shift || true
  case "${cmd}" in
    preflight)        cmd_preflight "$@" ;;
    install-deps)     cmd_install_deps "$@" ;;
    build)            cmd_build "$@" ;;
    dryrun|dry-run)   cmd_dryrun "$@" ;;
    unlock)           cmd_unlock "$@" ;;
    verify)           cmd_verify "$@" ;;
    stress)           cmd_stress "$@" ;;
    watch)            cmd_watch "$@" ;;
    restore)          cmd_restore "$@" ;;
    persist-enable)   cmd_persist_enable "$@" ;;
    persist-disable)  cmd_persist_disable "$@" ;;
    *)
      usage >&2
      die "未知子命令: ${cmd}"
      ;;
  esac
}

main "$@"
