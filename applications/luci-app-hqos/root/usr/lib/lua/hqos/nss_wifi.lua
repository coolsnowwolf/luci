-- SPDX-License-Identifier: GPL-2.0-only
-- Wireless egress stays in the NSS firmware. Each BF group contains a
-- token bucket and a FIFO. ECM must select the leaf (30: through 37:).
local fs, iface = require 'nixio.fs', require 'hqos.interface'
local M = {}
local batch = '/var/run/hqos-nss.batch'

local function run(cmd)
 local rc=os.execute(cmd..' 2>'..batch..'.error')
 local why=rc~=0 and fs.readfile(batch..'.error')
 fs.unlink(batch..'.error')
 assert(rc==0,why or 'Unable to configure NSS Wi-Fi queues')
end

local function read(dev)
 local p=assert(io.popen('tc -s qdisc show dev '..iface.quote(dev)..' 2>/dev/null','r'))
 local data=p:read('*a')
 p:close()
 return data
end

local function same(r)
 return tonumber(fs.readfile('/sys/class/net/'..r.dev..'/ifindex') or '')==r.index
end

local function owned(data)
 return data:match('qdisc nssbf 10: root [^\n]*accel_mode 0')~=nil
end

function M.stations(radios)
 local stations={}
 for _,r in ipairs(radios) do
  local arg=iface.quote(require('luci.jsonc').stringify({device=r.dev}))
  local list=iface.read('ubus call iwinfo assoclist '..arg)
  for _,entry in ipairs(list.results or {}) do
   if entry.mac then stations[entry.mac:lower()]=true end
  end
 end
 return stations
end

function M.check(r)
 assert(same(r) and read(r.dev):match('qdisc noqueue 0: root '),
  'Wi-Fi interface is missing or already has a root qdisc on '..r.dev)
 r.length=assert(tonumber(fs.readfile('/sys/class/net/'..r.dev..'/tx_queue_len') or ''))
end

local function length(r, n)
 run('ip link set dev '..iface.quote(r.dev)..' txqueuelen '..n)
end

local function bucket(i,rate)
 local burst=math.min(32768,math.max(2048,2*rate))
 return ('parent 10:%d handle %x: nsstbl rate %dkbit burst %d mtu 1600 accel_mode 0'):format(i+1,0x20+i-1,rate,burst)
end

-- At low rates a fixed 128-packet FIFO can hold seconds of traffic.
-- Size for about 80 ms at the configured rate with full-sized frames.
local function depth(rate) return math.max(4,math.min(128,math.ceil(rate/150))) end
local function leaf(i,rate)
 return ('parent %x:1 handle %x: nsspfifo limit %d accel_mode 0'):format(0x20+i-1,0x30+i-1,depth(rate))
end

function M.change(r,i,rate)
 assert(same(r),'Missing NSS Wi-Fi port '..r.dev)
 local change='tc qdisc change dev '..iface.quote(r.dev)..' '
 run(change..bucket(i,rate))
 run(change..leaf(i,rate))
end

function M.install(r, clients, save)
 local dev=r.dev
 assert(dev:match('^ath%d[%w_.-]*$') and same(r),'Invalid NSS Wi-Fi port')
 if r.length==0 then length(r,1000) end
 run('tc qdisc add dev '..iface.quote(dev)..' root handle 10: nssbf accel_mode 0')
 r.owned=true
 save()
 local lines={}
 local function add(kind, args)
  lines[#lines+1]=kind..' add dev '..dev..' '..args
 end
 local function group(id)
  add('class','parent 10: classid 10:'..id..' nssbf rate 2gbit burst 32768 mtu 1600 quantum 1600')
 end
 group(1)
 add('qdisc','parent 10:1 handle 11: nsspfifo limit 256 set_default accel_mode 0')
 for i,c in ipairs(clients) do
  if c.download>0 then
   group(i+1)
   add('qdisc',bucket(i,c.download))
   add('qdisc',leaf(i,c.download))
  end
 end
 assert(fs.writefile(batch,table.concat(lines,'\n')..'\n'))
 local ok,err=pcall(run,'tc -batch '..batch)
 fs.unlink(batch)
 if not ok then error(err,0) end
end

function M.release(r)
 -- A restarted VAP can have the same name and a different ifindex.
 if not same(r) then return end
 local data=read(r.dev)
 if r.owned and owned(data) then
  run('tc qdisc del dev '..iface.quote(r.dev)..' root')
  data=read(r.dev)
 end
 if data:match('qdisc noqueue 0: root ') and r.length==0 then length(r,0) end
end

-- The QSDK tc plug-ins output plain text even with -j.
function M.inspect(r, clients)
 local data=same(r) and read(r.dev) or ''
 local info={dev=r.dev, queues={}}
 if not owned(data) or not data:match('qdisc nsspfifo 11: parent 10:1 [^\n]*set_default accel_mode 0') then
  return false,info
 end
 local units={bit=0.001,kbit=1,mbit=1000,gbit=1000000}
 for i,c in ipairs(clients) do
  if c.download>0 then
   local tbl, fifo=('%x'):format(0x20+i-1), ('%x'):format(0x30+i-1)
   local line='qdisc nsstbl '..tbl..': parent 10:'..(i+1)..' [^\n]*rate ([%d.]+)(%a+) [^\n]*accel_mode 0'
   local value,unit=data:match(line)
   local rate=value and tonumber(value)*(units[unit:lower()] or 0)
   local bytes,packets=data:match('qdisc nsspfifo '..fifo..': parent '..tbl..':1 limit '..depth(c.download)..'p accel_mode 0%s+Sent (%d+) bytes (%d+) pkt')
   if not bytes or not rate or math.abs(rate-c.download)>math.max(1,c.download*0.005) then
    return false,info
   end
   info.queues[c.mac]={fifo=fifo..':',rate=rate,bytes=tonumber(bytes),packets=tonumber(packets)}
  end
 end
 return true,info
end
return M
