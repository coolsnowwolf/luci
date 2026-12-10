/* Exercise the actual rendered view's write handlers with a minimal form/UCI. */
'use strict';
const assert = require('assert');
const fs = require('fs');
const path = require('path');
const source = fs.readFileSync(path.join(__dirname, '../htdocs/luci-static/resources/view/network/switch.js'), 'utf8');
String.prototype.format = function(...args) {
	let n = 0;
	return this.replace(/%[sdu]/g, () => String(args[n++]));
};

function render(ports, initialPorts, ifname) {
	const data = {
		switch0: { '.name': 'switch0', '.type': 'switch' },
		vlan: { '.name': 'vlan', '.type': 'switch_vlan', device: 'switch0', vlan: '1', vid: '1', ports: initialPorts },
		lan: { '.name': 'lan', '.type': 'interface', ifname }
	};
	const uci = {
		get: (config, sid, key) => data[sid][key],
		set: (config, sid, key, value) => { data[sid][key] = value; },
		sections: (config, type) => Object.values(data).filter(s => s['.type'] === type)
	};
	class Value {
		constructor(section, option, title) { Object.assign(this, { section, option, title }); }
		value() {}
		depends() {}
		cfgvalue(sid) { return uci.get('network', sid, this.option); }
		formvalue(sid) { return this.selected === undefined ? this.cfgvalue(sid) : this.selected; }
		write(sid, value) { uci.set('network', sid, this.option, value); }
	}
	class Section {
		constructor(map, type) { Object.assign(this, { map, type, children: [] }); }
		option(Kind, ...args) { const o = new Kind(this, ...args); this.children.push(o); return o; }
		cfgsections() { return ['vlan']; }
	}
	class FormMap {
		constructor() { this.children = []; }
		section(Kind, type) { const s = new Kind(this, type); this.children.push(s); return s; }
		render() { return this; }
	}
	const form = { Map: FormMap, NamedSection: Section, TableSection: Section, Value, Flag: Value, ListValue: Value };
	const L = { toArray: v => Array.isArray(v) ? v : String(v || '').split(/\s+/).filter(Boolean), resource: s => s, bind: (fn, ctx, ...args) => fn.bind(ctx, ...args) };
	const deps = {
		view: { extend: v => v }, dom: { content() {} }, poll: { add() {} },
		ui: { addNotification() {} }, rpc: { declare: () => () => Promise.resolve({}) },
		uci, form, network: {}, L, _: s => s, E: () => ({})
	};
	const view = new Function(...Object.keys(deps), source)(...Object.values(deps));
	const original = JSON.stringify(ports);
	const map = view.render({ switch0: { ports, features: { vid_option: 'vid', min_vid: 1 } } });
	assert.equal(JSON.stringify(ports), original, 'render must not mutate cached topology');
	const section = map.children.find(s => s.type === 'switch_vlan');
	const vid = section.children.find(o => o.option === 'vid');
	return { data, vid };
}

// Shared CPU port appears twice in board.json, with LAN/WAN GMAC associations.
const shared = [
	{ num: 5, label: 'WAN' }, { num: 0, label: 'CPU LAN', device: 'eth1', need_tag: true },
	{ num: 2, label: 'LAN2' }, { num: 0, label: 'CPU WAN', device: 'eth0', need_tag: true },
	{ num: 1, label: 'LAN1' }
];
let t = render(shared, '0t 1 2', 'eth1');
assert.deepEqual(t.vid.port_opts.map(o => o.option), ['0', '1', '2', '5']);
assert.equal(t.vid.port_opts[0].portspec.device, undefined);
assert.equal(t.vid.port_opts[0].portspec.need_tag, true);
t.vid.write('vlan', '1');
assert.equal(t.data.vlan.ports, '0t 1 2');
assert.equal(t.data.lan.ifname, 'eth1');
t.vid.write('vlan', '20');
assert.equal(t.data.vlan.ports, '0t 1 2');
assert.equal(t.data.lan.ifname, 'eth1', 'shared CPU port cannot select one GMAC for automatic renaming');

// Unsorted topology used to associate the CPU migration with a different port.
t = render([{ num: 10, device: 'eth0', label: 'CPU' }, { num: 2, label: 'LAN' }], '10t 2', 'eth0.1');
assert.deepEqual(t.vid.port_opts.map(o => o.option), ['2', '10']);
t.vid.write('vlan', '3');
assert.equal(t.data.lan.ifname, 'eth0.3');
assert.equal(t.data.vlan.ports, '2 10t');
t.vid.port_opts.find(o => o.option === '10').selected = 'u';
t.vid.write('vlan', '3');
assert.equal(t.data.lan.ifname, 'eth0');
assert.equal(t.data.vlan.ports, '2 10');
console.log('PASS: shared CPU deduplication, save/apply stability, numeric sorting, single-GMAC migration');
