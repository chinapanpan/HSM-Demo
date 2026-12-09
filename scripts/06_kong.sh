#!/bin/bash
# Configure Kong OSS 3.9.5 to terminate TLS on :8443 with the same CloudHSM key (provider path).
set -euo pipefail; source "$(dirname "$0")/env.sh"; C=$D/../config
cat > "$WORK/remote_kong.sh" <<R
set -uo pipefail
echo '$(base64 -w0 $C/kong/kong.conf)' | base64 -d > /etc/kong/kong.conf
echo '$(base64 -w0 $C/kong/kong.yml)'  | base64 -d > /etc/kong/kong.yml
echo '$(base64 -w0 $C/systemd/kong-hsm.service)' | base64 -d > /etc/systemd/system/kong-hsm.service
systemctl daemon-reload
# pre-check: can Kong's bundled OpenSSL (via resty) load the reference PEM and sign through CloudHSM?
/usr/local/bin/hsm-demo-env.sh kong-test; set -a; . /run/hsm-demo/kong-test.env; set +a
/usr/local/openresty/bin/resty -e '
local pk=require("resty.openssl.pkey"); local x509=require("resty.openssl.x509")
local k=assert(pk.new(io.open("/etc/pki/hsm-demo/server.key"):read("*a")))
local sig=assert(k:sign("hsm-demo", "sha256"))
local pub=assert(x509.new(io.open("/etc/pki/hsm-demo/server.crt"):read("*a"))):get_pubkey()
print("Kong libcrypto=", require("resty.openssl.version").version_text, " cloudhsm provider=", tostring(require("resty.openssl.provider").is_available("cloudhsm")))
print("sign via reference PEM: ", #sig, " bytes; verifies with cert pubkey: ", tostring(pub:verify(sig, "hsm-demo", "sha256")))' 2>&1 | grep -v cloudhsm_openssl_provider
rm -f /run/hsm-demo/kong-test.env; unset CLOUDHSM_PIN OPENSSL_CONF
systemctl enable kong-hsm; systemctl restart kong-hsm; sleep 3; systemctl is-active kong-hsm
grep -E '^env' /usr/local/kong/nginx.conf
curl -s --cacert /etc/pki/hsm-demo/ca.crt --resolve gw.hsm-demo.internal:8443:127.0.0.1 https://gw.hsm-demo.internal:8443/; echo
tail -5 /usr/local/kong/logs/error.log
R
"$D/ssm_run.sh" $(o GatewayInstanceId) "$WORK/remote_kong.sh" 300
