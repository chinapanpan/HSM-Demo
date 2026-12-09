#!/bin/bash
# Configure stock AL2023 nginx (OpenSSL 3.5) to terminate TLS with the CloudHSM key.
set -euo pipefail; source "$(dirname "$0")/env.sh"; C=$D/../config
cat > "$WORK/remote_nginx.sh" <<R
set -euo pipefail
echo '$(base64 -w0 $C/systemd/hsm-demo-env.sh)' | base64 -d > /usr/local/bin/hsm-demo-env.sh; chmod 755 /usr/local/bin/hsm-demo-env.sh
mkdir -p /etc/systemd/system/nginx.service.d
echo '$(base64 -w0 $C/systemd/nginx-hsm.conf)' | base64 -d > /etc/systemd/system/nginx.service.d/hsm.conf
echo '$(base64 -w0 $C/nginx/hsm-demo.conf)' | base64 -d > /etc/nginx/conf.d/hsm-demo.conf
# main-context: pass env to workers; tls log format
grep -q '^env CLOUDHSM_PIN' /etc/nginx/nginx.conf || sed -i '1i env CLOUDHSM_PIN;\nenv OPENSSL_CONF;' /etc/nginx/nginx.conf
sed -i 's/^worker_processes .*/worker_processes 4;/' /etc/nginx/nginx.conf
grep -q 'tls_stat' /etc/nginx/nginx.conf || sed -i '/^http {/a\    log_format tls_stat '"'"'\$time_iso8601 \$remote_addr \$connection \$ssl_protocol \$ssl_cipher \$ssl_curve reused=\$ssl_session_reused \$request_time'"'"';' /etc/nginx/nginx.conf
mkdir -p /etc/pki/hsm-demo/baseline && cd /etc/pki/hsm-demo/baseline
[ -f sw.key ] || openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 7 -keyout sw.key -out sw.crt -subj /CN=baseline.hsm-demo.internal -addext subjectAltName=DNS:baseline.hsm-demo.internal 2>/dev/null
chown nginx sw.key; chmod 600 sw.key; cd /
systemctl daemon-reload
/usr/local/bin/hsm-demo-env.sh nginx-test; set -a; . /run/hsm-demo/nginx-test.env; set +a; nginx -t; rm -f /run/hsm-demo/nginx-test.env
systemctl enable --now nginx; systemctl restart nginx; sleep 1; systemctl is-active nginx
curl -s --cacert /etc/pki/hsm-demo/ca.crt --resolve gw.hsm-demo.internal:443:127.0.0.1 https://gw.hsm-demo.internal/
ls -l /run/hsm-demo/; echo "== PEM private keys on disk (expect only the baseline sw.key + the CloudHSM reference PEM):"; grep -rl 'PRIVATE KEY-----' /etc /opt /var /usr/local/kong 2>/dev/null || true
R
"$D/ssm_run.sh" $(o GatewayInstanceId) "$WORK/remote_nginx.sh" 300
