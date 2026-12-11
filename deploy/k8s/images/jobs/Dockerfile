# syntax=docker/dockerfile:1.20
# One image for the migrate Job, the wait-for-migrations init container and
# both CronJobs (stale-daemon-sweeper, database-maintenance). Runs TypeScript
# directly with bun. Build context: repo root.
FROM oven/bun:1.3 AS manifests
WORKDIR /usr/src/app
COPY package.json bun.lock bunfig.toml ./
COPY --parents apps/*/package.json packages/*/package.json contracts/*/package.json vendor/*/package.json ./

FROM manifests AS deps
RUN bun install --frozen-lockfile --production \
	--filter @humanlayer/riptide-migrator \
	--filter @humanlayer/stale-daemon-sweeper \
	--filter @humanlayer/database-maintenance-function

FROM oven/bun:1.3-slim
WORKDIR /usr/src/app
COPY --from=deps /usr/src/app /usr/src/app
COPY --parents packages contracts vendor apps/riptide-migrator apps/stale-daemon-sweeper apps/database-maintenance-function ./
COPY deploy/k8s/images/jobs/migrate.ts deploy/k8s/images/jobs/wait-for-migrations.ts ./apps/riptide-migrator/selfhost/
ENV NODE_ENV=production
USER bun
CMD ["bun", "/usr/src/app/apps/riptide-migrator/selfhost/migrate.ts"]
