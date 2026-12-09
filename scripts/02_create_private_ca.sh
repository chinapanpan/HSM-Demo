#!/bin/bash
# AWS Private CA root (SHORT_LIVED_CERTIFICATE mode, EC P-256) used to sign the HSM-generated CSR.
set -euo pipefail; source "$(dirname "$0")/env.sh"; cd "$WORK"
cat > ca_config.json <<'J'
{"KeyAlgorithm":"EC_prime256v1","SigningAlgorithm":"SHA256WITHECDSA",
 "Subject":{"Country":"US","Organization":"HSM-Demo","CommonName":"HSM-Demo Private Root CA"}}
J
CA_ARN=$(aws acm-pca create-certificate-authority --certificate-authority-configuration file://ca_config.json \
  --certificate-authority-type ROOT --usage-mode SHORT_LIVED_CERTIFICATE \
  --tags Key=Name,Value=hsm-demo --query CertificateAuthorityArn --output text)
echo "$CA_ARN" > ca_arn
aws acm-pca wait certificate-authority-csr-created --certificate-authority-arn $CA_ARN
aws acm-pca get-certificate-authority-csr --certificate-authority-arn $CA_ARN --output text > pca_root.csr
ROOT=$(aws acm-pca issue-certificate --certificate-authority-arn $CA_ARN --csr fileb://pca_root.csr \
  --signing-algorithm SHA256WITHECDSA --template-arn arn:aws:acm-pca:::template/RootCACertificate/V1 \
  --validity Value=5,Type=YEARS --query CertificateArn --output text)
aws acm-pca wait certificate-issued --certificate-authority-arn $CA_ARN --certificate-arn $ROOT
aws acm-pca get-certificate --certificate-authority-arn $CA_ARN --certificate-arn $ROOT --query Certificate --output text > pca_root.crt
aws acm-pca import-certificate-authority-certificate --certificate-authority-arn $CA_ARN --certificate fileb://pca_root.crt
aws acm-pca describe-certificate-authority --certificate-authority-arn $CA_ARN --query 'CertificateAuthority.[Status,UsageMode]' --output text
