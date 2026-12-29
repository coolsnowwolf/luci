-- SPDX-License-Identifier: GPL-2.0-only
-- AN7581 has two independent, mutually exclusive HQoS implementations.
local fs = require 'nixio.fs'
local path = '/sys/bus/platform/devices/an7581-bsp-ppe.0.auto'
local function backend(name, file, signature, first)
 local M = { name = name, path = path }
 local clients_path = path .. '/' .. file
 local function write(value)
  local f = assert(io.open(clients_path, 'w'))
  f:setvbuf('no')
  local ok, err = f:write(value .. '\n')
  local closed, why = f:close()
  assert(ok and closed, err or why or 'Cannot program Airoha hardware HQoS')
 end
 function M.status() return fs.readfile(clients_path) or '' end
 function M.probe()
  local compatible = fs.readfile('/proc/device-tree/compatible') or ''
  if not compatible:find('airoha,an7581', 1, true) and
     not (name == 'airoha-npu' and compatible:find('airoha,an7583', 1, true)) then return nil end
  local text = M.status()
  local clients, queues, rate = text:match('^' .. signature .. ' max_clients=(%d+) queues=(%d+) max_rate=(%d+)')
  if not clients then return nil end
  return {backend=M.name,max_clients=tonumber(clients),queues=tonumber(queues),max_rate=tonumber(rate)}
 end
 function M.ready()
  local text = fs.readfile(M.path .. '/status') or ''
  return text:find('initialized=1 npu_ready=1',1,true) and
   text:find('admission=1 failed=0',1,true) ~= nil
 end
 function M.snapshot()
  assert(not M.status():match('\n[%x:]+ '), 'Airoha HQoS is already owned by another service')
  return { backend=M.name }
 end
 function M.restore(snapshot)
  assert(snapshot.backend==M.name, 'Wrong hardware backup backend')
  write('')
 end
 function M.apply(clients)
  local lines = {}
  for i,c in ipairs(clients) do
   local up = first + 2 * (i - 1)
   c.up_queue, c.down_queue = c.upload>0 and up or 0, c.download>0 and (up+1) or 0
   lines[#lines+1] = c.mac .. ' ' .. c.upload .. ' ' .. c.download
  end
  write(table.concat(lines,'\n'))
 end
 function M.invalidate() write('') end
 function M.live_clients()
  local text, clients = M.status(), {}
  if not M.ready() or not text:match(' active=1 ') then return clients end
  for mac,up,down,up_rate,down_rate in text:gmatch('\n([%x:]+) (%d+) (%d+) (%d+) (%d+)') do
   up_rate,down_rate=tonumber(up_rate),tonumber(down_rate)
   if up_rate>0 or down_rate>0 then
    clients[mac:lower()]={up=up_rate>0 and tonumber(up) or 0,down=down_rate>0 and tonumber(down) or 0,
     upload=up_rate,download=down_rate}
   end
  end
  return clients
 end
 return M
end

local ppe = backend('airoha-ppe', 'hqos_clients', 'airoha%-hqos%-v1', 16)
ppe.npu = backend('airoha-npu', 'npu_hqos_clients', 'airoha%-npu%-hqos%-v1', 1)
return ppe
