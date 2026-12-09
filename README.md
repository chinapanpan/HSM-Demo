# HSM-Demo: Nginx / Kong TLS termination with the private key in AWS CloudHSM

POC: the gateway does TLS termination itself (L4 pass-through in front), but the certificate
private key is **generated inside CloudHSM, marked non-extractable, and never exists on the gateway**.
Only the TLS 1.3 `CertificateVerify` signature is sent to the HSM; key exchange (incl. hybrid
post-quantum `X25519MLKEM768`) stays in the gateway's OpenSSL.

```
client ──TLS──▶ gateway EC2 (nginx 1.30 / OpenSSL 3.5  |  Kong 3.9.5 / OpenSSL 3.2.3)
                  │  ssl_certificate_key = CloudHSM *reference PEM* (key handle, not a key)
                  │  CloudHSM OpenSSL Provider 5.18  ── TCP 2223-2225 ──▶ CloudHSM hsm2m.medium
                  │                                                      (EC P-256, extractable=false)
cert: CSR signed by the HSM key ──▶ AWS Private CA (short-lived mode, 7-day leaf)
```

## No public/managed CA? How the certificate is obtained

1. Generate the key pair **inside the HSM** (`key generate-asymmetric-pair ec ... extractable=false`).
   Only the public key can leave the HSM.
2. Export a *reference PEM* (`key generate-file --encoding reference-pem`) – it tells the provider
   which HSM key to use; it is useless without the HSM and CU credentials.
3. `openssl req` with the CloudHSM provider → CSR signed by the HSM key (proof of possession).
4. Any CA signs the CSR. This POC uses **AWS Private CA** (`EndEntityServerAuthCertificate/V1`).
   Production with public clients: send the same CSR to a public CA / ACME (`certbot --csr`).
5. Gateway gets `server.crt` (public) + reference PEM. Nothing secret on disk.

The CloudHSM *cluster* certificate (trust anchor for client↔HSM TLS) is a separate thing and is
signed by a throw-away local OpenSSL root in `03_init_cluster.sh`.

## Layout

| Path | What |
|---|---|
| `cdk/` | Python CDK: VPC (public + isolated subnets, no NAT), SGs (no 0.0.0.0/0 ingress), gateway + client EC2, IAM |
| `scripts/01_create_cluster.sh` | CloudHSM cluster (hsm2m.medium) + 1 HSM, SG rule gateway→HSM |
| `scripts/02_create_private_ca.sh` | AWS Private CA root, short-lived mode |
| `scripts/03_init_cluster.sh` | sign cluster CSR, initialize, activate, create crypto-user (passwords → Secrets Manager) |
| `scripts/04_key_csr_cert.sh` | HSM key → reference PEM → CSR → Private CA cert |
| `scripts/05_nginx.sh` / `06_kong.sh` | configure nginx (:443) / Kong (:8443) |
| `scripts/07_verify_gateway.sh` | non-extractability, fake-PEM proof, HSM connections, credential location |
| `scripts/08_verify_client.sh` | client interop, PQC group, HSM-down test, handshake benchmark |
| `scripts/09_bench_matrix.sh` | worker × concurrency benchmark matrix |
| `config/` | nginx / Kong / systemd files as deployed |
| `tools/hs_bench.py` | full-handshake latency/throughput bench |
| `docs/research.md` | background research notes |

## Run

```bash
cd cdk && python3.12 -m venv .venv && . .venv/bin/activate && pip install -r requirements.txt
npx aws-cdk@latest deploy --outputs-file ../outputs.json && cd ..
export HSM_DEMO_REGION=us-east-1
scripts/01_create_cluster.sh && scripts/02_create_private_ca.sh && scripts/03_init_cluster.sh
scripts/04_key_csr_cert.sh && scripts/05_nginx.sh && scripts/06_kong.sh
scripts/07_verify_gateway.sh && scripts/08_verify_client.sh 20 && scripts/09_bench_matrix.sh 15
scripts/99_cleanup.sh   # deletes HSM, cluster, Private CA, secrets, stack
```

## Key results (details: [`docs/results.md`](docs/results.md))

- nginx (OpenSSL 3.5) **and** Kong OSS 3.9.5 (bundled OpenSSL 3.2.3) both terminate TLS with the non-extractable
  CloudHSM key via the CloudHSM **OpenSSL Provider**; nginx additionally negotiates `X25519MLKEM768`.
- Export attempt denied by HSM; the reference PEM signs garbage without the HSM; CU PIN only in tmpfs.
- HSM unreachable ⇒ new handshakes fail (hard dependency, no fallback).
- **Must-have tuning:** `ip route ... quickack 1` towards the HSM ENI. Without it every handshake stalls
  ~40 ms (HSM-side Nagle × client delayed ACK): 4 workers 80/s → 520/s after fix.
- 1 HSM, 16 nginx workers: ~800 full handshakes/s, p50 5.7 ms (software key: 1.1 ms). Each worker holds
  2 TCP sockets to the HSM, but the 900 "concurrent client connections per cluster" quota counts
  SDK5 *applications* (= worker processes), so size it as gateways × workers (× 2 during reloads).
- Kong needs `admin_gui_listen = off` / `status_listen = off` (auto self-signed cert generation breaks
  when the provider is active).
- CloudHSM audit logs do not record individual sign operations — count/limit signatures on the gateway.

Report (Chinese, step-by-step with diagrams): see repository description.
