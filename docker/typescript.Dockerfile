FROM oven/bun:1.4-slim AS base
WORKDIR /repo
ARG SERVICE
ENV CI=true

FROM base AS manifests
COPY . .
RUN find . -mindepth 2 -type f ! -name package.json -delete \
 && find . -mindepth 1 -type d -empty -delete

FROM base AS deps
COPY --from=manifests /repo /repo
RUN bun install --frozen-lockfile

FROM deps AS build
COPY packages ./packages
COPY apps/${SERVICE} ./apps/${SERVICE}

RUN bun --filter @payrail/db db:generate

FROM base AS runtime
LABEL org.opencontainers.image.source="https://github.com/payrail/payrail" \
      org.opencontainers.image.title="payrail-${SERVICE}"
ENV NODE_ENV=production
COPY --from=build --chown=bun:bun /repo /repo
WORKDIR /repo/apps/${SERVICE}
USER bun

CMD ["bun", "src/index.ts"]