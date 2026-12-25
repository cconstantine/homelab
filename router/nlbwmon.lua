-- prometheus-node-exporter-lua collector for nlbwmon per-client traffic.
-- Install on the router (GL-MT3600BE, 192.168.8.1) as
--   /usr/lib/lua/prometheus-collectors/nlbwmon.lua
-- then: /etc/init.d/prometheus-node-exporter-lua restart
-- Firmware upgrades wipe this file; list it in /etc/sysupgrade.conf.
-- Exposes nlbwmon_{rx_bytes,tx_bytes,connections}, labels match the
-- Grafana smokeping dashboard (hostname falls back to the IP).

local function hostnames()
  local names = {}
  local f = io.open("/tmp/dhcp.leases")
  if f then
    for line in f:lines() do
      local _, mac, ip, name = line:match("^(%S+)%s+(%S+)%s+(%S+)%s+(%S+)")
      if ip and name and name ~= "*" then names[ip] = name end
    end
    f:close()
  end
  return names
end

local function split(line, sep)
  local out = {}
  for field in (line .. sep):gmatch("(.-)" .. sep) do
    out[#out + 1] = (field:gsub('^"(.*)"$', "%1"))
  end
  return out
end

local function scrape()
  local p = io.popen("nlbw -c csv 2>/dev/null")
  if not p then return end
  local header = p:read("*l")
  if not header then p:close() return end
  local cols = {}
  for i, name in ipairs(split(header, "\t")) do cols[name] = i end

  local names = hostnames()
  local rx = metric("nlbwmon_rx_bytes", "counter")
  local tx = metric("nlbwmon_tx_bytes", "counter")
  local conns = metric("nlbwmon_connections", "counter")

  for line in p:lines() do
    local r = split(line, "\t")
    local function col(n) return r[cols[n]] or "" end
    local ip = col("ip")
    local labels = {
      family = col("family"),
      proto = col("proto"),
      port = col("port"),
      mac = col("mac"),
      ip = ip,
      hostname = names[ip] or ip,
      layer7 = col("layer7"),
    }
    rx(labels, tonumber(col("rx_bytes")) or 0)
    tx(labels, tonumber(col("tx_bytes")) or 0)
    conns(labels, tonumber(col("conns")) or 0)
  end
  p:close()
end

return { scrape = scrape }
