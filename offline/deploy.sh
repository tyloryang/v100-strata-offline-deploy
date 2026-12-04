#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C

HERE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
ROOT=/opt/v100-strata
RT=/data/strata-v100-runtime
IMAGE=local/strata-v100-toolchain:cuda12.2
IMAGE_ID=sha256:46cb04d24a2699c99b0fa6b6e29035b316c61bfb7c0cf4f91e80c687920696a3
API=http://127.0.0.1:18080

die() { printf '%s\n' "$*" >&2; exit 1; }
require_bundle() {
  [[ -s "$HERE/BUNDLE_COMPLETE" && -s "$HERE/SHA256SUMS" ]] ||
    die 'Bundle is incomplete. BUNDLE_COMPLETE and SHA256SUMS are required.'
}
verify() {
  require_bundle
  (cd "$HERE"; sha256sum --check SHA256SUMS)
}
host_check() {
  [[ $EUID -eq 0 ]] || die 'Run host operations from a root shell.'
  [[ $(uname -m) == x86_64 ]] || die 'The bundled binaries target Linux x86_64.'
  mountpoint -q /data || die 'Mount the prepared data volume at /data.'
  for name in docker nvidia-smi curl python3; do
    command -v "$name" >/dev/null || die "Missing host command: $name"
  done
  nvidia-smi -L
  docker info --format '{{json .Runtimes}}' | grep -q '"nvidia"' ||
    die 'Docker NVIDIA runtime is unavailable.'
}
assert_free_path() {
  [[ ! -e $1 && ! -L $1 ]] || die "Existing destination: $1"
}
extract_parts() {
  local prefix=$1 destination=$2
  local -a parts
  shopt -s nullglob
  parts=("$HERE/$prefix".p[0-9][0-9][0-9])
  ((${#parts[@]})) || die "No archive volumes found: $prefix"
  cat -- "${parts[@]}" | tar -xpf - -C "$destination"
}
unpack() {
  local p existing opt_stage data_stage
  require_bundle
  host_check
  for p in "$ROOT" /data/Strata /data/models "$RT"; do
    assert_free_path "$p"
  done
  existing=$(docker image inspect --format '{{.Id}}' "$IMAGE" 2>/dev/null || true)
  [[ -z $existing || $existing == "$IMAGE_ID" ]] || die "Image tag already used by $existing"
  verify

  opt_stage=$(mktemp -d /opt/.v100-offline.XXXXXX)
  data_stage=$(mktemp -d /data/.v100-offline.XXXXXX)
  printf 'Staging paths\n%s\n%s\n' "$opt_stage" "$data_stage"
  tar -xzpf "$HERE/v100-tools.tar.gz" -C "$opt_stage"
  tar -xzpf "$HERE/v100-build.tar.gz" -C "$opt_stage"
  tar -xzpf "$HERE/strata-base.tar.gz" -C "$data_stage"
  extract_parts models.tar "$data_stage"
  extract_parts expert-packs.tar "$data_stage"
  extract_parts mtp.tar "$data_stage"

  test -x "$opt_stage/opt/v100-strata/FBR-RAM-Downloader/target/release/v100-unlock"
  "$opt_stage/opt/v100-strata/FBR-RAM-Downloader/target/release/v100-unlock" --help >/dev/null
  test -x "$data_stage/data/Strata/engine-cuda12/strata"
  test -s "$data_stage/data/strata-v100-runtime/config-mtp.json"
  test -s "$data_stage/data/strata-v100-runtime/iq3-s/config-mtp.json"
  test -s "$data_stage/data/strata-v100-runtime/mtp/rt/experts.bin"

  docker load --input "$HERE/strata-image.tar"
  [[ $(docker image inspect --format '{{.Id}}' "$IMAGE") == "$IMAGE_ID" ]] ||
    die 'Loaded image ID differs from the cloud snapshot.'
  mkdir -p "$data_stage/data/strata-v100-runtime/logs"
  ln -s /data/models "$opt_stage/opt/v100-strata/models"

  mv -nT -- "$opt_stage/opt/v100-strata" "$ROOT"
  [[ ! -e "$opt_stage/opt/v100-strata" ]] || die "Destination appeared during unpack: $ROOT"
  for p in Strata models strata-v100-runtime; do
    mv -nT -- "$data_stage/data/$p" "/data/$p"
    [[ ! -e "$data_stage/data/$p" ]] || die "Destination appeared during unpack: /data/$p"
  done
  rmdir -- "$opt_stage/opt" "$opt_stage" "$data_stage/data" "$data_stage"
  printf 'Restored %s, /data/Strata, /data/models and %s\n' "$ROOT" "$RT"
}
status() {
  docker ps -a --filter name=strata-v100
  curl -fsS --max-time 5 "$API/health"
  printf '\n'
  curl -fsS --max-time 5 "$API/v1/models"
  printf '\n'
}
start_model() {
  local name other cfg model p
  host_check
  case ${1:-iq3_xxs} in
    iq3_xxs)
      name=strata-v100
      other=strata-v100-iq3s
      cfg=$RT/config-mtp.json
      model=qwen3.8-flash-next-iq3_xxs
      ;;
    iq3_s)
      name=strata-v100-iq3s
      other=strata-v100
      cfg=$RT/iq3-s/config-mtp.json
      model=qwen3.8-flash-next-iq3_s
      ;;
    *) die 'Use iq3_xxs or iq3_s.' ;;
  esac
  test -s "$cfg" || die "Missing config: $cfg"
  [[ $(docker image inspect --format '{{.Id}}' "$IMAGE") == "$IMAGE_ID" ]] ||
    die 'Expected offline image is unavailable.'
  [[ $(docker inspect --format '{{.State.Running}}' "$other" 2>/dev/null || true) != true ]] ||
    die "Port 18080 is used by $other. Stop that container before switching."
  if docker inspect "$name" >/dev/null 2>&1; then
    [[ $(docker inspect --format '{{.Image}}' "$name") == "$IMAGE_ID" ]] ||
      die "Existing container uses another image: $name"
    docker inspect --format '{{range .Args}}{{println .}}{{end}}' "$name" |
      grep -Fxq "$cfg" || die "Existing container uses another config: $name"
    if [[ $(docker inspect --format '{{.State.Running}}' "$name") != true ]]; then
      docker start "$name"
    fi
  else
    docker run -d --name "$name" --init --runtime=nvidia --gpus device=0 --network host \
      -e PYTHONDONTWRITEBYTECODE=1 -e NVIDIA_DRIVER_CAPABILITIES=compute,utility \
      -v /data/Strata:/data/Strata:ro -v /data/models:/data/models:ro -v "$RT:$RT" \
      -w /data/Strata "$IMAGE" python3 -u -m serve.server --engine strata \
      --config "$cfg" --host 127.0.0.1 --port 18080
  fi
  for ((p=0; p<120; p++)); do
    if curl -fsS --max-time 3 "$API/health" 2>/dev/null |
      python3 -c 'import json,sys; s=json.load(sys.stdin); assert s["loaded"] is True and s["model"]==sys.argv[1]' \
        "$model" 2>/dev/null; then
      status
      return
    fi
    [[ $(docker inspect --format '{{.State.Running}}' "$name") == true ]] || break
    sleep 3
  done
  docker logs --tail 35 "$name" >&2 || true
  die "Strata did not report ready: $name"
}

case ${1:-} in
  verify) verify ;;
  unpack) unpack ;;
  check-host) host_check ;;
  start) start_model "${2:-iq3_xxs}" ;;
  status) status ;;
  *) die 'Usage: bash deploy.sh {verify|check-host|unpack|start [iq3_xxs|iq3_s]|status}' ;;
esac
