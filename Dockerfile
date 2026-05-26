# Dockerfile.railway — Railway.app compatible build
# Strips --mount=type=cache flags yang tidak support di Railway's BuildKit.
#
# Cara pakai:
# 1. Taruh file ini di root repo fork kamu (rename jadi Dockerfile, atau)
# 2. Di Railway: Settings → Build → Dockerfile Path → Dockerfile.railway

# ── Stage 0: Frontend build ──────────────────────────────────
FROM node:22-alpine AS web-builder

WORKDIR /web
COPY web/package.json web/package-lock.json* ./
RUN npm ci --ignore-scripts 2>/dev/null || npm install --ignore-scripts
COPY web/ .
RUN npm run build

# ── Stage 1: Rust build ──────────────────────────────────────
FROM rust:1.86-bookworm AS builder

WORKDIR /app

ARG ZEROCLAW_CARGO_FEATURES="channel-lark,whatsapp-web"

# Install build dependencies
RUN apt-get update && apt-get install -y \
    pkg-config \
    && rm -rf /var/lib/apt/lists/*

# 1. Copy manifests dulu biar dependency layer ter-cache oleh Railway
COPY Cargo.toml Cargo.lock ./
COPY crates/robot-kit/ crates/robot-kit/

# Dummy targets supaya cargo bisa parse manifest
RUN mkdir -p src benches \
    && echo "fn main() {}" > src/main.rs \
    && echo "" > src/lib.rs \
    && echo "fn main() {}" > benches/agent_benchmarks.rs

# Build dependencies dulu (tanpa cache mount)
RUN if [ -n "$ZEROCLAW_CARGO_FEATURES" ]; then \
        cargo build --release --locked --features "$ZEROCLAW_CARGO_FEATURES"; \
    else \
        cargo build --release --locked; \
    fi

RUN rm -rf src benches

# 2. Copy source & build final binary
COPY src/ src/
COPY benches/ benches/
COPY --from=web-builder /web/dist web/dist

RUN touch src/main.rs

RUN if [ -n "$ZEROCLAW_CARGO_FEATURES" ]; then \
        cargo build --release --locked --features "$ZEROCLAW_CARGO_FEATURES"; \
    else \
        cargo build --release --locked; \
    fi && \
    cp target/release/zeroclaw /app/zeroclaw && \
    strip /app/zeroclaw

# Sanity check: pastikan binary tidak dummy
RUN size=$(stat -c%s /app/zeroclaw) && \
    if [ "$size" -lt 1000000 ]; then \
        echo "ERROR: binary terlalu kecil (${size} bytes)" && exit 1; \
    fi

# Buat default config (akan di-override oleh env vars saat runtime)
RUN mkdir -p /zeroclaw-data/.zeroclaw /zeroclaw-data/workspace && \
    printf '%s\n' \
    'workspace_dir = "/zeroclaw-data/workspace"' \
    'config_path = "/zeroclaw-data/.zeroclaw/config.toml"' \
    'api_key = ""' \
    'default_provider = "openrouter"' \
    'default_model = "anthropic/claude-sonnet-4-20250514"' \
    'default_temperature = 0.7' \
    '' \
    '[gateway]' \
    'port = 42617' \
    'host = "[::]"' \
    'allow_public_bind = true' \
    '' \
    '[autonomy]' \
    'level = "supervised"' \
    'auto_approve = ["file_read", "file_write", "file_edit", "memory_recall", "memory_store", "web_search_tool", "web_fetch", "calculator", "glob_search", "content_search", "image_info", "weather", "git_operations"]' \
    > /zeroclaw-data/.zeroclaw/config.toml && \
    chown -R 65534:65534 /zeroclaw-data

# ── Stage 2: Runtime ─────────────────────────────────────────
FROM debian:bookworm-slim AS runtime

RUN apt-get update && apt-get install -y --no-install-recommends \
    bash \
    ca-certificates \
    curl \
    git \
    && rm -rf /var/lib/apt/lists/*

COPY --from=builder /app/zeroclaw /usr/local/bin/zeroclaw
COPY --from=builder /zeroclaw-data /zeroclaw-data

ENV LANG=C.UTF-8
ENV ZEROCLAW_WORKSPACE=/zeroclaw-data/workspace
ENV HOME=/zeroclaw-data
ENV ZEROCLAW_GATEWAY_PORT=42617

WORKDIR /zeroclaw-data

USER 65534:65534

# Railway inject PORT env — expose keduanya
EXPOSE 42617
EXPOSE 3000

HEALTHCHECK --interval=60s --timeout=10s --retries=3 --start-period=30s \
    CMD ["zeroclaw", "status", "--format=exit-code"]

ENTRYPOINT ["zeroclaw"]
CMD ["daemon"]