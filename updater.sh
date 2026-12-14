#!/bin/sh
# Updater neben dem Agent (Dienst "updater" in docker-compose.yml). Nur dieser Container hat Zugriff auf Docker.
#
# Der Agent stellt Aufträge als Datei <state>/updater/request (Zeilen key=value, Rechte 600):
#   id=<kennung>  action=update  tag=<image-tag> [target=tms]   Image ziehen, Agent (bzw. TMS) bei Änderung neu starten
# Das Ergebnis steht danach in <state>/updater/result (id, state, message, at). state:
#   pulling, restarting, done, current (schon aktuell), failed
# Updates nur auf Auftrag aus dem TMS (Oberfläche), kein nächtliches Update.
#
# Er startet nur den Dienst "agent" dieses Projekts neu und, wenn TMS_PROJECT_DIR gesetzt ist, den Dienst "tms" im
# Projekt des TMS auf derselben NAS (docs/tms-docker-synology.md). Nur Image-Tags aus [A-Za-z0-9._-].
set -u
PROJECT_DIR=${PROJECT_DIR:-/volume1/docker/tms-agent}
STATE=${STATE_DIR:-/state}/updater
AGENT_REPO=${AGENT_REPO:-ghcr.io/cineup/tms-agent}
TMS_PROJECT_DIR=${TMS_PROJECT_DIR:-}
TMS_REPO=${TMS_REPO:-ghcr.io/cineup/tms}

mkdir -p "$STATE"
cd "$PROJECT_DIR" || { echo "Projektordner $PROJECT_DIR fehlt"; exit 1; }

log() { echo "$(date '+%F %T') $*"; }
field() { sed -n "s/^$1=//p" "$2" | head -n 1; }

result() {  # result <id> <state> <message>
  printf 'id=%s\nstate=%s\nmessage=%s\nat=%s\n' "$1" "$2" "$(echo "$3" | tr '\n' ' ' | cut -c1-500)" "$(date +%s)" > "$STATE/result.tmp"
  mv "$STATE/result.tmp" "$STATE/result"
  log "$2: $3"
}

valid_tag() { echo "$1" | grep -Eq '^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$'; }

current_image() { docker inspect -f '{{.Config.Image}}' tms-agent 2>/dev/null; }

# Image-Zeile in .env setzen, damit Container Manager ("Erstellen") und update-agent.sh dieselbe Version nehmen
set_env_image() {
  if grep -q '^TMS_AGENT_IMAGE=' .env 2>/dev/null; then
    sed "s|^TMS_AGENT_IMAGE=.*|TMS_AGENT_IMAGE=$1|" .env > .env.tmp && cat .env.tmp > .env && rm -f .env.tmp
  else
    echo "TMS_AGENT_IMAGE=$1" >> .env
  fi
}

# Nach einem Update: Images unserer Repositories (auch der alten bis 0.1.29) löschen, die kein Container mehr nutzt.
# "docker image prune" allein entfernt nur Images ohne Tag, alte Versionen mit Tag blieben sonst liegen.
cleanup_images() {
  used=$(docker ps -aq | xargs -r docker inspect -f '{{.Image}}' 2>/dev/null)
  docker images --no-trunc --format '{{.Repository}} {{.Tag}} {{.ID}}' | while read -r repo tag iid; do
    case "$repo" in
      "$AGENT_REPO"|"$TMS_REPO"|ghcr.io/cineup/cineup-tms|ghcr.io/cineup/cineup-tms-agent|cineup-tms|cineup-tms-agent) ;;
      *) continue ;;
    esac
    echo "$used" | grep -q "$iid" && continue
    if [ "$tag" = "<none>" ]; then ref=$iid; else ref=$repo:$tag; fi
    docker rmi "$ref" >/dev/null 2>&1 && log "Altes Image entfernt: $repo:$tag"
  done
  docker image prune -f >/dev/null 2>&1
}

update() {  # update <id> <image>
  id=$1 image=$2
  before=$(docker inspect -f '{{.Image}}' tms-agent 2>/dev/null)
  result "$id" pulling "$image wird geladen"
  if ! out=$(docker pull -q "$image" 2>&1); then
    result "$id" failed "Laden von $image gescheitert: $out"
    return
  fi
  after=$(docker image inspect -f '{{.Id}}' "$image")
  set_env_image "$image"
  if [ "$before" = "$after" ] && [ "$(current_image)" = "$image" ] \
     && [ "$(docker inspect -f '{{.State.Running}}' tms-agent 2>/dev/null)" = "true" ]; then
    result "$id" current "$image ist bereits installiert"
    return
  fi
  result "$id" restarting "Agent wird mit $image neu gestartet"
  sleep 3  # Agent meldet "startet neu" noch an das TMS, bevor er beendet wird
  if ! out=$(TMS_AGENT_IMAGE="$image" docker compose up -d --no-deps agent 2>&1); then
    result "$id" failed "Neustart gescheitert: $out"
    return
  fi
  cleanup_images
  result "$id" done "Agent läuft mit $image"
}

update_tms() {  # update_tms <id> <image>: TMS auf derselben NAS (eigener Projektordner, Dienst "tms")
  id=$1 image=$2
  if [ -z "$TMS_PROJECT_DIR" ] || [ ! -f "$TMS_PROJECT_DIR/docker-compose.yml" ]; then
    result "$id" failed "Kein TMS auf dieser NAS eingerichtet (TMS_PROJECT_DIR)"
    return
  fi
  before=$(docker inspect -f '{{.Image}}' tms 2>/dev/null)
  result "$id" pulling "$image wird geladen"
  if ! out=$(docker pull -q "$image" 2>&1); then
    result "$id" failed "Laden von $image gescheitert: $out"
    return
  fi
  after=$(docker image inspect -f '{{.Id}}' "$image")
  ( cd "$TMS_PROJECT_DIR" && if grep -q '^TMS_IMAGE=' .env 2>/dev/null; then
      sed "s|^TMS_IMAGE=.*|TMS_IMAGE=$image|" .env > .env.tmp && cat .env.tmp > .env && rm -f .env.tmp
    else echo "TMS_IMAGE=$image" >> .env; fi )
  if [ "$before" = "$after" ] && [ "$(docker inspect -f '{{.State.Running}}' tms 2>/dev/null)" = "true" ]; then
    result "$id" current "$image ist bereits installiert"
    return
  fi
  result "$id" restarting "TMS wird mit $image neu gestartet"
  sleep 3  # Antwort geht noch an das TMS, bevor es beendet wird
  if ! out=$(cd "$TMS_PROJECT_DIR" && TMS_IMAGE="$image" docker compose up -d --no-deps tms 2>&1); then
    result "$id" failed "Neustart des TMS gescheitert: $out"
    return
  fi
  cleanup_images
  result "$id" done "TMS läuft mit $image"
}

handle_request() {
  req="$STATE/request.work"
  mv "$STATE/request" "$req" || return
  id=$(field id "$req") action=$(field action "$req")
  case "$action" in
    update)
      tag=$(field tag "$req") target=$(field target "$req")
      if ! valid_tag "$tag"; then result "$id" failed "Ungültige Version: $tag"
      elif [ "$target" = "tms" ]; then update_tms "$id" "$TMS_REPO:$tag"
      else update "$id" "$AGENT_REPO:$tag"; fi ;;
    *) result "$id" failed "Unbekannter Auftrag: $action" ;;
  esac
  rm -f "$req"
}

# Für den Agent: liegt das TMS auf dieser NAS, und aus welchem Repository (Versionsliste in der Oberfläche)
tms_project=""
[ -n "$TMS_PROJECT_DIR" ] && [ -f "$TMS_PROJECT_DIR/docker-compose.yml" ] && tms_project=$TMS_PROJECT_DIR
printf 'tms_project=%s\ntms_repo=%s\n' "$tms_project" "$TMS_REPO" > "$STATE/config.tmp" && mv "$STATE/config.tmp" "$STATE/config"

cleanup_images  # beim Start einmal aufräumen (z. B. nach dem Umstieg auf die öffentlichen Images)
log "Updater bereit (Projekt $PROJECT_DIR, Image $AGENT_REPO, TMS: ${TMS_PROJECT_DIR:-keins})"
while true; do
  date +%s > "$STATE/heartbeat"
  [ -f "$STATE/request" ] && handle_request
  sleep 2
done
