# syntax=docker/dockerfile:1.7
# ─────────────────────────────────────────────────────────────────────
# Multi-stage build for ${{ values.name }}
# Stage 1 (builder): Node 22 with npm — install + compile TS
# Stage 2 (runtime): distroless nodejs22 — no shell, no package manager,
#                    non-root user. Small attack surface.
# ─────────────────────────────────────────────────────────────────────

# ---- Stage 1: build ----
FROM node:22-slim AS builder

WORKDIR /app

# Install deps first (cached layer if package files unchanged).
# npm ci installs EXACTLY the lockfile — the same tree CI tested and
# Trivy scans. (npm install would re-resolve ranges at build time.)
COPY package.json package-lock.json ./
RUN npm ci --omit=dev --ignore-scripts && \
    cp -r node_modules /app/node_modules_prod && \
    npm ci --ignore-scripts

# Copy source + compile
COPY tsconfig.json ./
COPY src ./src
RUN npx tsc

# ---- Stage 2: runtime ----
# distroless nodejs22:nonroot — no shell, runs as UID 65532
#
# Debian 13, not 12: on 2026-12-15 the Debian 12 image carried 8 HIGH or
# CRITICAL findings (libssl3, libc6) that Debian had fixed but the image
# had not picked up, so every new service failed its scan. The Debian 13
# image scanned clean. Moving base was chosen over an ignore list, which
# hides findings and depends on someone remembering to review it.
FROM gcr.io/distroless/nodejs22-debian13:nonroot

WORKDIR /app

# Copy prod deps only (not dev)
COPY --from=builder --chown=nonroot:nonroot /app/node_modules_prod ./node_modules
COPY --from=builder --chown=nonroot:nonroot /app/dist ./dist
COPY --from=builder --chown=nonroot:nonroot /app/package.json ./

# Distroless nodejs images use `node` as ENTRYPOINT. Just pass the script.
CMD ["dist/index.js"]

EXPOSE 3000

# Kubernetes labels (OCI standard)
LABEL org.opencontainers.image.title="${{ values.name }}" \
      org.opencontainers.image.description="${{ values.description }}" \
      org.opencontainers.image.source="https://github.com/${{ values.github_org }}/${{ values.name }}"
