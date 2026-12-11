#!/usr/bin/env bash
# Install a single-node k3s cluster with our own Traefik (VPN/WAN entrypoints),
# and local-path storage. Run after the private network (VPN_IF) is up and
# after firewall-setup.sh.
#
#   sudo ./deploy/k8s/cluster/install-k3s.sh
#
# Then: cert-manager with a DNS-01 ClusterIssuer named letsencrypt (README, "TLS").
set -euo pipefail
[[ $EUID -eq 0 ]] || { echo "Run as root (sudo)." >&2; exit 1; }
[[ -f /etc/humanlayer/host.env ]] || {
	echo "Create /etc/humanlayer/host.env from deploy/k8s/cluster/host.env.example first." >&2
	exit 1
}
# shellcheck source=/dev/null
source /etc/humanlayer/host.env
here="$(cd "$(dirname "$0")" && pwd)"

K3S_VERSION="${K3S_VERSION:-v1.37.2+k3s1}"

# k3s uses 10.42.0.0/16 (pods) and 10.43.0.0/16 (services). VPN clients
# inside those ranges would be unreachable: the host routes them to pods.
python3 - "$VPN_IP" "${VPN_NETWORKS:-}" <<'PY'
import ipaddress, sys
k3s = [ipaddress.ip_network(n) for n in ("10.42.0.0/16", "10.43.0.0/16")]
nets = [sys.argv[1] + "/32"] + [n.strip() for n in sys.argv[2].split(",") if n.strip()]
for n in nets:
    net = ipaddress.ip_network(n, strict=False)
    for k in k3s:
        if net.subnet_of(k):
            sys.exit(f"{net} lies inside k3s range {k}. Pick other k3s ranges (--cluster-cidr/--service-cidr) first.")
        if net.overlaps(k):
            print(f"WARNING: {net} contains k3s range {k}. Fine as long as no VPN client has an address in {k}.", file=sys.stderr)
PY

# Let Traefik bind ${VPN_IP} even if ${VPN_IF} comes up after it does.
cat >/etc/sysctl.d/90-humanlayer.conf <<SYSCTL
net.ipv4.ip_nonlocal_bind = 1
SYSCTL
sysctl --system >/dev/null

# DNS for pods. CoreDNS forwards to the servers in --resolv-conf. Pin that to
# this host's normal upstream resolvers (not the private network's), so pods
# resolve the internet even when ${VPN_IF} is down; the private zones are
# forwarded to the DNS servers on ${VPN_IF} separately (coredns-custom below).
vpn_dns="$(resolvectl dns "$VPN_IF" 2>/dev/null | sed -E 's/^[^:]*:\s*//' || true)"
upstream="${K3S_UPSTREAM_DNS:-$(resolvectl dns 2>/dev/null | grep -v "(${VPN_IF})" | sed -E 's/^[^:]*:\s*//' |
	tr ' ' '\n' | grep -E '^[0-9]+(\.[0-9]+){3}$' | grep -v '^127\.' | sort -u | head -n3 | paste -sd' ' - || true)}"
[[ -n "$upstream" ]] || { echo "Could not find upstream DNS servers; set K3S_UPSTREAM_DNS in host.env." >&2; exit 1; }
for ns in $upstream; do echo "nameserver $ns"; done >/etc/humanlayer/k3s-resolv.conf
chmod 0644 /etc/humanlayer/k3s-resolv.conf
echo "Pods resolve through: $upstream"

# Container AppArmor profile, loaded before k3s so containerd uses it instead
# of generating its own (see cri-containerd.apparmor for why). It sits in
# /etc/apparmor.d, so apparmor.service loads it at every boot before k3s.
if [[ -d /sys/kernel/security/apparmor ]]; then
	install -m 0644 "$here/cri-containerd.apparmor" /etc/apparmor.d/cri-containerd.apparmor.d
	apparmor_parser -r /etc/apparmor.d/cri-containerd.apparmor.d
fi

if ! command -v k3s >/dev/null 2>&1; then
	echo "Installing k3s ${K3S_VERSION}..."
	# --disable traefik/servicelb: we run our own Traefik on the host network.
	# --tls-san: kubectl over the VPN (https://${VPN_IP}:6443).
	curl -sfL https://get.k3s.io | INSTALL_K3S_VERSION="${K3S_VERSION}" sh -s - \
		--disable traefik \
		--disable servicelb \
		--tls-san "${VPN_IP}" \
		--resolv-conf /etc/humanlayer/k3s-resolv.conf \
		--write-kubeconfig-mode 0600
else
	echo "k3s already installed: $(k3s --version | head -n1)"
fi

export KUBECONFIG=/etc/rancher/k3s/k3s.yaml
kubectl wait --for=condition=Ready node --all --timeout=180s

# Private zones (VPN_DNS_DOMAINS) -> the DNS servers configured on ${VPN_IF}.
# k3s' CoreDNS imports extra server blocks from the coredns-custom ConfigMap.
if [[ -n "${VPN_DNS_DOMAINS:-}" && -n "$vpn_dns" ]]; then
	zones=""
	for d in ${VPN_DNS_DOMAINS//,/ }; do zones+="${d#\~}:53 "; done
	kubectl apply -f - <<YAML
apiVersion: v1
kind: ConfigMap
metadata:
  name: coredns-custom
  namespace: kube-system
data:
  vpn-private-zones.server: |
    ${zones}{
        errors
        cache 30
        forward . ${vpn_dns}
    }
YAML
	# On a fresh install the node is Ready before k3s has deployed CoreDNS.
	for _ in $(seq 60); do
		kubectl -n kube-system get deploy/coredns >/dev/null 2>&1 && break
		sleep 2
	done
	kubectl -n kube-system rollout restart deploy/coredns
	echo "Pods resolve ${VPN_DNS_DOMAINS} through ${vpn_dns} (${VPN_IF})"
else
	echo "No split DNS on ${VPN_IF} (VPN_DNS_DOMAINS or DNS servers on ${VPN_IF} unset): pods won't resolve private zones."
fi

echo "Installing Traefik (vpn ${VPN_IP}, public ${WAN_IP})..."
export VPN_IP WAN_IP
# shellcheck disable=SC2016 # the variable list is for envsubst, not the shell
envsubst '${VPN_IP} ${WAN_IP}' <"$here/traefik.yaml.template" | kubectl apply -f -
kubectl -n traefik rollout status deploy/traefik --timeout=180s

cat <<MSG

Cluster ready. To use kubectl as your normal user:
  mkdir -p ~/.kube && sudo cp /etc/rancher/k3s/k3s.yaml ~/.kube/config && sudo chown "\$USER" ~/.kube/config
From a laptop on the VPN: copy that file and replace 127.0.0.1 with ${VPN_IP}.

Next: install cert-manager and a DNS-01 ClusterIssuer named letsencrypt
(see deploy/k8s/README.md, "TLS").
MSG
