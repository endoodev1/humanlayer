#!/usr/bin/env bash
# Apply everything, run migrations, wait for rollouts.
#
#   ./deploy/k8s/scripts/deploy.sh <overlay-dir>
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OVERLAY="$(cd "${1:?Usage: deploy.sh <overlay-dir> (e.g. deploy/k8s/overlays/example)}" && pwd)"
NS=humanlayer
export KUBECONFIG="${KUBECONFIG:-$HOME/.kube/config}"

missing=$(grep -l "REPLACE_ME" "$OVERLAY/env/config.env" "$OVERLAY/env/secrets.env" 2>/dev/null || true)
if [[ -n "$missing" ]]; then
	echo "Fill in every REPLACE_ME first:" >&2
	# shellcheck disable=SC2086 # intentional: several files
	grep -n "REPLACE_ME" $missing >&2
	exit 1
fi
for f in "$OVERLAY/env/secrets.env" "$OVERLAY/env/github-app-private-key.pem" "$OVERLAY/images/kustomization.yaml"; do
	[[ -f "$f" ]] || { echo "Missing $f (run init-secrets.sh / build-images.sh)" >&2; exit 1; }
done

# A StatefulSet never replaces a pod that is stuck unhealthy on an old revision
# (e.g. after a bad config): it waits for it to become Ready first. Each of ours
# has one pod, so replace it when it's on an old revision and not Ready.
heal_statefulset() {
	local sts="$1" pod="$1-0" want have ready
	want="$(kubectl -n "$NS" get statefulset "$sts" -o jsonpath='{.status.updateRevision}')"
	have="$(kubectl -n "$NS" get pod "$pod" -o jsonpath='{.metadata.labels.controller-revision-hash}' 2>/dev/null || true)"
	ready="$(kubectl -n "$NS" get pod "$pod" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)"
	if [[ -n "$have" && "$have" != "$want" && "$ready" != "True" ]]; then
		echo "$pod is unhealthy on an old revision; replacing it"
		kubectl -n "$NS" delete pod "$pod" --wait=true
	fi
}

echo "==> Applying workloads"
kubectl apply -k "$OVERLAY/app"
sleep 5
for sts in postgres redis electric durable-streams; do heal_statefulset "$sts"; done

echo "==> Waiting for Postgres"
kubectl -n "$NS" rollout status statefulset/postgres --timeout=300s

echo "==> Running migrations"
kubectl -n "$NS" delete job riptide-migrate --ignore-not-found --wait=true
kubectl apply -k "$OVERLAY/migrate"
if ! kubectl -n "$NS" wait --for=condition=complete job/riptide-migrate --timeout=900s; then
	kubectl -n "$NS" logs job/riptide-migrate --tail=100 || true
	exit 1
fi
kubectl -n "$NS" logs job/riptide-migrate --tail=20

echo "==> Waiting for rollouts"
for w in statefulset/redis statefulset/electric statefulset/durable-streams \
	deployment/riptide-api deployment/riptide-electric-proxy deployment/riptide-ui deployment/riptide-cloud; do
	kubectl -n "$NS" rollout status "$w" --timeout=600s
done

kubectl -n "$NS" get pods,ingress
kubectl -n "$NS" get certificate 2>/dev/null || true
