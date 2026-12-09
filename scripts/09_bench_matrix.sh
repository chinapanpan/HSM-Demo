#!/bin/bash
# Handshake benchmark matrix: nginx worker count × client concurrency (after the quickack fix).
set -euo pipefail; source "$(dirname "$0")/env.sh"
GW=$(o GatewayInstanceId); CL=$(o ClientInstanceId); SEC=${1:-15}
for W in 4 16; do
  echo "sed -i 's/^worker_processes .*/worker_processes $W;/' /etc/nginx/nginx.conf; systemctl restart nginx; sleep 2" > "$WORK/w.sh"
  "$D/ssm_run.sh" $GW "$WORK/w.sh" 60 >/dev/null
  echo "cd /opt/hsm-demo; for c in 1 8 32 64; do echo -n 'nginx_workers=$W '; python3 hs_bench.py gw.hsm-demo.internal 443 gw.hsm-demo.internal none \$c $SEC; done" > "$WORK/b.sh"
  "$D/ssm_run.sh" $CL "$WORK/b.sh" 600 | grep port=
done
echo "cd /opt/hsm-demo; for c in 1 8 32 64; do echo -n 'kong_workers=4 '; python3 hs_bench.py gw.hsm-demo.internal 8443 gw.hsm-demo.internal none \$c $SEC; echo -n 'baseline_sw_key workers=16 '; python3 hs_bench.py baseline.hsm-demo.internal 9443 x none \$c $SEC; done" > "$WORK/b.sh"
"$D/ssm_run.sh" $CL "$WORK/b.sh" 900 | grep port=
echo "ss -tn | awk '\$5 ~ /:2223\$/' | wc -l; top -bn1 | head -5 | tail -3" > "$WORK/c.sh"; "$D/ssm_run.sh" $GW "$WORK/c.sh" 60
