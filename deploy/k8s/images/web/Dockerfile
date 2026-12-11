# syntax=docker/dockerfile:1.20
# Static build of riptide-ui or riptide-cloud, served by nginx.
# All VITE_PUBLIC_* values are compiled in, so rebuild when an origin changes.
# Build context: repo root. Example:
#   docker build -f deploy/k8s/images/web/Dockerfile --build-arg APP=riptide-ui \
#     --build-arg VITE_PUBLIC_RIPTIDE_API_ORIGIN=https://riptide-api.example.com ... .
FROM oven/bun:1.3 AS manifests
WORKDIR /usr/src/app
COPY package.json bun.lock bunfig.toml ./
COPY --parents apps/*/package.json packages/*/package.json contracts/*/package.json vendor/*/package.json ./

FROM manifests AS builder
ARG APP
RUN test -n "$APP" && bun install --frozen-lockfile --filter "@humanlayer/${APP}"
COPY --parents apps/${APP} packages contracts vendor tsconfig*.json ./

ARG VITE_PUBLIC_RIPTIDE_API_ORIGIN
ARG VITE_PUBLIC_SYNC_ORIGIN
ARG VITE_PUBLIC_APP_ORIGIN
ARG VITE_PUBLIC_CLOUD_ORIGIN
ARG VITE_PUBLIC_WORKOS_CLIENT_ID
ARG VITE_PUBLIC_BILLING_ENFORCEMENT_ENABLED=false
ARG VITE_PUBLIC_BLOCK_NEW_ORG_CREATION=false
ARG VITE_PUBLIC_ENVIRONMENT=prod
ARG VITE_PUBLIC_BUILD_TYPE=prod
ARG VITE_PUBLIC_REMOTE_DAEMON_BUILD_TYPE=prod
ARG VITE_PUBLIC_DEEP_LINK_SCHEME
ARG VITE_PUBLIC_BUILD_VERSION
ARG VITE_PUBLIC_SENTRY_DSN
ARG VITE_PUBLIC_SENTRY_ENVIRONMENT
ARG VITE_PUBLIC_POSTHOG_KEY
ARG VITE_PUBLIC_POSTHOG_HOST

ENV NODE_ENV=production NODE_OPTIONS=--max-old-space-size=8192
# `bun run build` is `vite build && tsc`; only the vite output is needed here.
RUN cd apps/${APP} && bunx --bun vite build && find dist -name "*.map" -delete

FROM nginxinc/nginx-unprivileged:1.29-alpine
ARG APP
COPY deploy/k8s/images/web/nginx.conf /etc/nginx/conf.d/default.conf
COPY --from=builder /usr/src/app/apps/${APP}/dist /usr/share/nginx/html
EXPOSE 8080
