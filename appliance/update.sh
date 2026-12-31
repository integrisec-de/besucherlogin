#!/usr/bin/env bash
# Update auf ein neues Image-Tag – mit DB-Backup davor und automatischem
# Rollback, falls die neue Version nicht gesund wird.
#
#   sudo ./update.sh v1.1.0
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$HERE/lib.sh"

NEW_TAG="${1:-}"; [ -n "$NEW_TAG" ] || die "Aufruf: update.sh <TAG>   (z. B. v1.1.0)"
require_root
detect_runtime
[ -f "$ENV_FILE" ] || die "Keine Installation gefunden ($ENV_FILE fehlt). Zuerst setup.sh ausführen."

# Migration: Die Lizenzierung ist entfallen. Veraltete Variablen und Unit-Flags
# werden aktiv entfernt - ein blosser Hinweis wuerde ueberlesen.
for k in LICENSE_MODE LICENSE_API; do
  if env_unset "$k"; then ok "Veraltete Variable $k aus $ENV_FILE entfernt."; fi
done
if [ -f "$UNIT_FILE" ] && grep -qE "LICENSE_MODE|LICENSE_API" "$UNIT_FILE"; then
  sed -i 's| -e LICENSE_MODE=${LICENSE_MODE}||g; s| -e LICENSE_API=${LICENSE_API}||g' "$UNIT_FILE"
  systemctl daemon-reload
  ok "Veraltete Lizenz-Parameter aus $UNIT_FILE entfernt."
fi

# Migration: Startpasswort nicht mehr als Argument uebergeben (sonst in der
# Prozessliste sichtbar), Datenverzeichnisse fuer andere Benutzer sperren.
if [ -f "$UNIT_FILE" ] && grep -qF -- '-e ADMIN_PASSWORD=${ADMIN_PASSWORD}' "$UNIT_FILE"; then
  sed -i 's| -e ADMIN_PASSWORD=${ADMIN_PASSWORD}| -e ADMIN_PASSWORD|' "$UNIT_FILE"
  systemctl daemon-reload
  ok "Uebergabe des Startpassworts in $UNIT_FILE umgestellt."
fi
protect_dirs

CUR_TAG="$(env_get BESUCHERLOGIN_TAG)"; [ -n "$CUR_TAG" ] || die "Aktuelles Tag nicht ermittelbar."
log "Aktuell: $CUR_TAG   →   Neu: $NEW_TAG"
[ "$CUR_TAG" = "$NEW_TAG" ] && warn "Ziel-Tag entspricht dem aktuellen Tag."

# 1) DB-Backup VOR dem Update
log "Erstelle DB-Backup…"
"$HERE/backup.sh" || die "Backup fehlgeschlagen – Update abgebrochen, nichts geändert."

# 2) Neues Image zuerst holen (Pull-Fehler stoppt VOR der Downtime)
log "Hole $IMAGE:$NEW_TAG"
"$CR" pull "$IMAGE:$NEW_TAG" || die "Pull fehlgeschlagen – nichts geändert."

# 3) Umschalten: vorheriges Tag merken, neues setzen, Service neu starten
OLD_PREV_TAG="$(env_get BESUCHERLOGIN_PREV_TAG)"
OLD_IMAGE="$(env_get BESUCHERLOGIN_IMAGE)"
# Gleiches Tag nochmal: vorheriges Tag behalten, sonst zeigt rollback.sh auf sich selbst.
if [ "$CUR_TAG" != "$NEW_TAG" ]; then env_set BESUCHERLOGIN_PREV_TAG "$CUR_TAG"; fi
env_set BESUCHERLOGIN_IMAGE "$IMAGE"
env_set BESUCHERLOGIN_TAG "$NEW_TAG"
log "Starte Service mit $NEW_TAG neu…"
systemctl restart "$SERVICE"

# 4) Health prüfen – sonst automatischer Rollback aufs alte Tag
if wait_healthy 30; then
  ok "Update auf $NEW_TAG erfolgreich (Backup unter $BACKUP_DIR, vorher $CUR_TAG)."
  DATA="$(env_get BESUCHERLOGIN_DATA)"
  cert_hint "${DATA:-$DATA_DIR}/tls/cert.pem"
else
  warn "Neue Version nicht gesund – automatischer Rollback auf $CUR_TAG."
  env_set BESUCHERLOGIN_TAG "$CUR_TAG"
  env_set BESUCHERLOGIN_IMAGE "${OLD_IMAGE:-$IMAGE}"
  # Vorheriges Tag zuruecknehmen, sonst zeigt rollback.sh auf die aktuelle Version.
  if [ -n "$OLD_PREV_TAG" ]; then env_set BESUCHERLOGIN_PREV_TAG "$OLD_PREV_TAG"
  else env_unset BESUCHERLOGIN_PREV_TAG || true; fi
  systemctl restart "$SERVICE"
  if wait_healthy 30; then
    warn "Rollback auf $CUR_TAG erfolgreich. Das Update ($NEW_TAG) wurde verworfen."
    exit 1
  else
    die "Auch der Rollback ist nicht gesund. Manuell prüfen:  journalctl -u $SERVICE -e"
  fi
fi
