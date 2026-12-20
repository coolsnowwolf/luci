-- SPDX-License-Identifier: GPL-2.0-only
local fs, nixio = require 'nixio.fs', require 'nixio'
local json, uci = require 'luci.jsonc', require 'uci'
local backends = {['mtk-ppe']=require 'hqos.mtk', ['airoha-ppe']=require 'hqos.airoha', ['qca-ppe']=require 'hqos.qca', cpu=require 'hqos.cpu'}
backends['airoha-npu'] = backends['airoha-ppe'].npu
local nss = require 'hqos.nss'
backends[nss.name] = nss
local backend
local function select_backend(cursor, name)
 if nss.target() then return nss end
 name=name or cursor:get('hqos','global','backend') or 'auto'
 if name=='auto' then
  if backends['airoha-npu'].probe() then name='airoha-npu'
  elseif backends['qca-ppe'].probe() then name='qca-ppe'
  elseif backends['airoha-ppe'].probe() then name='airoha-ppe'
  elseif backends['mtk-ppe'].probe() then name='mtk-ppe'
  else name='cpu' end
 end
 return assert(backends[name], 'Unsupported QoS backend')
end
local M = {}
local state_path, backup_path = '/var/run/hqos.json', '/var/run/hqos-backup.json'
local function load(path) return json.parse(fs.readfile(path) or '') end
local function save(path, value)
 assert(fs.writefile(path .. '.tmp', json.stringify(value)), 'Cannot save state')
 assert(fs.rename(path .. '.tmp', path), 'Cannot publish state')
end
local function macaddr(s)
 s = (s or ''):lower()
 assert(s:match('^%x%x:%x%x:%x%x:%x%x:%x%x:%x%x$') and tonumber(s:sub(1,2),16)%2 == 0 and s ~= '00:00:00:00:00:00', 'Invalid unicast MAC')
 return s
end
local function integer(s, max, label)
 s = tostring(s or '0')
 assert(s:match('^%d+$') and tonumber(s) <= max, 'Invalid ' .. label)
 return tonumber(s)
end
local function locked(fn)
 local lock = assert(nixio.open('/var/lock/hqos.lock', 'w', '600'))
 assert(lock:lock('lock'), 'Cannot lock HQoS')
 local ok, result = pcall(fn)
 lock:close()
 if not ok then error(result, 0) end
 return result
end
local function policy(cursor)
 if backend.configure then backend.configure(cursor) end
 if cursor:get('hqos','global','enabled') ~= '1' then return {} end
 if backend.name~='cpu' and backend~=nss then
  local selected=cursor:get('hqos','global','interface') or 'lan'
  assert(selected=='lan' or selected=='br-lan', 'Interface selection requires the CPU backend; native hardware queues have no per-interface selector')
 end
 local cap = assert(backend.probe(), backend==nss and 'Missing IPQ60xx NSS HQoS support in ECM or qca-nss-hqos' or 'Kernel/platform does not support the selected QoS backend')
 assert(backend.ready(), backend==nss and 'Enable NSS ECM acceleration for IPv4 and IPv6 and load qca-nss-qdisc' or backend.name=='cpu' and 'Disable hardware flow offloading; CPU QoS supports software Flow Offloading' or 'Enable native PPE hardware flow offload first')
 local clients, seen, rates = {}, {}, 0
 cursor:foreach('hqos','client',function(c)
  if c.enabled == '0' then return end
  local mac = macaddr(c.mac)
  assert(not seen[mac], 'Duplicate client MAC: ' .. mac); seen[mac] = true
  local up, down = integer(c.upload,cap.max_rate,'upload rate'), integer(c.download,cap.max_rate,'download rate')
  if cap.min_rate then
   assert((up==0 or up>=cap.min_rate) and (down==0 or down>=cap.min_rate), 'Minimum PPE rate is '..cap.min_rate..' kbps')
  end
  local connections = integer(c.connections,65535,'connection limit')
  if up == 0 and down == 0 and connections == 0 then return end
  if up > 0 or down > 0 then rates = rates + 1 end
  clients[#clients+1] = {mac=mac,upload=up,download=down,connections=connections,name=c.name or ''}
 end)
 assert(rates <= cap.max_clients, 'QoS client capacity exceeded')
 assert(#clients <= 256, 'Too many client policies')
 return clients
end
local function live_connections()
 local pipe = io.popen('nft -j list table inet hqos_connections 2>/dev/null', 'r')
 if not pipe then return {} end
 local rules = json.parse(pipe:read('*a') or '') or {}; pipe:close()
 local clients, attached = {}, false
 for _, object in ipairs(rules.nftables or {}) do
  local chain, rule = object.chain, object.rule
  if chain and chain.name == 'forward' and chain.hook == 'forward' and chain.prio == -10 then attached=true end
  if rule and rule.chain == 'forward' then
   local mac, limit, original, new, reject
   for _, expression in ipairs(rule.expr or {}) do
    local match, count = expression.match, expression['ct count']
    if match then
     local left = match.left or {}
     if left.payload and left.payload.protocol == 'ether' and left.payload.field == 'saddr' and match.op == '==' then mac=match.right end
     if left.ct and left.ct.key == 'direction' and match.right == 'original' then original=true end
     if left.ct and left.ct.key == 'state' and match.right == 'new' then new=true end
    end
    if count and count.inv then limit=tonumber(count.val) end
    if expression.reject then reject=true end
   end
   if type(mac)=='string' and limit and original and new and reject then clients[mac:lower()]=limit end
  end
 end
 return attached and clients or {}
end
local nft_path = '/var/run/hqos-nft.next'
local function nft(clients, check)
 local exists = os.execute('nft list table inet hqos_connections >/dev/null 2>&1') == 0
 -- Replacing an unchanged connlimit expression would discard its live counts.
 if exists and backend==nss then
  local current=live_connections()
  local same=next(current)~=nil
  for _,c in ipairs(clients) do
   if (c.connections or 0)>0 then
    if current[c.mac]~=c.connections then same=false end
    current[c.mac]=nil
   end
  end
  if same and not next(current) then return end
 end
 local lines = exists and {'delete table inet hqos_connections'} or {}
 local rules = {}
 for _, c in ipairs(clients) do
  if (c.connections or 0) > 0 then
   rules[#rules+1] = 'ether saddr ' .. c.mac .. ' ct direction original ct count over ' .. c.connections .. ' ct state new counter reject with icmpx type admin-prohibited'
  end
 end
 if #rules > 0 then
  lines[#lines+1] = 'table inet hqos_connections { chain forward { type filter hook forward priority -10; policy accept;'
  for _, r in ipairs(rules) do lines[#lines+1] = r end
  lines[#lines+1] = '}'
  lines[#lines+1] = '}'
 end
 if #lines == 0 then return end
 assert(fs.writefile(nft_path, table.concat(lines,'\n') .. '\n'), 'Cannot save connection rules')
 local rc = os.execute('nft ' .. (check and '--check ' or '') .. '--file ' .. nft_path .. ' 2>/var/run/hqos-nft.error')
 fs.unlink(nft_path)
 assert(rc == 0, 'Connection rules failed: ' .. (fs.readfile('/var/run/hqos-nft.error') or 'nftables error'))
end
local function program(clients)
 local rates = {}
 for _, c in ipairs(clients) do
  if c.upload > 0 or c.download > 0 then rates[#rates+1] = c end
 end
 local backup = load(backup_path)
 if backup and not backup.snapshot then
  backup={backend=backup.backend or (load(state_path) or {}).backend or backend.name,snapshot=backup}
 end
 if backup and backup.backend~=backend.name then
  backends[backup.backend].restore(backup.snapshot)
  fs.unlink(backup_path); backup=nil
 end
 if #rates > 0 and not backup then
  backup={backend=backend.name,snapshot=backend.snapshot()}; save(backup_path,backup)
 end
 -- Publish admission rules before invalidating PPE so every relearn sees them.
 nft(clients,false)
 if #rates > 0 then
  if backend.prepare then
   backup.snapshot=backend.prepare(backup.snapshot); save(backup_path,backup)
  end
  backend.apply(rates,backup.snapshot)
 elseif backup then
  backend.restore(backup.snapshot); fs.unlink(backup_path)
 elseif backend.probe() then
  backend.invalidate()
 end
 save(state_path,{running=#clients>0,backend=backend.name,clients=clients,interface=backend.current_interface and backend.current_interface() or (uci.cursor():get('hqos','global','interface') or 'lan')})
end
local function apply(cursor, check)
 backend=select_backend(cursor)
 local clients = policy(cursor)
 nft(clients,true)
 if check then return {valid=true,clients=clients,capabilities=backend.probe()} end
 local previous = load(state_path) or {clients={}}
 local ok, err = pcall(program,clients)
 if not ok then
  backend=select_backend(cursor,previous.backend)
  if backend.configure then backend.configure(cursor,previous.interface or 'lan') end
  local restored, why = pcall(program,previous.clients or {})
  local state = load(state_path) or {running=false}
  state.error = tostring(err)
  if not restored then state.running=false; state.error=state.error .. '; rollback failed: ' .. tostring(why) end
  save(state_path,state)
  error(state.error,0)
 end
 return M.status()
end
function M.status()
 local s = load(state_path) or {clients={}}
 local cursor = uci.cursor()
 backend=select_backend(cursor,s.backend)
 s.backend=backend.name
 if backend.configure then backend.configure(cursor,s.interface or 'lan') end
 s.enabled=cursor:get('hqos','global','enabled')=='1'
 s.configured_clients=0
 cursor:foreach('hqos','client',function(c)
  if c.enabled~='0' and ((tonumber(c.upload) or 0)>0 or (tonumber(c.download) or 0)>0 or (tonumber(c.connections) or 0)>0) then
   s.configured_clients=s.configured_clients+1
  end
 end)
 s.capabilities=backend.probe(); s.supported=s.capabilities~=nil
 if backend==nss then
  if not s.supported then s.error='Missing IPQ60xx NSS HQoS support in ECM or qca-nss-hqos'
  elseif s.enabled and not nss.ready() then s.error='Enable NSS ECM acceleration for IPv4 and IPv6 and load qca-nss-qdisc' end
 end
 s.npu=backends['airoha-npu'].probe()
 local ok, live=pcall(backend.status)
 s.hardware=ok and live or {}
 if not ok and backend==nss then s.error=tostring(live) end
 s.kernel=(fs.readfile('/proc/sys/kernel/osrelease') or ''):gsub('%s+$','')
 local queues, connections = backend.live_clients(s.clients,s.hardware), live_connections()
 local expected, healthy = false, true
 for _, client in ipairs(s.clients or {}) do
  if client.upload > 0 or client.download > 0 then
   expected=true
   local entry=queues[client.mac]
   if not entry or (client.upload>0 and entry.up~=(client.up_queue or entry.up)) or
      (client.download>0 and entry.down~=(client.down_queue or entry.down)) or
      (entry.upload and entry.upload~=client.upload) or
      (entry.download and entry.download~=client.download) then healthy=false end
  end
  if (client.connections or 0)>0 then
   expected=true
   if connections[client.mac]~=client.connections then healthy=false end
  end
 end
 s.hardware_active=backend.name~='cpu' and next(queues)~=nil
 s.cpu_active=backend.name=='cpu' and next(queues)~=nil
 s.connections_active=next(connections)~=nil
 -- Never infer operation from UCI enablement or a cached running flag.
 s.running=expected and healthy or (not expected and (s.hardware_active or s.cpu_active or s.connections_active))
 if expected and not healthy and not s.error then s.error='Configured QoS queues or connection admission rules are inactive' end
 return s
end

function M.run(action)
 return locked(function()
  if action == 'stop' then
   local previous=load(state_path) or {}
   backend=select_backend(uci.cursor(),previous.backend)
   if backend.configure then backend.configure(uci.cursor(),previous.interface or 'lan') end
   nft({},true); program({}); return M.status()
  end
  assert(action == 'apply' or action == 'check','Unknown action')
  return apply(uci.cursor(),action == 'check')
 end)
end
function M.get(mac)
 mac=macaddr(mac)
 local result={mac=mac,upload=0,download=0,connections=0}
 local cursor=uci.cursor()
 cursor:foreach('hqos','client',function(c)
  if (c.mac or ''):lower()==mac then
   result={mac=mac,name=c.name or '',enabled=c.enabled~='0',upload=tonumber(c.upload) or 0,download=tonumber(c.download) or 0,connections=tonumber(c.connections) or 0}
  end
 end)
 return result
end
function M.set(request)
 return locked(function()
  local mac=macaddr(request.mac)
  backend=select_backend(uci.cursor())
  local cap=assert(backend.probe(),'Unsupported QoS kernel/platform')
  local up=integer(request.upload,cap.max_rate,'upload rate')
  local down=integer(request.download,cap.max_rate,'download rate')
  local connections=integer(request.connections,65535,'connection limit')
  local old=assert(fs.readfile('/etc/config/hqos'),'Missing HQoS config')
  -- A private savedir keeps unrelated pending LuCI edits out of this commit.
  local savedir='/var/run/hqos-uci'
  fs.mkdir(savedir,'700')
  local cursor=uci.cursor(nil,savedir)
  local sections={}
  cursor:foreach('hqos','client',function(c) if (c.mac or ''):lower()==mac then sections[#sections+1]=c['.name'] end end)
  local keep=backend==nss and (up>0 or down>0 or connections>0) and sections[1]
  for _, section in ipairs(sections) do
   if section~=keep then cursor:delete('hqos',section) end
  end
  if up>0 or down>0 or connections>0 then
   local section=keep or cursor:add('hqos','client')
   for key,value in pairs({mac=mac,name=tostring(request.name or ''):sub(1,128),upload=up,download=down,connections=connections,enabled='1'}) do cursor:set('hqos',section,key,tostring(value)) end
   cursor:set('hqos','global','enabled','1')
  end
  local ok, result=pcall(function()
   apply(cursor,true)
   assert(cursor:commit('hqos'),'Cannot commit HQoS configuration')
   return apply(cursor,false)
  end)
  if not ok then
   cursor:revert('hqos')
   assert(fs.writefile('/etc/config/hqos.rollback',old),'Cannot restore configuration')
   assert(fs.rename('/etc/config/hqos.rollback','/etc/config/hqos'),'Cannot publish restored configuration')
   error(result,0)
  end
  return result
 end)
end
return M
