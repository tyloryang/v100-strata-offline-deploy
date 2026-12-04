#!/usr/bin/env python3
"""Build a private single-V100 config for either Qwen3.8 IQ3 variant."""
import json
import os
import sys

if len(sys.argv) != 3 or sys.argv[2] not in ("iq3_xxs", "iq3_s"):
    raise SystemExit("Usage: prepare_config.py DESTINATION {iq3_xxs|iq3_s}")
variant = sys.argv[2]
base_path = ("/data/strata-v100-runtime/config-mtp.json" if variant == "iq3_xxs"
             else "/data/strata-v100-runtime/iq3-s/config-mtp.json")
api_path = "/data/strata-v100-runtime/config-mtp.json"
destination = sys.argv[1]
result_dir = os.environ.get(
    "V100_CONCURRENCY_RESULT_DIR",
    "/data/strata-v100-runtime/concurrency-test/" + variant)
with open(base_path, encoding="utf-8") as f:
    cfg = json.load(f)
with open(api_path, encoding="utf-8") as f:
    key = json.load(f)["api_key"]
if not isinstance(key, str) or not key:
    raise SystemExit("Strata API key missing")
model_dir = "IQ3_XXS" if variant == "iq3_xxs" else "IQ3_S"
prefix = "/data/models/" + model_dir + "/Qwen3.8-Flash-Next-GSQ-RCO-" + model_dir
cfg["args"] = [
    "--pack", "/data/strata-v100-runtime/packs/" + variant,
    "--native", prefix + "-00001-of-00002.gguf",
    "--ple-gguf", prefix + "-00002-of-00002.gguf",
    "--expert-profile", "/data/Strata/data/expert-profile.bin",
    "--expert-cache", "auto", "--prefill", "auto:12288",
    "--prompt-cache-every", "16384", "--short-read", "256",
    "--ple-io", "mmap", "--spec", "4", "--spec-min-p", "0.5",
    "--mtp", "/data/strata-v100-runtime/mtp/rt",
    "--suffix-draft", "3", "--max-context", "229376", "--kv-resident", "32768",
    "--kv", "int8", "--conversation-cache-mib", "0", "--batch", "8",
    "--resident-experts", "--vram-reserve-mib", "1536", "--pool-workers", "8",
    "--control-vector-scaled", "/data/Strata/data/experimental-speed-projection/Qwen3.8-Flash-Next-experimental-speed-projection.gguf:1.0",
    "--control-vector-layer-range", "4", "44", "--cvec-mode", "project",
    "--cvec-dir", "per-layer",
]
cfg.update(api_key=key, gpu=0, parallel=8, host="127.0.0.1", port=18880,
           model_name="qwen3.8-flash-next-" + variant, reasoning_effort="none",
           tokenizer="/data/strata-v100-runtime/packs/" + variant + "/tokenizer",
           sampling={"temperature": 0, "top_p": 0.95, "top_k": 20,
                     "experimental_speed_projection": True},
            log=os.path.join(result_dir, "engine.log"))
cfg["env"] = {"OMP_NUM_THREADS": "8", "OPENBLAS_NUM_THREADS": "1",
              "MKL_NUM_THREADS": "1", "STRATA_IQ_MT_MIN": "1",
              "STRATA_ROUTE_TAIL_SKIP": "0", "STRATA_PF_FUSED": "0",
              "MALLOC_MMAP_THRESHOLD_": "16777216", "STRATA_RESIDENT_HEADROOM_GIB": "2",
              "STRATA_SLOT_COPY_DIRECT": "1", "STRATA_SLOT_COPY_BATCHSYNC": "1"}
fd = os.open(destination, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
with os.fdopen(fd, "w", encoding="utf-8") as f:
    json.dump(cfg, f, ensure_ascii=False, indent=2)
