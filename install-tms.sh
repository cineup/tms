#!/bin/sh
# cineup TMS installieren: einmal je Organisation, auf einer Synology (DSM 7, Container Manager) oder einem
# Linux-Rechner mit Docker. Aufruf per SSH:
#
#   curl -fsSL https://raw.githubusercontent.com/cineup/tms/main/install-tms.sh | sudo sh
#
# Legt einen Ordner mit docker-compose.yml, .env, Updater und Datenordner an, startet TMS und Updater und zeigt
# Adresse, erste Anmeldung und Kennung der Installation (für die Lizenz).
# Ohne Rückfragen (Werte aus der Umgebung): CINEUP_YES=1, dazu TMS_DIR, TMS_PORT, TMS_ORG_NAME, TMS_ADMIN_EMAIL.
set -eu
umask 022  # Updater-Skript läuft als root: nie für andere schreibbar anlegen
PATH=/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:$PATH
RAW=${CINEUP_RAW:-https://raw.githubusercontent.com/cineup/tms/main}
IMAGE=${TMS_IMAGE:-ghcr.io/cineup/tms:stable}
YES=${CINEUP_YES:-0}

say() { printf '%s\n' "$*"; }
fail() { printf '\nAbbruch: %s\n' "$*" >&2; exit 1; }
ask() {  # ask <Frage> <Standard> -> Antwort (Standard bei Enter oder ohne Rückfragen)
  if [ "$YES" = 1 ] || [ ! -r /dev/tty ]; then printf '%s' "$2"; return; fi
  printf '%s [%s]: ' "$1" "$2" > /dev/tty
  read -r a < /dev/tty || a=""
  printf '%s' "${a:-$2}"
}
random() { od -An -N"$1" -tx1 /dev/urandom | tr -d ' \n'; }
fetch() { curl -fsSL "$1" -o "$2" || fail "Laden von $1 gescheitert"; }

say "cineup TMS: Installation"
say ""
[ "$(id -u)" = 0 ] || fail "Bitte mit sudo starten"
command -v docker >/dev/null || fail "Docker fehlt (Synology: Paket Container Manager installieren)"
docker compose version >/dev/null 2>&1 || fail "docker compose fehlt"
command -v curl >/dev/null || fail "curl fehlt"
case "$(uname -m)" in x86_64|amd64) ;; *) fail "Nur Intel/AMD (x86_64) wird unterstützt, hier: $(uname -m)";; esac

if [ -d /volume1 ]; then default_dir=/volume1/docker/tms; else default_dir=/opt/cineup/tms; fi
DIR=${TMS_DIR:-$(ask "Ordner" "$default_dir")}
PORT=${TMS_PORT:-$(ask "Port der Oberfläche" "8090")}
ORG=${TMS_ORG_NAME:-$(ask "Name der Organisation (z. B. Kinobetreiber)" "Kino")}
EMAIL=${TMS_ADMIN_EMAIL:-$(ask "E-Mail des ersten Administrators" "admin@kino.local")}

case "$DIR" in /*) ;; *) fail "Ordner bitte als absoluten Pfad angeben";; esac
echo "$PORT" | grep -Eq '^[0-9]{2,5}$' || fail "Port ungültig: $PORT"
[ -e "$DIR/data/tms.db" ] && fail "In $DIR ist schon ein TMS installiert. Updates laufen über die Oberfläche (Konfiguration > Lizenz)."
if docker ps -a --format '{{.Names}}' | grep -qx tms; then fail "Es gibt schon einen Container namens tms"; fi

say ""
say "== Ordner $DIR"
mkdir -p "$DIR/data/updater"
chmod 755 "$DIR"
chmod 750 "$DIR/data"
fetch "$RAW/updater.sh" "$DIR/updater.sh"
chmod 644 "$DIR/updater.sh"

if [ ! -f "$DIR/.env" ]; then
  umask 077
  cat > "$DIR/.env" <<EOF
# cineup TMS. TMS_SECRET_KEY nie weitergeben, ein neuer Wert meldet alle Benutzer ab.
TMS_SECRET_KEY=$(random 32)
TMS_IMAGE=$IMAGE
TMS_PORT=$PORT
TMS_DIR=$DIR
EOF
  umask 022
fi

cat > "$DIR/docker-compose.yml" <<'EOF'
# cineup TMS (Backend mit Oberfläche) und Updater. Angelegt von install-tms.sh, Einstellungen in .env.
# Updates: in der Oberfläche unter Konfiguration > Lizenz. Sicherung: Ordner data kopieren.
name: tms

services:
  tms:
    image: ${TMS_IMAGE:-ghcr.io/cineup/tms:stable}
    container_name: tms
    init: true
    restart: unless-stopped
    ports:
      - "${TMS_PORT:-8090}:8000"
    environment:
      TMS_SECRET_KEY: ${TMS_SECRET_KEY:?TMS_SECRET_KEY in .env setzen}
      TMS_SEED_DEMO: "false"
      TMS_CORS_ORIGINS: '[]'
      TMS_UPDATER_DIR: /data/updater
      # Nur beim allerersten Start gesetzt (install-tms.sh), danach leer
      TMS_ORG_NAME: ${TMS_ORG_NAME-}
      TMS_ADMIN_EMAIL: ${TMS_ADMIN_EMAIL-}
      TMS_ADMIN_PASSWORD: ${TMS_ADMIN_PASSWORD-}
      TZ: ${TZ:-Europe/Berlin}
    volumes:
      - ${TMS_DIR:?TMS_DIR in .env setzen}/data:/data
    logging:
      driver: json-file
      options: { max-size: "10m", max-file: "3" }

  # Führt Updates aus, die das TMS in Auftrag gibt (Datei data/updater/request). Nur dieser Container hat Zugriff auf
  # Docker. Zieht die öffentlichen Images ohne Anmeldung.
  updater:
    image: docker:27-cli
    container_name: tms-updater
    init: true
    restart: unless-stopped
    entrypoint: ["sh", "${TMS_DIR}/updater.sh"]
    environment:
      PROJECT_DIR: ${TMS_DIR}
      TMS_PROJECT_DIR: ${TMS_DIR}
      TMS_REPO: ghcr.io/cineup/tms
      STATE_DIR: /state
      TZ: ${TZ:-Europe/Berlin}
    volumes:
      - /var/run/docker.sock:/var/run/docker.sock
      - ${TMS_DIR}:${TMS_DIR}
      - ${TMS_DIR}/data:/state
    logging:
      driver: json-file
      options: { max-size: "2m", max-file: "2" }
EOF

say "== Image laden"
docker pull -q "$IMAGE" >/dev/null 2>&1 || docker image inspect "$IMAGE" >/dev/null 2>&1 || fail "Image $IMAGE nicht ladbar"

PASSWORD=$(random 9)
say "== Erster Start"
( cd "$DIR" && TMS_ORG_NAME="$ORG" TMS_ADMIN_EMAIL="$EMAIL" TMS_ADMIN_PASSWORD="$PASSWORD" docker compose up -d >/dev/null )
ok=0
for _ in $(seq 1 90); do
  if curl -fsS "http://127.0.0.1:$PORT/api/health" >/dev/null 2>&1; then ok=1; break; fi
  sleep 2
done
[ "$ok" = 1 ] || { docker logs tms 2>&1 | tail -20; fail "TMS antwortet nicht"; }
# Den Container ohne das Passwort neu erzeugen, damit es nicht in den Einstellungen des Containers stehen bleibt
( unset TMS_ORG_NAME TMS_ADMIN_EMAIL TMS_ADMIN_PASSWORD; cd "$DIR" && docker compose up -d --force-recreate tms >/dev/null )
for _ in $(seq 1 60); do
  if curl -fsS "http://127.0.0.1:$PORT/api/health" >/dev/null 2>&1; then break; fi
  sleep 2
done

# Kennung der Installation für die Lizenz
token=$(curl -fsS "http://127.0.0.1:$PORT/api/auth/login" -H 'Content-Type: application/json' \
  -d "{\"email\":\"$EMAIL\",\"password\":\"$PASSWORD\"}" | sed -n 's/.*"access_token":"\([^"]*\)".*/\1/p')
inst=""
[ -n "$token" ] && inst=$(curl -fsS "http://127.0.0.1:$PORT/api/license" -H "Authorization: Bearer $token" \
  | sed -n 's/.*"installation_id":"\([^"]*\)".*/\1/p')
version=$(curl -fsS "http://127.0.0.1:$PORT/api/health" | sed -n 's/.*"version":"\([^"]*\)".*/\1/p')
ip=$(ip route get 1.1.1.1 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p')

say ""
say "Fertig: cineup TMS ${version:-} läuft."
say ""
say "  Oberfläche:   http://${ip:-<Adresse dieses Rechners>}:$PORT"
say "  Anmeldung:    $EMAIL"
say "  Passwort:     $PASSWORD   (nur jetzt angezeigt, nach der Anmeldung unter Mein Konto ändern)"
[ -n "$inst" ] && say "  Installation: $inst   (an cineup schicken, die Lizenz kommt per Mail)"
say ""
say "Nächste Schritte: Kino und Säle anlegen, unter Konfiguration > Netz und Agent ein Agent-Token erzeugen und den"
say "Agent im Kino installieren (install-agent.sh). Ohne Lizenz ist das TMS 14 Tage voll nutzbar."
say "Ordner: $DIR (Sicherung: $DIR/data)"
