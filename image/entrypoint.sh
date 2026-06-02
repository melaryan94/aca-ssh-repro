#!/usr/bin/env bash
set -euo pipefail

echo "Starting SSH tunnel container..."
mkdir -p /run/sshd

if [ ! -f /mnt/secrets/authorized-keys ]; then
  echo "ERROR: /mnt/secrets/authorized-keys was not found."
  exit 1
fi

install -d -m 700 -o tunneluser -g tunneluser /home/tunneluser/.ssh
install -m 600 -o tunneluser -g tunneluser \
  /mnt/secrets/authorized-keys /home/tunneluser/.ssh/authorized_keys

# Persistent host keys: mount them at /mnt/hostkeys for stable fingerprints across restarts.
# If the mounted keys don't parse (e.g. CRLF munging when written to ACA secrets from Windows),
# fall back to freshly generated ephemeral keys so sshd still starts.
if [ -f /mnt/hostkeys/ssh_host_ed25519_key ] \
   && ssh-keygen -y -f /mnt/hostkeys/ssh_host_ed25519_key >/dev/null 2>&1; then
  install -m 600 /mnt/hostkeys/ssh_host_ed25519_key /etc/ssh/ssh_host_ed25519_key
  install -m 600 /mnt/hostkeys/ssh_host_rsa_key     /etc/ssh/ssh_host_rsa_key
  ssh-keygen -y -f /etc/ssh/ssh_host_ed25519_key > /etc/ssh/ssh_host_ed25519_key.pub
  ssh-keygen -y -f /etc/ssh/ssh_host_rsa_key     > /etc/ssh/ssh_host_rsa_key.pub
else
  echo "WARNING: persistent host keys missing or unparseable; generating ephemeral ones."
  ssh-keygen -A
fi

if [ -n "${SQLMI_HOST:-}" ]; then
  echo "Restricting SSH port forwarding to ${SQLMI_HOST}:1433"
  echo "PermitOpen ${SQLMI_HOST}:1433" >> /etc/ssh/sshd_config
fi

echo "Testing DNS resolution for SQLMI_HOST=${SQLMI_HOST:-not-set}"
if [ -n "${SQLMI_HOST:-}" ]; then
  nslookup "${SQLMI_HOST}" || true
fi

echo "Starting sshd..."
exec /usr/sbin/sshd -D -e
