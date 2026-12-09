#!/bin/bash
# Writes /run/hsm-demo/<svc>.env (tmpfs, 0600) with CLOUDHSM_PIN + OPENSSL_CONF for the given service.
set -euo pipefail
SVC=$1; mkdir -p /run/hsm-demo; umask 077
REGION=$(TOKEN=$(curl -sX PUT http://169.254.169.254/latest/api/token -H 'X-aws-ec2-metadata-token-ttl-seconds: 60'); \
         curl -s -H "X-aws-ec2-metadata-token: $TOKEN" http://169.254.169.254/latest/meta-data/placement/region)
PW=$(aws --region "$REGION" secretsmanager get-secret-value --secret-id hsm-demo/cu --query SecretString --output text)
printf 'CLOUDHSM_PIN=tlscu:%s\nOPENSSL_CONF=/etc/pki/hsm-demo/cloudhsm-openssl.cnf\n' "$PW" > /run/hsm-demo/$SVC.env

# PERF FIX (found in this POC): the HSM sends some responses as 2 small segments and holds the 2nd
# (Nagle) until the 1st is ACKed, while Linux delays the ACK ~40ms -> +40ms per TLS handshake.
# Disable delayed ACK on the route to each HSM ENI.
for HIP in $(jq -r '.clusters[].cluster.servers[].hostname' /opt/cloudhsm/etc/cloudhsm-openssl-provider.cfg); do
  ip route replace "$HIP/32" via "$(ip route show default | awk '{print $3; exit}')" \
     dev "$(ip route show default | awk '{print $5; exit}')" quickack 1
done
