'use strict';
'require view';
'require form';
'require rpc';
'require poll';
'require validation';
'require tools.widgets as widgets';
'require network';

var getStatus = rpc.declare({ object: 'hqos', method: 'status', expect: { '': {} } });

var getHosts = rpc.declare({ object: 'luci-rpc', method: 'getHostHints', expect: { '': {} } });

var getRates = rpc.declare({ object: 'luci.client-rates', method: 'get', params: ['addresses'], expect: { '': {} } });

return view.extend({
	load: function() {
		return Promise.all([ getStatus(), getHosts(), network.getNetworks() ]);
	},
	render: function(data) {
		var status = data[0], hints = data[1], liveRoot, engineNode, engineHint;
		var nss = status.backend == 'nss-ppe', cap = status.capabilities || {};
		var qca = cap.backend == 'qca-ppe', interfaces = {};
		(data[2] || []).forEach(function(net) {
			var dev = net.getL3Device() || net.getDevice();
			if (dev) interfaces[net.getName()] = dev.getName();
		});
		function addresses(mac) {
			var host = hints[mac] || hints[mac.toLowerCase()] || {};
			return Array.from(new Set([].concat(host.ipaddrs || [], host.ip6addrs || []).map(function(ip) {
				ip = ip.replace(/\/\d+$/, '');
				var v4 = validation.parseIPv4(ip), v6 = validation.parseIPv6(ip);
				return v4 ? v4.join('.') : v6 ? v6.map(function(word) { return word.toString(16); }).join(':') : null;
			}).filter(Boolean)));
		}
		function liveValue(option, kind) {
			option.textvalue = function(section) {
				var mac = (this.map.data.get('hqos', section, 'mac') || '').toUpperCase();
				var limit = Number(this.cfgvalue(section) || 0);
				return E('span', { 'class': 'hqos-live', 'data-mac': mac, 'data-kind': kind, 'data-limit': String(limit) },
					'-/' + (limit || _('Unlimited')));
			};
		}
		function updateLive() {
			if (!liveRoot) return Promise.resolve();
			return getHosts().then(function(hosts) {
				hints = hosts;
				var cells = Array.from(liveRoot.querySelectorAll('.hqos-live'));
				var ips = Array.from(new Set(cells.flatMap(function(cell) { return addresses(cell.dataset.mac); })));
				return getRates(ips.slice(0, 1024)).then(function(rates) {
					cells.forEach(function(cell) {
						var mac = cell.dataset.mac, kind = cell.dataset.kind, current = null;
						if (kind == 'connections') current = rates.routed_connections && rates.routed_connections[mac];
						else {
							var ips = addresses(mac), sum = 0;
							var ready = ips.length && ips.every(function(ip) {
								var rate = (rates.rates || {})[ip];
								if (!rate || !rate.ready || (rate.mac && rate.mac != mac)) return false;
								sum += Number(rate[kind] || 0); return true;
							});
							if (ready) current = Math.round(sum * 8 / 1000);
						}
						cell.textContent = (current == null ? '-' : current) + '/' + (Number(cell.dataset.limit) || _('Unlimited'));
					});
				});
			}).catch(function() {
				liveRoot.querySelectorAll('.hqos-live').forEach(function(cell) {
					cell.textContent = '-/' + (Number(cell.dataset.limit) || _('Unlimited'));
				});
			});
		}
		poll.add(updateLive, 2);
		function updateEngine(state) {
			status = state;
			if (engineNode) {
				var idle = state.enabled && state.configured_clients === 0 && !state.running && !state.error;
				engineNode.textContent = state.running ? _('Running') : idle ? _('Enabled, waiting for client rules') : state.enabled === false ? _('Disabled') : _('Not running');
				engineNode.style.color = state.running ? '#28a745' : idle ? '#b7791f' : state.enabled === false ? '#666' : '#dc3545';
				engineHint.textContent = idle ? _('Add a client rule and save & apply to start limiting traffic. No rate queues or connection limits are active yet.') : '';
				if ((nss || qca) && state.error)
					engineHint.textContent = state.error;
				else if (nss && state.hardware_active) {
					var hw = state.hardware || {};
					engineHint.textContent = _('NSS + PPE · Active clients %d · PPE queues %d · Wi-Fi interfaces %d').format(
						Object.keys(hw.live || {}).length, (hw.queues || []).length || 0, (hw.wifi || []).length || 0);
				}
				engineHint.style.display = engineHint.textContent ? '' : 'none';
			}
		}
		poll.add(function() { return getStatus().then(updateEngine).catch(function() { updateEngine({running:false}); }); }, 5);

		var m = new form.Map('hqos', _('Client QoS'),
			nss ? _('Limit wired and Wi-Fi clients by MAC address using Qualcomm NSS and PPE. IPv4 and IPv6 share each direction limit. Rates are in kbps. Enter 0 for unlimited.')
			: _('Limit clients by MAC address with hardware queues or CPU shaping. CPU mode supports software Flow Offloading; disable hardware offloading. Unconfigured clients bypass CPU shaping. IPv4 and IPv6 share each direction limit. Rates are in kbps; 0 means unlimited.'));
		var s = m.section(form.NamedSection, 'global', 'hqos');
		var o = s.option(form.Flag, 'enabled', _('Enable'));
		o.rmempty = false;
		o = s.option(form.ListValue, 'backend', _('QoS backend'));
		var backend = o;
		function ppeLimits() {
			var value = backend.formvalue('global') || 'auto';
			return nss || (qca && (value == 'auto' || value == 'qca-ppe'));
		}
		o.value('auto', _('Automatic'));
		o.default = 'auto';
		if (nss) {
			o.value('nss-ppe', _('Qualcomm NSS + PPE'));
			o.cfgvalue = function(section) {
				return this.map.data.get('hqos', section, 'backend') == 'nss-ppe' ? 'nss-ppe' : 'auto';
			};
			o.description = _('Automatic mode keeps NSS acceleration. PPE queues handle Ethernet traffic and NSS shapes Wi-Fi downloads. Up to %d clients can be rate limited. The minimum nonzero rate is %d kbps.').format(cap.max_clients || 8, cap.min_rate || 64);
		}
		else {
			if (status.npu) {
				o.value('airoha-npu', _('Airoha NPU HQOS'));
				o.value('airoha-ppe', _('Airoha PPE / QDMA'));
			}
			o.value('mtk-ppe', _('MediaTek PPE / QDMA'));
			if (!status.npu)
				o.value('airoha-ppe', _('Airoha PPE / QDMA'));
			o.value('qca-ppe', _('Qualcomm PPE hardware queues'));
			o.value('cpu', _('CPU / Software Flow Offloading'));
			o.description = qca
				? _('PPE limits up to %d clients. IPv4 and IPv6 share each direction limit. The minimum nonzero rate is %d kbps.').format(cap.max_clients, cap.min_rate || 64)
				: status.npu
				? _('Automatic mode prefers Airoha NPU HQOS. It limits routed PPE flows for up to %d clients using %d directional queues. Port rate limits stay independent.').format(status.npu.max_clients, status.npu.queues)
				: _('Automatic prefers supported hardware, otherwise CPU.');
			if (qca && cap.ethernet_only)
				o.description += ' ' + _('On IPQ95xx, these queues limit Ethernet egress. Direct Switch Wi-Fi downloads bypass them.');
			o.description += ' ' + _('CPU mode shapes the selected interface and requires exclusive use of its IFB devices.');
			o = s.option(widgets.DeviceSelect, 'interface', _('QoS interface'));
			o.default = 'br-lan';
			o.noaliases = true;
			o.nocreate = true;
			o.filter = function(section, value) { return value != 'hqos-up' && value != 'hqos-down'; };
			o.cfgvalue = function(section) {
				var value = this.map.data.get('hqos', section, 'interface') || 'lan';
				return interfaces[value] || value;
			};
			o.rmempty = false;
			o.description = _('Defaults to br-lan (LAN). Upload is always traffic sent by the client; download is traffic received by the client, including when WAN is selected.');
		}
		o = s.option(form.DummyValue, '_engine', _('QoS engine status'));
		o.renderWidget = function() {
			engineNode = E('span', { 'class': 'hqos-engine-state', 'style': 'font-weight:bold' });
			engineHint = E('div', { 'class': 'description hqos-engine-hint' });
			updateEngine(status); return E('div', {}, [ engineNode, engineHint ]);
		};
		var global = s;
		s = m.section(form.GridSection, 'client', _('Client limits'));
		// Saving the modal reloads its parent. Keep edits to the global settings.
		s.handleModalSave = function(map, ev) {
			return global.parse().then(() => form.GridSection.prototype.handleModalSave.call(this, map, ev));
		};
		s.addremove = true;
		s.anonymous = true;
		s.sortable = true;
		s.nodescriptions = true;
		o = s.option(form.Flag, 'enabled', _('Enable'));
		o.default = '1';
		o.rmempty = false;
		s.option(form.Value, 'name', _('Name'));
		o = s.option(form.Value, 'mac', _('Client MAC address'));
		o.datatype = 'macaddr';
		o.rmempty = false;
		if (nss || qca) o.validate = function(section, value) {
			if (!ppeLimits()) return true;
			if ((parseInt(value, 16) & 1) || value == '00:00:00:00:00:00')
				return _('Enter a unicast MAC address.');
			if (this.section.formvalue(section, 'enabled') != '0' && this.map.data.sections('hqos', 'client').some(
				c => c['.name'] != section && c.enabled != '0' && (c.mac || '').toLowerCase() == value.toLowerCase()))
				return _('A rule for this MAC address is already enabled.');
			return true;
		};
		Object.keys(hints || {}).forEach(function(mac) {
			o.value(mac, hints[mac].name ? '%s (%s)'.format(mac, hints[mac].name) : mac);
		});
		[ ['upload', _('Upload (kbps)')], ['download', _('Download (kbps)')] ].forEach(function(item) {
			var r = s.option(form.Value, item[0], item[1]);
			r.datatype = 'range(0,%d)'.format(cap.max_rate || 10000000);
			if (nss || qca) r.validate = function(section, value) {
				if (!ppeLimits()) return true;
				if (Number(value) == 0 || this.section.formvalue(section, 'enabled') == '0')
					return true;
				if (Number(value) < (cap.min_rate || 64))
					return _('Minimum rate is %d kbps.').format(cap.min_rate || 64);
				var used = this.map.data.sections('hqos', 'client').filter(c =>
					c['.name'] != section && c.enabled != '0' && (+c.upload > 0 || +c.download > 0)).length;
				var max = cap.max_clients != null ? cap.max_clients : 8;
				return used < max || _('Up to %d clients can have rate limits.').format(max);
			};
			r.default = '0';
			r.rmempty = false;
			liveValue(r, item[0]);
		});
		o = s.option(form.Value, 'connections', _('Connection limit'), _('IPv4 and IPv6 share this limit; 0 means unlimited'));
		o.datatype = 'range(0,65535)';
		o.default = '0';
		o.rmempty = false;
		liveValue(o, 'connections');
		return m.render().then(function(node) { liveRoot = E('div', {}, [ node ]); updateLive(); return liveRoot; });
	}
});
