#!/bin/sh
# Creates the encryption key on first start, then runs the given command.
set -eu

key_file="${DRIVECINEMA_ENCRYPTION_KEY_FILE:-/data/encryption.key}"
if [ -z "${DRIVECINEMA_ENCRYPTION_KEY:-}" ] && [ ! -s "$key_file" ]; then
  umask 077
  python -c 'from cryptography.fernet import Fernet; print(Fernet.generate_key().decode())' > "$key_file"
  echo "drivecinema: generated $key_file. Back it up together with the database; without it stored Google authorizations cannot be read." >&2
fi

mkdir -p "${DRIVECINEMA_DOWNLOAD_DIR:-/downloads/drivecinema}"

if [ ! -f "${GOOGLE_OAUTH_FILE:-/config/google-web-client.json}" ]; then
  echo "drivecinema: ${GOOGLE_OAUTH_FILE:-/config/google-web-client.json} not found. Put the Google Web OAuth client JSON in Server/config/ and restart; sign-in stays disabled until then." >&2
fi

exec "$@"
