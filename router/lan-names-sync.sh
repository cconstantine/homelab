#!/bin/sh
# Give every DHCP reservation on the GL-MT3600BE router (192.168.8.1) a
# <name>.lan DNS record.
#
# GL.iNet firmware stores a reservation's hostname in the host section's
# `tag` option (rendered as dnsmasq `set:<name>`), which dnsmasq never puts
# in DNS. This copies the tag into `name` and sets `dns=1` so OpenWrt writes
# the record to /tmp/hosts/dhcp.* even when the client holds no lease.
# Reservations that already have a name are left alone.
#
# Install: /usr/bin/lan-names-sync, run every minute from /etc/crontabs/root:
#   * * * * * /usr/bin/lan-names-sync
# Keep across firmware upgrades: list /usr/bin/lan-names-sync in
# /etc/sysupgrade.conf (/etc/crontabs/ is kept by default).

changed=0
for s in $(uci -q show dhcp | sed -n 's/^dhcp\.\([^.=]*\)=host$/\1/p'); do
	[ -n "$(uci -q get "dhcp.$s.name")" ] && continue
	tag=$(uci -q get "dhcp.$s.tag")
	[ -n "$tag" ] || continue
	# First tag word, made into a valid DNS label.
	name=$(echo "${tag%% *}" | tr -c 'A-Za-z0-9-\n' '-' | sed 's/^-*//; s/-*$//')
	[ -n "$name" ] || continue
	uci set "dhcp.$s.name=$name"
	uci set "dhcp.$s.dns=1"
	logger -t lan-names-sync "reservation $s: name=$name"
	changed=1
done

if [ "$changed" = 1 ]; then
	uci commit dhcp
	/etc/init.d/dnsmasq reload
fi
