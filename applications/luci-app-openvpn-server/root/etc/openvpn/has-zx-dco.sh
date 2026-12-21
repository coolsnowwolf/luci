#!/bin/sh

# Require both the ZTE Crypto API driver and a usable OpenVPN DCO backend.
grep -q '^driver[[:space:]]*:[[:space:]]*gcm-aes-zx279133$' /proc/crypto 2>/dev/null &&
	/usr/sbin/openvpn --version 2>/dev/null | grep -q '^DCO version: [0-9]'
