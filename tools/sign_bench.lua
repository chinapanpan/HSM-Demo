-- usage: resty sign_bench.lua <n>   : sequential HSM signs in one process, prints latency distribution
local pk = require("resty.openssl.pkey")
local k = assert(pk.new(io.open("/etc/pki/hsm-demo/server.key"):read("*a")))
local n = tonumber(arg[1] or 200); local lat = {}
ngx.update_time(); local t_all = ngx.now()
for i = 1, n do
  ngx.update_time(); local t0 = ngx.now()
  assert(k:sign("msg" .. i, "sha256"))
  ngx.update_time(); lat[#lat + 1] = (ngx.now() - t0) * 1000
end
ngx.update_time(); local tot = ngx.now() - t_all
table.sort(lat)
local q = function(p) return lat[math.max(1, math.floor(#lat * p))] end
print(string.format("signs=%d rate=%.0f/s p50=%.1fms p90=%.1fms p99=%.1fms", n, n / tot, q(.5), q(.9), q(.99)))
