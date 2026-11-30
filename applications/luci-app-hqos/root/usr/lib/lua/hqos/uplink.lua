-- SPDX-License-Identifier: GPL-2.0-only
-- Routed interfaces lose client MACs at NAT. Keep MAC classification at LAN
-- ingress and carry a reserved connection/packet tag across the selected link.
local fs, json = require 'nixio.fs', require 'luci.jsonc'
local iface=require 'hqos.interface'
local M={}
local mask='0xffff0000'
local function run(cmd)
 local rc=os.execute(cmd..' 2>/var/run/hqos-uplink.error')
 assert(rc==0,'Uplink QoS: '..cmd..': '..(fs.readfile('/var/run/hqos-uplink.error') or 'command failed'))
end
local function owned(mark) return math.floor(mark/16777216)==81 end
local function conntracks()
 local entries={}
 for _, family in ipairs({'ipv4','ipv6'}) do
  local p=assert(io.popen('conntrack -L -f '..family..' -o extended 2>/dev/null','r'))
  for line in p:lines() do
   local proto=line:match('^ipv[46]%s+%d+%s+(%S+)') or line:match('^(%w+)')
   local number=line:match('^ipv[46]%s+%d+%s+%S+%s+(%d+)')
   if proto then
    local sources={};for ip in line:gmatch('src=([^%s]+)') do sources[#sources+1]=ip end
    local src,dst=line:match('src=([^%s]+)%s+dst=([^%s]+)')
    local sport,dport=line:match('sport=(%d+)%s+dport=(%d+)')
    if src and dst then
     entries[#entries+1]={family=family,proto=proto,number=number,src=src,dst=dst,sport=sport,dport=dport,
      reply_src=sources[2],mark=tonumber(line:match('mark=(%d+)')) or 0}
    end
   end
  end
  p:close()
 end
 return entries
end
local function update(e,tag)
 local q=iface.quote
 -- UPDATE preserves the connection, OFFLOAD status, timeout and low mark bits.
 local cmd='conntrack -U -f '..e.family..' -p '..q(e.number or e.proto)..' -s '..q(e.src)..' -d '..q(e.dst)
 if (e.proto=='tcp' or e.proto=='udp') and e.sport and e.dport then cmd=cmd..' --sport '..e.sport..' --dport '..e.dport end
 cmd=cmd..' --mark '..tag..'/'..mask
 local rc=os.execute(cmd..' >/dev/null 2>/var/run/hqos-uplink.error')
 -- A connection may expire between the dump and update; no-match is benign.
 assert(rc==0 or (fs.readfile('/var/run/hqos-uplink.error') or ''):find('0 flow entries',1,true),
  'Cannot update existing client connection: '..(fs.readfile('/var/run/hqos-uplink.error') or 'conntrack error'))
end
function M.available()
 assert(fs.access('/usr/sbin/conntrack'),'Install conntrack for routed-interface QoS')
 assert(os.execute('nft list table inet hqos_classify >/dev/null 2>&1')~=0,'The hqos_classify table is already owned by another service')
 for _, e in ipairs(conntracks()) do assert(not owned(e.mark),'Connection mark prefix 0x51 is already in use') end
end
function M.clear()
 if os.execute('nft list table inet hqos_classify >/dev/null 2>&1')==0 then run('nft delete table inet hqos_classify') end
 for _, e in ipairs(conntracks()) do if owned(e.mark) then update(e,'0') end end
end
local function plan(clients)
 local bymac, addresses={},{}
 for i,c in ipairs(clients) do
  c.tag=string.format('0x%04x0000',0x5100+i-1)
  bymac[c.mac]=c
 end
 for _, n in ipairs(iface.read('ip -j neigh show')) do
  local c=bymac[(n.lladdr or ''):lower()]
  if c and n.dst then addresses[n.dst]=c.tag end
 end
 local entries=conntracks()
 for _, e in ipairs(entries) do
  e.tag=addresses[e.src] or addresses[e.reply_src]
  assert(not e.tag or math.floor(e.mark/65536)==0 or owned(e.mark),
   'Client connection mark bits 16..31 belong to another service')
 end
 return entries
end
function M.apply(clients,s,o)
 assert(#s.selection.lan_ports>0,'LAN ports are required to identify routed client uploads')
 local entries=plan(clients)
 local exists=os.execute('nft list table inet hqos_classify >/dev/null 2>&1')==0
 local lines=exists and {'delete table inet hqos_classify'} or {}
 lines[#lines+1]='table inet hqos_classify { chain forward { type filter hook forward priority -20; policy accept;'
 for _, c in ipairs(clients) do
  lines[#lines+1]='ether saddr '..c.mac..' ct mark set (ct mark & 0x0000ffff) | '..c.tag
 end
 lines[#lines+1]='}'
 lines[#lines+1]='}'
 assert(fs.writefile('/var/run/hqos-classify.next',table.concat(lines,'\n')..'\n'))
 run('nft --check --file /var/run/hqos-classify.next')
 run('nft --file /var/run/hqos-classify.next')
 fs.unlink('/var/run/hqos-classify.next')
 for _, e in ipairs(entries) do
  if e.tag or owned(e.mark) then
   local wanted=e.tag or '0'
   if math.floor(e.mark/65536)*65536~=tonumber(wanted) then update(e,wanted) end
  end
 end
 local downloads=false
 for _, c in ipairs(clients) do if c.download>0 then downloads=true end end
 if downloads then
  for _, port in ipairs(s.selection.ports) do
   o.tc('filter add dev '..o.quote(port)..' ingress protocol all pref 29999 matchall action connmark continue')
  end
 end
 for i,c in ipairs(clients) do
  if c.upload>0 then
   for _, port in ipairs(s.selection.lan_ports) do
    o.tc('filter add dev '..o.quote(port)..' ingress protocol all pref 30000 flower skip_hw src_mac '..c.mac..
     ' action skbedit mark '..c.tag..'/'..mask..' continue')
   end
  end
  for _, direction in ipairs({'upload','download'}) do
   local up=direction=='upload';local rate=c[direction]
   if rate>0 then
    local dev=up and o.updev or o.downdev
    local class=string.format('1:%x',i)
    c.cpu_class=class
    o.tc('class add dev '..dev..' parent 1: classid '..class..' htb rate '..rate..'kbit ceil '..rate..
     'kbit burst '..math.max(1600,math.ceil(rate*1000/8/100))..' cburst 1600 quantum 1514')
    o.tc('qdisc add dev '..dev..' parent '..class..' fq_codel')
    o.tc('filter add dev '..dev..' parent 1: protocol all pref 1 handle '..c.tag..'/'..mask..' fw classid '..class)
    for _, port in ipairs(s.selection.ports) do
     o.tc('filter add dev '..o.quote(port)..' '..(up and 'egress' or 'ingress')..' protocol all pref 30000 handle '..c.tag..'/'..mask..
      ' fw action mirred egress redirect dev '..dev)
    end
   end
  end
 end
end
function M.live(clients,selection)
 local result, classified={},{}
 local q=iface.quote
 local rules=iface.read('nft -j list table inet hqos_classify')
 local chain=false
 for _, entry in ipairs(rules.nftables or {}) do
  local ch,r=entry.chain,entry.rule
  if ch and ch.name=='forward' and ch.hook=='forward' and ch.prio==-20 then chain=true end
  if r and r.chain=='forward' then
   local mac,tag
   for _, expr in ipairs(r.expr or {}) do
    local m,mg=expr.match,expr.mangle
    if m and m.op=='==' and ((m.left or {}).payload or {}).protocol=='ether' and m.left.payload.field=='saddr' then mac=m.right end
    if mg and type(mg.value)=='table' and ((mg.key or {}).ct or {}).key=='mark' then
     local v=mg.value['|']
     if v and type(v[2])=='number' and type(v[1])=='table' and v[1]['&'] then
      local pair=v[1]['&']
      if type(pair[1])=='table' and (pair[1].ct or {}).key=='mark' and (pair[2]==65535 or pair[2]==65535+v[2]) then tag=v[2] end
     end
    end
   end
   if mac and tag then classified[mac]=tag end
  end
 end
 if not chain then return result end
 local taggers={}
 for _, port in ipairs(selection.lan_ports) do
  local tags={}
  for _, f in ipairs(iface.read('tc -j filter show dev '..q(port)..' ingress')) do
   local opt=f.options or {};local mac=(opt.keys or {}).src_mac
   if f.kind=='flower' and f.protocol=='all' and f.pref==30000 and mac then
    for _, a in ipairs(opt.actions or {}) do
     if a.kind=='skbedit' and a.mask=='ffff0000' and (a.control_action or {}).type=='continue' then tags[mac]=a.mark end
    end
   end
  end
  taggers[#taggers+1]=tags
 end
 local actual={}
 for _, direction in ipairs({'upload','download'}) do
  local up=direction=='upload';local dev=up and 'hqos-up' or 'hqos-down'
  local classes, filters, redirects={}, {}, {}
  local root=false
  for _, r in ipairs(iface.read('tc -j qdisc show dev '..dev)) do
   if r.kind=='htb' and r.root and r.handle=='1:' then root=true end
  end
  local flags=tonumber((fs.readfile('/sys/class/net/'..dev..'/flags') or ''):match('0x(%x+)') or '0',16)
  root=root and flags%2==1
  for _, cl in ipairs(iface.read('tc -j class show dev '..dev)) do
   if (cl.class or cl.kind)=='htb' then classes[cl.handle]=cl.options or cl end
  end
  for _, f in ipairs(iface.read('tc -j filter show dev '..dev..' parent 1:')) do
   local opt=f.options or {};local fw=opt.fw or {}
   if f.kind=='fw' and f.protocol=='all' and f.pref==1 and fw.mask==mask then filters[tonumber(fw.mark)]=opt.classid end
  end
  local connmark=true
  for _, port in ipairs(selection.ports) do
   local attached, restore={},false
   for _, f in ipairs(iface.read('tc -j filter show dev '..q(port)..' '..(up and 'egress' or 'ingress'))) do
    local opt=f.options or {};local fw=opt.fw or {}
    for _, a in ipairs(opt.actions or {}) do
     if f.kind=='matchall' and f.pref==29999 and f.protocol=='all' and a.kind=='connmark' and a.zone==0 and (a.control_action or {}).type=='continue' then restore=true end
     if f.kind=='fw' and f.pref==30000 and f.protocol=='all' and fw.mask==mask and
      a.kind=='mirred' and a.to_dev==dev and a.mirred_action=='redirect' and a.direction=='egress' then attached[tonumber(fw.mark)]=true end
    end
   end
   if not up then connmark=connmark and restore end
   redirects[#redirects+1]=attached
  end
  actual[direction]={root=root,classes=classes,filters=filters,redirects=redirects,connmark=connmark}
 end
 for _, c in ipairs(clients) do
  local tag=tonumber(c.tag or '')
  local valid=tag and classified[c.mac]==tag
  for _, direction in ipairs({'upload','download'}) do
   local rate=c[direction]
   if rate>0 then
    local a=actual[direction];local cl=a.classes[c.cpu_class or '']
    valid=valid and a.root and a.connmark and cl and cl.rate==rate*1000/8 and cl.ceil==cl.rate and a.filters[tag]==c.cpu_class
    for _, redirects in ipairs(a.redirects) do valid=valid and redirects[tag] end
    if direction=='upload' then for _, tags in ipairs(taggers) do valid=valid and tags[c.mac]==tag end end
   end
  end
  if valid then result[c.mac]={up=0,down=0,upload=c.upload,download=c.download} end
 end
 return result
end
return M
