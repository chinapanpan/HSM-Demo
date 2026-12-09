#!/usr/bin/env python3
"""Full-handshake latency/throughput bench (no session resumption).
usage: hs_bench.py HOST PORT SNI CAFILE CONCURRENCY SECONDS"""
import socket, ssl, sys, time, threading, statistics
host, port, sni, ca, conc, dur = sys.argv[1], int(sys.argv[2]), sys.argv[3], sys.argv[4], int(sys.argv[5]), float(sys.argv[6])
if ca == "none":   # bench mode: skip client-side chain verification so client CPU is equal for all targets
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT); ctx.check_hostname = False; ctx.verify_mode = ssl.CERT_NONE
else:
    ctx = ssl.create_default_context(cafile=ca)
ctx.minimum_version = ssl.TLSVersion.TLSv1_3
lat, errs, lock = [], [0], threading.Lock()
stop = time.time() + dur
def worker():
    while time.time() < stop:
        t0 = time.perf_counter()
        try:
            with socket.create_connection((host, port), timeout=5) as s:
                with ctx.wrap_socket(s, server_hostname=sni) as ts:   # new context each time -> full handshake
                    pass
            with lock: lat.append((time.perf_counter() - t0) * 1000)
        except Exception as e:
            with lock: errs[0] += 1
th = [threading.Thread(target=worker) for _ in range(conc)]
[t.start() for t in th]; [t.join() for t in th]
lat.sort(); n = len(lat)
q = lambda p: lat[min(n - 1, int(n * p))] if n else float('nan')
print(f"port={port} conc={conc} handshakes={n} errors={errs[0]} rate={n/dur:.0f}/s "
      f"p50={q(.5):.2f}ms p90={q(.9):.2f}ms p99={q(.99):.2f}ms max={lat[-1] if n else 0:.2f}ms")
