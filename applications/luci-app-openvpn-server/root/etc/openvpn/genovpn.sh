#!/bin/sh

set -e
umask 077

ddns="$(uci get openvpn.myvpn.ddns)"
port="$(uci get openvpn.myvpn.port)"
proto="$(uci get openvpn.myvpn.proto | sed 's/server/client/g')"
profile="$(mktemp /tmp/my.ovpn.XXXXXX)"
trap 'rm -f "$profile"' EXIT

{
	cat <<EOF_PROFILE
client
dev tun
proto $proto
remote $ddns $port
resolv-retry infinite
nobind
persist-key
persist-tun
verb 3
EOF_PROFILE
	echo '<ca>'
	cat /etc/openvpn/pki/ca.crt
	echo '</ca>'
	echo '<cert>'
	cat /etc/openvpn/pki/client1.crt
	echo '</cert>'
	echo '<key>'
	cat /etc/openvpn/pki/client1.key
	echo '</key>'

	addon=/etc/openvpn-addon.conf
	if [ "$(uci -q get openvpn.myvpn.allow_compression)" = no ] &&
	   [ "$(uci -q get openvpn.myvpn.data_ciphers)" = 'AES-256-GCM AES-128-GCM' ] &&
	   /etc/openvpn/has-zx-dco.sh; then
		echo 'allow-compression no'
		echo 'data-ciphers AES-256-GCM:AES-128-GCM'
		# Keep unrelated custom client options and leave the source file intact.
		if [ -f "$addon" ]; then
			sed -E '/^[[:space:]]*(--)?(comp-lzo|compress|allow-compression|data-ciphers|data-ciphers-fallback|fragment)([[:space:]]|$)/d' "$addon"
		fi
	elif [ -f "$addon" ]; then
		cat "$addon"
	fi
} > "$profile"

mv -f "$profile" /tmp/my.ovpn
