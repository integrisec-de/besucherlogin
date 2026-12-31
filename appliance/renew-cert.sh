#!/usr/bin/env bash
# Erneuert das mitgelieferte self-signed TLS-Zertifikat (ECDSA P-384).
# Ein eigenes, im Adminbereich eingespieltes Zertifikat bleibt unangetastet.
#
#   sudo ./renew-cert.sh
#
# Danach zeigen Browser und Tablets die Zertifikatswarnung einmal neu an. Wer das
# alte Zertifikat auf Geräten hinterlegt hat, hinterlegt dort das neue.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$HERE/lib.sh"

require_root
detect_runtime
[ -f "$ENV_FILE" ] || die "Keine Installation gefunden ($ENV_FILE fehlt). Zuerst setup.sh ausführen."

DATA="$(env_get BESUCHERLOGIN_DATA)"; TLS="${DATA:-$DATA_DIR}/tls"
if [ ! -f "$TLS/cert.pem" ] || [ ! -f "$TLS/key.pem" ]; then
  die "Kein Zertifikat unter $TLS gefunden. setup.sh legt eins an."
fi
cert_is_ours "$TLS/cert.pem" \
  || die "Unter $TLS liegt ein eigenes Zertifikat. Bitte im Adminbereich unter TLS austauschen."

# Erst fertig erzeugen, dann tauschen: Bei einem Fehler bleibt das alte in Betrieb.
WORK="$(mktemp -d "$TLS/.neu.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
log "Erzeuge neues Zertifikat für $(cert_host)…"
create_cert "$WORK" || die "openssl-Zertifikatserstellung fehlgeschlagen – nichts geändert."
chown "$APP_UID:$APP_GID" "$WORK/key.pem" "$WORK/cert.pem"
chmod 600 "$WORK/key.pem"; chmod 644 "$WORK/cert.pem"

cp -p "$TLS/key.pem" "$WORK/key.alt"; cp -p "$TLS/cert.pem" "$WORK/cert.alt"
mv -f "$WORK/key.pem" "$TLS/key.pem"; mv -f "$WORK/cert.pem" "$TLS/cert.pem"

log "Starte Service neu…"
systemctl restart "$SERVICE" || true
if wait_healthy 30; then
  ok "Neues Zertifikat aktiv, gültig bis $(openssl x509 -in "$TLS/cert.pem" -noout -enddate | cut -d= -f2)."
  openssl x509 -in "$TLS/cert.pem" -noout -fingerprint -sha256
else
  warn "App nicht gesund – altes Zertifikat wird zurückgesetzt."
  mv -f "$WORK/key.alt" "$TLS/key.pem"; mv -f "$WORK/cert.alt" "$TLS/cert.pem"
  systemctl restart "$SERVICE" || true
  if wait_healthy 30; then die "Zertifikat nicht erneuert, das alte ist wieder aktiv."; fi
  die "App ist auch mit dem alten Zertifikat nicht gesund:  journalctl -u $SERVICE -e"
fi
