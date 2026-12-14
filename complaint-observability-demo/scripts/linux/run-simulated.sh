#!/usr/bin/env bash
# Copyright (c) 2026 Huawei Technologies Co., Ltd.
# All Rights Reserved.
#
# SPDX-License-Identifier: Apache-2.0
#
#    Licensed under the Apache License, Version 2.0 (the License); you may
#    not use this file except in compliance with the License. You may obtain
#    a copy of the License at
#
#         http://www.apache.org/licenses/LICENSE-2.0
#
#    Unless required by applicable law or agreed to in writing, software
#    distributed under the License is distributed on an AS IS BASIS, WITHOUT
#    WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied. See the
#    License for the specific language governing permissions and limitations
#    under the License.
set -euo pipefail
case_name=${1:-success}
run_id=${2:-simulated-$(date +%s%3N)}
scenario=${3:-complaint}
[[ "$run_id" =~ ^[a-zA-Z0-9._-]+$ ]] || { echo 'invalid run ID' >&2; exit 2; }
python3 -c 'import grpc, opentelemetry.proto' || { echo 'Install grpcio and opentelemetry-proto with pip' >&2; exit 1; }
script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
demo_root=$(cd "$script_dir/../.." && pwd)
[[ ! -e "$demo_root/artifacts/$run_id.json" ]] || { echo "Run ID already exists: $run_id" >&2; exit 1; }
mkdir -p "$demo_root/target"
tmp=$(mktemp -d "$demo_root/target/simulated.XXXXXXXX")
duration=1800
[[ "$scenario" == mobile-fault ]] && duration=7200
python3 "$script_dir/../simulated_telemetry.py" --port-file "$tmp/port" --finish-file "$tmp/finish" --result-file "$tmp/result" --target "${OTEL_ENDPOINT:-http://127.0.0.1:14317}" --run-id "$run_id" --duration "$duration" >"$tmp/stdout.log" 2>"$tmp/stderr.log" &
proxy=$!
cleanup() { [[ -z "$proxy" ]] || kill "$proxy" 2>/dev/null || true; }
trap cleanup EXIT
for _ in $(seq 1 150); do [[ -f "$tmp/port" ]] && break; kill -0 "$proxy" 2>/dev/null || break; sleep .1; done
[[ -f "$tmp/port" ]] || { echo "Simulation capture failed; see $tmp/stderr.log" >&2; exit 1; }
DEMO_DURATION_SCALE=0 DEMO_LLM_DELAY_MS=0 ENABLE_TELEMETRY=true OTEL_PROTOCOL=http/protobuf \
  OTEL_ENDPOINT="http://127.0.0.1:$(cat "$tmp/port")" \
  OTEL_EXPORTER_OTLP_METRICS_DEFAULT_HISTOGRAM_AGGREGATION=base2_exponential_bucket_histogram \
  bash "$script_dir/run-four-jvm.sh" "$case_name" "$run_id" "$scenario"
python3 - "$demo_root/artifacts/$run_id.json" <<'PY'
import json, pathlib, sys
p = pathlib.Path(sys.argv[1])
report = json.loads(p.read_text(encoding='utf-8'))
report['timeMode'] = 'simulated'
report['isolatedMetricRunId'] = p.stem
tmp = p.with_name(p.name + '.simulated.tmp')
tmp.write_text(json.dumps(report, ensure_ascii=False, indent=2), encoding='utf-8')
tmp.replace(p)
if not report.get('otelFlush'):
    raise SystemExit('Workflow telemetry flush failed; simulation was not replayed')
for role in ('west', 'east', 'transport', 'waimo'):
    role_report = json.loads(p.with_name(p.stem + '.' + role + '.json').read_text(encoding='utf-8'))
    if not role_report.get('otelFlush'):
        raise SystemExit(f'Telemetry flush failed for {role}; simulation was not replayed')
PY
touch "$tmp/finish"
for _ in $(seq 1 600); do kill -0 "$proxy" 2>/dev/null || break; sleep .2; done
if kill -0 "$proxy" 2>/dev/null; then echo "Simulation replay timed out; see $tmp/stderr.log" >&2; exit 1; fi
wait "$proxy" || { echo "Simulation replay failed; see $tmp/stderr.log" >&2; exit 1; }
proxy=''
python3 - "$demo_root/artifacts/$run_id.json" "$tmp/result" <<'PY'
import json, pathlib, sys
p = pathlib.Path(sys.argv[1])
report = json.loads(p.read_text(encoding='utf-8'))
report['timeMode'] = 'simulated'
report['isolatedMetricRunId'] = p.stem
report['metricInstances'] = json.loads(pathlib.Path(sys.argv[2]).read_text(encoding='utf-8'))['metricInstances']
tmp = p.with_name(p.name + '.simulated.tmp')
tmp.write_text(json.dumps(report, ensure_ascii=False, indent=2), encoding='utf-8')
tmp.replace(p)
PY
cat "$tmp/result"
