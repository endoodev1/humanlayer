#!/usr/bin/env bash
# Create overlays/<env>/env/secrets.env with generated values (Postgres password,
# Electric secret, daemon token key pair) and REPLACE_ME markers for the rest.
# Also creates a throwaway GitHub App key if you don't have a real one yet.
# Never overwrites an existing file.
#
#   ./deploy/k8s/scripts/init-secrets.sh <overlay-dir>
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OVERLAY="$(cd "${1:?Usage: init-secrets.sh <overlay-dir> (e.g. deploy/k8s/overlays/example)}" && pwd)"
ENV_DIR="$OVERLAY/env"
SECRETS="$ENV_DIR/secrets.env"
GITHUB_KEY="$ENV_DIR/github-app-private-key.pem"

umask 077

if [[ -e "$SECRETS" ]]; then
	echo "$SECRETS already exists; not touching it."
else
	tmp="$(mktemp -d)"
	trap 'rm -rf "$tmp"' EXIT

	pg_password="$(openssl rand -hex 24)"
	electric_secret="$(openssl rand -hex 32)"
	openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "$tmp/daemon.key" 2>/dev/null
	openssl pkey -in "$tmp/daemon.key" -pubout -out "$tmp/daemon.pub"
	daemon_private="$(base64 -w0 <"$tmp/daemon.key")"
	daemon_public="$(base64 -w0 <"$tmp/daemon.pub")"
	db_url="postgresql://postgres:${pg_password}@postgres:5432/humanlayer?sslmode=disable"

	sed \
		-e "s|^POSTGRES_PASSWORD=.*|POSTGRES_PASSWORD=${pg_password}|" \
		-e "s|^DATABASE_URL=.*|DATABASE_URL=${db_url}|" \
		-e "s|^READ_REPLICA_DATABASE_URL=.*|READ_REPLICA_DATABASE_URL=${db_url}|" \
		-e "s|^ELECTRIC_SECRET=.*|ELECTRIC_SECRET=${electric_secret}|" \
		-e "s|^RIPTIDE_DAEMON_TOKEN_PUBLIC_KEY=.*|RIPTIDE_DAEMON_TOKEN_PUBLIC_KEY=${daemon_public}|" \
		-e "s|^RIPTIDE_DAEMON_TOKEN_PRIVATE_KEY=.*|RIPTIDE_DAEMON_TOKEN_PRIVATE_KEY=${daemon_private}|" \
		-e '/^# Copy is created/d' \
		"$ENV_DIR/secrets.env.example" >"$SECRETS"
	echo "Wrote $SECRETS"
fi

if [[ -e "$GITHUB_KEY" ]]; then
	echo "$GITHUB_KEY already exists; not touching it."
else
	# The API imports this key at startup, so it must be a valid PKCS#8 RSA key.
	# Replace it with your GitHub App's key: GitHub hands out PKCS#1, convert with
	#   openssl pkcs8 -topk8 -nocrypt -in downloaded.pem -out github-app-private-key.pem
	openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "$GITHUB_KEY" 2>/dev/null
	echo "Wrote a placeholder $GITHUB_KEY (replace it with your GitHub App key)"
fi

echo
echo "Still to fill in:"
grep -n "REPLACE_ME" "$SECRETS" "$ENV_DIR/config.env" || echo "  nothing"
echo
echo "Back up secrets.env somewhere safe (password manager). Losing it means"
echo "losing the Postgres password and invalidating every daemon token."
