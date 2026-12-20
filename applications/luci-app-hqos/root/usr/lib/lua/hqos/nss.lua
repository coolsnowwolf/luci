-- SPDX-License-Identifier: GPL-2.0-only
-- IPQ60xx: ECM/NSS owns the flows. CPPE classifies packets before/after
-- routing and shapes them on the existing physical egress schedulers.
local fs, json = require 'nixio.fs', require 'luci.jsonc'
local iface = require 'hqos.interface'
local wifi = require 'hqos.nss_wifi'
local M = {name='nss-ppe'}
local policy='/sys/kernel/debug/ecm/ecm_classifier_default/hqos_clients'
local version='nss-ppe-hqos-v1 '
local path = '/var/run/hqos-cppe.json'
local ok, hw = pcall(require, 'hqos.cppe')
local directions = {'upload', 'download'}
local slots = 8
-- Keep shaped Ethernet queues below the shared ingress PAUSE threshold.
-- AX5 mixed-traffic tests used a total of 144 cells, in steps of six.
local shared_cells, step = 144,6

function M.target()
 return (fs.readfile('/proc/device-tree/compatible') or ''):find('qcom,ipq60%d%d') ~= nil and
  (fs.readfile('/etc/openwrt_release') or ''):find('ipq60xx/',1,true)~=nil
end

function M.probe()
 if not M.target() or not ok or not fs.access('/dev/switch_ssdk') or
    (fs.readfile(policy) or ''):sub(1,#version)~=version then return nil end
 -- Keep priorities 0..7 available for ordinary DSCP, PCP and Wi-Fi traffic.
 return {backend=M.name, max_clients=slots, queues=slots, min_rate=64, max_rate=10000000}
end

function M.ready()
 if not M.probe() or not fs.access('/sys/module/qca_nss_drv') or
    not fs.access('/sys/module/qca_nss_qdisc') then return false end
 for _, family in ipairs({'ipv4','ipv6'}) do
  local base='/sys/kernel/debug/ecm/'
  if not fs.access(base..'ecm_nss_'..family..'/accelerated_count') or
     not (fs.readfile(base..'front_end_'..family..'_stop') or ''):match('^0') then return false end
 end
 return true
end

local function publish(text)
 assert(fs.writefile(policy,text)==#text and fs.readfile(policy)==version..text,
  'ECM client queue policy readback failed')
end

local function ports()
 local result, seen = {lan={},wan={},wifi={}}, {}
 for _, side in ipairs({'lan','wan'}) do
  local net=iface.read('ubus call network.interface.'..side..' status')
  local root=assert(net.device or net.l3_device, 'Missing '..side..' network')
  if side=='lan' then
   result.gateway=assert((fs.readfile('/sys/class/net/'..root..'/address') or ''):match('^([%x:]+)'),
    'Missing LAN gateway address')
  end
  for _, dev in ipairs(iface.ports(root)) do
   local base='/sys/class/net/'..dev..'/'
   local index=assert(tonumber(fs.readfile(base..'ifindex') or ''))
   local node=base..'device/of_node/'
   local id=fs.readfile(node..'qcom,id')
   if id and #id==4 then
    local a,b,c,d=id:byte(1,4)
    id=((a*256+b)*256+c)*256+d
    assert(id>=1 and id<=6 and not seen[id], 'Invalid or shared PPE port on '..dev)
    seen[id]=true
    local p=hw.port(id)
    assert(p.count>=16,'Insufficient PPE queues on '..dev)
    p.dev,p.id,p.index=dev,id,index
    table.insert(result[side],p)
   else
    assert(side=='lan' and dev:match('^ath%d[%w_.-]*$') and fs.access(base..'phy80211'),
     'Unsupported NSS port '..dev)
    table.insert(result.wifi,{dev=dev,index=index})
   end
  end
  assert(#result[side]>0, 'No physical PPE ports on '..side)
 end
 assert(#result.wan==1, 'PPE client limits require a single WAN port')
 return result
end

local function load()
 local data=fs.readfile(path)
 if data then return assert(json.parse(data),'Corrupt PPE queue state') end
end
local function save(state)
 assert(fs.writefile(path..'.tmp',json.stringify(state)),'Cannot save PPE queue state')
 assert(fs.rename(path..'.tmp',path),'Cannot publish PPE queue state')
end

local function matching(rule, client, dir, slot, gateway)
 return rule and rule.mac==client.mac and rule.priority==15-slot and
  rule.precedence==7 and rule.post==dir and (dir==1 or rule.gateway==gateway)
end
local function shaped(q, rate)
 -- SSDK converts CIR to a hardware refresh count and rounds on readback.
 return q.enabled==1 and q.unit==0 and q.excess==0 and q.rate>0 and
  math.abs(q.rate-rate)<=math.max(1,rate*0.001)
end

local function depth(q,rate)
 local ceiling=math.min(q.max_cells,step*math.max(2,math.ceil(rate/150)))
 return ceiling,math.min(q.original.resume,math.floor(ceiling/6))
end

local function plan(clients)
 assert(#clients>0 and #clients<=slots,'Invalid NSS client count')
 assert(fs.readfile(policy)==version..'0\n','ECM client queues are already in use')
 local topo=ports()
 local state={clients={},queues={},lists={},ports=topo}
 local lines={tostring(topo.wan[1].index)}
 -- Association is only a hint for sizing the shared buffer. All ports
 -- still get their rules, including for offline and roaming clients.
 local stations=wifi.stations(topo.wifi)
 local count={upload=0,download=0}
 state.download=false
 for _,c in ipairs(clients) do
  if c.download>0 then state.download=true end
  for _,field in ipairs(directions) do
   if c[field]>0 and not stations[c.mac] then count[field]=count[field]+1 end
  end
 end
 if state.download then
  for _,r in ipairs(topo.wifi) do wifi.check(r) end
 end
 for i,c in ipairs(clients) do
  local slot=i-1
  local client={mac=c.mac,upload=c.upload,download=c.download}
  state.clients[i]=client
  for j,field in ipairs(directions) do
   local dir, rate, pri=j-1,c[field],15-slot
   local label=dir==0 and 'up_queue' or 'down_queue'
   c[label]=rate>0 and pri or 0
   if rate>0 then
    assert(rate>=64,'Minimum PPE rate is 64 kbps')
    for _,p in ipairs(dir==0 and topo.wan or topo.lan) do
     local offset=hw.mapping(p.profile,pri)
     assert(offset==pri,'PPE priority mapping changed on '..p.dev)
     local id=p.base+offset
     local q=hw.queue(id)
     assert(q.port==p.id and q.weight>0,'Inactive PPE queue '..id)
     assert(q.enabled==0,'PPE queue '..id..' is already in use')
     assert(q.admission==1 and q.dynamic==1 and q.ceiling>0 and q.resume<=q.ceiling,
      'Unsupported PPE buffer policy on queue '..id)
     local limit=q.ceiling
     if not stations[c.mac] then
      limit=math.min(limit,step*math.floor(shared_cells/step/count[field]))
     end
     local queue={id=id,dev=p.dev,port=p.id,client=i,dir=dir,max_cells=limit,original=q}
     queue.ceiling,queue.resume=depth(queue,rate)
     table.insert(state.queues,queue)
    end
   end
  end
  lines[#lines+1]=('%s %d %d'):format(c.mac,c.up_queue,c.down_queue)
 end
 state.policy=table.concat(lines,'\n')..'\n'
 return state
end

function M.current_interface()
 return 'lan'
end

function M.snapshot()
 return {backend=M.name}
end

local function budget(q, b, force)
 return q.dynamic==1 and q.admission==1 and q.ceiling==b.ceiling and q.resume==b.resume and q.force==force
end

local function release(state)
 if not state then return end
 -- Check ownership before tearing down any part of a working policy.
 local current=fs.readfile(policy)
 assert(not current or current==version..'0\n' or current==version..state.policy,
  'ECM client queue ownership changed')
 for _,dir in ipairs(state.lists) do
  for slot=0,slots-1 do
   local r=hw.rule(dir,slot)
   if r then
    local c=state.clients[slot+1]
    assert(c and c[directions[dir+1]]>0 and matching(r,c,dir,slot,state.ports.gateway),
     'PPE ACL ownership changed')
   end
  end
 end
 for _,q in ipairs(state.queues) do
  local live=hw.queue(q.id)
  local rate=state.clients[q.client][directions[q.dir+1]]
  assert(live.port==q.port and (live.enabled==0 or shaped(live,rate)),
   'PPE queue ownership changed on '..q.dev)
  assert(budget(live,q.original,q.original.force) or budget(live,q,live.force),
   'PPE buffer ownership changed on '..q.dev)
 end
 if current==version..state.policy then publish('0\n') end
 if state.download then
  for _,r in ipairs(state.ports.wifi) do wifi.release(r) end
 end
 while #state.lists>0 do
  hw.list(state.lists[#state.lists],nil)
  table.remove(state.lists)
  save(state)
 end
 for _,q in ipairs(state.queues) do
  local live=hw.queue(q.id)
  local v=q.original
  if live.enabled~=0 then
   hw.shape(q.id,0,v.rate,v.burst,v.excess,v.eburst,v.frame,v.unit,v.coupled)
   assert(hw.queue(q.id).enabled==0,'Failed to release PPE queue '..q.id)
  end
  if not budget(live,v,v.force) then
   hw.budget(q.id,v.ceiling,v.resume,v.force)
   assert(budget(hw.queue(q.id),v,v.force),'Failed to restore PPE buffer '..q.id)
  end
 end
 fs.unlink(path)
end

function M.restore(snapshot)
 assert(snapshot.backend==M.name,'Wrong PPE queue backup')
 release(load())
end
function M.invalidate() release(load()) end

local function install(state)
 save(state)
 for j,field in ipairs(directions) do
  local dir,used=j-1,false
  for i,c in ipairs(state.clients) do
   if c[field]>0 then
    if not used then
     hw.list(dir,true)
     table.insert(state.lists,dir)
     save(state)
     used=true
    end
    hw.add(dir,i-1,c.mac,state.ports.gateway)
    assert(matching(hw.rule(dir,i-1),c,dir,i-1,state.ports.gateway),'PPE ACL readback failed for '..c.mac)
   end
  end
 end
 for _,q in ipairs(state.queues) do
  local rate=state.clients[q.client][directions[q.dir+1]]
  hw.budget(q.id,q.ceiling,q.resume,1)
  hw.shape(q.id,rate)
  local live=hw.queue(q.id)
  assert(shaped(live,rate) and budget(live,q,1),'PPE queue readback failed on '..q.dev)
 end
 if state.download then
  for _,r in ipairs(state.ports.wifi) do
   wifi.install(r,state.clients,function() save(state) end)
   assert(wifi.inspect(r,state.clients),'NSS queue readback failed on '..r.dev)
  end
 end
 for _,dir in ipairs(state.lists) do
  local mask=0
  for _,p in ipairs(dir==0 and state.ports.lan or state.ports.wan) do mask=mask+2^p.id end
  hw.list(dir,mask)
 end
 publish(state.policy)
 state.bound=true
 save(state)
end

local function inspect(state)
 local live,details={},{clients={},queues={},wifi={}}
 if not state or not state.bound or not M.ready() or fs.readfile(policy)~=version..state.policy then
  return live,details
 end
 if state.download then
  for _,r in ipairs(state.ports.wifi) do
   local valid,info=wifi.inspect(r,state.clients)
   table.insert(details.wifi,info)
   if not valid then return live,details end
  end
 end
 for i,c in ipairs(state.clients) do
  local item={upload=c.upload,download=c.download,up=0,down=0}
  local stats={}
  for j,field in ipairs(directions) do
   if c[field]>0 then
    local rule=hw.rule(j-1,i-1)
    if matching(rule,c,j-1,i-1,state.ports.gateway) then
     item[j==1 and 'up' or 'down']=rule.priority
     stats[field]=rule
    end
   end
  end
  details.clients[c.mac]=stats
  if (c.upload==0 or item.up>0) and (c.download==0 or item.down>0) then live[c.mac]=item end
 end
 for _,q in ipairs(state.queues) do
  local c=state.clients[q.client]
  local now=hw.queue(q.id)
  now.dev,now.id,now.mac,now.direction=q.dev,q.id,c.mac,directions[q.dir+1]
  table.insert(details.queues,now)
  if now.port~=q.port or now.weight==0 or not budget(now,q,1) or not shaped(now,c[now.direction]) then
   live[c.mac]=nil
  end
 end
 return live,details
end

local function same_ports(a,b)
 if a.gateway~=b.gateway then return false end
 for _,side in ipairs({'lan','wan','wifi'}) do
  if #a[side]~=#b[side] then return false end
  for i,p in ipairs(a[side]) do
   local q=b[side][i]
   if p.index~=q.index or p.id~=q.id or p.base~=q.base or p.profile~=q.profile then return false end
  end
 end
 return true
end

-- Reuse the accelerators across ifup/firewall reloads. A rate-only edit
-- does not change the classifier tags or require relearning any flows.
local function update(state,clients)
 if not state or not state.bound or #state.clients~=#clients then return false end
 local desired,changed={},false
 for i,c in ipairs(clients) do
  local old=state.clients[i]
  if old.mac~=c.mac or (old.upload>0)~=(c.upload>0) or (old.download>0)~=(c.download>0) then
   return false
  end
  desired[i]={mac=c.mac,upload=c.upload,download=c.download}
  if old.upload~=c.upload or old.download~=c.download then changed=true end
 end
 if not same_ports(state.ports,ports()) then return false end
 local live=inspect(state)
 for _,c in ipairs(clients) do
  local item=live[c.mac]
  if not item then return false end
  c.up_queue,c.down_queue=item.up,item.down
 end
 if not changed then return true end
 local function reshape(from,to)
  for _,q in ipairs(state.queues) do
   local i,field=q.client,directions[q.dir+1]
   if from[i][field]~=to[i][field] then
    local rate=to[i][field]
    q.ceiling,q.resume=depth(q,rate)
    hw.budget(q.id,q.ceiling,q.resume,1)
    hw.shape(q.id,rate)
    local now=hw.queue(q.id)
    assert(shaped(now,rate) and budget(now,q,1),'PPE rate readback failed on '..q.dev)
   end
  end
  for _,r in ipairs(state.ports.wifi) do
   for i,c in ipairs(to) do
    if c.download~=from[i].download then wifi.change(r,i,c.download) end
   end
   if state.download then assert(wifi.inspect(r,to),'NSS rate readback failed on '..r.dev) end
  end
 end
 local old=state.clients
 local ok,err=pcall(function()
  reshape(old,desired)
  state.clients=desired
  save(state)
 end)
 if not ok then
  reshape(desired,old)
  error(err,0)
 end
 return true
end

function M.apply(clients,snapshot)
 assert(snapshot.backend==M.name,'Wrong PPE queue backup')
 local previous=load()
 if update(previous,clients) then return end
 release(previous)
 local state=plan(clients)
 local success,err=pcall(install,state)
 if not success then
  release(state)
  error(err,0)
 end
end

function M.status()
 local live,details=inspect(load())
 details.live=live
 return details
end
function M.live_clients(_,details)
 return details and details.live or {}
end
return M
