#!/bin/sh
# Eingang für DCPs anderer Kinos (Kino zu Kino) in einen eingerichteten Agent einbinden. Auf der NAS des Kinos per SSH:
#
#   curl -fsSL https://raw.githubusercontent.com/cineup/tms/main/agent-inbox.sh | sudo sh
#
# Legt den Ordner an, trägt ihn in die docker-compose.yml des Agents ein (als einzigen Ordner mit Schreibrecht) und
# startet nur den Agent neu. Nicht während einer Vorstellung. Mehrfach aufrufbar, ändert dann nichts doppelt.
# Ohne Rückfragen (Werte aus der Umgebung): CINEUP_YES=1, dazu AGENT_INBOX (Freigabe/Ordner), AGENT_INBOX_USER, AGENT_DIR.
set -eu
umask 022
PATH=/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:$PATH
YES=${CINEUP_YES:-0}
VOLUME=${NAS_VOLUME:-/volume1}

say() { printf '%s\n' "$*"; }
fail() { printf '\nAbbruch: %s\n' "$*" >&2; exit 1; }
ask() {
  if [ "$YES" = 1 ] || [ ! -r /dev/tty ]; then printf '%s' "$2"; return; fi
  printf '%s [%s]: ' "$1" "$2" > /dev/tty
  read -r a < /dev/tty || a=""
  printf '%s' "${a:-$2}"
}

say "cineup TMS Agent: Eingang für DCPs anderer Kinos"
say ""
[ "$(id -u)" = 0 ] || fail "Bitte mit sudo starten"
docker compose version >/dev/null 2>&1 || fail "docker compose fehlt"
docker inspect tms-agent >/dev/null 2>&1 || fail "Hier läuft kein Agent (Container tms-agent)"

DIR=${AGENT_DIR:-$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project.working_dir"}}' tms-agent)}
FILE=""
for f in compose.yaml compose.yml docker-compose.yml docker-compose.yaml; do
  if [ -f "$DIR/$f" ]; then FILE=$DIR/$f; break; fi
done
[ -n "$FILE" ] || fail "Keine Compose-Datei in '$DIR' gefunden, Ordner mit AGENT_DIR angeben"
say "Compose-Datei: $FILE"

INBOX=${AGENT_INBOX:-$(ask "Eingang (Freigabe/Ordner)" "content/iroh")}
INBOX=${INBOX#"$VOLUME"}; INBOX=${INBOX#/}; INBOX=${INBOX%/}
case "$INBOX" in
  *..*|*//*|*[!A-Za-z0-9\ ._/-]*) fail "Ordnername nur mit Buchstaben, Ziffern, Leerzeichen, Punkt, - und _" ;;
  ?*/?*) ;;
  *) fail "Bitte einen Ordner in einer Freigabe angeben, z. B. content/iroh" ;;
esac
SHARE=${INBOX%%/*}
HOST=$VOLUME/$INBOX
[ -d "$VOLUME/$SHARE" ] || fail "Freigabe $VOLUME/$SHARE gibt es nicht"

owner=""
if [ -d "$HOST" ]; then owner=$(stat -c %U "$HOST"); fi
FTPUSER=${AGENT_INBOX_USER:-$(ask "FTP-Benutzer, wie am NAS-Gerät im TMS (bekommt den Ordner)" "$owner")}
[ -n "$FTPUSER" ] || fail "FTP-Benutzer fehlt"
id "$FTPUSER" >/dev/null 2>&1 || fail "Benutzer $FTPUSER gibt es auf dieser NAS nicht"
[ "$FTPUSER" != root ] || fail "Bitte den FTP-Benutzer angeben, nicht root"

if [ "$YES" != 1 ]; then
  say ""
  say "Der Agent startet kurz neu. Bitte nicht während einer Vorstellung."
  case "$(ask "Weiter? (j/n)" "n")" in j|J|ja|Ja) ;; *) fail "Nichts geändert" ;; esac
fi

mkdir -p "$HOST"
if [ "$owner" != "$FTPUSER" ]; then
  chown "$FTPUSER:$(id -gn "$FTPUSER")" "$HOST"
  chmod 755 "$HOST"
fi

# Ist der Ordner schon beschreibbar eingetragen? (auskommentierte Zeilen zählen nicht)
has() { grep -v '^[[:space:]]*#' "$FILE" | sed 's/["'\'']//g; s/[[:space:]]*$//' | grep -Eq "$1"; }
re() { printf '%s' "$1" | sed 's/\./\\./g'; }
lines=""
has ":/nas/$(re "$SHARE")(:ro)?\$" || lines="      - $VOLUME/$SHARE:/nas/$SHARE:ro
"
has ":/nas/$(re "$INBOX"):ro\$" && fail "/nas/$INBOX ist in $FILE nur lesend eingetragen, bitte dort :ro entfernen"
has ":/nas/$(re "$INBOX")(:rw)?\$" || lines="$lines      - $HOST:/nas/$INBOX
"

BACKUP=""
if [ -n "$lines" ]; then
  BACKUP=$FILE.vor-eingang
  NEW=$(mktemp)
  cp -p "$FILE" "$BACKUP"
  # Nach der state-Zeile des Agents einfügen (die erste im Dienst agent)
  LINES=$lines awk '
    /^  [A-Za-z_-]+:/ { agent = ($1 == "agent:") }
    { print }
    agent && !done && /^      - .*:\/state["\047]?[[:space:]]*$/ { printf "%s", ENVIRON["LINES"]; done = 1 }
    END { if (!done) exit 3 }' "$FILE" > "$NEW" || { rm -f "$NEW"; fail "Stelle in $FILE nicht gefunden, nichts geändert"; }
  cat "$NEW" > "$FILE"
  rm -f "$NEW"
  if ! ( cd "$DIR" && docker compose config -q ); then
    cat "$BACKUP" > "$FILE"
    fail "Compose-Datei wäre ungültig, alter Stand ist zurück"
  fi
  say "Eingetragen (Sicherung: $BACKUP):"
  printf '%s' "$lines"
else
  say "Schon eingetragen, Compose-Datei bleibt wie sie ist"
fi

say "== Agent neu starten"
up() { ( cd "$DIR" && docker compose up -d --no-deps agent ); }
mounted() {
  sleep 3
  [ "$(docker inspect -f '{{.State.Running}}' tms-agent 2>/dev/null)" = true ] &&
    docker inspect -f '{{range .Mounts}}{{if .RW}}{{println .Destination}}{{end}}{{end}}' tms-agent | grep -qxF "/nas/$INBOX"
}
if ! up || ! mounted; then
  docker logs --tail 20 tms-agent 2>&1 || true
  [ -n "$BACKUP" ] || fail "Agent läuft nicht mit dem Eingang"
  cat "$BACKUP" > "$FILE"
  up || fail "Agent startet nicht, auch nicht mit dem alten Stand. Bitte prüfen: docker logs tms-agent"
  fail "Agent läuft nicht mit dem Eingang, alter Stand ist zurück"
fi

say ""
say "Fertig: Der Agent darf in $HOST schreiben."
say "Im TMS: bei der NAS einen Ordner mit dem Pfad /$INBOX anlegen, \"Eingang von anderen Kinos\" einschalten,"
say "dann Verbindungstest. Den Ordner auf der NAS nicht löschen oder umbenennen, sonst startet der Agent nicht mehr."
