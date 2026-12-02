#!/bin/sh
# ============================================================================
# Genii DocuSeal — one-command cloud bootstrap
# Target: fresh Ubuntu 22.04/24.04 VM (2 vCPU / 4 GB RAM / 30 GB disk)
# Result: DocuSeal 3.3.7 (pinned digest) + Postgres 16 (pinned) + Caddy
#         serving HTTPS at https://doc.geniinow.com
#
# Usage (as root, or with sudo sh):
#   sh setup.sh                 # uses doc.geniinow.com
#   sh setup.sh sign.example.com
#
# Before running: create a DNS A record  doc.geniinow.com -> <this VM's IP>
# and wait until it resolves. Caddy cannot issue a certificate until DNS
# points here.
# ============================================================================
set -eu

DOMAIN="${1:-doc.geniinow.com}"
DOCUSEAL_IMAGE="docuseal/docuseal:3.3.7@sha256:d2e998dd1fbf9c462a1749df38e4b93f03f8bc552865aad6350d01511d450a65"
POSTGRES_IMAGE="postgres:16-alpine@sha256:81e77a4833487b8132fe4b00bedd39dc3f74b8641e387f19312a48f7de218c2e"

if [ "$(id -u)" != "0" ]; then
  echo "Run as root:  sudo sh setup.sh" >&2
  exit 1
fi

echo "==> 1/6  Checking DNS for ${DOMAIN}"
VM_IP="$(curl -fsS https://api.ipify.org || true)"
echo "    This VM's public IP appears to be: ${VM_IP:-unknown}"
echo "    Make sure ${DOMAIN} has an A record pointing at that IP."

echo "==> 2/7  Swap (small instances)"
MEM_MB="$(awk '/MemTotal/ {print int($2/1024)}' /proc/meminfo)"
if [ "${MEM_MB}" -lt 2048 ] && [ ! -f /swapfile ]; then
  fallocate -l 2G /swapfile && chmod 600 /swapfile && mkswap /swapfile >/dev/null && swapon /swapfile
  grep -q '/swapfile' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
  echo "    2GB swap added (host has ${MEM_MB} MB RAM)"
else
  echo "    no swap needed (host has ${MEM_MB} MB RAM)"
fi

echo "==> 3/7  Installing Docker"
if ! command -v docker >/dev/null 2>&1; then
  curl -fsSL https://get.docker.com | sh
fi
docker --version

echo "==> 4/7  Creating /opt/genii-docuseal"
install -d -m 0700 /opt/genii-docuseal
cd /opt/genii-docuseal

echo "==> 5/7  Writing Caddyfile, docker-compose.yml and .env (fresh secrets)"
DB_PASSWORD="$(head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n')"
SECRET_KEY_BASE="$(head -c 48 /dev/urandom | od -An -tx1 | tr -d ' \n')"

cat > Caddyfile <<EOF
${DOMAIN} {
	reverse_proxy docuseal:3000
}
EOF

cat > docker-compose.yml <<EOF
name: genii-docuseal

services:
  caddy:
    image: caddy:2-alpine
    restart: unless-stopped
    ports:
      - "80:80"
      - "443:443"
    volumes:
      - ./Caddyfile:/etc/caddy/Caddyfile:ro
      - caddy-data:/data
      - caddy-config:/config
    networks: [signing]
    depends_on: [docuseal]

  docuseal:
    image: ${DOCUSEAL_IMAGE}
    restart: unless-stopped
    expose:
      - "3000"        # internal only — Caddy is the only public door
    environment:
      DATABASE_URL: postgresql://docuseal:${DB_PASSWORD}@postgres:5432/docuseal
      SECRET_KEY_BASE: ${SECRET_KEY_BASE}
      HOST: ${DOMAIN}
      FORCE_SSL: "true"
    volumes:
      - docuseal-data:/data/docuseal
    networks: [signing]
    depends_on:
      postgres:
        condition: service_healthy

  postgres:
    image: ${POSTGRES_IMAGE}
    restart: unless-stopped
    environment:
      POSTGRES_USER: docuseal
      POSTGRES_PASSWORD: ${DB_PASSWORD}
      POSTGRES_DB: docuseal
    volumes:
      - pgdata:/var/lib/postgresql/data
    networks: [signing]
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U docuseal -d docuseal"]
      interval: 10s
      timeout: 5s
      retries: 5

networks:
  signing:

volumes:
  pgdata:
  docuseal-data:
  caddy-data:
  caddy-config:
EOF

umask 077
cat > .env <<EOF
# Genii DocuSeal host-local secrets — never commit, never paste into chat
DOCUSEAL_HOST=${DOMAIN}
DOCUSEAL_DB_PASSWORD=${DB_PASSWORD}
DOCUSEAL_SECRET_KEY_BASE=${SECRET_KEY_BASE}
EOF

echo "==> 6/7  Pulling pinned images"
docker pull "${DOCUSEAL_IMAGE}"
docker pull "${POSTGRES_IMAGE}"
docker pull caddy:2-alpine

echo "==> 7/7  Starting the stack"
docker compose up -d
sleep 10
docker compose ps
echo "public IP: $(curl -fsS --max-time 5 https://api.ipify.org || echo unknown)"

echo ""
echo "======================================================================"
echo " DocuSeal is starting. Next steps (human, ~5 minutes):"
echo ""
echo " 1. Open  https://${DOMAIN}  (first TLS issue can take ~60s;"
echo "    watch with:  docker compose logs -f caddy )"
echo " 2. Create YOUR admin account (first signup becomes the owner)."
echo "    Do this before sharing the URL — on OSS every account is admin."
echo " 3. Settings -> Email (SMTP): without this, signature invitations"
echo "    silently never arrive. For Google Workspace (homegenii.com):"
echo "    smtp.gmail.com : 465 SSL, login = a Google account + APP PASSWORD"
echo "    (myaccount.google.com/apppasswords — needs 2-Step Verification on)."
echo "    Send yourself a test from the SMTP settings page."
echo " 4. Settings -> Templates: create your first template, then send a"
echo "    test envelope to yourself and one colleague before real signers."
echo ""
echo " Backup:  ../backup.sh still applies — schedule it nightly and copy"
echo "          the recovery set off this VM (a backup on the same disk is"
echo "          not a backup). Restore rehearsal is still required once."
echo "======================================================================"
