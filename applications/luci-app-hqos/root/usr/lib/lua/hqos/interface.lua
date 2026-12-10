-- SPDX-License-Identifier: GPL-2.0-only
local fs, json = require 'nixio.fs', require 'luci.jsonc'
local M={}
function M.quote(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end
function M.read(cmd)
 local p=assert(io.popen(cmd .. ' 2>/dev/null','r'))
 local s=p:read('*a'); p:close(); return json.parse(s) or {}
end
function M.ports(root)
 local result, seen={},{}
 local function visit(dev)
  assert(type(dev)=='string' and dev:match('^[%w_.:@-]+$'),'Invalid QoS device')
  assert(fs.access('/sys/class/net/'..dev),'QoS device is missing: '..dev)
  if seen[dev] then return end
  seen[dev]=true
  local ports=fs.dir('/sys/class/net/'..dev..'/brif')
  if ports then
   for port in ports do visit(port) end
  else
   local info=M.read('ip -j -d link show dev '..M.quote(dev))[1] or {}
   if (info.linkinfo or {}).info_kind=='vlan' then
    local found=false
    for entry in fs.dir('/sys/class/net/'..dev) do
     local lower=entry:match('^lower_(.+)$')
     if lower then visit(lower); found=true end
    end
    assert(found,'Cannot resolve VLAN lower device: '..dev)
   else result[#result+1]=dev end
  end
 end
 visit(root);table.sort(result)
 assert(#result>0,'No ports on the QoS interface')
 return result
end
function M.resolve(value)
 value=value or require('uci').cursor():get('hqos','global','interface') or 'lan'
 assert(type(value)=='string' and value:match('^[%w_.:@-]+$'),'Invalid QoS interface')
 local lan=M.read('ubus call network.interface.lan status')
 local lanroot=lan.l3_device or lan.device
 local status=M.read('ubus call '..M.quote('network.interface.'..value)..' status')
 local root=status.l3_device or status.device or value
 if value=='lan' then root=assert(lanroot,'LAN interface is down') end
 local ports=M.ports(root)
 local lanports=lanroot and M.ports(lanroot) or {}
 local wan=M.read('ubus call network.interface.wan status')
 local wanroot=wan.l3_device or wan.device
 local client=root==lanroot or (root~=wanroot and fs.access('/sys/class/net/'..root..'/bridge'))
 for _, port in ipairs(ports) do
  for _, lp in ipairs(lanports) do if port==lp then client=true end end
 end
 assert(root~='lo' and root~='hqos-up' and root~='hqos-down','Unsupported QoS interface')
 return {interface=value,root=root,ports=ports,lan_ports=lanports,side=client and 'client' or 'uplink'}
end
return M
