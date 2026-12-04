#!/usr/bin/env python3
"""Run the two-model V100 concurrency experiment and restore the service."""
import datetime
import json
import os
import re
import signal
import subprocess
import sys
import threading
import time
import urllib.request
import xml.etree.ElementTree as ET

ROOT = '/data/strata-v100-runtime'
HERE = ROOT + '/concurrency-test'
RUN = HERE + '/' + sys.argv[1]
COMPOSE = ROOT + '/docker-compose.yml'
TEMP = 'strata-v100-concurrency-test'
stop_monitor = threading.Event()
faults = []
current_process = None


def utc():
    return datetime.datetime.now(datetime.timezone.utc).isoformat()


def event(state, **kw):
    row = {'time': utc(), 'state': state, **kw}
    with open(RUN + '/events.jsonl', 'a', encoding='utf8') as f:
        f.write(json.dumps(row, ensure_ascii=False) + '\n')
    print(json.dumps(row, ensure_ascii=False), flush=True)


def cmd(args, timeout=60, check=True):
    return subprocess.run(args, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                          encoding='utf8', errors='replace', timeout=timeout, check=check)


def hardware():
    xml = cmd(['nvidia-smi', '-q', '-x'], timeout=10).stdout
    gpu = ET.fromstring(xml).find('gpu')
    def num(path):
        m = re.search(r'-?\d+', gpu.findtext(path) or '')
        return int(m.group()) if m else None
    return {'gpu_c': num('temperature/gpu_temp'), 'hbm_c': num('temperature/memory_temp'),
            'ecc_ce': num('ecc_errors/volatile/single_bit/total'),
            'ecc_ue': num('ecc_errors/volatile/double_bit/total'),
            'reset': (gpu.findtext('.//reset_required') or '').strip().lower()}


def xid_count():
    return len(re.findall(r'NVRM: Xid', cmd(['dmesg'], timeout=10).stdout, re.I))


def monitor(baseline, xid_baseline):
    while not stop_monitor.is_set():
        try:
            h = hardware()
            h.update(time=utc(), xid_new=max(0, xid_count() - xid_baseline))
            with open(RUN + '/hardware.jsonl', 'a', encoding='utf8') as f:
                f.write(json.dumps(h) + '\n')
            if ((h['gpu_c'] is not None and h['gpu_c'] >= 83) or
                (h['hbm_c'] is not None and h['hbm_c'] >= 85) or
                (h['ecc_ue'] is not None and baseline is not None and h['ecc_ue'] > baseline) or
                h['reset'] == 'yes' or h['xid_new'] > 0):
                faults.append(h)
                event('hardware_stop', details=h)
                cmd(['docker', 'stop', '--time', '10', TEMP], timeout=30, check=False)
                return
        except Exception as e:
            event('monitor_error', error=type(e).__name__)
            faults.append({'monitor_error': type(e).__name__})
            cmd(['docker', 'stop', '--time', '10', TEMP], timeout=30, check=False)
            return
        stop_monitor.wait(5)


def health(port):
    with urllib.request.urlopen('http://127.0.0.1:%d/health' % port, timeout=5) as r:
        return json.load(r)


def await_ready(model, max_context, port=18880, seconds=900):
    end = time.monotonic() + seconds
    last = None
    while time.monotonic() < end:
        if faults and port == 18880:
            raise RuntimeError('hardware monitor stopped benchmark')
        try:
            data = health(port)
            if data.get('loaded') and data.get('model') == model and data.get('max_context') == max_context:
                return data
            last = data
        except Exception as e:
            last = type(e).__name__
        if port == 18880:
            alive = cmd(['docker', 'inspect', '--format', '{{.State.Running}}', TEMP], check=False)
            if alive.returncode or alive.stdout.strip() != 'true':
                raise RuntimeError('test container stopped before readiness')
        time.sleep(5)
    raise RuntimeError('health timeout: ' + str(last))


def remove_test():
    if cmd(['docker', 'inspect', TEMP], check=False).returncode == 0:
        cmd(['docker', 'rm', '-f', TEMP], timeout=90, check=False)


def stop_signal(number, frame):
    raise KeyboardInterrupt('signal ' + str(number))


def main():
    os.makedirs(RUN, mode=0o700, exist_ok=False)
    for s in (signal.SIGINT, signal.SIGTERM):
        signal.signal(s, stop_signal)
    if cmd(['docker', 'inspect', TEMP], check=False).returncode == 0:
        raise RuntimeError('test container name already in use')
    baseline = hardware()
    xids = xid_count()
    if baseline['ecc_ue'] is None or baseline['gpu_c'] is None or baseline['hbm_c'] is None or baseline['reset'] != 'no':
        raise RuntimeError('GPU health fields unavailable or reset required')
    if baseline['gpu_c'] >= 83 or baseline['hbm_c'] >= 85:
        raise RuntimeError('GPU temperature exceeds limit')
    h = health(8800)
    if not h.get('loaded') or h.get('model') != 'qwen3.8-flash-next-iq3_xxs':
        raise RuntimeError('original service not healthy')
    with open(ROOT + '/config-mtp.json', encoding='utf8') as f:
        original_cfg = json.load(f)
    event('starting', baseline=baseline, original_health=h)
    stopped = False
    try:
        stopped = True
        cmd(['docker', 'compose', '-f', COMPOSE, 'stop', 'strata-v100'], timeout=90)
        thread = threading.Thread(target=monitor, args=(baseline['ecc_ue'], xids), daemon=True)
        thread.start()
        for variant in ('iq3_xxs', 'iq3_s'):
            if faults:
                break
            private = RUN + '/' + variant + '.private.json'
            try:
                event('preparing', model=variant)
                os.makedirs(RUN + '/' + variant, mode=0o700, exist_ok=True)
                os.environ['V100_CONCURRENCY_RESULT_DIR'] = RUN + '/' + variant
                cmd(['python3', HERE + '/prepare_config.py', private, variant])
                with open(private, encoding='utf8') as f:
                    sanitized = json.load(f)
                sanitized.pop('api_key', None)
                with open(RUN + '/' + variant + '.redacted.json', 'w', encoding='utf8') as f:
                    json.dump(sanitized, f, ensure_ascii=False, indent=2)
                args = ['docker', 'run', '-d', '--name', TEMP, '--init', '--runtime=nvidia',
                        '--gpus', 'device=0', '--network', 'host', '--memory', '40g',
                        '--memory-swap', '44g', '-e', 'PYTHONDONTWRITEBYTECODE=1',
                        '-e', 'NVIDIA_DRIVER_CAPABILITIES=compute,utility',
                        '-v', '/data/Strata:/data/Strata:ro', '-v', '/data/models:/data/models:ro',
                        '-v', ROOT + ':' + ROOT, '-w', '/data/Strata',
                        'local/strata-v100-toolchain:cuda12.2', 'python3', '-u', '-m', 'serve.server',
                        '--engine', 'strata', '--config', private, '--host', '127.0.0.1', '--port', '18880']
                cmd(args, timeout=90)
                event('loading', model=variant)
                info = await_ready('qwen3.8-flash-next-' + variant, 229376)
                event('ready', model=variant, health=info)
                try:
                    req = urllib.request.Request('http://127.0.0.1:18880/v1/status',
                            headers={'Authorization': 'Bearer ' + original_cfg['api_key']})
                    with urllib.request.urlopen(req, timeout=10) as r:
                        status = json.load(r)
                    with open(RUN + '/' + variant + '.status.json', 'w', encoding='utf8') as f:
                        json.dump(status, f, ensure_ascii=False, indent=2)
                except Exception as e:
                    event('status_unavailable', model=variant, error=type(e).__name__)
                event('testing', model=variant)
                with open(RUN + '/' + variant + '.benchmark.log', 'w', encoding='utf8') as f:
                    proc = subprocess.run(['python3', '-u', HERE + '/stream_bench.py', '--config', private,
                           '--model', 'qwen3.8-flash-next-' + variant,
                           '--output', RUN + '/' + variant, '--rounds', '3'],
                           stdout=f, stderr=subprocess.STDOUT, timeout=5400)
                event('model_completed', model=variant, exit_code=proc.returncode)
            except Exception as e:
                event('model_failed', model=variant, error=type(e).__name__ + ': ' + str(e)[:400])
            finally:
                with open(RUN + '/' + variant + '.container.log', 'w', encoding='utf8') as f:
                    subprocess.run(['docker', 'logs', TEMP], stdout=f, stderr=subprocess.STDOUT, timeout=60)
                remove_test()
                if os.path.exists(private):
                    os.unlink(private)
    finally:
        stop_monitor.set()
        remove_test()
        if stopped:
            event('restoring')
            cmd(['docker', 'compose', '-f', COMPOSE, 'start', 'strata-v100'], timeout=90)
            h = await_ready('qwen3.8-flash-next-iq3_xxs', 262144, port=8800)
            payload = json.dumps({'model': 'qwen3.8-flash-next-iq3_xxs', 'messages': [
                {'role':'user','content':'Reply exactly OK'}], 'max_tokens': 8, 'temperature': 0}).encode()
            req = urllib.request.Request('http://127.0.0.1:8800/v1/chat/completions', data=payload,
                    headers={'Content-Type':'application/json', 'Authorization':'Bearer '+original_cfg['api_key']})
            with urllib.request.urlopen(req, timeout=180) as r:
                out = json.load(r)
            event('restored', health=h, http_status=200, completion=out.get('choices',[{}])[0].get('message',{}).get('content'))
    event('finished', hardware_faults=faults)


if __name__ == '__main__':
    try:
        main()
    except BaseException as exc:
        try:
            event('fatal', error=type(exc).__name__ + ': ' + str(exc)[:400])
        except Exception:
            pass
        raise
