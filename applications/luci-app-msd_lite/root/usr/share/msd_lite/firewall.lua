local uci = require("uci").cursor()
local enabled, device = arg[1] == "1", arg[2]
if enabled and (not device:match("^[%w_.%-]+$") or #device > 15 or device == "lo") then
	os.exit(1)
end

assert(uci:load("firewall"))
-- Never commit another application's pending firewall edits.
if next(uci:changes("firewall") or {}) then os.exit(1) end

local changed = false
local function covers(r, proto)
	if r.src ~= "*" or r.device ~= device or r.target ~= "ACCEPT" or
		(r.direction or "in") ~= "in" or (r.enabled or "1") ~= "1" then return false end
	if r.family and r.family ~= "any" and not (proto == "igmp" and r.family == "ipv4") then
		return false
	end
	-- A port, address, time or other constraint makes this a different rule.
	local known = {name=true, src=true, device=true, direction=true, target=true,
		proto=true, family=true, enabled=true, log=true, comment=true}
	for k in pairs(r) do
		if k:sub(1, 1) ~= "." and not known[k] then return false end
	end
	local protocols = type(r.proto) == "table" and r.proto or {r.proto or "tcp udp"}
	for p in table.concat(protocols, " "):gmatch("%S+") do
		if p == proto or p == "all" then return true end
	end
	return false
end

for _, proto in ipairs({"igmp", "udp"}) do
	local id = "msd_lite_" .. proto
	local name = "MSD-Lite-" .. proto:upper()
	local rule = uci:get_all("firewall", id)
	local owned = rule and rule[".type"] == "rule" and rule.name == name
	local exists = false
	uci:foreach("firewall", "rule", function(r)
		if r[".name"] ~= id and covers(r, proto) then exists = true end
	end)
	local need = enabled and not exists
	if owned and (not need or not covers(rule, proto)) then
		assert(uci:delete("firewall", id))
		changed, rule = true, nil
	end
	if need and not rule then
		assert(uci:set("firewall", id, "rule"))
		for key, value in pairs({
			name = name, src = "*", device = device, direction = "in",
			family = proto == "igmp" and "ipv4" or "any",
			proto = proto, target = "ACCEPT"
		}) do
			assert(uci:set("firewall", id, key, value))
		end
		changed = true
	end
end

if changed then
	assert(uci:commit("firewall"))
	assert(os.execute("/etc/init.d/firewall reload") == 0)
end
