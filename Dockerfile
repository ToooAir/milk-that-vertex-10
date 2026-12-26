# Multi-arch manifest index digests (linux/amd64 + linux/arm64)
FROM rust:1-alpine@sha256:1906bb6dd3d6de828a5b0707f06fb35c1f1de4e79c3bceb0193df54e7caa6d32 AS builder

RUN apk add --no-cache musl-dev

WORKDIR /app
COPY Cargo.toml Cargo.lock ./
COPY src ./src

# Pass --target explicitly so +crt-static applies only to the final binary (not host proc-macros)
RUN TARGET="$(rustc -vV | sed -n 's/^host: //p')" && \
    RUSTFLAGS="-C target-feature=+crt-static" cargo build --release --locked --target "${TARGET}" && \
    cp "target/${TARGET}/release/vertex-openai-proxy" /app/vertex-openai-proxy && \
    file /app/vertex-openai-proxy || ls -lh /app/vertex-openai-proxy

FROM gcr.io/distroless/static-debian12:nonroot@sha256:afa5c872c891853ca7fcf1f12c3edb23f7eeef36189728842dd51042ff57f7ab

COPY --from=builder /app/vertex-openai-proxy /usr/local/bin/vertex-openai-proxy

# Distroless nonroot user (UID 65532); Rust binary runs directly as PID 1 and handles SIGTERM immediately
ENTRYPOINT ["/usr/local/bin/vertex-openai-proxy"]
