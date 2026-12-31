#!/usr/bin/env bash
# Gemeinsame Konfiguration + Helfer für die Besucherlogin-Appliance-Scripts.
# Wird von setup.sh / update.sh / rollback.sh / backup.sh / renew-cert.sh per `source` geladen.

set -euo pipefail

# ---- Konfiguration (alles per Umgebungsvariable überschreibbar) -------------
# Hinweis: Der GHCR-Namespace richtet sich nach dem GitHub-Owner. Das Repo liegt
# unter der Organisation "integrisec-de" -> Default unten. Fuer einen eigenen
# Namespace entsprechend setzen:
#   export BESUCHERLOGIN_IMAGE=ghcr.io/<eigener-owner>/besucherlogin
# Nach der Installation gilt der Wert aus dem Env-File weiter (siehe unten: IMAGE).
DEFAULT_IMAGE="ghcr.io/integrisec-de/besucherlogin"
DATA_DIR="${BESUCHERLOGIN_DATA:-/opt/besucherlogin/data}"
BACKUP_DIR="${BESUCHERLOGIN_BACKUPS:-/opt/besucherlogin/backups}"
ENV_FILE="${BESUCHERLOGIN_ENVFILE:-/etc/besucherlogin/besucherlogin.env}"
UNIT_FILE="${BESUCHERLOGIN_UNIT:-/etc/systemd/system/besucherlogin.service}"
CONTAINER="besucherlogin"
SERVICE="besucherlogin.service"
APP_UID=10001
APP_GID=10001

# ---- Ausgabe ----------------------------------------------------------------
c_blue=$'\033[34m'; c_green=$'\033[32m'; c_red=$'\033[31m'; c_yellow=$'\033[33m'; c_0=$'\033[0m'
log()  { printf '%s==>%s %s\n' "$c_blue"   "$c_0" "$*"; }
ok()   { printf '%s  ok%s %s\n' "$c_green"  "$c_0" "$*"; }
warn() { printf '%s  !!%s %s\n' "$c_yellow" "$c_0" "$*" >&2; }
die()  { printf '%sFehler:%s %s\n' "$c_red" "$c_0" "$*" >&2; exit 1; }

require_root() { [ "$(id -u)" -eq 0 ] || die "Bitte als root ausführen (rootful Podman/Docker), z. B. mit sudo."; }

detect_runtime() {
  if   command -v podman >/dev/null 2>&1; then CR=podman; CR_BIN="$(command -v podman)"
  elif command -v docker >/dev/null 2>&1; then CR=docker; CR_BIN="$(command -v docker)"
  else die "Weder podman noch docker gefunden. Container-Runtime installieren."; fi
}

# Einzelnen Wert aus dem Env-File lesen (z. B. aktuelles Tag).
env_get() { [ -f "$ENV_FILE" ] && sed -n "s/^$1=//p" "$ENV_FILE" | tail -n1 || true; }

# Image-Quelle: Umgebungsvariable, sonst die der Installation, sonst der Default.
IMAGE="${BESUCHERLOGIN_IMAGE:-$(env_get BESUCHERLOGIN_IMAGE)}"
IMAGE="${IMAGE:-$DEFAULT_IMAGE}"

# Schlüssel im Env-File idempotent setzen/ersetzen.
env_set() {
  local key="$1" val="$2"
  install -d -m 700 "$(dirname "$ENV_FILE")"
  [ -f "$ENV_FILE" ] || { : > "$ENV_FILE"; }
  chmod 600 "$ENV_FILE"
  if grep -q "^$key=" "$ENV_FILE"; then
    sed -i "s|^$key=.*|$key=$val|" "$ENV_FILE"
  else
    printf '%s=%s\n' "$key" "$val" >> "$ENV_FILE"
  fi
}

# Schlüssel aus dem Env-File entfernen. Rueckgabe 0 = entfernt, 1 = war nicht da.
env_unset() {
  local key="$1"
  [ -f "$ENV_FILE" ] || return 1
  grep -q "^$key=" "$ENV_FILE" || return 1
  sed -i "/^$key=/d" "$ENV_FILE"
}

# Daten und Backups enthalten Besucherdaten und Passwort-Hashes: Zugriff nur fuer
# den Container-Benutzer bzw. root, nicht fuer andere Benutzer der VM.
protect_dirs() {
  local data; data="$(env_get BESUCHERLOGIN_DATA)"; data="${data:-$DATA_DIR}"
  if [ -d "$data" ]; then chmod 700 "$data"; fi
  if [ -d "$BACKUP_DIR" ]; then chmod 700 "$BACKUP_DIR"; fi
}

# ---- Self-signed Zertifikat --------------------------------------------------
# 825 Tage: laengere Laufzeiten lehnen Apple-Geraete auch dann ab, wenn das
# Zertifikat dort als vertrauenswuerdig hinterlegt ist.
CERT_DAYS=825

cert_host() { printf '%s' "${BESUCHERLOGIN_HOSTNAME:-$(hostname -f 2>/dev/null || hostname)}"; }

# Schreibt key.pem und cert.pem (ECDSA P-384) in den angegebenen Ordner.
create_cert() {
  local dir="$1" host ip san
  host="$(cert_host)"
  ip="$(hostname -I 2>/dev/null | awk '{print $1}')" || ip=""
  san="DNS:${host},DNS:localhost"
  if [ -n "$ip" ]; then san="${san},IP:${ip}"; fi
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-384 -sha384 -nodes -days "$CERT_DAYS" \
    -keyout "$dir/key.pem" -out "$dir/cert.pem" \
    -subj "/CN=${host}" -addext "subjectAltName=${san}" -addext "extendedKeyUsage=serverAuth" \
    >/dev/null 2>&1
}

# Stammt das Zertifikat aus setup.sh / renew-cert.sh? (self-signed und "localhost"
# im SAN). Vom Kunden eingespielte Zertifikate fassen die Scripts nie an.
cert_is_ours() {
  local cert="$1" subject issuer
  subject="$(openssl x509 -in "$cert" -noout -subject 2>/dev/null)" || return 1
  issuer="$(openssl x509 -in "$cert" -noout -issuer 2>/dev/null)" || return 1
  [ "${subject#subject=}" = "${issuer#issuer=}" ] || return 1
  openssl x509 -in "$cert" -noout -text 2>/dev/null | grep -qE 'DNS:localhost(,|$)'
}

# Hinweis, wenn das mitgelieferte Zertifikat erneuert werden sollte. Bewusst kein
# automatischer Tausch: Geraete, die das alte Zertifikat kennen, warnen danach neu.
cert_hint() {
  local cert="$1" why=""
  if [ ! -f "$cert" ] || ! cert_is_ours "$cert"; then return 0; fi
  if ! openssl x509 -in "$cert" -noout -checkend $((90 * 86400)) >/dev/null 2>&1; then
    why="läuft in weniger als 90 Tagen ab oder ist abgelaufen"
  elif openssl x509 -in "$cert" -noout -text 2>/dev/null | grep -q 'rsaEncryption'; then
    why="nutzt noch RSA"
  fi
  if [ -n "$why" ]; then
    warn "Das self-signed Zertifikat $why. Erneuern:  sudo ./renew-cert.sh"
  fi
}

# Wartet, bis die App im laufenden Container gesund antwortet (Default 30x2s).
wait_healthy() {
  local tries="${1:-30}" i
  for ((i=1; i<=tries; i++)); do
    if "$CR" exec "$CONTAINER" node -e \
      "process.env.NODE_TLS_REJECT_UNAUTHORIZED='0';fetch('https://127.0.0.1:8443/branding').then(r=>process.exit(r.ok?0:1)).catch(()=>process.exit(1))" \
      >/dev/null 2>&1; then
      return 0
    fi
    sleep 2
  done
  return 1
}
