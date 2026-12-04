#!/usr/bin/env python3
"""Independent, barrier-start SSE measurements against a local Strata API."""
import argparse
import concurrent.futures
import datetime
import json
import os
import sys
import threading
import time
import urllib.error
import urllib.request
import uuid


def run_one(index, barrier, config, port, model):
    nonce = uuid.uuid4().hex
    prompt = (f"独立测试编号 {nonce}。请用中文说明 Linux 文件缓存对大模型推理的影响，"
              "分别解释冷启动、热启动、缓存命中、磁盘读取以及如何核实。"
              "请逐条列举，给出具体观察指标和分析步骤。")
    payload = {"model": model, "messages": [{"role": "user", "content": prompt}],
               "temperature": 0, "max_tokens": 256, "stream": True,
               "stream_options": {"include_usage": True}}
    req = urllib.request.Request(
        f"http://127.0.0.1:{port}/v1/chat/completions",
        data=json.dumps(payload, ensure_ascii=False).encode(),
        headers={"Content-Type": "application/json", "Authorization": "Bearer " + config["api_key"]})
    result = {"index": index, "nonce": nonce, "outcome": "error"}
    barrier.wait()
    start = time.monotonic()
    result["started_utc"] = datetime.datetime.now(datetime.timezone.utc).isoformat()
    first = last = None
    usage = {}
    finish = None
    timing = None
    saw_done = False
    try:
        with urllib.request.urlopen(req, timeout=600) as response:
            result["http_status"] = response.status
            for raw in response:
                if not raw.startswith(b"data:"):
                    continue
                raw = raw[5:].strip()
                if raw == b"[DONE]":
                    saw_done = True
                    break
                if not raw:
                    continue
                obj = json.loads(raw)
                if obj.get("error"):
                    message = str(obj["error"]).replace(config["api_key"], "[REDACTED]")
                    raise RuntimeError("api_response_error: " + message[:300])
                usage = obj.get("usage") or usage
                timing = obj.get("timings") or timing
                for choice in obj.get("choices") or []:
                    delta = choice.get("delta") or {}
                    if delta.get("content") or delta.get("reasoning_content") or delta.get("reasoning"):
                        now = time.monotonic()
                        first = now if first is None else first
                        last = now
                    finish = choice.get("finish_reason") or finish
        if not saw_done:
            raise RuntimeError("missing_sse_done")
        if first is None or finish in (None, "error", "abort", "aborted", "cancelled"):
            raise RuntimeError("missing_content_or_bad_finish: " + str(finish))
        if not isinstance(usage.get("completion_tokens"), int):
            raise RuntimeError("missing_completion_token_usage")
        result["outcome"] = "ok"
    except urllib.error.HTTPError as e:
        result["http_status"] = e.code
        result["error"] = "http_error: " + str(e.reason).replace(config["api_key"], "[REDACTED]")[:200]
    except Exception as e:
        message = str(e).replace(config["api_key"], "[REDACTED]")
        result["error"] = type(e).__name__ + ": " + message[:300]
    end = time.monotonic()
    n = usage.get("completion_tokens")
    details = usage.get("prompt_tokens_details") or usage.get("input_tokens_details") or {}
    cached = (details.get("cached_tokens", details.get("cache_read_input_tokens"))
              if isinstance(details, dict) else None)
    decode = ((n - 1) / (last - first) if isinstance(n, int) and n > 1 and
              first is not None and last is not None and last > first else None)
    result.update(ttft_s=round(first - start, 6) if first is not None else None,
                  elapsed_s=round(end - start, 6),
                  decode_tps=round(decode, 4) if decode else None,
                  tpot_ms=round(1000 / decode, 4) if decode else None,
                  prompt_tokens=usage.get("prompt_tokens"),
                  cached_prompt_tokens=cached,
                  completion_tokens=n,
                  usage=usage, finish_reason=finish, server_timings=timing,
                  terminal_marker=saw_done)
    return result


def arg_value(args, name):
    try:
        return args[args.index(name) + 1]
    except (ValueError, IndexError):
        return None


def status_snapshot(config, port, expected_context, expected_slots):
    req = urllib.request.Request(
        f"http://127.0.0.1:{port}/v1/status",
        headers={"Authorization": "Bearer " + config["api_key"]})
    with urllib.request.urlopen(req, timeout=15) as response:
        status = json.load(response)
    concurrency = status.get("concurrency") or {}
    context = status.get("context") or {}
    snapshot = {
        "checked_utc": datetime.datetime.now(datetime.timezone.utc).isoformat(),
        "http_status": response.status,
        "loaded": status.get("loaded"),
        "model": status.get("model"),
        "engine": status.get("engine"),
        "max_context": status.get("cache_max_tokens", context.get("max_positions")),
        "reported_slots": concurrency.get("serving"),
        "reported_requested_slots": concurrency.get("requested"),
        "expected_model": config.get("model_name"),
        "expected_context": expected_context,
        "expected_slots": expected_slots,
    }
    snapshot["compatible"] = (
        snapshot["loaded"] is True and
        snapshot["model"] == snapshot["expected_model"] and
        snapshot["max_context"] == expected_context and
        snapshot["reported_slots"] == expected_slots and
        snapshot["reported_requested_slots"] == expected_slots
    )
    return snapshot


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--config", required=True)
    parser.add_argument("--output", required=True)
    parser.add_argument("--port", type=int, default=18880)
    parser.add_argument("--model", help="must match config model_name; defaults to config")
    parser.add_argument("--rounds", type=int, default=3)
    parser.add_argument("--expected-context", type=int, default=229376)
    parser.add_argument("--expected-slots", type=int, default=8)
    parser.add_argument("--stop-marker", help="hardware monitor halt JSON path")
    args = parser.parse_args()
    with open(args.config, encoding="utf-8") as f:
        config = json.load(f)
    model = args.model or config.get("model_name")
    if model != config.get("model_name"):
        parser.error("--model must match config model_name")
    configured_context = arg_value(config.get("args") or [], "--max-context")
    configured_batch = arg_value(config.get("args") or [], "--batch")
    if int(config.get("parallel", 0)) != args.expected_slots or int(configured_batch or 0) != args.expected_slots:
        parser.error("config parallel and --batch must both match --expected-slots")
    if int(configured_context or 0) != args.expected_context:
        parser.error("config --max-context does not match --expected-context")
    os.makedirs(args.output, mode=0o700, exist_ok=True)
    try:
        preflight = status_snapshot(config, args.port, args.expected_context, args.expected_slots)
    except Exception as e:
        message = str(e).replace(config.get("api_key", ""), "[REDACTED]")
        preflight = {"compatible": False, "error": type(e).__name__ + ": " + message[:300]}
    with open(os.path.join(args.output, "preflight.json"), "x", encoding="utf-8") as f:
        json.dump(preflight, f, ensure_ascii=False, indent=2)
        f.write("\n")
    if not preflight.get("compatible"):
        raise SystemExit("v1/status preflight failed; see preflight.json")
    path = os.path.join(args.output, "requests.jsonl")
    with open(path, "x", encoding="utf-8") as output:
        for concurrency in (2, 4, 6, 8):
            for iteration in range(1, args.rounds + 1):
                if args.stop_marker and os.path.exists(args.stop_marker):
                    raise SystemExit(2)
                barrier = threading.Barrier(concurrency + 1)
                with concurrent.futures.ThreadPoolExecutor(max_workers=concurrency) as pool:
                    futures = [pool.submit(run_one, i, barrier, config, args.port, model)
                               for i in range(concurrency)]
                    barrier.wait()
                    started = time.monotonic()
                    rows = [f.result() for f in futures]
                    wall = time.monotonic() - started
                batch_tokens = sum(r.get("completion_tokens") or 0 for r in rows)
                batch_tps = batch_tokens / wall if wall > 0 else None
                for row in rows:
                    row.update(model=model, concurrency=concurrency, iteration=iteration,
                               reported_slots=preflight.get("reported_slots"),
                               max_context=preflight.get("max_context"),
                               batch_wall_s=round(wall, 6), batch_completion_tokens=batch_tokens,
                               batch_throughput_tps=round(batch_tps, 4) if batch_tps else None)
                    output.write(json.dumps(row, ensure_ascii=False) + "\n")
                output.flush()
                print(json.dumps({"concurrency": concurrency, "round": iteration,
                                  "successful": sum(r["outcome"] == "ok" for r in rows),
                                  "failed": sum(r["outcome"] != "ok" for r in rows),
                                  "batch_wall_s": round(wall, 3),
                                  "completion_tokens": batch_tokens,
                                  "batch_throughput_tps": round(batch_tps, 3) if batch_tps else None,
                                  "reported_slots": preflight.get("reported_slots")},
                                 ensure_ascii=False), flush=True)
                if args.stop_marker and os.path.exists(args.stop_marker):
                    print("hardware monitor requested stop; remaining rounds skipped", file=sys.stderr, flush=True)
                    raise SystemExit(2)


if __name__ == "__main__":
    main()
