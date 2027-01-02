# Everything needed to build the Linux binaries, for CI and local use. The image
# builds static musl binaries for its own architecture.
#
#   docker build -t infraweave-build --build-arg RUST_VERSION=<channel in rust-toolchain.toml> .github/build-image
#   docker run --rm -v "$PWD:/work" -v infraweave-target:/work/target \
#     -v infraweave-registry:/usr/local/cargo/registry infraweave-build \
#     cargo build --release --locked --target aarch64-unknown-linux-musl --bin cli
FROM docker.io/library/ubuntu:24.04@sha256:541f4bc68ba6724c7bbf055e3f8e9fd1be134f690a5521a22e7904249ed82f09

# perl and make build the vendored OpenSSL, zstd is for the GitHub cache, and
# python3 only for the report of the timing spike.
RUN apt-get update \
    && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
        build-essential ca-certificates curl git lld musl-tools perl python3 zstd \
    && rm -rf /var/lib/apt/lists/*

ARG RUST_VERSION
ARG RUSTUP_VERSION=1.29.4
# RUSTUP_TOOLCHAIN: the components in rust-toolchain.toml are for developers, and
# rustup would otherwise install them on the first cargo call.
ENV RUSTUP_HOME=/usr/local/rustup \
    CARGO_HOME=/usr/local/cargo \
    PATH=/usr/local/cargo/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    RUSTUP_TOOLCHAIN=${RUST_VERSION}
RUN set -eu; \
    case "$(uname -m)" in \
        aarch64) sha=62688ed6e38d7331725d3d7d6029811188350be85d74f07f6edf22929a8a9125 ;; \
        x86_64) sha=dd881cd289f588cae10e098b675fe77e2dc66cba7246a2ef2381f33a0f363c13 ;; \
        *) echo "unsupported architecture: $(uname -m)" >&2; exit 1 ;; \
    esac; \
    : "${RUST_VERSION:?pass the channel from rust-toolchain.toml}"; \
    curl --proto '=https' --tlsv1.2 -sSfo /tmp/rustup-init \
        "https://static.rust-lang.org/rustup/archive/${RUSTUP_VERSION}/$(uname -m)-unknown-linux-gnu/rustup-init"; \
    echo "$sha  /tmp/rustup-init" | sha256sum -c -; \
    chmod +x /tmp/rustup-init; \
    /tmp/rustup-init -y --no-modify-path --profile minimal \
        --default-toolchain "$RUST_VERSION" --target "$(uname -m)-unknown-linux-musl"; \
    rm /tmp/rustup-init

# The cc crate looks for <arch>-linux-musl-gcc, which musl-tools does not ship
# for arm64. Only the variables of the target being built have an effect.
ENV CC_aarch64_unknown_linux_musl=musl-gcc \
    CC_x86_64_unknown_linux_musl=musl-gcc \
    CARGO_TARGET_AARCH64_UNKNOWN_LINUX_MUSL_RUSTFLAGS=-Clink-arg=-fuse-ld=lld \
    CARGO_TARGET_X86_64_UNKNOWN_LINUX_MUSL_RUSTFLAGS=-Clink-arg=-fuse-ld=lld \
    K8S_OPENAPI_ENABLED_VERSION=v1.33

WORKDIR /work
