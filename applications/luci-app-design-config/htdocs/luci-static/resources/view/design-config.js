'use strict';
'require form';
'require uci';
'require view';

return view.extend({
	load() {
		return uci.load('design');
	},

	render() {
		const m = new form.Map('design', _('Design Config'),
			_('Configure the Design theme appearance and mobile navigation shortcuts.'));
		const s = m.section(form.TypedSection, 'global', _('Theme configuration'));

		s.anonymous = true;
		s.addremove = false;

		let o = s.option(form.ListValue, 'mode', _('Theme mode'),
			_('Choose whether the theme follows your device appearance or uses a fixed color mode.'));
		o.value('normal', _('Follow System'));
		o.value('light', _('Force Light'));
		o.value('dark', _('Force Dark'));
		o.default = 'normal';
		o.rmempty = false;

		o = s.option(form.ListValue, 'navbar', _('Navigation bar setting'),
		_('Show or hide the fixed navigation bar at the bottom of the page.'));
		o.value('display', _('Display navigation bar'));
		o.value('close', _('Close navigation bar'));
		o.default = 'display';
		o.rmempty = false;

		o = s.option(form.RichListValue, 'navbar_proxy', _('Navigation bar proxy'),
		_('Select which installed proxy service appears in the navigation bar, or hide the proxy shortcut.'));
		for (const [name, label, icon] of [
			[ 'openclash', 'OpenClash', 'openclash.png' ],
			[ 'homeproxy', 'HomeProxy', 'homeproxy.svg' ],
			[ 'shadowsocksr', 'ShadowsocksR', 'ssr.png' ],
			[ 'nikki', 'Nikki', 'nikki.svg' ],
			[ 'passwall', 'PassWall', 'passwall.svg' ],
			[ 'passwall2', 'PassWall 2', 'passwall2.svg' ]
		]) {
			o.value(name, E('span', [
				E('img', {
					src: L.resource('../design/images/' + icon),
					alt: '', width: 20, height: 20,
					style: 'vertical-align: middle; margin-inline-end: .5em'
				}),
				label
			]));
		}
		o.value('hide', _('Hide'));
		o.default = 'shadowsocksr';
		o.rmempty = false;

		return m.render();
	}
});
