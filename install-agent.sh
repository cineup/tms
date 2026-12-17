#!/bin/sh
# cineup TMS Agent installieren: einmal je Kino, auf der NAS des Kinos (Synology DSM 7 mit Container Manager) oder
# einem Linux-Rechner mit Docker im Control-Netz des Kinos. Aufruf per SSH:
#
#   curl -fsSL https://raw.githubusercontent.com/cineup/tms/main/install-agent.sh | sudo sh
#
# Vorher im TMS das Kino anlegen und unter Konfiguration > Netz und Agent ein Agent-Token erzeugen.
# Ohne Rückfragen (Werte aus der Umgebung): CINEUP_YES=1, dazu AGENT_DIR, TMS_ADDRESS, AGENT_TOKEN, AGENT_SHARES
# sowie für den Eingang von anderen Kinos AGENT_INBOX (Freigabe/Ordner) und AGENT_INBOX_USER.
set -eu
umask 022  # Updater-Skript läuft als root: nie für andere schreibbar anlegen
PATH=/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:$PATH
RAW=${CINEUP_RAW:-https://raw.githubusercontent.com/cineup/tms/main}
IMAGE=${TMS_AGENT_IMAGE:-ghcr.io/cineup/tms-agent:stable}
YES=${CINEUP_YES:-0}

say() { printf '%s\n' "$*"; }
fail() { printf '\nAbbruch: %s\n' "$*" >&2; exit 1; }
ask() {
  if [ "$YES" = 1 ] || [ ! -r /dev/tty ]; then printf '%s' "$2"; return; fi
  printf '%s [%s]: ' "$1" "$2" > /dev/tty
  read -r a < /dev/tty || a=""
  printf '%s' "${a:-$2}"
}
ask_secret() {  # ohne Echo
  if [ "$YES" = 1 ] || [ ! -r /dev/tty ]; then printf ''; return; fi
  printf '%s: ' "$1" > /dev/tty
  stty -echo < /dev/tty 2>/dev/null || true
  read -r a < /dev/tty || a=""
  stty echo < /dev/tty 2>/dev/null || true
  printf '\n' > /dev/tty
  printf '%s' "$a"
}
fetch() { curl -fsSL "$1" -o "$2" || fail "Laden von $1 gescheitert"; }

say "cineup TMS Agent: Installation"
say ""
[ "$(id -u)" = 0 ] || fail "Bitte mit sudo starten"
command -v docker >/dev/null || fail "Docker fehlt (Synology: Paket Container Manager installieren)"
docker compose version >/dev/null 2>&1 || fail "docker compose fehlt"
command -v curl >/dev/null || fail "curl fehlt"
case "$(uname -m)" in x86_64|amd64) ;; *) fail "Nur Intel/AMD (x86_64) wird unterstützt, hier: $(uname -m)";; esac
if docker ps -a --format '{{.Names}}' | grep -qx tms-agent; then fail "Es gibt schon einen Container namens tms-agent"; fi

if [ -d /volume1 ]; then default_dir=/volume1/docker/tms-agent; else default_dir=/opt/cineup/tms-agent; fi
DIR=${AGENT_DIR:-$(ask "Ordner" "$default_dir")}
ADDRESS=${TMS_ADDRESS:-$(ask "Adresse des TMS (z. B. 10.8.0.1:8090 oder https://tms.kino.de)" "")}
TOKEN=${AGENT_TOKEN:-$(ask_secret "Agent-Token aus dem TMS (Konfiguration > Netz und Agent)")}

case "$DIR" in /*) ;; *) fail "Ordner bitte als absoluten Pfad angeben";; esac
[ -n "$ADDRESS" ] || fail "Adresse des TMS fehlt"
[ -n "$TOKEN" ] || fail "Agent-Token fehlt"
[ -s "$DIR/state/token" ] && fail "In $DIR ist schon ein Agent eingerichtet"
# Adresse -> WebSocket des TMS: https -> wss, http oder ohne Schema -> ws
case "$ADDRESS" in
  https://*) URL="wss://${ADDRESS#https://}" ;;
  http://*) URL="ws://${ADDRESS#http://}" ;;
  ws://*|wss://*) URL=$ADDRESS ;;
  *) URL="ws://$ADDRESS" ;;
esac
URL="${URL%/}"
case "$URL" in */api/agent/ws) ;; *) URL="$URL/api/agent/ws" ;; esac
probe=$(echo "$URL" | sed -e 's|^wss://|https://|' -e 's|^ws://|http://|' -e 's|/api/agent/ws$|/api/health|')
curl -fsS --max-time 10 "$probe" >/dev/null 2>&1 || say "Hinweis: $probe antwortet nicht (VPN? Adresse?). Der Agent versucht es weiter."

# Freigaben der NAS für DCP-Prüfung, Tonmessung und "Auf NAS holen" (nur lesend eingebunden unter /nas/<Name>)
SHARES=${AGENT_SHARES-}
if [ -z "${AGENT_SHARES+x}" ] && [ -d /volume1 ]; then
  found=$(find /volume1 -mindepth 1 -maxdepth 1 -type d ! -name '@*' ! -name '#*' ! -name docker ! -name homes \
    -exec basename {} \; 2>/dev/null | sort | tr '\n' ' ')
  say ""
  say "Freigaben auf dieser NAS: ${found:-keine}"
  SHARES=$(ask "Freigaben mit DCPs (durch Leerzeichen getrennt, leer = keine)" "")
fi
volumes=""
for s in $SHARES; do
  [ -d "/volume1/$s" ] || fail "Freigabe /volume1/$s gibt es nicht"
  volumes="$volumes      - /volume1/$s:/nas/$s:ro
"
done

# Eingang für DCPs anderer Kinos (Kino zu Kino): einziger Ordner mit Schreibrecht. Später geht es mit agent-inbox.sh
INBOX=${AGENT_INBOX-}
if [ -z "${AGENT_INBOX+x}" ] && [ -n "$SHARES" ]; then
  INBOX=$(ask "Eingang für DCPs anderer Kinos (Freigabe/Ordner, z. B. content/iroh, leer = keiner)" "")
fi
if [ -n "$INBOX" ]; then
  INBOX=${INBOX#/volume1}; INBOX=${INBOX#/}; INBOX=${INBOX%/}
  case "$INBOX" in
    *..*|*//*|*[!A-Za-z0-9\ ._/-]*) fail "Eingang: nur Buchstaben, Ziffern, Leerzeichen, Punkt, - und _" ;;
    ?*/?*) ;;
    *) fail "Eingang: bitte einen Ordner in einer Freigabe angeben, z. B. content/iroh" ;;
  esac
  case " $SHARES " in *" ${INBOX%%/*} "*) ;; *) fail "Eingang: ${INBOX%%/*} ist keine der angegebenen Freigaben" ;; esac
  INBOX_USER=${AGENT_INBOX_USER:-$(ask "FTP-Benutzer für das TMS auf dieser NAS (bekommt den Ordner)" "")}
  id "$INBOX_USER" >/dev/null 2>&1 || fail "Eingang: Benutzer '$INBOX_USER' gibt es auf dieser NAS nicht"
  volumes="$volumes      - /volume1/$INBOX:/nas/$INBOX
"
fi

say ""
say "== Ordner $DIR"
mkdir -p "$DIR/state"
chmod 755 "$DIR"
chmod 700 "$DIR/state"
if [ -n "$INBOX" ]; then
  # Muss vor dem Start da sein, sonst startet Docker den Agent nicht
  mkdir -p "/volume1/$INBOX"
  chown "$INBOX_USER:$(id -gn "$INBOX_USER")" "/volume1/$INBOX"
  chmod 755 "/volume1/$INBOX"
fi
fetch "$RAW/updater.sh" "$DIR/updater.sh"
chmod 644 "$DIR/updater.sh"
umask 077
printf '%s\n' "$TOKEN" > "$DIR/state/token"
umask 022
cat > "$DIR/.env" <<EOF
TMS_URL=$URL
TMS_AGENT_IMAGE=$IMAGE
AGENT_DIR=$DIR
EOF

{
  cat <<'EOF'
# cineup TMS Agent und Updater. Angelegt von install-agent.sh, Einstellungen in .env, Token in state/token.
# Updates: im TMS unter Konfiguration > Netz und Agent.
name: tms-agent

services:
  agent:
    image: ${TMS_AGENT_IMAGE:-ghcr.io/cineup/tms-agent:stable}
    container_name: tms-agent
    # Host-Netz: Control-Netz (Geräte, VPN) und Storage-Netz, Netzsuche per Broadcast
    network_mode: host
    init: true
    restart: unless-stopped
    environment:
      TMS_URL: ${TMS_URL:?TMS_URL in .env setzen}
      TZ: ${TZ:-Europe/Berlin}
    volumes:
      - ${AGENT_DIR}/state:/state
EOF
  printf '%s' "$volumes"
  cat <<'EOF'
    logging:
      driver: json-file
      options: { max-size: "10m", max-file: "3" }

  # Führt Updates aus, die das TMS über den Agent in Auftrag gibt. Nur dieser Container hat Zugriff auf Docker.
  updater:
    image: docker:27-cli
    container_name: tms-agent-updater
    network_mode: host
    init: true
    restart: unless-stopped
    entrypoint: ["sh", "${AGENT_DIR}/updater.sh"]
    environment:
      PROJECT_DIR: ${AGENT_DIR}
      AGENT_REPO: ghcr.io/cineup/tms-agent
      STATE_DIR: /state
      TZ: ${TZ:-Europe/Berlin}
    volumes:
      - /var/run/docker.sock:/var/run/docker.sock
      - ${AGENT_DIR}:${AGENT_DIR}
      - ${AGENT_DIR}/state:/state
    logging:
      driver: json-file
      options: { max-size: "2m", max-file: "2" }
EOF
} > "$DIR/docker-compose.yml"

say "== Image laden"
docker pull -q "$IMAGE" >/dev/null 2>&1 || docker image inspect "$IMAGE" >/dev/null 2>&1 || fail "Image $IMAGE nicht ladbar"
say "== Start"
( cd "$DIR" && docker compose up -d >/dev/null )

connected=0
for _ in $(seq 1 45); do
  if [ -f "$DIR/state/heartbeat" ]; then connected=1; break; fi
  sleep 2
done
say ""
if [ "$connected" = 1 ]; then
  say "Fertig: Agent läuft und ist mit dem TMS verbunden ($URL)."
  say "Im TMS: Geräte unter Konfiguration > Säle und Geräte anlegen oder per Netzsuche finden."
else
  say "Agent läuft, aber noch nicht mit dem TMS verbunden. Protokoll: docker logs tms-agent"
  say "Häufig: VPN fehlt, Adresse falsch oder Token schon ersetzt."
fi
if [ -n "$INBOX" ]; then say "Eingang: im TMS bei der NAS den Ordner /$INBOX anlegen, \"Eingang von anderen Kinos\" einschalten."; fi
say "Ordner: $DIR (state/ nie löschen: Schlüssel des Agents, sonst Zugangsdaten der Geräte neu eingeben)"
