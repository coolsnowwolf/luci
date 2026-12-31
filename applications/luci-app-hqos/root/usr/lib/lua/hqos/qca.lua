-- SPDX-License-Identifier: GPL-2.0-only
-- Native QSDK12 PPE queues. ECM binds both IP families by client MAC.
local fs = require 'nixio.fs'
local iface = require 'hqos.interface'
local M = {name='qca-ppe', path='/sys/kernel/debug/ecm/ecm_classifier_default/hqos_clients'}
local handle, major = '4851:', 0x48510000
local ceiling = 10000000
local function read(cmd)
 local p=assert(io.popen(cmd .. ' 2>/dev/null','r'))
 local text=p:read('*a');p:close();return text
end
local function run(cmd)
 assert(os.execute(cmd .. ' 2>/var/run/hqos-qca.error')==0,
  'PPE QoS: '..cmd..': '..(fs.readfile('/var/run/hqos-qca.error') or 'command failed'))
end
local function write(lines)
 local f=assert(io.open(M.path,'w'))
 f:setvbuf('no')
 local ok,err=f:write(table.concat(lines or {},'\n')..'\n')
 local closed,why=f:close()
 assert(ok and closed,err or why or 'Cannot replace PPE MAC queue policy')
end
local function cell(path)
 local s=fs.readfile(path)
 if not s or #s<4 then return nil end
 local a,b,c,d=s:byte(1,4);return ((a*256+b)*256+c)*256+d
end
local function text(path) return (fs.readfile(path) or ''):gsub('%z','') end
-- DSA user ports share the PPE scheduler of their CPU-facing netdevice.
-- Resolve iflink only for a switch port, leaving ordinary netdevices alone.
local function scheduler(dev)
 local path='/sys/class/net/'..dev..'/'
 if not fs.access(path..'device/of_node/ports') or not fs.access(path..'of_node/reg') then return dev end
 local index=tonumber(fs.readfile(path..'iflink') or '')
 for lower in fs.dir('/sys/class/net') do
  local base='/sys/class/net/'..lower..'/'
  if index and tonumber(fs.readfile(base..'ifindex') or '')==index and
     cell(base..'device/of_node/qcom,id') then return lower end
 end
 return dev
end
local function appe()
 return text('/proc/device-tree/compatible'):find('qcom,ipq9574',1,true)~=nil
end
local function ports()
 local result,directions={},{}
 local lan=iface.read('ubus call network.interface.lan status')
 local wan=iface.read('ubus call network.interface.wan status')
 local split=appe()
 local function collect(net,dir)
  local found=false
  for _, port in ipairs(iface.ports(net.device or net.l3_device)) do
   -- Direct Switch radios share the CPU port, outside the physical
   -- Ethernet scheduler pools. Never replace the CPU port qdisc.
   if not split or not fs.access('/sys/class/net/'..port..'/wireless') then
    local dev=scheduler(port)
    if not directions[dev] then
     result[#result+1]=dev
     directions[dev]={}
    end
    local dirs=directions[dev]
    dirs[dir]=true
    if not split then dirs.upload=true;dirs.download=true end
    found=true
   end
  end
  assert(found,'No physical PPE port for '..dir)
 end
 collect(lan,'download')
 collect(wan,'upload')
 table.sort(result);return result,directions
end
local function capacity(dev,dirs)
 local soc=fs.access('/proc/device-tree/soc@0') and '/proc/device-tree/soc@0/' or '/proc/device-tree/soc/'
 local id=cell('/sys/class/net/'..dev..'/device/of_node/qcom,id')
 if not id then
  for name in fs.dir(soc) do
   if text(soc..name..'/label')==dev then id=cell(soc..name..'/qcom,id');break end
  end
 end
 assert(id,'Cannot identify physical PPE port: '..dev)
 local pool=soc..'ess-instance/ess-switch@3a000000/port_scheduler_resource/port@'..id..'/ucast_queue'
 local s=assert(fs.readfile(pool),'Missing PPE queue resources for '..dev)
 local a,b,c,d,e,f,g,h=s:byte(1,8)
 assert(h,'Invalid PPE queue resource range')
 local first=((a*256+b)*256+c)*256+d
 local last=((e*256+f)*256+g)*256+h
 -- Reserve the default queue. A shared trunk needs both directions,
 -- separate LAN and WAN ports only need the egress limit.
 return math.floor((last-first)/((dirs.upload and dirs.download) and 2 or 1))
end
function M.probe()
 if not appe() and not text('/proc/device-tree/compatible'):find('qcom,ipq5332',1,true) then return nil end
 if not (fs.readfile(M.path) or ''):match('^qca%-ppe%-hqos%-v1 ') or
    not fs.access('/sys/module/qca_nss_ppe_qdisc') then return nil end
 local ok,devices,directions=pcall(ports)
 if not ok then return {backend=M.name,max_clients=0,min_rate=64,max_rate=ceiling,queues=0} end
 local count=32
 for _,dev in ipairs(devices) do
  local valid,n=pcall(capacity,dev,directions[dev]);if not valid then return nil end
  count=math.min(count,n)
 end
 return {backend=M.name,max_clients=count,queues=count*2+1,min_rate=64,max_rate=ceiling,
  ports=devices,directions=directions,ethernet_only=appe()}
end
function M.ready()
 return fs.access('/sys/module/ecm') and fs.access('/sys/module/qca_nss_ppe') and
  text('/sys/kernel/debug/ecm/front_end_ipv4_stop'):match('^0')~=nil and
  text('/sys/kernel/debug/ecm/front_end_ipv6_stop'):match('^0')~=nil and M.probe()~=nil
end
local function qdisc(dev) return read('tc qdisc show dev '..iface.quote(dev)) end
local function classes(dev) return read('tc class show dev '..iface.quote(dev)) end
local function own(dev) return qdisc(dev):find('qdisc ppehtb '..handle..' root',1,true)~=nil end
function M.snapshot()
 assert(not (fs.readfile(M.path) or ''):match('\n[%x:]+ '),'PPE MAC policy is already owned by another service')
 local devices,directions=ports()
 for _,dev in ipairs(devices) do
  local kind,id=qdisc(dev):match('qdisc (%S+) (%S+) root')
  assert(not kind or (id=='0:' and (kind=='mq' or kind=='noqueue' or kind=='fq_codel' or kind=='pfifo_fast')),
   'Refusing to replace an existing root qdisc on '..dev)
 end
 return {backend=M.name,ports=devices,directions=directions}
end
function M.restore(snapshot)
 assert(snapshot.backend==M.name,'Wrong hardware backup backend')
 write({})
 for _,dev in ipairs(snapshot.ports or {}) do
  if own(dev) then run('tc qdisc del dev '..iface.quote(dev)..' root') end
 end
end
local function class(dev,id,parent,rate)
 run('tc class add dev '..iface.quote(dev)..' parent '..handle..parent..' classid '..handle..id..
  ' ppehtb rate '..rate..'kbit burst 32768 crate '..rate..'kbit cburst 32768 priority 3 quantum 1024')
end
-- MPPE counts 256-byte buffer units. Bound the delay of shaped queues
-- while leaving the unshaped default queue at the original size.
local function leaf(dev,id,parent,default)
 run('tc qdisc add dev '..iface.quote(dev)..' parent '..handle..parent..' handle '..id..
  ': ppepfifo limit '..(default and '1024 set_default' or '256'))
end
function M.apply(clients,snapshot)
 M.restore(snapshot)
 local lines={}
 for i,c in ipairs(clients) do
  local up,down=16+i*2-2,16+i*2-1
  c.up_queue=c.upload>0 and major+up or 0
  c.down_queue=c.download>0 and major+down or 0
  lines[#lines+1]=c.mac..' '..c.up_queue..' '..c.down_queue
 end
 for _,dev in ipairs(snapshot.ports) do
  run('tc qdisc add dev '..iface.quote(dev)..' root handle '..handle..' ppehtb r2q 10')
  -- Shared port and flow schedulers, with one queue-level shaper per limit.
  class(dev,'1','',ceiling)
  class(dev,'2','1',ceiling)
  class(dev,'ff','2',ceiling);leaf(dev,'48ff','ff',true)
  for i,c in ipairs(clients) do
   for _,dir in ipairs({'upload','download'}) do
    if c[dir]>0 and (not snapshot.directions or snapshot.directions[dev][dir]) then
     local minor=16+(i-1)*2+(dir=='download' and 1 or 0)
     local id=string.format('%x',minor)
     class(dev,id,'2',c[dir]);leaf(dev,string.format('%x',0x4900+minor),id,false)
    end
   end
  end
 end
 write(lines)
end
function M.invalidate() write({}) end
local function rate(value)
 local n,unit=value:match('^([%d.]+)(%a+)$')
 local scale={bit=0.001,Kbit=1,Mbit=1000,Gbit=1000000,kbit=1,mbit=1000,gbit=1000000}
 return n and scale[unit] and tonumber(n)*scale[unit] or nil
end
function M.live_clients()
 local clients={}
 if not M.ready() then return clients end
 local cap=M.probe()
 local programmed={}
 for _,dev in ipairs(cap.ports or {}) do
  if not own(dev) then return clients end
  local found={}
  for line in classes(dev):gmatch('[^\n]+') do
   local id=line:match('^class ppehtb 4851:(%x+) ')
   local value=line:match(' crate (%S+)')
   if id and value then found[major+tonumber(id,16)]=rate(value) end
  end
  programmed[dev]=found
 end
 for mac,up,down in (fs.readfile(M.path) or ''):gmatch('\n([%x:]+) (%d+) (%d+)') do
  up,down=tonumber(up),tonumber(down)
  local valid,upload,download=true
  for dev,found in pairs(programmed) do
   if up>0 and cap.directions[dev].upload then
    if not found[up] or (upload and upload~=found[up]) then valid=false else upload=found[up] end
   end
   if down>0 and cap.directions[dev].download then
    if not found[down] or (download and download~=found[down]) then valid=false else download=found[down] end
   end
  end
  if valid and next(programmed) and (up==0 or upload) and (down==0 or download) then
   clients[mac:lower()]={up=up,down=down,upload=upload or 0,download=download or 0}
  end
 end
 return clients
end
function M.status()
 local result={policy=fs.readfile(M.path) or '',ports={}}
 local cap=M.probe()
 for _,dev in ipairs((cap or {}).ports or {}) do
  result.ports[dev]={qdiscs=read('tc -s qdisc show dev '..iface.quote(dev)),classes=read('tc -s class show dev '..iface.quote(dev))}
 end
 return result
end
return M
