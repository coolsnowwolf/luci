'use strict';
'require baseclass';
'require rpc';
'require ui';

var get = rpc.declare({ object: 'hqos', method: 'get', params: ['mac'], expect: { '': {} } });
var set = rpc.declare({ object: 'hqos', method: 'set', params: ['mac', 'name', 'upload', 'download', 'connections'], expect: { '': {} } });

return baseclass.extend({
	renderAction: function(client) {
		return E('button', {
			'type': 'button', 'class': 'cbi-button cbi-button-apply',
			'disabled': !client.macaddr || !L.hasViewPermission() || null,
			'click': ui.createHandlerFn(this, 'open', client)
		}, _('Set limits'));
	},

	open: function(client) {
		return get(client.macaddr).then(function(config) {
			if (config.error) throw new Error(config.error);
			var fields = {};
			var rows = [
				E('p', {}, (client.hostname || config.name || '') + ' · ' + client.macaddr),
				E('p', {}, _('0 means unlimited. Rates are in kbps and shared by all IPv4 and IPv6 connections of this MAC. Hardware backends may round rates. Connection limits reject new routed connections and preserve existing connections.'))
			];
			[ ['download', _('Download (kbps)')], ['upload', _('Upload (kbps)')], ['connections', _('Concurrent connections')] ].forEach(function(item) {
				var value = Number(config[item[0]]) || 0;
				fields[item[0]] = E('input', { 'class': 'cbi-input-text', 'type': 'number', 'min': '0',
					'step': '1', 'value': value });
				rows.push(E('div', { 'class': 'cbi-value' }, [E('label', { 'class': 'cbi-value-title' }, item[1]), E('div', { 'class': 'cbi-value-field' }, fields[item[0]])]));
			});
			var error = E('p', { 'class': 'alert-message warning', 'style': 'display:none' });
			rows.push(error);
			var save = E('button', { 'type': 'button', 'class': 'cbi-button cbi-button-positive', 'click': function() {
				var values = {};
				for (var key in fields) {
					var number = Number(fields[key].value);
					if (fields[key].value.trim() === '' || !Number.isInteger(number) || number < 0 || (key == 'connections' && number > 65535)) {
						error.textContent = _('Enter valid non-negative limits.'); error.style.display = ''; return;
					}
					values[key] = number;
				}
				save.disabled = true;
				return set(client.macaddr, client.hostname || config.name || '', values.upload, values.download, values.connections).then(function(result) {
					if (result.error) throw new Error(result.error);
					ui.hideModal();
					ui.addNotification(null, E('p', {}, _('Client limits saved and applied.')), 'info');
				}).catch(function(err) {
					error.textContent = err.message; error.style.display = '';
				}).finally(function() { save.disabled = false; });
			} }, _('Save & Apply'));
			rows.push(E('div', { 'class': 'right' }, [E('button', { 'type': 'button', 'class': 'cbi-button', 'click': ui.hideModal }, _('Cancel')), ' ', save]));
			ui.showModal(_('Client rate limit'), rows);
		}).catch(function(err) { ui.addNotification(null, E('p', {}, err.message), 'error'); });
	}
});
