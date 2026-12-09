#!/bin/bash
# Runs on the gateway: install CloudHSM CLI + OpenSSL Provider (+ Dynamic Engine as fallback) + Kong OSS 3.9.5
set -eux
cd /tmp
B=https://s3.amazonaws.com/cloudhsmv2-software/CloudHsmClient/Amzn2023
for p in cloudhsm-cli cloudhsm-openssl-provider cloudhsm-dyn; do curl -sfO $B/$p-latest.amzn2023.x86_64.rpm; done
dnf install -y ./cloudhsm-cli-latest.amzn2023.x86_64.rpm ./cloudhsm-openssl-provider-latest.amzn2023.x86_64.rpm ./cloudhsm-dyn-latest.amzn2023.x86_64.rpm
curl -sfO https://packages.konghq.com/public/gateway-39/rpm/amzn/2023/x86_64/kong-3.9.5.aws.x86_64.rpm
dnf install -y ./kong-3.9.5.aws.x86_64.rpm
rpm -q cloudhsm-cli cloudhsm-openssl-provider cloudhsm-dyn kong nginx
rpm -ql cloudhsm-openssl-provider | grep '\.so'
openssl version; /usr/local/kong/bin/openssl version 2>/dev/null || ls /usr/local/kong/bin /usr/local/kong/lib | head
ldd /opt/cloudhsm/lib/libcloudhsm_openssl_provider.so | grep -E 'ssl|crypto' || true
