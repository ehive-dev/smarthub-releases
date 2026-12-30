# SmartHub Releases

Hier findest du das [aktuelle stabile SmartHub-Paket für den eHive One](https://github.com/ehive-dev/smarthub-releases/releases/latest).

## Schnellstart

Am einfachsten aktualisierst du SmartHub über den stabilen Kanal im System-Updater des eHive. Dieser erstellt beim Update eine lokale Rückfallsicherung.

Für ein Update mit dem separaten Installationsskript sollte das Debian-Paket `dpkg-repack` installiert sein. So kann das Skript die bisher installierte Version auch dann lokal sichern, wenn das ursprüngliche Paket weder im lokalen Cache noch als öffentlicher Download vorliegt.

### Stabile Version über das Skript installieren

```bash
curl -fsSL https://raw.githubusercontent.com/ehive-dev/smarthub-releases/main/install.sh | sudo bash
```

### Vorabversion oder bestimmte Version installieren

Eine Vorabversion lässt sich nur installieren, wenn unter [Releases](https://github.com/ehive-dev/smarthub-releases/releases) eine solche veröffentlicht ist.

```bash
curl -fsSL https://raw.githubusercontent.com/ehive-dev/smarthub-releases/main/install.sh | sudo bash -s -- --pre
```

Für die Installation einer bestimmten Version muss das zugehörige Release mit dem Paket öffentlich verfügbar sein. Der folgende Aufruf verwendet Version 1.2.0.

```bash
curl -fsSL https://raw.githubusercontent.com/ehive-dev/smarthub-releases/main/install.sh | sudo bash -s -- --tag v1.2.0
```

## Service

```bash
systemctl status smarthub --no-pager
journalctl -u smarthub -f
```

### Lokalen Dienst prüfen

```bash
curl http://127.0.0.1:3002/healthz
```

## Lizenz

Die Nutzung ist für private und nicht-kommerzielle Zwecke erlaubt. Kommerzielle Nutzung benötigt eine vorherige schriftliche Zustimmung von ehive. Siehe `LICENSE.txt` und `THIRD_PARTY_NOTICES.txt`.
