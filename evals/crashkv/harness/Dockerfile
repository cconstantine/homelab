FROM rust:1.100.1-slim-bookworm@sha256:47145dcd375f5f2a29b245a79009b5a341c6001cf42e9bff5f5e5ab9f4abf16a
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates curl git ripgrep procps python3 nginx-light \
 && rm -rf /var/lib/apt/lists/* && rustup component add clippy rustfmt
ARG OPENCODE=1.19.6
RUN curl -fsSL https://registry.npmjs.org/opencode-linux-x64/-/opencode-linux-x64-${OPENCODE}.tgz | tar xz -C /tmp \
 && install -m755 /tmp/package/bin/opencode /usr/local/bin/opencode && rm -rf /tmp/package && opencode --version
RUN useradd -m -u 1000 dev
USER dev
WORKDIR /work
