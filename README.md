# cineup TMS

Theatre Management System für Kinos: Säle, Server, Projektoren und Ton steuern, Inhalte, KDMs und Playlisten
verwalten. Diese Seite beschreibt Installation und Updates. Der Quellcode ist nicht öffentlich.

Images:

* `ghcr.io/cineup/tms`: TMS (Backend und Oberfläche), einmal je Organisation
* `ghcr.io/cineup/tms-agent`: Agent, einmal je Kino, verbindet die Geräte des Kinos mit dem TMS

Tags: Versionsnummer (`0.1.30`) und `stable` für die empfohlene Version. Nur Intel/AMD (x86_64).

## Voraussetzungen

* Synology NAS mit DSM 7 und Paket Container Manager, oder ein Linux-Rechner mit Docker und `docker compose`
* SSH-Zugang mit Administratorrechten (`sudo`)
* TMS: eine Adresse, die alle Agents erreichen (z. B. über VPN)
* Agent: im Control-Netz des Kinos, auf der NAS mit den DCPs

## TMS installieren

Einmal je Organisation. Per SSH auf dem Zielrechner:

```sh
curl -fsSL https://raw.githubusercontent.com/cineup/tms/main/install-tms.sh | sudo sh
```

Das Skript fragt Ordner, Port, Namen der Organisation und E-Mail des ersten Administrators. Am Ende zeigt es
Adresse, Passwort für die erste Anmeldung (nur einmal) und die Kennung der Installation. Die Kennung an cineup
schicken, die Lizenz kommt per Mail und wird unter Konfiguration > Lizenz eingespielt. Ohne Lizenz ist das TMS
14 Tage voll nutzbar.

## Agent installieren

Einmal je Kino. Vorher im TMS das Kino anlegen und unter Konfiguration > Netz und Agent ein Agent-Token erzeugen.
Dann per SSH auf der NAS des Kinos:

```sh
curl -fsSL https://raw.githubusercontent.com/cineup/tms/main/install-agent.sh | sudo sh
```

Das Skript fragt Adresse des TMS, Token und die Freigaben mit DCPs (werden nur lesend eingebunden). USB-Platten an der
NAS brauchen keine Einbindung: im TMS als Gerät "USB-Platte an der NAS" anlegen, Import und Export laufen über den
FTP-Server der NAS.

Soll das Kino DCPs aus anderen Kinos empfangen (Kino zu Kino, Pro), fragt das Skript auch nach einem Eingang, z. B.
`content/iroh`. Das ist der einzige Ordner, in den der Agent schreiben darf. Bei einem schon eingerichteten Agent
nachträglich, nicht während einer Vorstellung (der Agent startet kurz neu):

```sh
curl -fsSL https://raw.githubusercontent.com/cineup/tms/main/agent-inbox.sh | sudo sh
```

Den Ordner danach nicht löschen oder umbenennen, sonst startet der Agent nicht mehr.

## Updates

Nur aus der Oberfläche, nie automatisch:

* TMS: Konfiguration > Lizenz, Abschnitt Updates
* Agent: Konfiguration > Netz und Agent

Updates gibt es, solange die Lizenz gültig ist. Ein Updater-Container neben TMS und Agent lädt das Image, startet
neu und entfernt alte Images.

## Sicherung

* TMS: Ordner `data` im Installationsordner (Datenbank, Schlüssel). Zusammen mit `.env` sichern.
* Agent: Ordner `state` (Schlüssel des Agents, damit gespeicherte Zugangsdaten der Geräte lesbar bleiben).

## Rechtliches

Copyright cineup. Alle Rechte vorbehalten. Die Images dürfen nur mit gültiger Lizenz von cineup betrieben werden.
Die Skripte in diesem Repository dürfen zur Installation und zum Betrieb des cineup TMS genutzt werden.

Die Images enthalten freie Software unter eigenen Lizenzen, für sie gelten deren Bedingungen. Übersicht und Texte stehen
im TMS unter System > Hilfe > Lizenzen und im Agent-Image in `/usr/share/doc/cineup-tms/licenses.txt`. FFmpeg, SoX (beide
GPL) und MediaInfo stammen unverändert aus Debian: Lizenztexte in `/usr/share/doc/<Paket>/copyright`, Quellen zur
jeweiligen Version unter https://snapshot.debian.org. Die Versionen im Image zeigt:

```sh
docker run --rm --entrypoint dpkg-query ghcr.io/cineup/tms-agent:stable -W
```
