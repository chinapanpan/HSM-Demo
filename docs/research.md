# CloudHSM (SDK5) + NGINX / Kong TLS offload POC: research notes

Scope: AL2023 x86_64, hsm2m.medium, 1 HSM, EC P-256 non-extractable key in the HSM, cert from AWS Private CA. **Region: us-east-1.**
Researched 2026-12-09. Read-only: no AWS resources were created.

---

## 0. TL;DR recommendation

| Item | Recommendation |
|---|---|
| OpenSSL integration | Use the **CloudHSM OpenSSL Provider** (`cloudhsm-openssl-provider`), not the Dynamic Engine. AWS says the Provider "is the recommended approach for new deployments using OpenSSL 3.2 and later". AL2023 ships OpenSSL 3.2.2. The Provider needs **hsm2m.medium + SDK >= 5.17.0**, which this POC meets. Latest SDK is **5.18.1**. |
| NGINX | Follow the official guide "SSL/TLS offload on Linux using NGINX or HAProxy with OpenSSL Provider": a separate `openssl.cnf` that activates the `cloudhsm` provider, `OPENSSL_CONF` and `CLOUDHSM_PIN` set through a systemd `EnvironmentFile`, `env CLOUDHSM_PIN; env OPENSSL_CONF;` in nginx.conf, and `ssl_certificate_key` pointing at the **reference ("fake") PEM**. |
| Kong | Kong OSS stops at **3.9.x**: 3.9.5 is the last OSS tag, and Kong publishes no OSS 3.10+ packages. Kong 3.9.x bundles **OpenSSL 3.2.3** at `/usr/local/kong`. Most likely to work: the same Provider approach, using `OPENSSL_CONF` pointed at a standalone cnf that loads `/opt/cloudhsm/lib/libcloudhsm_openssl_provider.so` by absolute path, plus `nginx_main_env` injection and `ssl_cert`/`ssl_cert_key` set to the reference PEM. Fallback: Dynamic Engine via `nginx_main_ssl_engine = cloudhsm`. Last resort: put stock AL2023 NGINX with the HSM key in front of Kong. |
| Single HSM | You **must** disable client key durability: `configure-* --disable-key-availability-check`. |
| mTLS (client to HSM) | **Optional** ("recommended"). It is only available on hsm2m.medium. Skip it for the first pass of the POC and add it later if needed (steps in section 3). |
| Private CA | Short-lived mode costs **$50/CA-month** (prorated) plus **$0.058/cert**, but end-entity certs are capped at **7 days**. General-purpose costs **$400/CA-month** (prorated) plus $0.75/cert. The first CA per Region per account gets a 30-day no-operation-charge trial. For a POC that is torn down within days, both modes cost very little. Short-lived is cheaper if trial eligibility is unknown. Use GENERAL_PURPOSE only if you need cert validity over 7 days. |

---

## 1. Engine vs Provider

### OpenSSL Provider (new, recommended)
- Docs: https://docs.aws.amazon.com/cloudhsm/latest/userguide/openssl-provider-library.html
  - "The Provider interface is the recommended approach for new deployments using OpenSSL 3.2 and later."
  - Platforms: OpenSSL **3.2+**, i.e. **EL9+, EL10+, Ubuntu 26.04 LTS, Amazon Linux 2023+**. The Provider is **not** available for AL2 or RHEL8.
- Requirements (https://docs.aws.amazon.com/cloudhsm/latest/userguide/openssl-provider-install.html): "**hsm2m.medium** cluster types and minimum CloudHSM Client SDK version **5.17.0** or later". The verify example in the docs prints Provider version 5.17.0 against OpenSSL 3.2.2. The latest release is **5.18.1** (https://docs.aws.amazon.com/cloudhsm/latest/userguide/latest-releases.html). It lists an OpenSSL Provider package for AL2023, RHEL9, RHEL10 and Ubuntu 26.04. Exact release dates were not on the pages fetched.
- Key types (https://docs.aws.amazon.com/cloudhsm/latest/userguide/openssl-provider-key-types.html): RSA; **EC P-256/P-384/P-521 (ECDSA)**; Ed25519 (non-FIPS clusters, TLS 1.3 only); ML-DSA-44/65/87 (needs OpenSSL 3.5+, TLS 1.3 only). Only sign runs on the HSM. "Verification is offloaded to OpenSSL software."
- TLS: the official NGINX config uses `ssl_protocols TLSv1.2 TLSv1.3;`. ECDSA P-256 works on both.

### OpenSSL Dynamic Engine (legacy)
- Docs: https://docs.aws.amazon.com/cloudhsm/latest/userguide/openssl-library.html. Library path: `/opt/cloudhsm/lib/libcloudhsm_openssl_engine.so`.
- Known issues (https://docs.aws.amazon.com/cloudhsm/latest/userguide/ki-openssl-sdk.html):
  - Incompatible with the OpenSSL 3.x FIPS provider; the default provider must be active.
  - ECDSA with TLS 1.0/1.1 fails from SDK 5.16. Use TLS 1.2/1.3.
  - Only RSA/ECC private-key generation is offloaded; other key types fall back to software silently.
  - "Only RSA offload ... by default". EC-DH and RNG stay in software, which is fine for signing.
- The AWS Security Blog states the engine supports TLS 1.2 and 1.3.
- Note: some distros (RHEL10) have dropped ENGINE support from OpenSSL. This is another reason to choose the Provider.

### Download URLs (AL2023 x86_64; "latest" aliases)
```
# CloudHSM CLI
https://s3.amazonaws.com/cloudhsmv2-software/CloudHsmClient/Amzn2023/cloudhsm-cli-latest.amzn2023.x86_64.rpm
# OpenSSL Provider  (installs /opt/cloudhsm/lib/libcloudhsm_openssl_provider.so; the AWS page has a typo "licloudhsm_...")
https://s3.amazonaws.com/cloudhsmv2-software/CloudHsmClient/Amzn2023/cloudhsm-openssl-provider-latest.amzn2023.x86_64.rpm
# OpenSSL Dynamic Engine (fallback)
https://s3.amazonaws.com/cloudhsmv2-software/CloudHsmClient/Amzn2023/cloudhsm-dyn-latest.amzn2023.x86_64.rpm
# EL9 equivalents
https://s3.amazonaws.com/cloudhsmv2-software/CloudHsmClient/EL9/cloudhsm-openssl-provider-latest.el9.x86_64.rpm
https://s3.amazonaws.com/cloudhsmv2-software/CloudHsmClient/EL9/cloudhsm-dyn-latest.el9.x86_64.rpm
```
The CLI EL9 rpm follows the same pattern (`EL9/cloudhsm-cli-latest.el9.x86_64.rpm`); I inferred this and did not test it. Install with `sudo yum install -y ./<rpm>`. SHA256 checksums are on latest-releases.html.

### Bootstrap / configure (each component has its own configure tool and config file)
```bash
# Place the cluster trust anchor (the cert you passed to initialize-cluster) at the default path:
sudo cp customerCA.crt /opt/cloudhsm/etc/customerCA.crt     # default for --hsm-ca-cert

sudo /opt/cloudhsm/bin/configure-cli              -a <HSM_ENI_IP>
sudo /opt/cloudhsm/bin/configure-openssl-provider -a <HSM_ENI_IP>
#   (engine: sudo /opt/cloudhsm/bin/configure-dyn -a <HSM_ENI_IP>)
# alternatively: --cluster-id <cluster-id> --region us-east-1  (calls DescribeClusters; needs IAM + internet or the cloudhsmv2 VPC endpoint)
# optional: --hsm-ca-cert /path/to/customerCA.crt if not at the default path

# Single-HSM cluster: REQUIRED
sudo /opt/cloudhsm/bin/configure-cli              --disable-key-availability-check
sudo /opt/cloudhsm/bin/configure-openssl-provider --disable-key-availability-check
```
Sources:
- Parameters: https://docs.aws.amazon.com/cloudhsm/latest/userguide/configure-tool-params5.html
- Examples: https://docs.aws.amazon.com/cloudhsm/latest/userguide/configure-tool-examples5.html
- Provider bootstrap: https://docs.aws.amazon.com/cloudhsm/latest/userguide/configure-openssl-provider.html

Verify:
```bash
CLOUDHSM_PIN=<cu>:<pw> openssl list -providers -provider cloudhsm
# expect: cloudhsm  name: AWS CloudHSM OpenSSL Provider  version: 5.1x  status: active
```

---

## 2. Official NGINX + Provider tutorial (SDK5)
Source: https://docs.aws.amazon.com/cloudhsm/latest/userguide/third-offload-linux-openssl-provider.html
Engine variant: https://docs.aws.amazon.com/cloudhsm/latest/userguide/third-offload-linux-openssl.html

### Key generation (CloudHSM CLI, as crypto user)
```
/opt/cloudhsm/bin/cloudhsm-cli interactive
aws-cloudhsm > login --username <cu> --role crypto-user
aws-cloudhsm > key generate-asymmetric-pair ec \
    --curve prime256v1 \
    --public-label tls_ec_pub \
    --private-label tls_ec_private \
    --private-attributes sign=true extractable=false
```
- The AWS doc uses `--curve prime256v1`, not `secp256r1`.
- `extractable=false` is my addition to meet your non-extractable requirement. The doc example leaves the default, which is `extractable: true`. Check the JSON output for `"extractable": false`, `"token": true` and `"sign": true`.
- The doc's sample EC output is inconsistent: it shows secp224r1 and token=false. Do not rely on it.

### Reference ("fake") PEM
```
aws-cloudhsm > key generate-file --encoding reference-pem --path /etc/pki/nginx/private/server.key --filter attr.label=tls_ec_private
aws-cloudhsm > quit
```
RSA/EC keys use `reference-pem`. Ed25519/ML-DSA keys use `cloudhsm-reference-pem`.

### CSR (Provider variant; a digest is mandatory for EC/RSA)
```bash
export CLOUDHSM_PIN=<cu>:<pw>
openssl req -provider cloudhsm -provider default -new -sha256 \
  -key /etc/pki/nginx/private/server.key -out server.csr -subj "/CN=poc.example.internal"
# (engine variant: openssl req -engine cloudhsm -new -key <fake.pem> -out <csr>)
```
Self-signed for testing:
`openssl x509 -provider cloudhsm -provider default -req -sha256 -days 365 -in server.csr -signkey server.key -out server.crt`

### OpenSSL config scoped to NGINX (do NOT edit the system openssl.cnf)
```ini
# /etc/pki/tls/cloudhsm-openssl.cnf
.include /etc/pki/tls/openssl.cnf
[provider_sect]
default = default_sect
cloudhsm = cloudhsm_sect
[default_sect]
activate = 1
[cloudhsm_sect]
activate = 1
```

### nginx.conf
```nginx
env CLOUDHSM_PIN;          # top of file (main context)
env OPENSSL_CONF;
...
server {
    listen 443 ssl;  http2 on;
    ssl_certificate     "/etc/pki/nginx/server.crt";          # PCA leaf (+ chain)
    ssl_certificate_key "/etc/pki/nginx/private/server.key";  # reference PEM
    ssl_session_cache shared:SSL:1m;
    ssl_session_timeout 10m;
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_ciphers "ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-ECDSA-AES256-GCM-SHA384:ECDHE-ECDSA-CHACHA20-POLY1305";
    ssl_prefer_server_ciphers off;
}
```
Run `chown nginx` on the cert and key.
(Engine variant: add `ssl_engine cloudhsm;` plus `env CLOUDHSM_PIN;` at the top and leave out OPENSSL_CONF.)

### systemd credentials
```
# /lib/systemd/system/nginx.service  [Service]
EnvironmentFile=/etc/sysconfig/nginx
# /etc/sysconfig/nginx   (chmod 600, root)
CLOUDHSM_PIN=<cu>:<password>
OPENSSL_CONF=/etc/pki/tls/cloudhsm-openssl.cnf
```
Better: use a drop-in (`systemctl edit nginx`) rather than editing the unit file. Escape shell special characters in the PIN.

### Limitations and notes
- "Each cluster can support a maximum of **1000 NGINX worker processes** across all NGINX web servers." With `worker_processes auto`, each worker opens HSM sessions.
- A shared `ssl_session_cache` is used in the official config and is fine. Resumed sessions skip CertificateVerify, which reduces HSM sign load.
- TLS 1.2 and 1.3 are both supported. TLS 1.0/1.1 plus ECDSA fails on SDK >= 5.16 (FIPS hash rule).
- SELinux: allow outbound TCP 2223. AL2023 defaults to permissive.
- `store:` URIs in `ssl_certificate_key` (OSSL_STORE) exist only in nginx >= 1.29.0. They are not needed here because the reference-PEM decoder path is what AWS documents.

---

## 3. Cluster initialization (hsm2m.medium, SDK5)
Sources:
- https://docs.aws.amazon.com/cloudhsm/latest/userguide/initialize-cluster.html
- https://docs.aws.amazon.com/cloudhsm/latest/userguide/activate-cluster.html
- https://docs.aws.amazon.com/cloudhsm/latest/userguide/cloudhsm_cli-cluster-activate.html

```bash
# 1. CSR from the first HSM
aws cloudhsmv2 describe-clusters --region us-east-1 --filters clusterIds=<CID> \
  --output text --query 'Clusters[].Certificates.ClusterCsr' > <CID>_ClusterCsr.csr
# 2. Local root CA (supported: RSA 2048/3072/4096, ECDSA prime256v1/secp384r1/secp521r1; SHA-224..512)
openssl genrsa -aes256 -out customerRootCA.key 2048
openssl req -new -x509 -days 3652 -key customerRootCA.key -out customerRootCA.crt -subj "/CN=POC CloudHSM Root"
#   must be self-signed, RFC 5280, with Basic Constraints present if v3 extensions are used; max 8 KB
# 3. Sign the cluster CSR
openssl x509 -req -days 3652 -in <CID>_ClusterCsr.csr -CA customerRootCA.crt -CAkey customerRootCA.key \
  -CAcreateserial -out <CID>_CustomerHsmCertificate.crt
openssl verify -purpose sslserver -CAfile customerRootCA.crt <CID>_CustomerHsmCertificate.crt
# 4. Initialize
aws cloudhsmv2 initialize-cluster --region us-east-1 --cluster-id <CID> \
  --signed-cert file://<CID>_CustomerHsmCertificate.crt --trust-anchor file://customerRootCA.crt
#   -> INITIALIZE_IN_PROGRESS -> INITIALIZED
# 5. On the client: install the CLI, copy the trust anchor, bootstrap
sudo cp customerRootCA.crt /opt/cloudhsm/etc/customerCA.crt
sudo /opt/cloudhsm/bin/configure-cli -a <HSM_ENI_IP>
sudo /opt/cloudhsm/bin/configure-cli --disable-key-availability-check
# 6. Activate and create the CU
/opt/cloudhsm/bin/cloudhsm-cli interactive
aws-cloudhsm > cluster activate                # sets the initial admin password (unactivated-admin -> admin)
aws-cloudhsm > login --username admin --role admin
aws-cloudhsm > user create --username <cu> --role crypto-user
aws-cloudhsm > quit
```

### mTLS (client to HSM) on hsm2m.medium: OPTIONAL
Source: https://docs.aws.amazon.com/cloudhsm/latest/userguide/getting-started-setup-mtls.html. The page title says "(recommended)". It is available only on hsm2m.medium and is not supported for KMS custom key stores.

The configure-sg page says hsm2m mTLS stops unauthenticated zeroization by anyone who can reach the SG.

Steps:
```bash
openssl genrsa -out mtls_ca_root_1.key -aes256 4096
openssl req -new -x509 -days 9130 -key mtls_ca_root_1.key -out mtls_ca_root_1.crt
# as admin in cloudhsm-cli (max 2 trust anchors on hsm2m.medium; chain <= 6980 bytes):
aws-cloudhsm > cluster mtls register-trust-anchor --path /path/mtls_ca_root_1.crt
openssl genrsa -out ssl-client.key 4096
openssl req -new -key ssl-client.key -out ssl-client.csr
openssl x509 -req -days 1826 -in ssl-client.csr -CA mtls_ca_root_1.crt -CAkey mtls_ca_root_1.key -CAcreateserial -out ssl-client.crt
cat ssl-client.crt mtls_ca_root_1.crt > ssl-client.pem
sudo cp ssl-client.pem ssl-client.key /opt/cloudhsm/etc/
# for EACH component:
sudo /opt/cloudhsm/bin/configure-cli \
  --client-cert-hsm-tls-file /opt/cloudhsm/etc/ssl-client.pem --client-key-hsm-tls-file /opt/cloudhsm/etc/ssl-client.key
sudo /opt/cloudhsm/bin/configure-openssl-provider \
  --client-cert-hsm-tls-file /opt/cloudhsm/etc/ssl-client.pem --client-key-hsm-tls-file /opt/cloudhsm/etc/ssl-client.key
# Step 3 (optional) enforce: aws-cloudhsm > cluster mtls set-enforcement --level cluster
#   Configure every client (CLI, provider) BEFORE enforcing, or you lock yourself out.
```
The exact set-enforcement syntax is on the same page (Step 3), which I only partly read. Run `help cluster mtls set-enforcement` to confirm.

### Security groups
Sources:
- https://docs.aws.amazon.com/cloudhsm/latest/userguide/configure-sg.html
- https://docs.aws.amazon.com/cloudhsm/latest/userguide/configure-sg-client-instance.html

- The cluster SG `cloudhsm-cluster-<CID>-sg` is auto-created with a self-referencing TCP **2223-2225** rule. Do not modify that rule.
- Either attach the cluster SG to the EC2 client, or add TCP 2223-2225 inbound on the cluster SG from the client SG and allow the same outbound from the client. Use SG references only; never 0.0.0.0/0.
- If you use `--cluster-id` in a private subnet without internet access, you need the `com.amazonaws.us-east-1.cloudhsmv2` interface endpoint. `-a <ip>` avoids this.

### Region (us-east-1)
- hsm2m.medium is "Available in AWS Regions that CloudHSM is available" (https://docs.aws.amazon.com/cloudhsm/latest/userguide/hsm-types.html).
- CloudHSM is available in us-east-1 (endpoint `cloudhsmv2.us-east-1.amazonaws.com`).
- hsm1.medium can no longer be used to create new clusters.
- Individual AZs may lack capacity. Pick a subnet AZ that the console offers for HSM creation.

---

## 4. Kong Gateway OSS on AL2023

### Facts
- **The last OSS release is 3.9.x** (3.9.5, 2026-11). There is **no OSS 3.10**. Kong 3.10+ is Enterprise-only; see https://github.com/Kong/kong/discussions/14405.
- AL2023 rpm (HTTP 200 verified):
  `https://packages.konghq.com/public/gateway-39/rpm/amzn/2023/x86_64/kong-3.9.5.aws.x86_64.rpm`
- **Bundled OpenSSL: 3.2.3** in Kong 3.9.x, per `.requirements` at tag 3.9.5 (https://github.com/Kong/kong/blob/3.9.5/.requirements) and CHANGELOG 3.9.0 "Bumped OpenSSL to 3.2.3".
  - Enterprise 3.10.0.9+ moved to OpenSSL 3.5.x. This matters only if you switch to Enterprise.
- Kong's OpenSSL build (https://github.com/Kong/kong/blob/3.9.5/build/openresty/openssl/openssl.bzl):
  - Configure flags: `shared no-threads --prefix=/usr/local/kong --openssldir=/usr/local/kong --libdir=lib`, with rpath `/usr/local/kong/lib`.
  - Engines are **not** disabled: the build ships `engines-3/*.so`.
  - Its default config is therefore `/usr/local/kong/openssl.cnf`, its MODULESDIR is `/usr/local/kong/lib/ossl-modules`, and it honors the standard `OPENSSL_CONF` env variable.
- How Kong uses `ssl_cert`/`ssl_cert_key`:
  - `nginx_kong.lua` emits `ssl_certificate $(ssl_cert[i]); ssl_certificate_key $(ssl_cert_key[i]);`, so file paths go straight to nginx.
  - `kong/runloop/certificate.lua` `init()` also reads the default key and runs `ngx.ssl.parse_pem_priv_key()`, which is `PEM_read_bio_PrivateKey` through Kong's libcrypto.
  - The handshake keeps the nginx-set default cert when no SNI-matching DB cert exists (`if cert_and_key == default_cert_and_key then return`).
  - `conf_loader/parse.lua` calls `openssl_pkey.new()` only when the value is **not** an existing file path (inline/base64). A file path skips that validation.
- `nginx_main_*` injection exists (template: `# injected nginx_main_* directives`), so `nginx_main_env` and `nginx_main_ssl_engine` work.
- No public examples were found of Kong with CloudHSM, PKCS#11 or an engine for listener private keys. Treat this as **untested territory**.

### Most likely-working approach (Provider)
```ini
# /etc/kong/cloudhsm-openssl.cnf   (standalone: do NOT .include the AL2023 system cnf / crypto-policies)
openssl_conf = openssl_init
[openssl_init]
providers = provider_sect
[provider_sect]
default = default_sect
cloudhsm = cloudhsm_sect
[default_sect]
activate = 1
[cloudhsm_sect]
module = /opt/cloudhsm/lib/libcloudhsm_openssl_provider.so   # absolute path: Kong's MODULESDIR differs from the system one
activate = 1
```
Check the exact `.so` name with `rpm -ql cloudhsm-openssl-provider`.

```
# /etc/kong/kong.conf
proxy_listen = 0.0.0.0:8443 ssl
ssl_cert = /etc/kong/tls/server-chain.crt
ssl_cert_key = /etc/kong/tls/server.key          # CloudHSM reference PEM
ssl_protocols = TLSv1.2 TLSv1.3
nginx_main_env = CLOUDHSM_PIN; env OPENSSL_CONF  # semicolon trick to emit two env lines; or use a custom --nginx-conf template
nginx_main_worker_processes = 2
```

```
# systemd drop-in for kong (EnvironmentFile, chmod 600)
CLOUDHSM_PIN=<cu>:<pw>
OPENSSL_CONF=/etc/kong/cloudhsm-openssl.cnf
```

Pre-check before starting Kong (uses Kong's bundled OpenSSL and resty CLI):
```bash
OPENSSL_CONF=/etc/kong/cloudhsm-openssl.cnf CLOUDHSM_PIN=... /usr/local/openresty/bin/resty -e \
 'local pk=require("resty.openssl.pkey"); local k=assert(pk.new(io.open("/etc/kong/tls/server.key"):read("*a"))); local d=require("resty.openssl.digest").new("sha256"); d:update("x"); print(#assert(k:sign(d)))'
# and: ldd /opt/cloudhsm/lib/libcloudhsm_openssl_provider.so | grep -E 'libcrypto|libssl'
```

Risks:
1. The provider `.so` may link the system `libcrypto.so.3` (3.2.2) while Kong has already loaded its own 3.2.3. Same SONAME, so the loader should reuse Kong's copy, but check that symbol versions resolve.
2. The default provider might decode the EC reference PEM as an ordinary software key, which would produce a bad signature (handshake "decrypt error") instead of using the HSM. Test with `openssl s_client` and confirm HSM sign activity in the CloudHSM client logs.
3. Kong `kong start` and `kong prepare` also run under resty, so they need `OPENSSL_CONF` too.

### Fallback A: Dynamic Engine in Kong
- Install `cloudhsm-dyn`.
- In kong.conf set `nginx_main_ssl_engine = cloudhsm` and `nginx_main_env = CLOUDHSM_PIN`.
- Make Kong's OpenSSL find the engine: either symlink `/opt/cloudhsm/lib/libcloudhsm_openssl_engine.so` to `/usr/local/kong/lib/engines-3/cloudhsm.so`, or add an `[engine_section] cloudhsm = { dynamic_path = ... }` block to the OPENSSL_CONF.
- Same ABI caveat as the Provider.

### Fallback B (most robust)
Terminate TLS on stock AL2023 NGINX, which is AWS-documented with the Provider. Proxy to Kong on localhost/HTTP, or to Kong over a software-key TLS listener. Kong then handles only API-gateway logic.

---

## 5. AWS Private CA
Sources:
- Pricing: https://aws.amazon.com/private-ca/pricing/
- Modes: https://docs.aws.amazon.com/privateca/latest/userguide/ca-usage-mode.html
- Create a CA: https://docs.aws.amazon.com/privateca/latest/userguide/create-CA.html
- Short-lived mode blog: https://aws.amazon.com/blogs/security/how-to-use-aws-private-certificate-authority-short-lived-certificate-mode/

| | GENERAL_PURPOSE | SHORT_LIVED_CERTIFICATE |
|---|---|---|
| CA operation | $400/CA/month | $50/CA/month |
| Proration | "pro-rated for partial months based on when you create and delete the CA" (both modes) | same |
| Certs | $0.75 (1-1k), $0.35 (1k-10k), $0.001 (10k+) per month per Region | $0.058 flat |
| Max end-entity validity | any | **7 days** |
| Other | 30-day free trial (no operation charge) for the **first CA per account per Region** | ACM cannot issue from it. The CA's own cert can be long-lived. |

Prices are list prices from the global pricing page, with no per-Region variation shown. us-east-1 matches.

Example cost for a CA kept 3 days: short-lived ≈ $50 × 3/30 ≈ **$5** plus pennies per cert. General-purpose ≈ $40, or $0 if within the free trial.

```bash
cat > ca_config.json <<'EOF'
{"KeyAlgorithm":"EC_prime256v1","SigningAlgorithm":"SHA256WITHECDSA",
 "Subject":{"Country":"US","Organization":"POC","CommonName":"POC Root CA"}}
EOF
CA_ARN=$(aws acm-pca create-certificate-authority --region us-east-1 \
  --certificate-authority-configuration file://ca_config.json \
  --certificate-authority-type ROOT --usage-mode SHORT_LIVED_CERTIFICATE \
  --query CertificateAuthorityArn --output text)
aws acm-pca wait certificate-authority-csr-created --region us-east-1 --certificate-authority-arn $CA_ARN
aws acm-pca get-certificate-authority-csr --region us-east-1 --certificate-authority-arn $CA_ARN --output text > ca.csr
ROOT_CERT_ARN=$(aws acm-pca issue-certificate --region us-east-1 --certificate-authority-arn $CA_ARN \
  --csr fileb://ca.csr --signing-algorithm SHA256WITHECDSA \
  --template-arn arn:aws:acm-pca:::template/RootCACertificate/V1 \
  --validity Value=1,Type=YEARS --query CertificateArn --output text)
aws acm-pca wait certificate-issued --region us-east-1 --certificate-authority-arn $CA_ARN --certificate-arn $ROOT_CERT_ARN
aws acm-pca get-certificate --region us-east-1 --certificate-authority-arn $CA_ARN \
  --certificate-arn $ROOT_CERT_ARN --query Certificate --output text > root.crt
aws acm-pca import-certificate-authority-certificate --region us-east-1 \
  --certificate-authority-arn $CA_ARN --certificate fileb://root.crt
# end-entity from the HSM-signed CSR
LEAF_ARN=$(aws acm-pca issue-certificate --region us-east-1 --certificate-authority-arn $CA_ARN \
  --csr fileb://server.csr --signing-algorithm SHA256WITHECDSA \
  --template-arn arn:aws:acm-pca:::template/EndEntityServerAuthCertificate/V1 \
  --validity Value=7,Type=DAYS --query CertificateArn --output text)   # <=7 days in short-lived mode
aws acm-pca wait certificate-issued --region us-east-1 --certificate-authority-arn $CA_ARN --certificate-arn $LEAF_ARN
aws acm-pca get-certificate --region us-east-1 --certificate-authority-arn $CA_ARN --certificate-arn $LEAF_ARN \
  --query Certificate --output text > server.crt
cat server.crt root.crt > server-chain.crt      # for nginx ssl_certificate / Kong ssl_cert
# teardown: aws acm-pca update-certificate-authority --status DISABLED ...; aws acm-pca delete-certificate-authority --permanent-deletion-time-in-days 7 ...
```

Notes:
- The CSR needs a SAN for browser and curl hostname checks. Add `-addext "subjectAltName=DNS:poc.example.internal"` to `openssl req`. EndEntityServerAuthCertificate/V1 copies SANs from the CSR.
- `--validity` for the root cert in short-lived mode can be longer than 7 days. The docs note that "AWS Private CA does not perform validity checks on root CA certificates".
- A deleted CA still bills during its restore window only if you restore it.
