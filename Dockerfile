FROM debian:trixie

# Install requirements
RUN apt-get update \
    && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
       curl ca-certificates parted gzip pigz xz-utils udev e2fsprogs \
    && rm -rf /var/lib/apt/lists/*

# Setup Env
ENV LANG=C.UTF-8
ENV TERM=xterm-256color
WORKDIR /workdir

# Copy pishrink in
COPY pishrink.sh /usr/local/bin/pishrink
RUN chmod +x /usr/local/bin/pishrink
ENTRYPOINT [ "/usr/local/bin/pishrink" ]
