# syntax=docker/dockerfile:1
FROM ubuntu:24.04

USER root
RUN apt-get update \
 && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      bash ca-certificates curl git python3 python3-venv \
      transmission-daemon transmission-cli \
 && rm -rf /var/lib/apt/lists/*

# Sandboxes expect a non-root `agent` user with UID 1000; ubuntu:24.04 ships
# `ubuntu` with that UID. The runtime installs its egress proxy CA into
# /usr/local/share/ca-certificates and merges it into the system bundle.
RUN userdel --remove ubuntu \
 && groupadd --gid 1000 agent \
 && useradd --uid 1000 --gid 1000 --create-home --shell /bin/bash agent \
 && mkdir -p /home/agent/workspace /home/agent/downloads /home/agent/.config \
      /home/agent/.local/state/drivecinema /usr/local/share/ca-certificates \
 && chown -R agent:agent /home/agent \
 && touch /etc/sandbox-persistent.sh \
 && chown agent:agent /etc/sandbox-persistent.sh \
 && printf '%s\n' '. /etc/sandbox-persistent.sh' > /etc/profile.d/sandbox-persistent.sh

COPY requirements.txt /opt/drivecinema/requirements.txt
RUN python3 -m venv /opt/drivecinema/venv \
 && /opt/drivecinema/venv/bin/pip install --no-cache-dir -r /opt/drivecinema/requirements.txt
COPY drivecinema /opt/drivecinema/app/drivecinema
COPY --chmod=0755 deploy/sandbox/start-transmission.sh /usr/local/bin/drivecinema-transmission
COPY --chmod=0755 deploy/sandbox/probe.sh /usr/local/bin/drivecinema-probe
COPY --chmod=0755 deploy/sandbox/start-node.sh /usr/local/bin/drivecinema-node-start

# Python's httpx and requests bundle their own CA lists; point them at the
# system bundle so they trust the sandbox proxy.
ENV HOME=/home/agent \
    BASH_ENV=/etc/sandbox-persistent.sh \
    PATH=/opt/drivecinema/venv/bin:${PATH} \
    PYTHONPATH=/opt/drivecinema/app \
    SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt \
    REQUESTS_CA_BUNDLE=/etc/ssl/certs/ca-certificates.crt \
    CURL_CA_BUNDLE=/etc/ssl/certs/ca-certificates.crt

USER agent
WORKDIR /home/agent/workspace
ENTRYPOINT ["bash"]
CMD ["-l"]
