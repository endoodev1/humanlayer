#!/usr/bin/env bash
# Install the host firewall (hostfw.nft.template) as a systemd service.
# Applies it with a 60-second safety window: if you don't confirm, it is
# removed again, so a mistake can't lock you out of SSH.
#
#   sudo ./deploy/k8s/cluster/firewall-setup.sh
set -euo pipefail
[[ $EUID -eq 0 ]] || { echo "Run as root (sudo)." >&2; exit 1; }
[[ -f /etc/humanlayer/host.env ]] || {
	echo "Create /etc/humanlayer/host.env from deploy/k8s/cluster/host.env.example first." >&2
	exit 1
}
# shellcheck source=/dev/null
source /etc/humanlayer/host.env
here="$(cd "$(dirname "$0")" && pwd)"

if command -v ufw >/dev/null && ufw status | grep -q "Status: active"; then
	echo "ufw is active. Disable it first (ufw disable): it conflicts with these rules." >&2
	exit 1
fi
apt-get install -y nftables gettext-base

if [[ "${PUBLIC_WEBHOOKS:-false}" == "true" ]]; then
	PUBLIC_WEBHOOKS_RULE="iifname \"${WAN_IF}\" ip daddr ${WAN_IP} tcp dport 443 accept"
else
	PUBLIC_WEBHOOKS_RULE="# public webhooks disabled (PUBLIC_WEBHOOKS=false)"
fi
export WAN_IF VPN_IF WAN_IP PUBLIC_WEBHOOKS_RULE

rendered="$(mktemp)"
# shellcheck disable=SC2016 # the variable list is for envsubst, not the shell
envsubst '${WAN_IF} ${VPN_IF} ${WAN_IP} ${PUBLIC_WEBHOOKS_RULE}' \
	<"$here/hostfw.nft.template" >"$rendered"
nft -c -f "$rendered"

nft -f "$rendered"
echo "Firewall applied. Open a NEW ssh session to check you can still log in."
if ! read -r -t 60 -p "Type 'yes' within 60s to keep it: " answer || [[ "$answer" != "yes" ]]; then
	nft delete table inet hostfw
	echo
	echo "Not confirmed: firewall removed."
	exit 1
fi

install -m 0644 "$rendered" /etc/hostfw.nft
rm -f "$rendered"
cat >/etc/systemd/system/hostfw.service <<'UNIT'
[Unit]
Description=HumanLayer host firewall (nftables table inet hostfw)
Wants=network-pre.target
Before=network-pre.target k3s.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/sbin/nft -f /etc/hostfw.nft
ExecStop=/usr/sbin/nft delete table inet hostfw

[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
systemctl enable hostfw.service
# Ubuntu's nftables.service loads /etc/nftables.conf, which starts with
# "flush ruleset" and would wipe the k3s and Docker rules. Keep it off.
systemctl disable --now nftables.service 2>/dev/null || true
echo "Firewall kept and enabled at boot (hostfw.service)."
