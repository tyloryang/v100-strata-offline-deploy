#!/usr/bin/env python3
"""Record V100 telemetry and stop only the named benchmark container on risk."""
import argparse
import datetime
import json
import os
import re
import signal
import subprocess
import sys
import threading
import time

GPU_LIMIT_C = 83
HBM_LIMIT_C = 85


def run(command, timeout=8):
    return subprocess.run(command, text=True, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, timeout=timeout)


def number(value):
    value = value.strip()
    if not value.isdigit():
        raise RuntimeError("nvidia-smi returned a non-numeric field")
    return int(value)


class Monitor:
    def __init__(self, args):
        self.args = args
        self.stop = threading.Event()
        self.started = datetime.datetime.now(datetime.timezone.utc)
        self.started_arg = self.started.strftime("%Y-%m-%d %H:%M:%S")
        self.baseline_ue = None
        self.xid_seen = set()
        self.last_fbr = 0.0
        self.output_fd = os.open(args.output, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)

    def kernel_xids(self):
        p = run(["journalctl", "-k", "-b", "--since", self.started_arg,
                 "--no-pager", "-o", "short-iso"], timeout=8)
        if p.returncode != 0:
            p = run(["dmesg", "-T"], timeout=8)
            if p.returncode != 0:
                raise RuntimeError("kernel Xid telemetry unavailable")
        return [line.strip() for line in p.stdout.splitlines()
                if re.search(r"\bNVRM:\s*Xid\b", line)]

    def sample(self):
        fields = "temperature.gpu,ecc.errors.corrected.volatile.total," \
                 "ecc.errors.uncorrected.volatile.total,ecc.errors.corrected.aggregate.total," \
                 "ecc.errors.uncorrected.aggregate.total"
        p = run(["nvidia-smi", "-i", str(self.args.gpu), "--query-gpu=" + fields,
                 "--format=csv,noheader,nounits"])
        if p.returncode != 0:
            raise RuntimeError("nvidia-smi query failed")
        values = [number(x) for x in p.stdout.splitlines()[0].split(",")]
        if len(values) != 5:
            raise RuntimeError("nvidia-smi returned an incomplete ECC sample")
        q = run(["nvidia-smi", "-q", "-i", str(self.args.gpu)])
        if q.returncode != 0:
            raise RuntimeError("nvidia-smi health query failed")
        hbm = re.search(r"Memory Current Temp\s*:\s*(\d+)\s*C", q.stdout)
        reset = re.search(r"Reset Required\s*:\s*(Yes|No)", q.stdout)
        drain = re.search(r"Drain and Reset Recommended\s*:\s*(Yes|No|N/A)", q.stdout)
        if not hbm or not reset or not drain:
            raise RuntimeError("temperature or reset telemetry unavailable")
        xids = [line for line in self.kernel_xids() if line not in self.xid_seen]
        self.xid_seen.update(xids)
        now = time.monotonic()
        fbr = None
        if now - self.last_fbr >= 30:
            self.last_fbr = now
            fp = run(["/opt/v100-strata/FBR-RAM-Downloader/target/release/v100-unlock",
                      "status", "--card", "0000:00:08.0"], timeout=8)
            fbr = fp.stdout.strip() if fp.returncode == 0 else "unavailable"
        sample = {
            "sampled_at_utc": datetime.datetime.now(datetime.timezone.utc).isoformat(),
            "gpu_index": self.args.gpu,
            "gpu_temperature_c": values[0],
            "hbm_temperature_c": int(hbm.group(1)),
            "ecc_corrected_volatile": values[1],
            "ecc_uncorrected_volatile": values[2],
            "ecc_corrected_aggregate": values[3],
            "ecc_uncorrected_aggregate": values[4],
            "reset_required": reset.group(1) == "Yes",
            "drain_and_reset_recommended": drain.group(1) == "Yes",
            "new_xid_events": xids,
            "fbr_status": fbr,
        }
        if self.baseline_ue is None:
            self.baseline_ue = (values[2], values[4])
            sample["ecc_uncorrected_baseline"] = list(self.baseline_ue)
        return sample

    def append(self, row):
        os.write(self.output_fd, (json.dumps(row, ensure_ascii=False) + "\n").encode("utf-8"))
        os.fsync(self.output_fd)

    def halt(self, reason, sample):
        row = {"reason": reason, "detected_at_utc": sample.get("sampled_at_utc"),
               "sample": sample, "thresholds_c": {"gpu": GPU_LIMIT_C, "hbm": HBM_LIMIT_C}}
        path = self.args.halt_file
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump(row, f, ensure_ascii=False, indent=2)
            f.write("\n")
            f.flush()
            os.fsync(f.fileno())
        print("HARDWARE HALT: " + reason, file=sys.stderr, flush=True)
        p = run(["docker", "stop", "--time", "3", self.args.container], timeout=15)
        print("benchmark container stop exit=" + str(p.returncode), file=sys.stderr, flush=True)

    def loop(self):
        ready_written = False
        try:
            while not self.stop.is_set():
                try:
                    row = self.sample()
                    self.append(row)
                    if not ready_written:
                        fd = os.open(self.args.ready_file, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
                        os.close(fd)
                        ready_written = True
                    reason = None
                    if row["gpu_temperature_c"] >= GPU_LIMIT_C:
                        reason = "gpu_temperature_limit"
                    elif row["hbm_temperature_c"] >= HBM_LIMIT_C:
                        reason = "hbm_temperature_limit"
                    elif (row["ecc_uncorrected_volatile"] > self.baseline_ue[0] or
                          row["ecc_uncorrected_aggregate"] > self.baseline_ue[1]):
                        reason = "new_uncorrected_ecc"
                    elif row["new_xid_events"]:
                        reason = "new_xid"
                    elif row["reset_required"] or row["drain_and_reset_recommended"]:
                        reason = "gpu_reset_required"
                    if reason:
                        self.halt(reason, row)
                        return 2
                except Exception as e:
                    row = {"sampled_at_utc": datetime.datetime.now(datetime.timezone.utc).isoformat(),
                           "telemetry_error": type(e).__name__ + ": " + str(e)[:300]}
                    self.append(row)
                    self.halt("telemetry_unavailable", row)
                    return 2
                self.stop.wait(self.args.interval)
            return 0
        finally:
            os.close(self.output_fd)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--container", required=True)
    parser.add_argument("--output", required=True)
    parser.add_argument("--halt-file", required=True)
    parser.add_argument("--ready-file", required=True)
    parser.add_argument("--gpu", type=int, default=0)
    parser.add_argument("--interval", type=float, default=2)
    args = parser.parse_args()
    if not args.container.startswith("strata-v100-concurrency-"):
        parser.error("container must be a dedicated strata-v100-concurrency-* container")
    monitor = Monitor(args)
    signal.signal(signal.SIGTERM, lambda _sig, _frame: monitor.stop.set())
    signal.signal(signal.SIGINT, lambda _sig, _frame: monitor.stop.set())
    return monitor.loop()


if __name__ == "__main__":
    sys.exit(main())
