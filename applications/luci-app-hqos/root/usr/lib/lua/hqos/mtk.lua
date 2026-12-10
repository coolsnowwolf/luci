-- SPDX-License-Identifier: GPL-2.0-only
-- Hardware shaping backend. All rates are aggregate IPv4 + IPv6 kbit/s.
local fs = require 'nixio.fs'
local M = { name = 'mtk-ppe', path = '/sys/kernel/debug/hnat' }
local function read(name)
	local s = fs.readfile(M.path .. '/' .. name)
	assert(s, 'Cannot read hardware interface ' .. name)
	return s
end
local function write(name, value)
	local f, err = io.open(M.path .. '/' .. name, 'w')
	assert(f, err)
	-- debugfs replacement must be one write, without stdio splitting the table.
	f:setvbuf('no')
	local ok, msg = f:write(value .. '\n')
	local closed, why = f:close()
	assert(ok and closed, msg or why or ('Hardware write failed: ' .. name))
end
function M.probe()
	local compatible = fs.readfile('/proc/device-tree/compatible') or ''
	if not compatible:find('mediatek,mt798[1678]') then return nil end
	local s = fs.readfile(M.path .. '/hqos_clients') or ''
	local clients, queues = s:match('hqos%-v1 max_clients=(%d+) queues=(%d+)')
	if not clients then return nil end
	return { backend = M.name, max_clients = tonumber(clients), queues = tonumber(queues),
		max_rate = compatible:find('mt798[78]') and 10000000 or 1000000 }
end
function M.ready()
 return (fs.readfile(M.path .. '/hook_toggle') or ''):match('^enabled') ~= nil
end
function M.snapshot()
	local out = { queues = {}, schedulers = {} }
	local cap = assert(M.probe(), 'Kernel lacks the per-MAC hardware QoS interface')
	local mode = read('qos_toggle')
	-- The old ABI does not distinguish PPPQ from HQoS on read. Refuse to
	-- take ownership if another manager is already using either mode.
	assert(mode:match('^disabled'), 'HQoS/PPPQ is already in use by another service')
	for i = 0, cap.queues - 1 do
		local s = read('qdma_txq' .. i)
		local sch = assert(s:match('scheduler:%s*(%d+)'))
		local resv = assert(s:match('hw resv:%s*(%d+)'))
		assert(resv == s:match('sw resv:%s*(%d+)'), 'Unequal HW/SW reservation cannot be restored')
		local maxen, maxrate, weight = s:match('max%s+(%d+)%s+(%d+)%s+(%d+)')
		local minen, minrate = s:match('min%s+(%d+)%s+(%d+)')
		assert(maxen and minen, 'Unrecognized QDMA queue ABI')
		out.queues[i + 1] = table.concat({sch, minen, minrate, maxen, maxrate, weight, resv}, ' ')
	end
	for i = 0, 3 do
		local s = read('qdma_sch' .. i)
		local en, mode, rate = s:match('\n(%d+)%s+(%w+)%s+(%d+)')
		assert(en, 'Unrecognized QDMA scheduler ABI')
		out.schedulers[i + 1] = en .. ' ' .. mode:lower() .. ' ' .. rate
	end
	return out
end
function M.restore(snapshot)
	write('hqos_clients', '')
	for i, value in ipairs(snapshot.queues) do write('qdma_txq' .. (i - 1), value) end
	for i, value in ipairs(snapshot.schedulers) do write('qdma_sch' .. (i - 1), value) end
	write('qos_toggle', '0')
end
function M.apply(clients)
	-- Empty table invalidates old flows before queue reassignment.
	write('hqos_clients', '')
	for i = 0, 3 do write('qdma_sch' .. i, '0 wrr 0') end
	local cap = assert(M.probe())
	for i = 0, cap.queues - 1 do write('qdma_txq' .. i, '0 0 0 0 0 4 4') end
	local lines = {}
	for i, c in ipairs(clients) do
		c.up_queue = c.upload > 0 and (i * 2 - 1) or 0
		c.down_queue = c.download > 0 and (i * 2) or 0
		if c.up_queue > 0 then
			write('qdma_txq' .. c.up_queue, '2 0 0 1 ' .. c.upload .. ' 4 4')
		end
		if c.down_queue > 0 then
			write('qdma_txq' .. c.down_queue, '3 0 0 1 ' .. c.download .. ' 4 4')
		end
		lines[#lines + 1] = c.mac .. ' ' .. c.up_queue .. ' ' .. c.down_queue
	end
	write('qos_toggle', '1')
	write('hqos_clients', table.concat(lines, '\n'))
end
function M.invalidate() write('hqos_clients', '') end
-- Read the actual kernel switches and programmed queues, independently of
-- the userspace runtime flag. A nonzero mapping without a shaper is inactive.
function M.live_clients()
 local clients, checked = {}, {}
 if not (fs.readfile(M.path .. '/hook_toggle') or ''):match('^enabled') or
    not (fs.readfile(M.path .. '/qos_toggle') or ''):match('^enabled') then return clients end
 local function valid_queue(qid)
  if qid == 0 then return true end
  if checked[qid] == nil then
   local text = fs.readfile(M.path .. '/qdma_txq' .. qid) or ''
   local enabled, rate = text:match('max%s+(%d+)%s+(%d+)')
   checked[qid] = enabled == '1' and (tonumber(rate) or 0) > 0
  end
  return checked[qid]
 end
 for line in M.status():gmatch('[^\n]+') do
  local mac, up, down = line:match('^([%x:]+)%s+(%d+)%s+(%d+)')
  if mac then
   up, down = tonumber(up), tonumber(down)
   if (up > 0 or down > 0) and valid_queue(up) and valid_queue(down) then
    clients[mac:lower()] = {up=up,down=down}
   end
  end
 end
 return clients
end
function M.status()
	return fs.readfile(M.path .. '/hqos_clients') or ''
end
return M
