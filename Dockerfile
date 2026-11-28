FROM node:22-alpine3.24 AS base
RUN apk add --no-cache libc6-compat openssl
# pnpm version comes from "packageManager" in package.json
RUN corepack enable
WORKDIR /app

# Install dependencies
FROM base AS deps
COPY package.json pnpm-lock.yaml pnpm-workspace.yaml ./
RUN pnpm install --frozen-lockfile

# Build (next.config.ts uses output: "standalone")
FROM base AS builder
COPY --from=deps /app/node_modules ./node_modules
COPY . .
ENV NEXT_TELEMETRY_DISABLED=1
RUN pnpm exec prisma generate
RUN pnpm build
# Versions for the migrator, taken from the lockfile
RUN node -e 'const v = p => JSON.parse(require("fs").readFileSync(`node_modules/${p}/package.json`)).version; console.log(`PRISMA_VERSION=${v("prisma")}\nDOTENV_VERSION=${v("dotenv")}`)' > /versions.env

# Prisma CLI for running the migrations at container start (the standalone
# server doesn't include it). The rm drops packages `migrate deploy` never
# loads (Prisma Postgres dev server, Studio's UI, other DB drivers, types);
# the --version call fails the build if one of them turns out to be needed.
FROM base AS migrator
WORKDIR /migrate
COPY --from=builder /versions.env /tmp/versions.env
RUN . /tmp/versions.env \
  && npm init -y >/dev/null \
  && npm install --omit=dev --no-audit --no-fund "prisma@$PRISMA_VERSION" "dotenv@$DOTENV_VERSION" \
  && cd node_modules \
  && rm -rf @electric-sql @radix-ui @standard-schema @types @visx d3-* delaunator elkjs internmap \
       robust-predicates lodash classnames react react-dom scheduler csstype mysql2 aws-ssl-profiles \
       denque generate-function iconv-lite is-property long lru.min named-placeholders safer-buffer \
       seq-queue sqlstring postgres @prisma/query-plan-executor @prisma/streams-local \
  && cd .. && node node_modules/prisma/build/index.js --version >/dev/null

# Production: plain Alpine plus the node binary (no npm, yarn or corepack).
# openssl is for Prisma's schema engine.
FROM alpine:3.24 AS runner
RUN apk add --no-cache libstdc++ openssl \
  && addgroup -g 1000 node \
  && adduser -D -H -u 1000 -G node node
COPY --from=base /usr/local/bin/node /usr/local/bin/node
WORKDIR /app
ENV NODE_ENV=production \
    NEXT_TELEMETRY_DISABLED=1 \
    PRISMA_HIDE_UPDATE_MESSAGE=1 \
    CHECKPOINT_DISABLE=1 \
    PORT=3000 \
    HOSTNAME=0.0.0.0
COPY --from=builder --chown=node:node /app/public ./public
COPY --from=builder --chown=node:node /app/.next/standalone ./
COPY --from=builder --chown=node:node /app/.next/static ./.next/static
COPY --from=migrator /migrate/node_modules /migrate/node_modules
COPY prisma/schema.prisma /migrate/prisma/schema.prisma
COPY prisma/migrations /migrate/prisma/migrations
COPY prisma.config.ts /migrate/prisma.config.ts
COPY --chmod=755 docker-entrypoint.sh /usr/local/bin/docker-entrypoint.sh
USER node
EXPOSE 3000

HEALTHCHECK --interval=30s --timeout=5s --start-period=40s --retries=3   CMD wget -qO- http://127.0.0.1:3000/api/health >/dev/null || exit 1

ENTRYPOINT ["docker-entrypoint.sh"]
CMD ["node", "server.js"]
