#!/usr/bin/env python3
"""Collect repeatable single-stream Strata metrics without saving response text."""
import json
import os
import sys
import time
from pathlib import Path

sys.path.insert(0, '/data/Strata/tools')
from strata_bench import chat, digest, http_json

config = json.loads(Path('/data/strata-v100-runtime/config-mtp.json').read_text())
key = config['api_key']
base = 'http://127.0.0.1:8800'
target = Path(sys.argv[1])
if target.exists():
    raise SystemExit('Output exists')
status = http_json(base, '/v1/status', key)
if status.get('loaded') is not True or status.get('model') != 'qwen3.8-flash-next-iq3_xxs':
    raise SystemExit('Unexpected service state')
if (status.get('concurrency') or {}).get('serving') != 1 or status.get('cache_max_tokens') != 262144:
    raise SystemExit('Unexpected concurrency or context')

facts = '\n'.join('采样点 %02d，请求量 %d，平均延迟 %d 毫秒，缓存命中率 %d%%，异常数 %d。' %
                  (i, 110 + 13*i, 19 + i%7, 82+i%13, i%5) for i in range(27))
medium = '以下是压测监控的采样点。用中文写一份分析，解释负载、延迟和缓存命中率，区分观察和推断，给出至少三种验证方法，至少写600字。\n' + facts
short = [
    '请解释 Linux 页缓存对模型推理冷热启动的影响，并给出可核对的指标。',
    '请解释 HTTP 流式推理的首 token 延迟与解码速度应怎样测量。',
    '请说明 GPU、主机内存和 SSD 之间的数据搬运与性能瓶颈。',
]
results = []
for round_no in range(2):
    for i, prompt in enumerate(short + [medium]):
        raw = chat(base, key, [{'role': 'user', 'content': prompt}], 256 if i == 3 else 128, timeout=300)
        row = digest(raw)
        row.pop('answer_sample', None)
        row.update(round=round_no + 1, case='medium' if i == 3 else 'short%d' % (i + 1))
        results.append(row)
        print(json.dumps(row, ensure_ascii=False), flush=True)
        if not row.get('ok'):
            break
    if not results[-1].get('ok'):
        break
    time.sleep(1)
target.write_text(json.dumps({'results': results}, ensure_ascii=False, indent=2))
if len(results) != 8 or any(not x.get('ok') for x in results):
    raise SystemExit(1)
