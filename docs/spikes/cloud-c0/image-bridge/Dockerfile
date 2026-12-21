# C0 probe 1/3/4: the unchanged ham-bridge (release bundle) as a remote bridge.
# Build context gets the release tarball, config.toml and bridge-config.mjs copied
# in by hand (gitignored); see ../README.md.
FROM --platform=linux/amd64 node:22-bookworm-slim
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates curl git tini procps keyutils \
 && rm -rf /var/lib/apt/lists/*
RUN npm install -g @anthropic-ai/claude-code @zed-industries/claude-code-acp && npm cache clean --force
COPY heimdall-local-linux-amd64-*.tar.gz /tmp/heimdall.tgz
RUN mkdir -p /opt/heimdall && tar xzf /tmp/heimdall.tgz -C /opt/heimdall && rm /tmp/heimdall.tgz
ENV PATH=/opt/heimdall/bin:$PATH
ARG IMG_REV=8
ENV IMG_REV=$IMG_REV
COPY config.toml bridge-config.mjs /opt/remote/
COPY remote-bridge.sh /opt/remote/remote-bridge.sh
RUN chmod +x /opt/remote/remote-bridge.sh && useradd -m -u 1001 box
USER box
WORKDIR /home/box
ENTRYPOINT ["/usr/bin/tini", "--", "/opt/remote/remote-bridge.sh"]
