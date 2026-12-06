#!/usr/bin/env bash
# One-shot, idempotent setup for the Vibe Vetted backend on a fresh Ubuntu VPS.
# Safe to re-run: every step checks before it changes anything.
#
# Run from your laptop:
#   ssh root@NEW_IP 'DOMAIN=api.vibevetted.tech OPENAI_API_KEY=sk-... bash -s' < deploy/provision.sh
#
# Env vars:
#   DOMAIN          (required) public hostname for the API
#   OPENAI_API_KEY  (optional) written to backend/.env if that file doesn't exist yet
#   CERTBOT_EMAIL   (optional) Let's Encrypt expiry notices; omitted -> no email
#   REPO_URL        (optional) defaults to the public GitHub repo
set -euo pipefail

DOMAIN="${DOMAIN:?set DOMAIN, e.g. api.vibevetted.tech}"
REPO_URL="${REPO_URL:-https://github.com/jorisnls/vibevetted.git}"
APP_DIR=/opt/vibevetted
APP_USER=vibevetted
SERVICE=vibevetted-backend

log() { printf '\n\033[1;32m==> %s\033[0m\n' "$*"; }
export DEBIAN_FRONTEND=noninteractive

[[ $EUID -eq 0 ]] || { echo "run as root"; exit 1; }

log "System packages"
apt-get update -qq
apt-get install -y -qq git nginx certbot python3-certbot-nginx curl pipx software-properties-common

log "Python 3.11"
# requirements.txt pins pydantic_core 2.23.4, which has no wheels for Python >= 3.14,
# so we need a real 3.11 rather than the distro default.
if ! command -v python3.11 >/dev/null; then
  if ! apt-get install -y -qq python3.11 python3.11-venv 2>/dev/null; then
    add-apt-repository -y ppa:deadsnakes/ppa
    apt-get update -qq
    apt-get install -y -qq python3.11 python3.11-venv
  fi
fi
python3.11 --version

log "Swap (semgrep can spike memory on small boxes)"
if ! swapon --show | grep -q .; then
  fallocate -l 2G /swapfile && chmod 600 /swapfile && mkswap /swapfile && swapon /swapfile
  grep -q '^/swapfile' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
fi

log "semgrep (isolated via pipx so its deps don't clash with FastAPI's)"
export PIPX_HOME=/opt/pipx PIPX_BIN_DIR=/usr/local/bin
if command -v semgrep >/dev/null; then pipx upgrade semgrep || true; else pipx install semgrep; fi
semgrep --version

log "gitleaks"
case "$(uname -m)" in
  x86_64) GL_ARCH=x64 ;;
  aarch64|arm64) GL_ARCH=arm64 ;;   # Hetzner CAX (ARM) boxes
  *) echo "unsupported arch $(uname -m)"; exit 1 ;;
esac
GL_VERSION=$(curl -fsSL https://api.github.com/repos/gitleaks/gitleaks/releases/latest \
  | grep -oP '"tag_name":\s*"v\K[^"]+')
if [[ "$(gitleaks version 2>/dev/null || true)" != *"$GL_VERSION"* ]]; then
  tmp=$(mktemp -d)
  curl -fsSL -o "$tmp/gl.tgz" \
    "https://github.com/gitleaks/gitleaks/releases/download/v${GL_VERSION}/gitleaks_${GL_VERSION}_linux_${GL_ARCH}.tar.gz"
  tar -xzf "$tmp/gl.tgz" -C "$tmp" gitleaks
  install -m 755 "$tmp/gitleaks" /usr/local/bin/gitleaks
  rm -rf "$tmp"
fi
gitleaks version

log "Runtime user"
id "$APP_USER" >/dev/null 2>&1 || useradd -r -s /usr/sbin/nologin "$APP_USER"
install -d -o "$APP_USER" -g "$APP_USER" -m 700 "/home/$APP_USER"

log "App code"
# root runs git against a vibevetted-owned repo; tell git that's fine
git config --global --get-all safe.directory | grep -qx "$APP_DIR" \
  || git config --global --add safe.directory "$APP_DIR"
if [[ -d "$APP_DIR/.git" ]]; then
  git -C "$APP_DIR" fetch --depth=1 origin main
  git -C "$APP_DIR" reset --hard origin/main
else
  git clone --depth=1 "$REPO_URL" "$APP_DIR"
fi

log "Python venv + deps"
cd "$APP_DIR/backend"
[[ -d venv ]] || python3.11 -m venv venv
venv/bin/pip install -q --upgrade pip
venv/bin/pip install -q -r requirements.txt

log "backend/.env"
if [[ ! -f .env ]]; then
  if [[ -n "${OPENAI_API_KEY:-}" ]]; then
    printf 'OPENAI_API_KEY=%s\n' "$OPENAI_API_KEY" > .env
  else
    echo "OPENAI_API_KEY=" > .env
    echo "WARNING: no OPENAI_API_KEY given; edit $APP_DIR/backend/.env and restart $SERVICE"
  fi
fi
chmod 600 .env
chown -R "$APP_USER:$APP_USER" "$APP_DIR"

log "systemd service"
install -m 644 "$APP_DIR/deploy/$SERVICE.service" "/etc/systemd/system/$SERVICE.service"
systemctl daemon-reload
systemctl enable "$SERVICE"
systemctl restart "$SERVICE"

log "nginx"
# Only (re)write the site if certbot hasn't taken it over yet, so re-runs keep HTTPS.
SITE=/etc/nginx/sites-available/vibevetted
if [[ ! -f $SITE ]] || ! grep -q 'managed by Certbot' "$SITE"; then
  sed "s/__DOMAIN__/$DOMAIN/" "$APP_DIR/deploy/nginx-vibevetted.conf" > "$SITE"
fi
ln -sf "$SITE" /etc/nginx/sites-enabled/vibevetted
rm -f /etc/nginx/sites-enabled/default
nginx -t && systemctl reload nginx

log "Firewall"
if command -v ufw >/dev/null; then
  ufw allow OpenSSH >/dev/null
  ufw allow 'Nginx Full' >/dev/null
  ufw --force enable >/dev/null
fi

log "HTTPS"
MY_IP=$(curl -4 -fsS https://api.ipify.org)
DNS_IP=$(getent ahostsv4 "$DOMAIN" | awk 'NR==1{print $1}' || true)
if [[ "$DNS_IP" == "$MY_IP" ]]; then
  if [[ -n "${CERTBOT_EMAIL:-}" ]]; then email_args=(-m "$CERTBOT_EMAIL"); else email_args=(--register-unsafely-without-email); fi
  certbot --nginx -d "$DOMAIN" --non-interactive --agree-tos --redirect "${email_args[@]}"
else
  echo "SKIPPED: $DOMAIN resolves to '${DNS_IP:-nothing}', this box is $MY_IP."
  echo "Point the DNS A record at $MY_IP, wait for it to propagate, then re-run this script."
fi

log "Health check"
sleep 2
curl -fsS http://127.0.0.1:8000/health && echo
echo "Done."
