#!/usr/bin/env bash
set -euo pipefail
cd /home/cmm/lab3
root=$PWD/data/d-all-20261202-final2
lbpid=; prom_pid=; node_pid=; unit=; keeper=
cleanup_round() {
 if [[ -n $unit ]]; then sudo -n journalctl -u "$unit" --no-pager >"$round/scaler.log" || true; sudo -n systemctl stop "$unit" || true; unit=; fi
 for p in "$lbpid" "$prom_pid"; do if [[ -n $p ]]; then kill "$p" 2>/dev/null || true; wait "$p" 2>/dev/null || true; fi; done
 lbpid=; prom_pid=
}
finish() { cleanup_round; [[ -z $node_pid ]] || kill "$node_pid" 2>/dev/null || true; [[ -z $keeper ]] || kill "$keeper" 2>/dev/null || true; }
trap finish EXIT
sudo -n true
(while :; do sudo -n -v || exit; sleep 30; done) & keeper=$!
ps -eo user,pid,pcpu,comm >"$root/processes-start.txt"
true
sleep 2
for port in 8080 8090 8091 9090 9100; do
 if ss -ltn | awk '{print $4}' | grep -q ":$port$"; then echo "port $port occupied"; exit 1; fi
done
taskset -c 0-1 tools/node_exporter --web.listen-address=127.0.0.1:9100 >"$root/node.log" 2>&1 & node_pid=$!
for mode in naive graceful heal; do
 if [[ $mode == heal ]]; then name=d2-heal; else name=d1-$mode; fi
 round=$root/$mode
 [[ ! -e runs/$name && ! -e $round ]] || { echo 'run already exists'; exit 1; }
 mkdir "$round"
 extra=()
 if [[ $mode == naive ]]; then old=v1; new=v2; duration=180; elif [[ $mode == graceful ]]; then old=v2; new=v3; duration=420; else old=v1; new=v1; duration=480; extra=(-restart on-failure -memory 64M -args "-warmup 10s -work 1000000 -leak-kb 16"); fi
 printf 'export C=84\nexport D_RPS=168\nexport GEN_CPUS=0-1\nexport INSTANCE_CPU=2\n' >"$round/parameters.env"
 python3 - "$round" <<'PY'
from pathlib import Path
import sys
p=Path(sys.argv[1]);s=Path('deploy/prometheus.yml').read_text().replace('../data/targets.json',str(p/'targets.json')).replace('127.0.0.1:8090','127.0.0.1:8090').replace('127.0.0.1:9100','127.0.0.1:9100');(p/'prometheus.yml').write_text(s)
PY
 taskset -c 0-1 tools/prometheus --config.file="$round/prometheus.yml" --storage.tsdb.path="/dev/shm/lab3-cmm-d-final2-$mode-20261202" --web.listen-address=127.0.0.1:9090 >"$round/prometheus.log" 2>&1 & prom_pid=$!
 taskset -c 0-1 bin/lbd -addr 127.0.0.1:8080 -admin 127.0.0.1:8090 -events "$round/lbd-events.csv" >"$round/lbd.log" 2>&1 & lbpid=$!
 sleep 2
 unit=lab3-cmm-d1-${mode}-controller
 sudo -n systemd-run --unit="$unit" --collect --working-directory="$PWD" -p CPUAffinity=0-1 "$root/scaler" -admin 127.0.0.1:8091 -lb http://127.0.0.1:8090 -prom http://127.0.0.1:9090 -base-port 8101 -mode fixed -replicas 3 -cpus 2 -version "$old" -data "$round" -bin "$PWD/bin/enrolld" "${extra[@]}"
 echo "$(date -Iseconds) $mode waiting for 3 ready instances"
 ready=0
 for n in {1..120}; do
  if curl -fsS http://127.0.0.1:8091/instances | python3 -c 'import json,sys;x=json.load(sys.stdin);sys.exit(0 if len(x)==3 and all(i["state"]=="ready" for i in x) else 1)' 2>/dev/null; then ready=1; break; fi
  sleep 2
 done
 [[ $ready == 1 ]] || { echo 'readiness timeout'; exit 1; }
 curl -fsS http://127.0.0.1:8090/backends >"$round/backends-before.json"
 ps -eo user,pid,psr,pcpu,comm >"$round/processes-before.txt"
 if [[ $mode == heal ]]; then
  for port in 8101 8102 8103; do echo "lab3-inst-$port"; systemctl show "lab3-inst-$port" -p NRestarts -p ActiveState -p Result; done >"$round/restarts-before.txt"
 fi
 (
  while [[ ! -s $round/run-start ]]; do sleep 0.2; done
  if [[ $mode == heal ]]; then exit 0; fi
  start=$(cat "$round/run-start")
  while [[ $(date +%s) -lt $((start+30)) ]]; do sleep 0.2; done
  { date -Iseconds; echo "trigger_unix_ms=$(date +%s%3N)"; echo "run_start=$start mode=$mode version=$new"; curl -fsS --max-time 10 -X POST "http://127.0.0.1:8091/rollout?version=$new&mode=$mode"; echo; } >"$round/rollout-control.txt"
 ) & trigger=$!
 LB=http://127.0.0.1:8090 SCALER=http://127.0.0.1:8091 DATA="$round" GEN_CPUS=0-1 bash scripts/run3.sh "$name" -url http://127.0.0.1:8080/api/courses/1 -plan "168@${duration}s" >"$round/run3.log" 2>&1 & load=$!
 elapsed=0
 while kill -0 "$load" 2>/dev/null; do sleep 20; elapsed=$((elapsed+20)); echo "$(date -Iseconds) $name elapsed~${elapsed}s"; done
 wait "$load"
 wait "$trigger"
 [[ ! -f $round/rollout-control.txt ]] || cp "$round/rollout-control.txt" "runs/$name/"
 cp "$round/parameters.env" "$round/backends-before.json" "$round/processes-before.txt" "runs/$name/"
 sudo -n journalctl -u "$unit" --no-pager >"runs/$name/scaler.log"
 cp "$round/lbd.log" "runs/$name/"
 python3 scripts/manual-report.py "runs/$name" >"runs/$name/manual-summary.md"
 sha256sum bin/enrolld "$root/scaler" bin/lbd bin/loadgen bin/lab3sum >"runs/$name/binaries.sha256"
 curl -fsS http://127.0.0.1:8090/backends >"runs/$name/backends-after.json"
 if [[ $mode == heal ]]; then
  cp "$round/restarts-before.txt" "runs/$name/"
  for port in 8101 8102 8103; do
   echo "lab3-inst-$port"
   systemctl show "lab3-inst-$port" -p NRestarts -p ActiveState -p Result
   sudo -n journalctl -u "lab3-inst-$port" --since "@$(cat "$round/run-start")" --no-pager >"runs/$name/systemd-$port.log"
  done >"runs/$name/restarts-after.txt"
  curl -fsSG http://127.0.0.1:9090/api/v1/query --data-urlencode 'query=sum(changes(process_start_time_seconds{job="instances"}[10m]))' >"runs/$name/restart-query.json"
  curl -fsSG http://127.0.0.1:9090/api/v1/query --data-urlencode 'query=deriv(enrolld_leaked_bytes{job="instances"}[30s])/1024/1024' --data-urlencode "time=$(( $(cat "$round/run-start") + 45 ))" >"runs/$name/leak-rate-query.json"
 fi
 cp "$root/prediction.txt" "runs/$name/prediction.txt"
 cp "$root/run.sh" "runs/$name/run.sh"
 echo "$(date -Iseconds) FINISHED $name"
 head -4 "runs/$name/manual-summary.md"
 cleanup_round
 sleep 3
done
ps -eo user,pid,pcpu,comm >"$root/processes-end.txt"
echo 'D_ALL_COMPLETE'
