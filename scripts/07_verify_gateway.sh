#!/bin/bash
# Security verifications on the gateway (run after 04/05/06).
set -euo pipefail; source "$(dirname "$0")/env.sh";
cat > "$WORK/remote_verify_gw.sh" <<'R'
set -uo pipefail
export AWS_REGION=$(TOKEN=$(curl -sX PUT http://169.254.169.254/latest/api/token -H 'X-aws-ec2-metadata-token-ttl-seconds: 60'); curl -s -H "X-aws-ec2-metadata-token: $TOKEN" http://169.254.169.254/latest/meta-data/placement/region)
CU=$(aws secretsmanager get-secret-value --secret-id hsm-demo/cu --query SecretString --output text)
export CLOUDHSM_ROLE=crypto-user CLOUDHSM_PIN="tlscu:$CU"; H=/opt/cloudhsm/bin/cloudhsm-cli
cd /etc/pki/hsm-demo
echo "### V1 key attributes in HSM"
$H key list --filter attr.label=tls_ec_private --verbose | grep -E '"(extractable|never-extractable|local|sensitive|sign|token)"'
echo "### V2 try to export the private key (wrap with an AES key) -> must FAIL"
$H key list --filter attr.label=demo_wrap_key | grep -q key-reference || $H key generate-symmetric aes --label demo_wrap_key --key-length-bytes 32 --attributes wrap=true >/dev/null
$H key wrap aes-gcm --payload-filter attr.label=tls_ec_private --wrapping-filter attr.label=demo_wrap_key --tag-length-bits 128 2>&1 | head -5
echo "### V3 what does the reference PEM contain?"
openssl pkey -in server.key -noout -text 2>/dev/null | head -12 || true
echo "### V4 sign with the reference PEM using SOFTWARE ONLY (default provider) -> signature must NOT verify"
echo hsm-demo > /tmp/m.txt
openssl x509 -in server.crt -noout -pubkey > /tmp/pub.pem
OPENSSL_CONF=/dev/null openssl dgst -sha256 -sign server.key -out /tmp/sw.sig /tmp/m.txt 2>&1 | head -2
openssl dgst -sha256 -verify /tmp/pub.pem -signature /tmp/sw.sig /tmp/m.txt 2>&1 | head -1
echo "### V5 same reference PEM via CloudHSM provider -> signature MUST verify"
OPENSSL_CONF=/etc/pki/hsm-demo/cloudhsm-openssl.cnf openssl dgst -sha256 -sign server.key -out /tmp/hsm.sig /tmp/m.txt
openssl dgst -sha256 -verify /tmp/pub.pem -signature /tmp/hsm.sig /tmp/m.txt
echo "### V6 HSM TCP connections held by gateway processes"
ss -tnp | awk '$5 ~ /:222[345]$/' | sed -E 's/users:\(\("([^"]+)",pid=([0-9]+).*/\1 pid=\2/' | awk '{print $NF, $(NF-1), $5}' | sort | uniq -c
echo "### V6b distinct HSM sockets (local port) per process + master processes"
ss -tnp | awk '$5 ~ /:222[345]$/ {print $4, $NF}' | sort -u | wc -l
ps -eo pid,ppid,user,cmd | grep -E 'nginx: (master|worker)' | grep -v grep
echo "### V7 credential location"
ls -l /run/hsm-demo/; findmnt -no FSTYPE /run; grep -rl "$CU" /etc /opt /var/log /usr/local/kong 2>/dev/null || echo "CU password not found on persistent disk"
R
"$D/ssm_run.sh" $(o GatewayInstanceId) "$WORK/remote_verify_gw.sh" 300
