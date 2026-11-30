-- SPDX-License-Identifier: GPL-2.0-only
-- MAC-selective shaping outside the nft software flowtable bypass.
local fs, json = require 'nixio.fs', require 'luci.jsonc'
local M = {name='cpu'}
local updev, downdev = 'hqos-up', 'hqos-down'
local nss_policy = '/sys/kernel/debug/ecm/ecm_classifier_default/hqos_software_clients'
local function nss_ecm()
 return fs.access('/sys/module/ecm') and fs.access('/sys/module/qca_nss_drv')
end
local function nss_clients()
 local text = fs.readfile(nss_policy) or ''
 if not text:match('^nss%-hqos%-v1\n') then return nil end
 local clients = {}
 for mac in text:gmatch('%x%x:%x%x:%x%x:%x%x:%x%x:%x%x') do clients[mac:lower()] = true end
 return clients
end
local function set_nss_clients(clients)
 if not nss_ecm() then return end
 local macs = {}
 for _, client in ipairs(clients) do macs[#macs+1] = client.mac end
 local file = assert(io.open(nss_policy, 'w'))
 file:setvbuf('no')
 local ok, err = file:write(table.concat(macs, '\n') .. '\n')
 local closed, why = file:close()
 assert(ok and closed, err or why or 'Cannot replace NSS ECM client policy')
end
local function quote(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end
local function output(cmd)
 local p=assert(io.popen(cmd .. ' 2>/dev/null','r'))
 local s=p:read('*a'); p:close(); return s
end
local function read(cmd) return json.parse(output(cmd)) or {} end
local function run(cmd)
 assert(os.execute(cmd .. ' 2>/var/run/hqos-tc.error')==0,
  'CPU QoS: ' .. cmd .. ': ' .. (fs.readfile('/var/run/hqos-tc.error') or 'command failed'))
end
local function tc(args) run('tc ' .. args) end
local interface=require 'hqos.interface'
local selected, selected_value
function M.configure(cursor,value)
 selected_value=value or cursor:get('hqos','global','interface') or 'lan'
 selected=nil
end
local function selection()
 if not selected then selected=interface.resolve(selected_value) end
 return selected
end
function M.current_interface() return selected_value or 'lan' end
local function devices() return selection().ports end
function M.probe()
 if not fs.access('/sbin/tc') or not fs.access('/sbin/ip') then return nil end
 return {backend=M.name,max_clients=256,max_rate=10000000}
end
function M.ready()
 if nss_ecm() and not nss_clients() then return false end
 -- Judge the live flowtable, not a hardware checkbox on incapable boards.
 local tables=read('nft -j list ruleset')
 if type(tables.nftables)~='table' then return false end
 for _, o in ipairs(tables.nftables or {}) do
  if o.flowtable then
   for _, flag in ipairs(o.flowtable.flags or {}) do
    if flag=='offload' then return false end
   end
  end
 end
 local mtk=require 'hqos.mtk'
 local airoha=require 'hqos.airoha'
 if mtk.probe() and mtk.ready() then return false end
 if airoha.probe() and airoha.ready() then return false end
 return true
end
local function priorities(s,dev,direction)
 if not s.selection or s.selection.side=='client' then return {30000} end
 for _, port in ipairs(s.selection.ports) do
  if port==dev then return direction=='ingress' and {29999,30000} or {30000} end
 end
 return direction=='ingress' and {30000} or {}
end
function M.snapshot()
 assert(M.ready(),'CPU QoS requires software forwarding; disable hardware flow offloading')
 assert(not fs.access('/sys/class/net/'..updev) and not fs.access('/sys/class/net/'..downdev),
  'CPU QoS IFB devices are already in use')
 local s={devices={},selection=selection()}
 if s.selection.side=='uplink' then require('hqos.uplink').available() end
 local all={}
 for _, dev in ipairs(devices()) do all[dev]=true end
 if s.selection.side=='uplink' then
  for _, dev in ipairs(s.selection.lan_ports) do all[dev]=true end
 end
 local names={}
 for dev in pairs(all) do names[#names+1]=dev end
 table.sort(names)
 for _, dev in ipairs(names) do
  local clsact=false
  for _, q in ipairs(read('tc -j qdisc show dev '..quote(dev))) do
   assert(q.kind~='ingress','LAN ingress qdisc belongs to another service: '..dev)
   if q.kind=='clsact' then clsact=true end
  end
  for _, direction in ipairs({'ingress','egress'}) do
   for _, f in ipairs(read('tc -j filter show dev '..quote(dev)..' '..direction)) do
    for _, pref in ipairs(priorities(s,dev,direction)) do
     assert(f.pref~=pref,'CPU QoS filter priorities already in use: '..dev)
    end
   end
  end
  s.devices[#s.devices+1]={name=dev,created_clsact=not clsact}
 end
 return s
end
local function clean(s)
 for _, d in ipairs(s.devices) do
  if fs.access('/sys/class/net/'..d.name) then
   for _, dir in ipairs({'ingress','egress'}) do
    local present={}
    for _, f in ipairs(read('tc -j filter show dev '..quote(d.name)..' '..dir)) do
     if f.pref then present[f.pref]=true end
    end
    for _, pref in ipairs(priorities(s,d.name,dir)) do
     if present[pref] then tc('filter del dev '..quote(d.name)..' '..dir..' pref '..pref) end
    end
   end
  end
 end
 for _, dev in ipairs({updev,downdev}) do
  if fs.access('/sys/class/net/'..dev) then run('ip link del dev '..dev) end
 end
end
function M.restore(s)
 clean(s)
 if s.selection and s.selection.side=='uplink' then require('hqos.uplink').clear() end
 for _, d in ipairs(s.devices) do
  if d.created_clsact and fs.access('/sys/class/net/'..d.name) and
   #read('tc -j filter show dev '..quote(d.name)..' ingress')==0 and
   #read('tc -j filter show dev '..quote(d.name)..' egress')==0 then
   -- Leave a clsact alone if another service added filters since our snapshot.
   for _, q in ipairs(read('tc -j qdisc show dev '..quote(d.name))) do
    if q.kind=='clsact' then tc('qdisc del dev '..quote(d.name)..' clsact') end
   end
  end
 end
 if nss_ecm() and nss_clients() then set_nss_clients({}) end
end
function M.prepare(s)
 local current=selection()
 local old=s.selection or {side='client',root=current.root,ports={}}
 if not s.selection then for _, d in ipairs(s.devices) do old.ports[#old.ports+1]=d.name end end
 local same=current.side==old.side and current.root==old.root and table.concat(current.ports,',')==table.concat(old.ports,',') and
  table.concat(current.lan_ports,',')==table.concat(old.lan_ports or current.lan_ports,',')
 if same then return s end
 M.restore(s)
 return M.snapshot()
end
function M.apply(clients,s)
 assert(M.ready(),'Disable hardware flow offloading before using CPU QoS')
 clean(s)
 for _, dev in ipairs({updev,downdev}) do
  run('ip link add name '..dev..' type ifb')
  run('ip link set dev '..dev..' up')
  tc('qdisc add dev '..dev..' root handle 1: htb')
 end
 for _, d in ipairs(s.devices) do
  local present=false
  for _, q in ipairs(read('tc -j qdisc show dev '..quote(d.name))) do if q.kind=='clsact' then present=true end end
  if not present then tc('qdisc add dev '..quote(d.name)..' clsact') end
 end
 if selection().side=='uplink' then
  require('hqos.uplink').apply(clients,s,{tc=tc,run=run,read=read,quote=quote,updev=updev,downdev=downdev})
  set_nss_clients(clients)
  return
 end
 for i,c in ipairs(clients) do
  for _, dir in ipairs({'upload','download'}) do
   local rate=c[dir]
   if rate>0 then
    local upload=dir=='upload'
    local dev=upload and updev or downdev
    local field=upload and 'src_mac' or 'dst_mac'
    local class=string.format('1:%x',i)
    tc('class add dev '..dev..' parent 1: classid '..class..' htb rate '..rate..'kbit ceil '..rate..'kbit burst '..math.max(1600,math.ceil(rate*1000/8/100))..' cburst 1600 quantum 1514')
    tc('qdisc add dev '..dev..' parent '..class..' fq_codel')
    tc('filter add dev '..dev..' parent 1: protocol all pref 1 flower skip_hw '..field..' '..c.mac..' classid '..class)
    for _, d in ipairs(s.devices) do
     tc('filter add dev '..quote(d.name)..' '..(upload and 'ingress' or 'egress')..' protocol all pref 30000 flower skip_hw '..field..' '..c.mac..' action mirred egress redirect dev '..dev)
    end
   end
  end
 end
 set_nss_clients(clients)
end
function M.invalidate() end
function M.status()
 local software=false
 for _, o in ipairs(read('nft -j list ruleset').nftables or {}) do
  if o.flowtable then
   local hardware=false
   for _, flag in ipairs(o.flowtable.flags or {}) do if flag=='offload' then hardware=true end end
   if not hardware then software=true end
  end
 end
 return {interface=selection().interface,device=selection().root,side=selection().side,devices=devices(),cpu_path_ready=M.ready(),software_flow_offloading=software}
end
function M.live_clients(clients)
 local resolved, current=pcall(selection)
 if not resolved then return {} end
 if not M.ready() then return {} end
 local excluded = nss_ecm() and nss_clients()
 if current.side=='uplink' then
  local result = require('hqos.uplink').live(clients or {},selection())
  if excluded then
   for mac in pairs(result) do if not excluded[mac] then result[mac] = nil end end
  end
  return result
 end
 local result={}
 local ok, ports=pcall(devices)
 if not ok then return result end
 for _, direction in ipairs({'upload','download'}) do
  local upload=direction=='upload'
  local dev=upload and updev or downdev
  local field=upload and 'src_mac' or 'dst_mac'
  local classes, redirects={},{}
  for _, port in ipairs(ports) do
   local attached={}
   for _, p in ipairs(read('tc -j filter show dev '..quote(port)..' '..(upload and 'ingress' or 'egress'))) do
    local opt=p.options or {}; local mac=(opt.keys or {})[field]
    if p.kind=='flower' and p.protocol=='all' and p.pref==30000 and opt.skip_hw and mac then
     for _, a in ipairs(opt.actions or {}) do
      if a.kind=='mirred' and a.to_dev==dev and a.mirred_action=='redirect' and a.direction=='egress' then attached[mac]=true end
     end
    end
   end
   redirects[#redirects+1]=attached
  end
  local root=false
  for _, q in ipairs(read('tc -j qdisc show dev '..dev)) do
   if q.kind=='htb' and q.root and q.handle=='1:' then root=true end
  end
  if root and fs.access('/sys/class/net/'..dev..'/operstate') and
   (tonumber((fs.readfile('/sys/class/net/'..dev..'/flags') or ''):match('0x(%x+)') or '0',16)%2==1) then
   for _, c in ipairs(read('tc -j class show dev '..dev)) do
    if (c.class or c.kind)=='htb' then classes[c.handle]=c.options or c end
   end
   for _, f in ipairs(read('tc -j filter show dev '..dev..' parent 1:')) do
    local o=f.options or {}; local mac=(o.keys or {})[field]
    local class=classes[o.classid or '']
    local valid=f.kind=='flower' and f.protocol=='all' and o.skip_hw and mac and class and type(class.rate)=='number' and class.rate==class.ceil
    for _, attached in ipairs(redirects) do valid=valid and attached[mac] end
    if valid and (not excluded or excluded[mac]) then
     result[mac]=result[mac] or {up=0,down=0,upload=0,download=0}
     result[mac][direction]=math.floor(class.rate*8/1000+0.5)
    end
   end
  end
 end
 return result
end
return M
