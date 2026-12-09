#!/bin/bash
# On the gateway: generate a NON-EXTRACTABLE EC P-256 key pair inside CloudHSM, export only a
# key *reference* PEM, build the CSR (signed by the HSM key via the OpenSSL Provider),
# have AWS Private CA issue the server cert (7-day, short-lived mode), install cert + chain.
set -euo pipefail; source "$(dirname "$0")/env.sh"; cd "$WORK"
GW=$(o GatewayInstanceId); CA_ARN=$(cat ca_arn);
HOST=${TLS_HOST:-gw.hsm-demo.internal}
cat > remote_key.sh <<R
set -euo pipefail
export AWS_REGION=$AWS_REGION
CU=\$(aws secretsmanager get-secret-value --secret-id hsm-demo/cu --query SecretString --output text)
export CLOUDHSM_ROLE=crypto-user CLOUDHSM_PIN="tlscu:\$CU"
H=/opt/cloudhsm/bin/cloudhsm-cli
mkdir -p /etc/pki/hsm-demo && cd /etc/pki/hsm-demo
if ! \$H key list --filter attr.label=tls_ec_private | grep -q '"key-reference"'; then
  \$H key generate-asymmetric-pair ec --curve prime256v1 \
     --public-label tls_ec_public --private-label tls_ec_private \
     --private-attributes sign=true extractable=false
fi
echo "== private key attributes"
\$H key list --filter attr.label=tls_ec_private --verbose | grep -E '"(key-reference|label|class|key-type|curve|extractable|never-extractable|local|token|sign|sensitive)"'
rm -f server.key; \$H key generate-file --encoding reference-pem --path server.key --filter attr.label=tls_ec_private
echo "== reference PEM (this is ALL that sits on the gateway disk)"; cat server.key
cat > cloudhsm-openssl.cnf <<'C'
openssl_conf = openssl_init
[openssl_init]
providers = provider_sect
[provider_sect]
default = default_sect
cloudhsm = cloudhsm_sect
[default_sect]
activate = 1
[cloudhsm_sect]
module = /opt/cloudhsm/lib/libcloudhsm_openssl_provider.so
activate = 1
C
OPENSSL_CONF=/etc/pki/hsm-demo/cloudhsm-openssl.cnf openssl req -new -sha256 -key server.key -out server.csr \
   -subj "/O=HSM-Demo/CN=$HOST" -addext "subjectAltName=DNS:$HOST" -addext "keyUsage=critical,digitalSignature" -addext "extendedKeyUsage=serverAuth"
openssl req -in server.csr -noout -verify -text | grep -E 'verify|Subject:|ASN1 OID|DNS:'
ARN=\$(aws acm-pca issue-certificate --certificate-authority-arn $CA_ARN --csr fileb://server.csr --signing-algorithm SHA256WITHECDSA \
   --template-arn arn:aws:acm-pca:::template/EndEntityServerAuthCertificate/V1 --validity Value=7,Type=DAYS --query CertificateArn --output text)
aws acm-pca wait certificate-issued --certificate-authority-arn $CA_ARN --certificate-arn \$ARN
aws acm-pca get-certificate --certificate-authority-arn $CA_ARN --certificate-arn \$ARN --query Certificate --output text > server.crt
aws acm-pca get-certificate-authority-certificate --certificate-authority-arn $CA_ARN --query Certificate --output text > ca.crt
cat server.crt > server-chain.crt
openssl x509 -in server.crt -noout -subject -issuer -dates -ext subjectAltName
echo "== cert public key == HSM public key ?"
diff <(openssl x509 -in server.crt -noout -pubkey) <(openssl req -in server.csr -noout -pubkey) && echo "MATCH"
openssl verify -CAfile ca.crt server.crt
chmod 644 server.crt server-chain.crt ca.crt server.key
R
"$D/ssm_run.sh" $GW remote_key.sh 300
