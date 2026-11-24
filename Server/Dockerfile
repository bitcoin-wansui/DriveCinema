# DriveCinema cloud-download API and worker. Used by compose.yaml next to this file.
FROM python:3.12-slim

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    DRIVECINEMA_DATA_DIR=/data \
    DRIVECINEMA_DOWNLOAD_DIR=/downloads/drivecinema \
    DRIVECINEMA_ENCRYPTION_KEY_FILE=/data/encryption.key \
    GOOGLE_OAUTH_FILE=/config/google-web-client.json

WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

COPY drivecinema ./drivecinema
COPY docker/entrypoint.sh /usr/local/bin/drivecinema-entrypoint

# UID/GID 1000 matches PUID/PGID of the Transmission container, which writes into the same downloads volume.
RUN groupadd --gid 1000 drivecinema \
 && useradd --uid 1000 --gid 1000 --no-create-home --home-dir /data --shell /usr/sbin/nologin drivecinema \
 && mkdir -p /data /downloads/drivecinema /config \
 && chown -R drivecinema:drivecinema /data /downloads \
 && chmod 0755 /usr/local/bin/drivecinema-entrypoint
USER drivecinema

EXPOSE 9191
HEALTHCHECK --interval=30s --timeout=5s --start-period=20s \
  CMD python -c "import urllib.request; urllib.request.urlopen('http://127.0.0.1:9191/health', timeout=4)"
ENTRYPOINT ["drivecinema-entrypoint"]
# One process only: the worker holds an exclusive lock, so do not add uvicorn workers.
# Forwarded client addresses are only trusted from private networks (Caddy, a proxy on the host
# via the Docker gateway); the rightmost public address in X-Forwarded-For is taken as the client.
ENV FORWARDED_ALLOW_IPS="127.0.0.1,::1,10.0.0.0/8,172.16.0.0/12,192.168.0.0/16,fc00::/7"
CMD ["python", "-m", "uvicorn", "drivecinema.api:app_factory", "--factory", "--host", "0.0.0.0", "--port", "9191", \
     "--no-access-log", "--proxy-headers"]
