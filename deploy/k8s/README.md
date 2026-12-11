# Self-host HumanLayer on a single-node Kubernetes cluster

This folder deploys the HumanLayer web apps (API, sync, web UI, admin UI) to one Ubuntu server running k3s. The server is a member of a **private network** you already run (a WireGuard or Tailscale VPN, or a private VPC interface) and has an address on it (`VPN_IP`, e.g. `10.8.0.20`). **Everything is reachable only over that private network**, except SSH and the webhook path that GitHub, WorkOS, Stripe and Resend push to. It replaces the AWS/Pulumi setup in `.claude/skills/self-host-humanlayer/references`, which is the source of every setting here.

The examples use the domain `hl.example.com` (`overlays/example`). Copy that overlay for your own environment, ideally into a separate private repository (see [Your own overlay](#your-own-overlay)).

| Hostname                     | Reachable from       | Service                                                                      |
| ---------------------------- | -------------------- | ---------------------------------------------------------------------------- |
| `app.hl.example.com`         | private network      | riptide-ui (main web app)                                                    |
| `cloud.hl.example.com`       | private network      | riptide-cloud (admin, install pages)                                         |
| `riptide-api.hl.example.com` | private network      | riptide-api                                                                  |
| `sync.hl.example.com`        | private network      | riptide-electric-proxy (Electric + durable streams for browsers and daemons) |
| `hooks.hl.example.com`       | internet             | riptide-api, **only `/webhooks/*`** (every route verifies a signature)       |
| SSH (port 22)                | internet and private | host                                                                         |
| kubectl (`VPN_IP:6443`)      | private network      | k3s API server                                                               |

```mermaid
graph LR
  subgraph internet
    saas[GitHub / WorkOS / Stripe / Resend]
    admin[Admin SSH]
  end
  subgraph vpn[Your private network]
    browser[Browser / daemon]
  end
  browser -->|"VPN_IP:443"| traefik[Traefik, host network]
  saas -->|"WAN_IP:443, /webhooks/* only"| traefik
  admin -->|":22"| host[(host)]
  traefik --> ui[riptide-ui] & cloud[riptide-cloud] & api[riptide-api] & proxy[electric-proxy]
  browser --> s3[(S3 bucket, presigned URLs)]
  api --> pg[(postgres)] & redis[(redis)] & ds[durable-streams] & s3
  proxy --> electric[electric] & ds & pg
  electric --> pg
```

## How the private/public split works

Three layers, so one mistake doesn't expose anything:

1. **Traefik listens on specific addresses.** It runs on the host network (k3s' bundled Traefik and ServiceLB are off) with three listeners: `VPN_IP:80` (redirect), `VPN_IP:443` (default for every Ingress) and `WAN_IP:443`. Only the Ingress annotated `public-https` (`overlays/<env>/app/public-webhooks.yaml`) is served on the WAN listener, and it only routes `/webhooks/`. Nothing listens on the WAN port 80.
2. **Host firewall** (`cluster/hostfw.nft.template`, its own nftables table), optionally plus your provider's network firewall. From the internet: SSH and 443 to `WAN_IP`. Everything else only over `VPN_IF`.
3. **TLS without public HTTP.** Let's Encrypt validates via DNS-01: cert-manager writes a TXT record into your **public** DNS zone. The web hostnames themselves exist only in a **private** DNS zone that clients on your private network resolve.

Every person using the web app, and every machine running a HumanLayer daemon, must be on the private network. The S3 bucket stays on its public endpoint: browsers and daemons use presigned URLs to reach it directly.

## Layout

| Path                        | What it is                                                                                                                 |
| --------------------------- | -------------------------------------------------------------------------------------------------------------------------- |
| `cluster/host.env.example`  | Host settings (WAN and private interface/IP, private DNS zones), copied to `/etc/humanlayer/host.env`                      |
| `cluster/firewall-setup.sh` | Installs the host firewall, with a 60-second "keep it?" safety window                                                      |
| `cluster/install-k3s.sh`    | Installs k3s and our Traefik (`traefik.yaml.template`)                                                                     |
| `base/`                     | Workloads: postgres, redis, electric, durable-streams, riptide-api, riptide-electric-proxy, the two web apps, the CronJobs |
| `migrate/`                  | The migrate Job (kept apart because Jobs are immutable)                                                                    |
| `images/`                   | Dockerfiles for the web apps (nginx) and the jobs image                                                                    |
| `overlays/example/env/`     | `config.env` (committed) and `secrets.env` + GitHub key (gitignored)                                                       |
| `overlays/example/images/`  | Image tags, written by `build-images.sh` (gitignored)                                                                      |
| `overlays/example/app/`     | Ingresses, certificate and the full app, applied by `deploy.sh`                                                            |
| `scripts/`                  | `init-secrets.sh`, `build-images.sh`, `deploy.sh`; each takes the overlay directory as its argument                        |

## Why k3s and not minikube

Minikube works for this, but it is built for a laptop. It runs the cluster inside a Docker container or VM, so binding to the private and WAN addresses needs extra forwarding, the cluster doesn't come back on its own after a reboot, and its data lives inside the minikube node. k3s is a single binary that runs as a systemd service, its pods can use the host network directly, and its default storage keeps PVCs in plain host directories. The manifests are plain Kubernetes, so they also run on minikube if you need it.

## Server

- **Ubuntu 26.04 LTS** (24.04 works too).
- 8 vCPU, 16 GB RAM and 200 GB disk are comfortable. The riptide-ui image build alone uses up to 8 GB of RAM.
- Inbound from the internet: TCP 22 and TCP 443 only. The host firewall in step 2 enforces this. If your provider also has a network firewall, allow inbound TCP 22 and 443 there.
- Docker with buildx, to build the images on the server. Docker CE publishes packages for 26.04 (`resolute`); see docs.docker.com/engine/install/ubuntu.
- A clone of this repo on the server.
- Keep a rescue system or out-of-band console at hand while you set up the firewall, in case SSH breaks.

Ubuntu 26.04 replaces GNU coreutils with the Rust rewrite (uutils) and `sudo` with `sudo-rs`. The scripts here have been run on 26.04 and work with both.

**SSH hardening** (recommended, since SSH stays on the internet): key-only login (`PasswordAuthentication no`, `PermitRootLogin prohibit-password` in `/etc/ssh/sshd_config.d/`), and optionally `fail2ban` or `sshguard`.

## 1. Private network and host settings

Connect the server to your private network first (e.g. as a WireGuard or Tailscale client). These scripts don't set that up. Then:

```bash
sudo mkdir -p /etc/humanlayer
sudo cp deploy/k8s/cluster/host.env.example /etc/humanlayer/host.env
sudoedit /etc/humanlayer/host.env          # WAN_IF, WAN_IP, VPN_IF, VPN_IP, VPN_NETWORKS, VPN_DNS_DOMAINS
```

`WAN_IP` is the IPv4 address on the server's internet interface (`ip -4 -br addr`). `VPN_IP` is the server's address on `VPN_IF`.

**Split DNS.** If your private DNS zone (e.g. `hl.example.com`) is served by DNS servers reachable over `VPN_IF`, configure them on that interface for those domains only (e.g. `resolvectl dns <VPN_IF> <servers>` and `resolvectl domain <VPN_IF> ~hl.example.com`, `resolvectl default-route <VPN_IF> false`). Every other name keeps going to the host's normal resolvers, so the server, k3s, image pulls, Let's Encrypt and WorkOS logins keep working when the private network is down. List the same zones in `VPN_DNS_DOMAINS`: `install-k3s.sh` forwards them for pods too.

## 2. Firewall

```bash
sudo ./deploy/k8s/cluster/firewall-setup.sh
```

It applies the rules, then asks you to type `yes` within 60 seconds. **Before you answer, open a new SSH session** to confirm you still get in. If you don't confirm, it removes the rules again. Once kept, `hostfw.service` loads them at boot. Don't enable `ufw` or Ubuntu's `nftables.service` alongside it: `nftables.service` starts with `flush ruleset`, which wipes the rules k3s and Docker manage.

## 3. Install the cluster

```bash
sudo ./deploy/k8s/cluster/install-k3s.sh
mkdir -p ~/.kube && sudo cp /etc/rancher/k3s/k3s.yaml ~/.kube/config && sudo chown "$USER" ~/.kube/config
```

It pins the pods' upstream DNS to the host's normal resolvers, and forwards `VPN_DNS_DOMAINS` to the DNS servers configured on `VPN_IF` (`coredns-custom` ConfigMap). To use kubectl from your laptop, copy that file over the private network and replace `127.0.0.1` with `VPN_IP`.

## 4. TLS

The overlay's `app/certificate.yaml` asks for a wildcard certificate from a cert-manager **ClusterIssuer named `letsencrypt`**. Install cert-manager (`helm install cert-manager jetstack/cert-manager --namespace cert-manager --create-namespace --set crds.enabled=true`) and create that issuer with a **DNS-01** solver for your DNS provider (cert-manager supports several directly, others through webhooks). HTTP-01 doesn't work: the app hostnames aren't reachable from the internet.

If the private zone has the same name as the certificate's domain, cert-manager may look up the challenge in the private zone. Then run it with `--dns01-recursive-nameservers-only` and public resolvers (Helm values `extraArgs: ["--dns01-recursive-nameservers-only", "--dns01-recursive-nameservers=9.9.9.9:53,1.1.1.1:53"]`).

## 5. DNS records and the certificate

**One wildcard certificate** (`overlays/<env>/app/certificate.yaml`) covers all five hostnames:

- It is issued for `*.hl.example.com` only, through **one** DNS-01 challenge: TXT `_acme-challenge.hl.example.com`.
- The TXT record exists only while a challenge runs. cert-manager creates it, Let's Encrypt checks it, and cert-manager deletes it. Renewals happen about every 60 days.
- Certificate Transparency logs are public and permanent. They only show `*.hl.example.com`, not the app/cloud/riptide-api/sync names that live in the private zone.
- Don't add the bare `hl.example.com` to the certificate. It would need a second value on the same TXT name, which some DNS-01 webhooks can't handle.

**Public zone** (`example.com`):

| Record                           | Type | Value                                                  |
| -------------------------------- | ---- | ------------------------------------------------------ |
| `hooks.hl.example.com`           | A    | the server's public IP (`WAN_IP`)                      |
| `_acme-challenge.hl.example.com` | TXT  | created and removed by cert-manager, don't add by hand |

**Private zone** `hl.example.com`, resolvable by clients on your private network and by this host over `VPN_IF`:

| Record                                | Type | Value                                                                          |
| ------------------------------------- | ---- | ------------------------------------------------------------------------------ |
| `app`, `cloud`, `riptide-api`, `sync` | A    | `VPN_IP`                                                                       |
| `hooks`                               | A    | the server's public IP; optional, so `hooks` also resolves for private clients |

Don't put the four app names in the public zone: outside the private network they then don't exist.

## 6. Outside accounts

Collect these values. They go into `overlays/<env>/env/config.env` (non-secret) and `secrets.env` (secret). Browser redirect URLs (OAuth callbacks) use the private hostnames. **Webhook URLs use `hooks.`**, because those services call in from the internet.

**WorkOS (required: all login goes through it).**

1. Create an environment, then copy the client ID to `WORKOS_CLIENT_ID` and the API key to `WORKOS_API_KEY`.
2. Add these redirect URIs: `https://app.hl.example.com`, `https://app.hl.example.com/auth/callback` and `https://cloud.hl.example.com/auth/callback`.
3. Allow the origins `https://app.hl.example.com` and `https://cloud.hl.example.com` (CORS).
4. Add a webhook to `https://hooks.hl.example.com/webhooks/workos` with the event `organization_membership.created`, then copy its signing secret to `WORKOS_WEBHOOK_SECRET`. It keeps memberships and seats in sync.
5. Set the **JWT template** (Authentication → Sessions → JWT Template) so access tokens carry HumanLayer's own organization ID, which the API writes into each WorkOS organization's metadata when the organization is created:
    ```
    {
      "internal_org_id": {{ organization.metadata.internal_org_id }}
    }
    ```
    Without it you can create organizations but never enter one: the API answers `ORGANIZATION_REQUIRED` and the sync proxy returns 401 (`JWTMissingInternalOrgIdError` in its logs).
6. The API and proxy fetch WorkOS signing keys at runtime (outbound internet). The sync proxy won't serve anything until that works.

**Stripe, test mode (required, even without billing).** Creating an organization calls Stripe: it creates a customer and a $0 "Starter" subscription. `IS_BILLING_ENFORCEMENT_ENABLED=false` only turns off the billing gates. A Stripe account in test mode is free and needs no business verification.

1. Copy the test secret key (`sk_test_...`) to `STRIPE_SECRET_KEY`.
2. Create a product "Starter" with a recurring monthly price of 0 per unit (licensed). Copy its price ID to `STRIPE_PRICE_STARTER`.
3. Create a product "Pro" with any recurring monthly price. Copy its price ID to `STRIPE_PRICE_PRO`.
4. Add a webhook endpoint `https://hooks.hl.example.com/webhooks/stripe` with the `customer.subscription.*`, `invoice.*` and `checkout.session.completed` events. Copy its signing secret to `STRIPE_WEBHOOK_SECRET`.

**Resend (required: the API won't start without it).**

1. Create an API key (`RESEND_API_KEY`) and verify a sending domain, for example `mail.example.com`. Set `RESEND_FROM_EMAIL`, for example `noreply@mail.example.com`.
2. Create a segment for product users and copy its ID to `RESEND_PRODUCT_USERS_SEGMENT_ID`.
3. Add a webhook to `https://hooks.hl.example.com/webhooks/resend` and copy its signing secret to `RESEND_WEBHOOK_SECRET`.

**GitHub App (repo access; its webhooks drive PR status, reviews, checks and installation changes).**

1. Create the app with webhook URL `https://hooks.hl.example.com/webhooks/github` and callback URL `https://riptide-api.hl.example.com/integrations/github/callback`.
2. Set `GITHUB_APP_ID`, `GITHUB_APP_CLIENT_ID`, `GITHUB_APP_SLUG` and `GITHUB_APP_WEBHOOK_SECRET`.
3. The private key must be PKCS#8. Convert the key GitHub gives you:
    ```bash
    openssl pkcs8 -topk8 -nocrypt -in downloaded.pem -out overlays/<env>/env/github-app-private-key.pem
    ```
    Until you have one, `init-secrets.sh` creates a placeholder key so the API can start.

**Anthropic.** Copy an API key to `ANTHROPIC_API_KEY`. It powers the server-side summaries, titles and research.

**Not used for now.** Slack, Linear and Jira are set to `disabled`. The API needs some value for each, and those integrations stay off. OpenAI, Exa, Context7, Sentry and PostHog are optional and commented out.

**S3 bucket.** Set `S3_ARTIFACTS_ENDPOINT` (https), `S3_ARTIFACTS_REGION`, `S3_ARTIFACTS_BUCKET`, `S3_ACCESS_KEY_ID` and `S3_SECRET_ACCESS_KEY`.

- The API always uses path-style URLs (`https://endpoint/bucket/key`), so your provider must support them.
- Browsers and daemons upload and download through presigned URLs, so the endpoint must be public HTTPS.
- Apply the CORS rules in `overlays/<env>/s3-cors.json`:
    ```bash
    aws s3api put-bucket-cors --endpoint-url "$S3_ARTIFACTS_ENDPOINT" \
      --bucket "$S3_ARTIFACTS_BUCKET" --cors-configuration file://overlays/<env>/s3-cors.json
    ```

## 7. Secrets

```bash
./deploy/k8s/scripts/init-secrets.sh deploy/k8s/overlays/<env>
```

This writes `overlays/<env>/env/secrets.env`. It generates the Postgres password, the Electric secret and the daemon token key pair, and marks everything else `REPLACE_ME`. Fill in every `REPLACE_ME` in `secrets.env` and `config.env`. `deploy.sh` refuses to run while one is left.

There is no secret tool yet, so `secrets.env` lives only on the server, and git ignores it. **Back it up in a password manager.** Without it you lose the Postgres password, and every daemon token becomes invalid. When you want secrets in git, encrypt them with [SOPS](https://github.com/getsops/sops) and an age key. Kustomize doesn't decrypt SOPS on its own, so `deploy.sh` would need to decrypt before applying.

## 8. Build the images

```bash
./deploy/k8s/scripts/build-images.sh deploy/k8s/overlays/<env>
```

This builds six images: riptide-api, riptide-electric-proxy, durable-streams, riptide-jobs, riptide-ui and riptide-cloud. It imports them into k3s and pins their tags in `overlays/<env>/images/kustomization.yaml`. The first build takes about 10–15 minutes; durable-streams compiles from Rust.

- `ONLY="api ui"` rebuilds only some images.
- `REGISTRY=ghcr.io/<org>` pushes to a registry instead of importing into k3s.

The web images compile in `RIPTIDE_API_ORIGIN`, `SYNC_ORIGIN`, `APP_ORIGIN`, `CLOUD_ORIGIN` and `WORKOS_CLIENT_ID` from `config.env`. Rebuild `ui` and `cloud` whenever one of them changes.

## 9. Deploy

```bash
./deploy/k8s/scripts/deploy.sh deploy/k8s/overlays/<env>
```

This applies everything, waits for Postgres, runs the migrate Job, and waits for every rollout. riptide-api and riptide-electric-proxy start only after the migrations they ship are applied; a `wait-for-migrations` init container blocks them until then.

Before the first run, add a WorkOS client ID: the sync proxy stays unready without one and `deploy.sh` waits for it.

`deploy.sh` also replaces a singleton pod (postgres, redis, electric, durable-streams) that is stuck unhealthy on an old revision. Kubernetes won't do that by itself, so a single bad config would otherwise block every later update.

Check, from a machine on the private network:

```bash
kubectl -n humanlayer get pods,certificate
curl https://riptide-api.hl.example.com/health        # 200
curl https://sync.hl.example.com/                     # {"status":"online"}
```

And from outside the private network (e.g. a phone on mobile data):

```bash
curl -X POST https://hooks.hl.example.com/webhooks/github   # 401 (unsigned)
curl https://hooks.hl.example.com/health                    # 404
curl https://app.hl.example.com/                            # no answer: not in public DNS
```

Then open `https://app.hl.example.com` over the private network, sign in, and create an organization.

## 10. CLI and daemon on other machines

Sessions run in a daemon on each user's machine, and the daemon ships inside the HumanLayer CLI. **Don't use the `@humanlayer/cli` package from npm.** It has HumanLayer's cloud URLs and WorkOS client ID built in, so it signs in to and syncs with HumanLayer's cloud, not this stack. The URLs are fixed at build time: only `--local` reads them from the environment, and even then it keeps the built-in WorkOS client ID. Build your own CLI instead.

### Build it

Build on this server or any machine with the repo. It needs Bun at the repo's version (`packageManager` in the root `package.json`) and `unzip` for the Bun installer.

```bash
sudo apt-get install -y unzip
curl -fsSL https://bun.sh/install | bash -s "bun-v1.3.14"
bun install --ignore-scripts    # skips node-pty's native build (needs node-gyp); the CLI doesn't use it
```

Then build with the origins and WorkOS client ID from `config.env`:

```bash
C=deploy/k8s/overlays/<env>/env/config.env
cfg() { grep -E "^$1=" "$C" | tail -n1 | cut -d= -f2-; }
API=$(cfg RIPTIDE_API_ORIGIN) SYNC=$(cfg SYNC_ORIGIN) APP=$(cfg APP_ORIGIN) CLOUD=$(cfg CLOUD_ORIGIN)
WORKOS=$(cfg WORKOS_CLIENT_ID)
cd apps/cli && env -i HOME="$HOME" PATH="$HOME/.bun/bin:/usr/bin:/bin" \
  PROD_API_ORIGIN="$API" PROD_SYNC_ORIGIN="$SYNC" PROD_CLOUD_ORIGIN="$CLOUD" PROD_APP_ORIGIN="$APP" \
  PROD_WORKOS_CLIENT_ID="$WORKOS" \
  RIPTIDE_DAEMON_API_ORIGIN="$API" RIPTIDE_DAEMON_SYNC_ORIGIN="$SYNC" \
  RIPTIDE_DAEMON_CLOUD_ORIGIN="$CLOUD" RIPTIDE_DAEMON_APP_ORIGIN="$APP" \
  NODE_ENV=production BUILD_TYPE=prod \
  bun run ./build.ts --all
```

- The values become the CLI's default environment (`prod`), so users run it without `--beta`, `--dev` or `--local`. The other environments stay unset, and their flags exit with "not configured in this build".
- `env -i` keeps the build from picking up stray `DEV_*`, `BETA_*` or Sentry variables from your shell. Bun also loads a `.env` from the working directory, so don't keep one in `apps/cli`.
- `BUILD_TYPE` makes the build fail if a `RIPTIDE_DAEMON_*` origin is missing.
- `--all` builds every platform into `apps/cli/dist/` (gitignored; each build overwrites it). Leave it out to build only the current platform.

| Machine            | File                       |
| ------------------ | -------------------------- |
| Linux x86-64       | `humanlayer-linux-x64`     |
| Linux ARM          | `humanlayer-linux-arm64`   |
| Mac, Apple Silicon | `humanlayer-darwin-arm64`  |
| Mac, Intel         | `humanlayer-darwin-x64`    |
| Windows            | `humanlayer-win32-x64.exe` |

To check that a build points at this stack:

```bash
grep -a -o -E 'https://[a-z0-9.-]*hl\.example\.com' apps/cli/dist/humanlayer-linux-x64 | sort -u   # the four origins
grep -a -c -E 'https://[a-z0-9.-]*\.humanlayer\.(dev|com)' apps/cli/dist/humanlayer-linux-x64     # 0
```

Rebuild after you change an origin or `WORKOS_CLIENT_ID`, and when you update the server, so the daemon matches the API.

### Run the daemon

On each machine that should run sessions:

1. Connect it to your private network. The daemon talks to `riptide-api.` and `sync.`, which resolve and answer only there.
2. Install Claude Code. The daemon runs sessions through it.
3. Copy the binary over and install it:
    ```bash
    scp <user>@<this-host>:humanlayer/apps/cli/dist/humanlayer-linux-x64 ~/humanlayer
    sudo install -m 755 ~/humanlayer /usr/local/bin/humanlayer
    ```
    On a Mac, also run `xattr -d com.apple.quarantine /usr/local/bin/humanlayer`. The binary isn't signed, so macOS blocks it otherwise.
4. Sign in and start the daemon:
    ```bash
    humanlayer login
    humanlayer daemon launch --no-self-update
    ```

**Self-update.** The daemon can update itself from npm, which would replace your build with the public package and point it back at HumanLayer's cloud. It only does that when the CLI was installed with npm (its path contains `node_modules/@humanlayer/cli-`), so a binary in `/usr/local/bin` never self-updates. `--no-self-update`, or `HUMANLAYER_DISABLE_SELF_UPDATE=1`, guards against that anyway. To update a daemon, replace the binary and restart it.

**The web app's "connect a daemon" command** still shows `npx @humanlayer/cli …`, which installs the public package. Ignore it and use your build. Changing it means editing `packages/ui/src/lib/humanlayer-cli.ts` and rebuilding the web images.

**`--version` prints the version from `apps/cli/package.json`.** `BUILD_VERSION` doesn't change it, so the version alone doesn't tell your build apart from the public package. Use the origin check above.

## Updating

```bash
git pull
./deploy/k8s/scripts/build-images.sh deploy/k8s/overlays/<env>
./deploy/k8s/scripts/deploy.sh deploy/k8s/overlays/<env>
```

After editing only `config.env` or `secrets.env`, run just `deploy.sh`. The ConfigMap and Secret names carry a content hash, so pods that use them restart on their own. If you changed an origin or `WORKOS_CLIENT_ID`, also rebuild the web images first (`ONLY="ui cloud" build-images.sh …`).

## Your own overlay

`overlays/example` is a template. For a real environment, keep the overlay out of this repository, e.g. in a private repository checked out next to this one:

```
~/humanlayer/                     this repository
~/humanlayer-config/overlays/prod/  a copy of overlays/example with your hostnames and config.env
```

- In the copied `app/kustomization.yaml` and `migrate/kustomization.yaml`, point the resources at this repository: `../../../../humanlayer/deploy/k8s/base` and `../../../../humanlayer/deploy/k8s/migrate`. Kustomize accepts directories outside the overlay.
- Pass the overlay directory to the scripts: `~/humanlayer/deploy/k8s/scripts/deploy.sh ~/humanlayer-config/overlays/prod`.
- Gitignore `env/secrets.env`, `env/*.pem` and `images/` there as well.

## Singletons: Electric and durable streams

Each runs as a StatefulSet with `replicas: 1` and its own PVC. On an update, the StatefulSet stops the old pod before it starts the new one, so two copies never run at once. Keep it that way: never scale them up, and never change them to a Deployment. Because state lives on the PVC, a restart doesn't wipe the Electric shape cache or the stream data. Each deploy still costs about 30–90 seconds of interrupted live streaming.

## Postgres

`base/postgres.yaml` runs `postgres:18` with `wal_level=logical`, which Electric needs. Its data lives on a 50 Gi local-path PVC under `/var/lib/rancher/k3s/storage`. **Nothing backs it up yet.** Before real use, add a nightly `pg_dump` to your S3 store, or snapshot the disk.

### Moving to managed Postgres later

The managed database must be Postgres 18, with logical replication on (`wal_level=logical`) and a user that has the `REPLICATION` attribute or can create publications and replication slots.

1. Scale the writers down:
    ```bash
    kubectl -n humanlayer scale deploy/riptide-api deploy/riptide-electric-proxy --replicas=0
    kubectl -n humanlayer scale sts/electric --replicas=0
    kubectl -n humanlayer patch cronjob stale-daemon-sweeper -p '{"spec":{"suspend":true}}'
    ```
2. Dump and restore:
    ```bash
    kubectl -n humanlayer exec postgres-0 -- pg_dump -U postgres -Fc humanlayer > humanlayer.dump
    pg_restore --no-owner -d "$MANAGED_URL" humanlayer.dump
    ```
3. Set `DATABASE_URL` and `READ_REPLICA_DATABASE_URL` in `secrets.env` to the managed URL. Use `sslmode=require` if the provider wants TLS, and the provider's read replica URL if it has one.
4. Remove `postgres.yaml` from `base/kustomization.yaml`.
5. Wipe Electric's PVC so it re-syncs from the new database:
    ```bash
    kubectl -n humanlayer delete pvc data-electric-0
    ```
6. Run `deploy.sh` and resume the sweeper:
    ```bash
    kubectl -n humanlayer patch cronjob stale-daemon-sweeper -p '{"spec":{"suspend":false}}'
    ```
7. Afterwards, delete the old `data-postgres-0` PVC.

Clients re-sync on their own after the switch.

## Not covered yet

- **Turning off public webhooks.** Remove `public-webhooks.yaml` from `overlays/<env>/app/kustomization.yaml`, set `PUBLIC_WEBHOOKS=false` in `/etc/humanlayer/host.env`, and re-run `firewall-setup.sh`. GitHub PR updates, WorkOS seat sync and Stripe/Resend events then stop arriving.
- **Monitoring.** The AWS setup used CloudWatch alarms. Here there's nothing yet. At minimum, watch pod restarts and disk usage on the four PVCs.
- **Desktop apps and updater.** Out of scope (web apps only).

## Troubleshooting

| Symptom                                                                                              | Check                                                                                                                                                                                                                                                  |
| ---------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| riptide-api in CrashLoopBackOff                                                                      | `kubectl -n humanlayer logs deploy/riptide-api`. Startup fails on any missing or empty required value (see `config.env` and `secrets.env`).                                                                                                            |
| Pods stuck in `Init:0/1`                                                                             | The migrate Job failed: `kubectl -n humanlayer logs job/riptide-migrate`                                                                                                                                                                               |
| sync proxy never becomes ready                                                                       | It fetches WorkOS signing keys before it serves anything. Check `WORKOS_CLIENT_ID` and outbound internet access.                                                                                                                                       |
| Organization creation fails                                                                          | Look for `billing provisioning failed` in the API logs: the Stripe key or price IDs are wrong.                                                                                                                                                         |
| Uploads fail in the browser                                                                          | The bucket's CORS rules, and whether `S3_ARTIFACTS_ENDPOINT` is reachable over HTTPS from the browser                                                                                                                                                  |
| Certificate not ready                                                                                | `kubectl -n humanlayer describe certificate humanlayer-wildcard`, then `kubectl describe challenges -A` and the logs of your DNS-01 solver. If the challenge is looked up in the private zone, see the recursive nameservers note in [TLS](#4-tls).    |
| Names don't resolve on a client                                                                      | On the client: `nslookup app.hl.example.com` must return `VPN_IP` while connected. If not, the client isn't using the DNS that serves the private zone.                                                                                                |
| Traefik not ready                                                                                    | `kubectl -n traefik logs deploy/traefik`. It binds `VPN_IP` and `WAN_IP` from `/etc/humanlayer/host.env`; re-run `install-k3s.sh` after changing them.                                                                                                 |
| No access after a reboot                                                                             | Run `systemctl status hostfw k3s` and check that `VPN_IF` is up with `VPN_IP`. SSH over the WAN still works.                                                                                                                                           |
| Pods can't resolve a private name                                                                    | `kubectl -n kube-system get cm coredns-custom -o yaml` should forward your private zones to the DNS servers on `VPN_IF`. If you added zones to `VPN_DNS_DOMAINS` later, re-run `install-k3s.sh`.                                                       |
| postgres never listens (gosu at 100% CPU) or Bun pods crash with `embedder failed to suspend thread` | `dmesg \| grep 'apparmor="DENIED"'` shows `operation="signal"` with `peer="cri-containerd.apparmor.d//&unconfined"`. Re-run `install-k3s.sh`: it installs the fixed container profile (`cluster/cri-containerd.apparmor`). Then delete the stuck pods. |
