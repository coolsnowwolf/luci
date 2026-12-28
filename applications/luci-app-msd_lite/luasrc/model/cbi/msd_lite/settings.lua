local sys = require "luci.sys"

m = Map("msd_lite", "RTP/UDP/RTSP IPTV Server", translate("Multi Stream daemon (msd) / rtp2httpd for IPTV streaming on the network via HTTP"))

m:section(SimpleSection).template  = "msd_lite/msdlite_status"

s = m:section(TypedSection, "msd_lite")
s.addremove = false
s.anonymous = true

enable=s:option(Flag, "enable", translate("Enabled"))
enable.rmempty = false

type=s:option(ListValue, "type", translate("Program Select"))
type:value("0", translate("MSD Lite"))
type:value("1", translate("rtp2httpd"))
type.default = "0"

port=s:option(Value, "port", translate("Port"))
port.datatype = "port"
port.default = "7088"
port.rmempty = false

source=s:option(Value, "source", translate("Source Interface VLAN"))
source.datatype = "network"
source.default = "eth0.85"
source.rmempty = false
for _, e in ipairs(sys.net.devices()) do
	if e ~= "lo" then source:value(e) end
end

threads=s:option(Value, "threads", translate("Max CPU threads"))
threads.default = "0"
threads.rmempty = false
threads:value("0", translate("Auto Threads"))
threads:value("1")
threads:value("2")
threads:value("3")
threads:value("4")
threads.description = translate("0 = auto")

buffer=s:option(Value, "buffer", translate("Buffer Size"))
buffer.default = "16384"
buffer.rmempty = false

rejointime=s:option(Value, "rejointime", translate("IGMP Rejoin Time"))
rejointime.default = "0"
rejointime.rmempty = true
rejointime.datatype = "uinteger"
rejointime.description = translate("0 = off")

local fcc_enabled = s:option(Flag, "fcc_enabled", translate("Enable FCC"),
	translate("Enable carrier-grade FCC (Fast Channel Change) for fast channel switching"))
fcc_enabled:depends("type", "1")
fcc_enabled.rmempty = false
function fcc_enabled.cfgvalue(self, section)
	local enabled = self.map:get(section, self.option)
	if enabled then
		return enabled
	end
	for _, name in ipairs({ "fcc_server", "fcc_interface" }) do
		if (self.map:get(section, name) or "") ~= "" then
			return self.enabled
		end
	end
	return self.disabled
end
function fcc_enabled.remove()
	-- Keep the saved choice when the selected program hides the checkbox.
	return false
end

local function remove_fcc_setting(self, section)
	if type:formvalue(section) == "1" and fcc_enabled:formvalue(section) then
		return AbstractValue.remove(self, section)
	end
end

local fcc_server = s:option(Value, "fcc_server", translate("FCC server"),
	translate("IPv4 address and UDP port for fast channel change in the rtp2httpd playlist. Leave empty to use only per-channel FCC settings."))
fcc_server:depends({ type = "1", fcc_enabled = "1" })
fcc_server.remove = remove_fcc_setting
fcc_server.placeholder = "183.59.156.166:8027"
fcc_server.datatype = "ip4addrport"
function fcc_server.validate(self, value)
	local address, port = value:match("^([%d.]+):(%d+)$")
	if address and tonumber(port) > 0 and require("luci.cbi.datatypes").ip4addrport(value) then
		return value
	end
	return nil, translate("Enter an IPv4 address and a port from 1 to 65535.")
end

local fcc_type = s:option(ListValue, "fcc_type", translate("FCC protocol"))
fcc_type:depends({ type = "1", fcc_enabled = "1" })
fcc_type.remove = remove_fcc_setting
fcc_type:value("", translate("Automatic by server port"))
fcc_type:value("telecom", translate("Telecom / ZTE / FiberHome"))
fcc_type:value("huawei", translate("Huawei"))
fcc_type.default = ""
fcc_type.rmempty = true

local fcc_interface = s:option(Value, "fcc_interface", translate("FCC upstream interface"),
	translate("Leave empty to use the upstream interface above."))
fcc_interface:depends({ type = "1", fcc_enabled = "1" })
fcc_interface.remove = remove_fcc_setting
fcc_interface.datatype = "network"
for _, e in ipairs(sys.net.devices()) do
	if e ~= "lo" then fcc_interface:value(e) end
end

return m
