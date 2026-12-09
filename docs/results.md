# HSM-Demo results (us-east-1, 2026-12-09)

Environment: CloudHSM hsm2m.medium ×1 (FIPS mode, us-east-1b), Client SDK 5.18.1 (OpenSSL Provider),
gateway c6i.xlarge AL2023 (us-east-1a; nginx 1.30.8 + OpenSSL 3.5.8; Kong OSS 3.9.5 + bundled OpenSSL 3.2.3),
client c6i.large AL2023. Cert: EC P-256, issued by AWS Private CA (short-lived mode, 7 days).

## Functional / security verification

| # | Check | Result |
|---|---|---|
| F1 | nginx :443 TLS 1.3 with HSM key, chain verifies against Private CA root | PASS (`Verify return code: 0`, `Peer signature type: ecdsa_secp256r1_sha256`) |
| F2 | PQC hybrid key exchange on nginx (OpenSSL 3.5) | PASS (`Negotiated TLS1.3 group: X25519MLKEM768`) |
| F3 | TLS 1.2 ECDHE-ECDSA on nginx | PASS |
| F4 | Kong :8443 TLS 1.3 with the same HSM key | PASS (needs `admin_gui_listen=off`, `status_listen=off`) |
| F5 | Kong's bundled OpenSSL 3.2.3 loads the CloudHSM provider (absolute module path) | PASS; Kong 3.9 has no ML-KEM (OpenSSL 3.2) |
| S1 | Key attributes | `extractable=false never-extractable=true local=true sensitive=true token=true sign=true` |
| S2 | Try to export key (`key wrap aes-gcm`) | DENIED: "The key's attributes do not allow it to be extracted." |
| S3 | Reference PEM content | real public key + fake scalar `eafcfcee…` (magic + key handle) |
| S4 | Sign with reference PEM in software only | signature does NOT verify → PEM has no key material |
| S5 | Same PEM via CloudHSM provider | `Verified OK` |
| S6 | CU credential | only in `/run/hsm-demo/*.env` (tmpfs, 0600), pulled from Secrets Manager at service start; not found on disk |
| S7 | HSM unreachable (iptables REJECT 2223-2225) | new handshakes on 443/8443 time out; software-key port 9443 unaffected; recovers when HSM path restored |
| S8 | HSM connections | 2 TCP sockets per nginx/Kong **worker**; master holds none; opened lazily. Quota (900/cluster) counts SDK5 applications = worker processes, not sockets |
| S9 | nginx reload under 525 hs/s load | 0 errors; HSM connections not doubled (short connections) |
| S10 | CloudHSM audit log (CloudWatch) | logs login / key generation / user mgmt / extract attempts; **does not log each sign** |

## Performance (full TLS 1.3 handshakes, no resumption, Python client)

Before fix: 4 workers ≈ 80/s; 1 worker ≈ 23/s; p90 ≈ 53 ms at concurrency 1.
Root cause (tcpdump): HSM sends some responses as 2 small segments and holds the 2nd until ACK (Nagle);
Linux delayed ACK (ato 40 ms) → +43–45 ms stall. Fix: `ip route replace <HSM_IP>/32 via <gw> dev ens5 quickack 1`.

| Target | workers | conc=1 | conc=8 | conc=32 | conc=64 |
|---|---|---|---|---|---|
| nginx + HSM | 4 | 172/s p50 5.7 ms p99 6.8 | 506/s p99 23 ms | 516/s | 526/s |
| nginx + HSM | 16 | 173/s p50 5.7 ms p99 7.4 | 633/s | 799/s p99 121 ms | 796/s |
| Kong + HSM | 4 | 168/s p50 5.8 ms | 512/s | 518/s | 521/s |
| nginx software key (baseline) | 16 | 887/s p50 1.1 ms | 2400/s* | 2398/s* | 2374/s* |

\* client-bound. Gateway CPU ~idle during HSM tests: workers block synchronously on the HSM.
Per handshake the provider performs ~5–6 HSM round trips (3× DigestSignInit + 1 ctx dup, streaming digest-sign
on the HSM) — gateway (1a) ↔ HSM (1b) cross-AZ RTT ≈ 0.4 ms.
