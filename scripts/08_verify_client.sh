#!/bin/bash
# Client-side verification: chain/protocol/PQC group, HSM-down failure test, handshake benchmark.
# usage: 08_verify_client.sh [bench_seconds]
set -euo pipefail; source "$(dirname "$0")/env.sh";
GW=$(o GatewayInstanceId); CL=$(o ClientInstanceId); GIP=$(o GatewayPrivateIp); SEC=${1:-20}
CA_B64=$(aws acm-pca get-certificate-authority-certificate --certificate-authority-arn $(cat $WORK/ca_arn) --query Certificate --output text | base64 -w0)
HOSTS="gw.hsm-demo.internal baseline.hsm-demo.internal"
cat > "$WORK/remote_client_setup.sh" <<R
set -eu
mkdir -p /opt/hsm-demo; echo '$CA_B64' | base64 -d > /opt/hsm-demo/ca.crt
echo '$(base64 -w0 $D/../tools/hs_bench.py)' | base64 -d > /opt/hsm-demo/hs_bench.py
grep -q hsm-demo.internal /etc/hosts || echo "$GIP $HOSTS" >> /etc/hosts
cd /opt/hsm-demo
for p in 443 8443; do
  echo "### C1 port \$p: s_client (TLS1.3, hybrid PQC group offered)"
  echo | openssl s_client -connect gw.hsm-demo.internal:\$p -servername gw.hsm-demo.internal -CAfile ca.crt -groups X25519MLKEM768:X25519 -tls1_3 2>&1 \
    | grep -E 'subject=|issuer=|Peer signature type|Negotiated TLS1.3 group|Server Temp Key|Protocol|Cipher is|Verify return code' | sort -u
  echo "### C2 port \$p: curl"; curl -s --cacert ca.crt https://gw.hsm-demo.internal:\$p/; echo
done
echo "### C3 TLS1.2 + ECDHE-ECDSA on 443"; echo | openssl s_client -connect gw.hsm-demo.internal:443 -CAfile ca.crt -tls1_2 2>&1 | grep -E 'Protocol|Cipher is|Verify return' | sort -u
R
"$D/ssm_run.sh" $CL "$WORK/remote_client_setup.sh" 120

echo "################ HSM-unreachable test"
cat > "$WORK/gw_block.sh" <<R
iptables -I OUTPUT -d $(cat $WORK/hsm_ip) -p tcp --dport 2223:2225 -j REJECT && echo "HSM traffic blocked on gateway"
R
cat > "$WORK/gw_unblock.sh" <<R
iptables -D OUTPUT -d $(cat $WORK/hsm_ip) -p tcp --dport 2223:2225 -j REJECT && echo "HSM traffic restored"
R
cat > "$WORK/cl_probe.sh" <<'R'
cd /opt/hsm-demo
for p in 443 8443 9443; do printf "port %s: " $p; curl -s -m 8 -o /dev/null -w '%{http_code} ssl_verify=%{ssl_verify_result}\n' --cacert ca.crt -k https://gw.hsm-demo.internal:$p/ || echo "handshake FAILED (rc=$?)"; done
R
# dnf iptables may be missing
echo 'command -v iptables >/dev/null || dnf install -y -q iptables-nft >/dev/null 2>&1; echo ok' > "$WORK/gw_ipt.sh"; "$D/ssm_run.sh" $GW "$WORK/gw_ipt.sh" 200 >/dev/null
"$D/ssm_run.sh" $GW "$WORK/gw_block.sh" 60
"$D/ssm_run.sh" $CL "$WORK/cl_probe.sh" 120 || true
"$D/ssm_run.sh" $GW "$WORK/gw_unblock.sh" 60
sleep 5; "$D/ssm_run.sh" $CL "$WORK/cl_probe.sh" 120 || true

echo "################ benchmark (full handshakes, TLS1.3, no resumption) ${SEC}s each"
cat > "$WORK/cl_bench.sh" <<R
cd /opt/hsm-demo
for c in 1 8 32 64; do
  python3 hs_bench.py gw.hsm-demo.internal 443  gw.hsm-demo.internal none \$c $SEC
  python3 hs_bench.py gw.hsm-demo.internal 8443 gw.hsm-demo.internal none \$c $SEC
  python3 hs_bench.py baseline.hsm-demo.internal 9443 baseline.hsm-demo.internal none \$c $SEC
done
R
"$D/ssm_run.sh" $CL "$WORK/cl_bench.sh" 1200
