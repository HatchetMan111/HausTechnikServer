# 🏠 OpenGewerk Haustechnik – Proxmox VE Installer (Vollautomatisch)

Installer für [OpenGewerk Haustechnik](https://github.com/OpenGewerk/opengewerk-haustechnik) (AGPL-3.0) – Open-Source-CAFM für technisches Gebäudemanagement – auf **Proxmox VE** als **Debian-VM** mit **vollautomatischer Installation**.

| | |
|---|---|
| **VM** | Debian 12 (Genericcloud) + Cloud-Init, 4 vCPU · 8 GB RAM · 20 GB Data-Disk (+ 3 GB System-Disk) |
| **Dienst** | OpenGewerk Haustechnik (Docker Compose) inkl. PostgreSQL 19, Renderer (Chromium), Backup-Schedule, Updater |
| **Zugriff** | nginx-Reverse-Proxy mit TLS (selbstsigniert) auf Port **443** → `https://<VM-IP>` (App intern nur `127.0.0.1:23800`) |
| **Einrichtung** | Einrichtungscode wird am Ende ausgegeben (steht in `docker/.env`) |
| **Modi** | DHCP (Default, mit Auto-Origin-Sync) oder statische IP (`--ip`/`--gw`) |

---

## Was das Script tut

1. Prüft Host, Argumente, Storage (Content `images`/`snippets`), freie VM-ID und SSH-Key
2. Ermittelt das neueste Release von `OpenGewerk/opengewerk-haustechnik` (Tag + Tarball + `.sha256`)
3. Erzeugt Cloud-Init User-Data (Snippet) mit einem Installations-Skript für die VM
4. Lädt bei Bedarf das Debian-12-Cloud-Image (ca. 350 MB, wird gecacht) und prüft es gegen die Debian-`SHA512SUMS`
5. Erstellt die VM, importiert das Image als System-Disk und legt eine Data-Disk (`--disk` GB) für Docker/App-Daten an
6. Startet die VM und **installiert automatisch im Gast:**
   - Docker Engine + Compose Plugin aus dem **offiziellen Docker-Repo** (≥ 28.3.3 – von der App gefordert; das Debian-`docker.io` ist zu alt)
   - OpenGewerk-Haustechnik-Release-Paket, inkl. **SHA-256-Prüfung**
   - TLS-Zertifikat (selbstsigniert, SAN = VM-IP) + nginx als Reverse Proxy auf Port 443 (inkl. Upload-Grenzen der App bis 50 MB; Port 80 leitet auf HTTPS um)
   - `docker/start.sh` mit `HAUSTECHNIK_ADDRESS=https://<VM-IP>` → erzeugt `.env` mit allen Secrets und `TRUSTED_ORIGINS` (die App akzeptiert `http://` nur für localhost)
   - Data-Disk (ext4, `/var/lib/docker`) für Docker-Images, Container-Volumes, App-Daten und Backups; `containerd`-Root wird dorthin umgelenkt
   - systemd-Service `haustechnik-sync-address.service` (passt `TRUSTED_ORIGINS` + TLS-Zertifikat bei DHCP-IP-Wechsel an)
7. Wartet auf `/health` = 200 und den Abschluss-Status in der VM (Abbruch bei Fehler mit Log-Auszug)
8. Gibt URL, **Einrichtungscode**, SSH-Zugang und Deinstallations-Befehl aus

Bei einem Fehler wird die angelegte VM standardmäßig wieder entfernt (`--keep-vm` behält sie zum Untersuchen).

## Voraussetzungen

- Proxmox VE Host (root-Zugang, getestet mit PVE 9.1.1)
- SSH-Key auf dem Host (`~/.ssh/id_ed25519.pub` o. ä.) oder `--ssh-key`
- Storage mit Platz für System- und Data-Disk (Standard 20 GB; bei Thin-Pools zählt der tatsächlich belegte Platz, ca. 8–10 GB)
- Host-RAM: empfohlen ≥ 8 GB für die Standard-VM; auf kleineren Hosts wird der VM-RAM automatisch reduziert (Warnung im Log), explizit per `--memory` steuerbar
- Internetzugang der VM: `download.docker.com`, `ghcr.io`, `github.com`, `cdimage.debian.org`, `deb.debian.org`

## Verwendung

### One-Liner

```bash
bash -c "$(curl -fsSL https://raw.githubusercontent.com/HatchetMan111/HausTechnikServer/main/install/opengewerk-haustechnik.sh)"
```

### Mit Optionen

```bash
curl -fsSL https://raw.githubusercontent.com/HatchetMan111/HausTechnikServer/main/install/opengewerk-haustechnik.sh -o /tmp/install.sh
chmod +x /tmp/install.sh

# Eigene VM-ID + Storage
/tmp/install.sh --id 114 --storage local-lvm

# Statische IP statt DHCP
/tmp/install.sh --id 114 --ip 10.120.1.50/24 --gw 10.120.1.1

# Bestimmte Version
/tmp/install.sh --version v0.3.0
```

## Optionen

| Option | Beschreibung | Default |
|--------|-------------|---------|
| `--id <VMID>` | VM-ID | nächste freie ID |
| `--storage <storage>` | Storage für VM-Disks (Content `images`) | automatisch (bevorzugt `lvmthin`/`zfs`/`btrfs`, mit genug Platz) |
| `--cores <n>` | vCPUs (1–128) | 4 |
| `--memory <MB>` | RAM (4096–1048576) | 8192, auf kleinen Hosts automatisch auf Host-RAM − 2 GB begrenzt (min. 4096) |
| `--disk <GB>` | Data-Disk in GB (20–4096) | 20 |
| `--ip <CIDR>` | Statische IPv4 der VM (mit `--gw`) | DHCP |
| `--gw <IP>` | Gateway für `--ip` | – |
| `--bridge <br>` | Proxmox-Bridge | `vmbr0` |
| `--ssh-key <key\|datei>` | SSH Public Key oder Pfad zur `.pub` | aus `~/.ssh/` |
| `--version <tag>` | Release-Tag, z. B. `v0.3.0` | neuestes Release |
| `--hostname <name>` | VM-Hostname | `opengewerk-haustechnik` |
| `--timeout <min>` | Max. Wartezeit auf die Installation (5–240) | 60 |
| `--no-renderer` | PDF-Renderer (Chromium, ~4 GB Disk / ~340 MB RAM) deaktivieren – keine PDFs/Drucke | aus |
| `--keep-vm` | VM bei Fehler nicht löschen | aus |
| `--status` | Status der VM/App anzeigen (mit `--id` oder per Name) | – |
| `--update` | Bestehende VM auf das neueste Release aktualisieren | – |
| `--uninstall` | VM + Snippet entfernen (fragt nach; mit `--yes` ohne Rückfrage) | – |
| `--yes`, `-y` | Bestätigung für `--uninstall` | aus |
| `--debug` | Debug-Ausgabe (`set -x`) | aus |
| `--help`, `-h` | Hilfe | – |

## Ablauf nach dem Start

```
PVE-Host                         VM (Debian 12)
----------                       --------------
1. VM + Cloud-Init erstellen --> 2. Cloud-Init bootet, Debian-Pakete
3. Cloud-Image importieren   --> 4. Docker CE + Compose Plugin (Docker-Repo)
5. Data-Disk (--disk GB)        5. Release-Tarball + SHA-256 prüfen
6. VM starten                 --> 6. TLS-Zertifikat + nginx (Port 443 → 127.0.0.1:23800)
7. Health-Check https://IP/.. <-- 7. docker/start.sh (Secrets, Migration, App)
8. Einrichtungscode holen     <-- 8. Setup-Code + Status "ok" in der VM
```

## Nach erfolgreicher Installation

- **URL:** `https://<VM-IP>` (nginx auf Port 443, kein Port 23800 nötig)
  - Das TLS-Zertifikat ist selbstsigniert (SAN = VM-IP). Der Browser zeigt beim ersten Öffnen eine Zertifikatswarnung → „Erweitert“ → „Weiter zu …“ (oder Zertifikat `/etc/ssl/opengewerk-haustechnik/haustechnik.crt` in der VM importieren).
- **Einrichtungscode:** wird in der Zusammenfassung ausgegeben und steht in `docker/.env` unter `SETUP_CODE`:
  ```bash
  ssh debian@<VM-IP> 'sudo sed -n "s/^SETUP_CODE=//p" /opt/opengewerk-haustechnik/docker/.env'
  ```
- **Ersteinrichtung:** Browser öffnet die Ersteinrichtung → Code eingeben → Betreiber, erstes Konto und zweiten Faktor anlegen
- **SSH:** `ssh debian@<VM-IP>` (mit deinem Public Key)
- **Installations-Log:** `ssh debian@<VM-IP> 'sudo cat /var/log/haustechnik-install.log'`
- **App-Logs:** `ssh debian@<VM-IP> 'cd /opt/opengewerk-haustechnik && sudo docker compose -f docker/compose.yaml logs -f app'`

### Produktion: HTTPS + Domain

Die App lauscht absichtlich nur auf `127.0.0.1:23800` und verlangt in `TRUSTED_ORIGINS` HTTPS (außer `localhost`/`127.0.0.1`). Der Installer setzt deshalb einen HTTPS-Reverse-Proxy (nginx, selbstsigniertes Zertifikat mit IP-SAN) auf Port 443 davor. Für Produktion:

1. DNS auf die VM zeigen lassen und Reverse Proxy mit TLS einrichten – Vorlagen liegen im App-Repo unter `docker/proxy/` (`nginx.conf`/`apache.conf`), z. B. mit certbot.
2. In `/opt/opengewerk-haustechnik/docker/.env` bei `TRUSTED_ORIGINS` die Domain ergänzen (komma-getrennt):
   ```
   TRUSTED_ORIGINS=https://haustechnik.example.de,https://10.120.1.50
   ```
3. Container neu erzeugen: `cd /opt/opengewerk-haustechnik && sudo docker compose -f docker/compose.yaml up -d app`
4. Alternativ statische IP schon bei der Installation setzen (`--ip`/`--gw`) – dann bleibt die Origin stabil.

### IP-Wechsel (DHCP)

Beim Boot prüft `haustechnik-sync-address.service` die aktuelle IPv4 der VM. Hat sie sich geändert, wird `TRUSTED_ORIGINS` in `docker/.env` angepasst und die App neu erzeugt. Manuell testen:

```bash
ssh debian@<VM-IP> 'sudo systemctl status haustechnik-sync-address.service --no-pager'
```

## Ressourcen-Empfehlung

| Lastprofil | vCPU | RAM | Disk |
|------------|------|-----|------|
| Test (Standard) | 4 | 8192 MB | 20 GB |
| Produktion | 4 | 8192 MB | 80 GB |

Hinweise: Die App hat ein eigenes Limit von 4 GB (`HAUSTECHNIK_MEMORY_LIMIT` in `docker/.env`), der Renderer ca. 340 MB. Der erste Image-Pull umfasst ca. 1,6 GB Download (entpackt inkl. Chromium ca. 5 GB auf der Data-Disk). Die System-Disk (3 GB Cloud-Image) ist nach der Installation zu ca. 58 % belegt, alles Weitere landet auf der Data-Disk.

## Fehlerbehebung

| Problem | Ursache / Lösung |
|---------|------------------|
| Timeout beim Health-Check | Logs prüfen: `ssh debian@<IP> 'sudo tail -n 100 /var/log/haustechnik-install.log'` und `/var/log/cloud-init-output.log`. Mit `--keep-vm` bleibt die VM zur Diagnose stehen. |
| VM bootet nicht / Cloud-Init-Fehler | `qm cloudinit dump <ID> user`, `ssh debian@<IP> 'sudo cloud-init status --long'` |
| Kein SSH-Zugang | Passender Key nötig (`--ssh-key ~/.ssh/id_ed25519.pub`); Debian-User ist `debian`. |
| `TRUSTED_ORIGINS` falsch (IP gewechselt) | Reboot (Sync-Service erneuert Origin + Zertifikat) oder: `sudo sed -i 's|^TRUSTED_ORIGINS=.*|TRUSTED_ORIGINS=https://<neue-IP>|' /opt/opengewerk-haustechnik/docker/.env && cd /opt/opengewerk-haustechnik && sudo docker compose -f docker/compose.yaml up -d app` (Zertifikat ggf. neu erzeugen) |
| Einrichtungscode vergessen | `sudo sed -n 's/^SETUP_CODE=//p' /opt/opengewerk-haustechnik/docker/.env` |
| App-Container startet nicht | `cd /opt/opengewerk-haustechnik && sudo docker compose -f docker/compose.yaml ps && sudo docker compose -f docker/compose.yaml logs app` |
| Release-Asset nicht gefunden | `--version v0.3.0` explizit setzen (Fallback, falls GitHub-API-Rate-Limit). |
| Kein Storage mit genug Platz | `--storage <name>` oder `--disk <GB>` angeben; `pvesm status --content images` zeigt freie Kapazität. |
| Zertifikatswarnung im Browser | Erwartet bei selbstsigniertem Zertifikat: einmal bestätigen oder `/etc/ssl/opengewerk-haustechnik/haustechnik.crt` importieren. |
| Kein `snippets`-Content aktiv | Wird automatisch auf dem `local`-Dir-Storage aktiviert; falls kein `local` existiert, vorher `pvesm set <dir-storage> --content ...,snippets` setzen. |

## Status, Update und Deinstallation (Installer-Modi)

Der Installer kennt drei Lebenszyklus-Modi; alle nutzen den veröffentlichten One-Liner:

```bash
RAW=https://raw.githubusercontent.com/HatchetMan111/HausTechnikServer/main/install/opengewerk-haustechnik.sh

# Status (IP, Health, Einrichtungscode falls offen, Container)
bash -c "$(curl -fsSL $RAW)" -- --status --id <VMID>

# Update auf das neueste Release (.env/Secrets bleiben erhalten)
bash -c "$(curl -fsSL $RAW)" -- --update --id <VMID>

# Deinstallation (fragt nach; --yes für nicht-interaktiv)
bash -c "$(curl -fsSL $RAW)" -- --uninstall --id <VMID> --yes
```

Ohne `--id` werden `--status`, `--update` und `--uninstall` über den VM-Namen `opengewerk-haustechnik` aufgelöst (eindeutig nötig). `--uninstall` verweigert die Arbeit, wenn die VM-ID auf eine anders benannte VM zeigt.

Die App bringt zusätzlich einen eigenen Updater-Dienst mit (Bereich der Instanz → „Aktualisierung“). Von Hand in der VM:

```bash
cd /opt/opengewerk-haustechnik
sudo sh docker/start.sh    # lädt geprüfte Images / führt Migrationen aus
```

## Produktiv nutzen – Schritt für Schritt

1. **Vorbereiten:** Snapshot/Backup der bestehenden VMs/CTs anlegen, freien Platz prüfen (`pvesm status --content images`), SSH-Key auf dem Host sicherstellen.
2. **Installieren:** One-Liner ausführen (siehe oben). Für eine feste Adresse `--id <VMID>` und optional `--ip <CIDR> --gw <GW>` mitgeben.
3. **Erster Login:** `https://<VM-IP>` öffnen, Zertifikatswarnung bestätigen, Einrichtungscode aus der Zusammenfassung eingeben, Betreiber + erstes Konto + zweiten Faktor anlegen. Der Code wird danach ungültig.
4. **Netzwerk/HTTPS:** Für Produktion DNS + echtes TLS-Zertifikat (certbot) und Domain in `TRUSTED_ORIGINS` ergänzen (`docker/proxy/`-Vorlagen im App-Repo). Ohne Domain bleibt das selbstsignierte Zertifikat (SAN = IP); bei DHCP-IP-Wechsel aktualisiert `haustechnik-sync-address.service` Origin und Zertifikat.
5. **Sicherung:** Der Backup-Dienst läuft nächtlich (`BACKUP_KEEP=14`). Für Produktion `BACKUP_TARGET` in `docker/.env` auf NAS/externe Sicherung legen und regelmäßig `restore.sh` testen (siehe `docker/.env.example`/`docs/betrieb.md` im App-Repo).
6. **Updates:** Über `--update --id <VMID>` oder den eingebauten Updater. Vorher Snapshot/Backup.
7. **Monitoring/Reboot:** `--status --id <VMID>` zeigt Health und Container; nach Reboot prüft der Sync-Service Origin/Zertifikat. VM hat `onboot: 1`.
8. **Deinstallation:** `--uninstall --id <VMID>` (entfernt VM und Snippet). Backup-Daten im Docker-Volume der VM werden dabei mit gelöscht.
9. **Rechtliches:** Vor produktivem Betrieb Impressum/Datenschutz/AVV klären (siehe unten).

## Aufbau & Erweiterung

```
install/opengewerk-haustechnik.sh   Host-Installer + eingebettete Gast-Skripte
tests/harness.sh                    Mock-Harness (Syntax, Lint, CLI, Mock-PVE)
README.md                           Diese Dokumentation
LICENSE                             AGPL-3.0
```

Das Host-Skript erzeugt die Cloud-Init-User-Data aus vier Heredocs (`GUEST_INSTALL_SCRIPT`, `GUEST_SYNC_SCRIPT`, `GUEST_SYNC_UNIT`, `GUEST_UPDATE_SCRIPT`). Änderungen an einem Gast-Skript zuerst dort vornehmen und danach `./tests/harness.sh` laufen lassen; auf einem PVE-Host testet `HARNESS_MOCK_PVE=1 ./tests/harness.sh` die Modi `--status`, `--update` und `--uninstall` gegen gemockte `qm`/`pvesm`-Befehle, ohne echte VMs anzufassen. Erweiterungen (z. B. weitere Optionen) gehören in den Argument-Parser und in `--help`, dazu ein Test in `tests/harness.sh`.

## Sicherheitshinweis

- Vor Installation: Backup/Snapshot bestehender VMs
- Das selbstsignierte Zertifikat schützt nur gegen passive Mitleser, nicht gegen aktive Man-in-the-Middle – für Produktion ein echtes Zertifikat (Let's Encrypt) mit Domain davor (siehe oben)
- Der Einrichtungscode ist nur für die Ersteinrichtung gültig; `.env` ist nur für root/debian lesbar (`0600`)
- Kein Internet-Export der VM ohne Reverse Proxy/TLS
- Backup-Ziel der App (`BACKUP_TARGET`) zeigt standardmäßig in ein Docker-Volume; für Produktion auf NAS/externe Sicherung legen (siehe `docker/.env.example` im App-Repo)

## Tests

- [x] `bash -n` Syntax-Check
- [x] `shellcheck -S warning` (Host-Skript + eingebettete Gast-Skripte)
- [x] Cloud-Init-User-Data als YAML validiert, eingebettete Skripte mit `bash -n` geprüft
- [x] Argument-Validierung (`--disk`, `--ip`, `--help`) + `$0`-Fallback/leading `--`
- [x] Mock-Harness `tests/harness.sh`: 11/11 lokal; `HARNESS_MOCK_PVE=1` auf PVE-Host 14/14 (Status/Update/Uninstall gegen gemockte `qm`/`pvesm`)
- [x] Live-Test auf ProxSmartHome (PVE 9.1.1) per GitHub-One-Liner (2026-12-23, 2027-01-01) inkl. Reboot-, Update-, Status- und SIGTERM-Cleanup-Test

### Live-Test auf ProxSmartHome (2027-01-01, Commit `3e67549`/`81c8092`)

Getestet mit dem veröffentlichten One-Liner (wegen der Host-Ressourcen mit `--no-renderer --memory 4096 --timeout 60`; die übrigen Installationsschritte sind identisch):

- **VM:** ID 132, `opengewerk-haustechnik`, 4 vCPU (`x86-64-v2-AES`), 4096 MB RAM, 3 GB System + 20 GB Data-Disk (`/var/lib/docker`, ext4, `/dev/sdb`)
- **Dauer:** 14m 04s bis Health-Check 200
- **URL:** https://10.120.1.115 · **Einrichtungscode:** `ZFKC-8H9D` (in `/etc/haustechnik/setup-code` und `docker/.env`); `/setup` → `{"needed":true}`, `/health` → `{"status":"bereit","database":true,"version":"0.3.0"}`, HTTP 80 → 301, Zertifikat `SAN IP:10.120.1.115`
- **Gast:** `cloud-init status: done`, Zeitzone `Europe/Berlin`, `install-status: ok 2027-01-01T15:48:51+01:00`, nginx/docker aktiv, Container app (healthy), postgres (healthy), backup-schedule, updater (Renderer per `--no-renderer` bewusst aus), `COMPOSE_PROFILES=` in `.env`
- **Reboot-Test:** `qm reboot 132` → Agent wieder da, `haustechnik-sync-address.service` Ergebnis `success`, Health 200, alle Container wieder healthy, Data-Disk gemountet
- **Status-Test:** `--status --id 132` per GitHub-One-Liner → VM/Status/IP/Health/Container/offener Einrichtungscode `ZFKC-8H9D` korrekt
- **Update-Test:** `--update --id 132` per GitHub-One-Liner → 43 s, Exit 0, Health 200, `.env` unverändert (`COMPOSE_PROFILES=`, `TRUSTED_ORIGINS=https://10.120.1.115`, `SETUP_CODE=ZFKC-8H9D`), Container healthy, `update-status: ok`
- **SIGTERM-Cleanup-Test:** Abgebrochener Lauf räumte VM und Disks automatisch ab (`VM … und ihre Disks wurden entfernt`), Host-Speicher/Thin-Pool sofort frei
- **Cloud-Image-Prüfung:** Debian veröffentlichte während des Tests eine neue Cloud-Image-Build – die SHA512SUMS-Prüfung erkannte das vorhandene alte Image, lud neu und verifizierte die neue Prüfsumme vor dem Import
- **Host-Hinweis:** ProxSmartHome war während der Tests stark belegt (7,7 GB RAM, 25+ CTs, Thin-Pool >95 %). Standard-Installation (8 GB RAM, Renderer) lief in zwei Anläufen in Timeout bzw. an die Thin-Pool-Grenze; daraus entstanden `--timeout`, Host-RAM-Auto-Begrenzung, `--no-renderer` und die kalibrierte Platzprüfung (9 GB mit / 5 GB ohne Renderer). Bei freien Ressourcen ist die Standard-Installation 5–15 Minuten schneller.

### Live-Test auf ProxSmartHome (2026-12-23)

Installiert mit dem dokumentierten One-Liner (Stand Commit `25a0d76`) auf **ProxSmartHome** (PVE 9.1.1):

- **VM:** ID 117, `opengewerk-haustechnik`, 4 vCPU (`x86-64-v2-AES`), 8192 MB RAM, 3 GB System-Disk + 30 GB Data-Disk (`/var/lib/docker`)
- **Dauer:** 19 Minuten bis Health-Check 200 (Host unter Last, Image-Download ~1,6 GB inkl. Chromium/Renderer)
- **Ergebnis:** `/health` → `{"status":"bereit","database":true,"version":"0.3.0"}`; `/setup` → `{"needed":true}`; HTTP 80 leitet per 301 auf HTTPS um; Zertifikat mit `SAN IP:10.120.1.157`
- **Container:** app (healthy), postgres (healthy), renderer, backup-schedule, updater — alle `Up`; Migration `Exited (0)`
- **Daten-Disk:** `/dev/sdb` (30 GB, ext4) auf `/var/lib/docker` gemountet, `containerd`-Root `/var/lib/docker/containerd`, System-Disk 58 % belegt
- **Reboot-Test:** VM neu gestartet → `haustechnik-sync-address.service` `success`, nginx/docker aktiv, alle Container wieder healthy, `/health` 200, `/setup` weiterhin `needed:true`, Zertifikat unverändert
- **Einrichtungscode** wurde in der Zusammenfassung ausgegeben und in `/etc/haustechnik/setup-code` (root, 0600) gespeichert

Der Testlauf hat mehrere echte Blocker gefunden und behoben (siehe unten): Release-Asset-Name mit `v` (404), zu altes Debian-Docker, HTTP-Origin abgelehnt, `--pivot` bei `qm agent`, 3-GB-System-Disk voll (containerd-Root), `kvm64`-CPU vs. `sharp` (x86-64-v2 nötig) und der Kernel-Panic beim Root-Resize vor dem ersten Boot.

## Was gegenüber der ersten Version behoben wurde

- **Release-Asset-Name:** Tarball heißt `opengewerk-haustechnik-0.3.0.tar.gz` (ohne `v`) – vorher wurde `...-v0.3.0.tar.gz` geladen → 404.
- **Docker zu alt:** `docker.io`/`docker-compose` aus Debian 12 (Docker 20.10) erfüllt die App-Anforderung (≥ 28.3.3, Compose ≥ 2.22) nicht; jetzt offizielles Docker-CE-Repo mit `docker-compose-plugin`.
- **Adresse ohne TTY:** `docker/start.sh` fragt interaktiv nach der Adresse; jetzt wird `HAUSTECHNIK_ADDRESS` gesetzt.
- **CPU-Modell:** PVE-Default `kvm64` reicht nicht – das App-Image (Alpine/musl, `sharp`) verlangt x86-64-v2 (SSE4.2/POPCNT) und crasht sonst mit „Unsupported CPU: Prebuilt binaries for Linux x64 require v2 microarchitecture“. Die VM bekommt jetzt `--cpu x86-64-v2-AES`.
- **App nur auf 127.0.0.1 + HTTPS-Pflicht:** Compose veröffentlicht `127.0.0.1:23800`; `setup.sh` lehnt `http://` für LAN-Adressen ab. Jetzt selbstsigniertes TLS-Zertifikat (SAN = IP) + nginx-Reverse-Proxy auf Port 443 (inkl. Upload-Grenzen und `X-Forwarded-For`), Port 80 leitet auf HTTPS um.
- **`--pivot` in `qm agent`:** ungültige Option (PVE 9 nutzt `qm guest cmd`), IP-Ermittlung funktioniert jetzt per Guest-Agent + ARP-Fallback.
- **Importdisk-Volume:** Volume-ID wird generisch aus der `qm importdisk`-Ausgabe gelesen (funktioniert für `lvmthin` und `dir`/qcow2).
- **Data-Disk statt Root-Resize:** `--disk` wird als zweite Disk (scsi1) angelegt, im Gast mit ext4 formatiert und als `/var/lib/docker` gemountet; zusätzlich wird `containerd` (`root = /var/lib/docker/containerd`) auf die Data-Disk umgelenkt, sonst läuft die 3-GB-System-Disk beim Image-Pull voll. Die Disk-Erkennung sucht die leere Nicht-Root-Disk (sda/sdb sind bei virtio-scsi nicht in fester Reihenfolge). Ein Resize der GPT-System-Disk vor dem ersten Boot führte in der Debian-Cloud-Image-Initramfs zu einem Kernel-Panic (`Attempted to kill init`).
- **Health-Check:** prüft `/health` über den Proxy **und** den Abschluss-Status in der VM; erkennt Fehler früh über `install-status`, zeigt Log-Auszug und räumt bei Fehler auf (`--keep-vm` optional).
- **Storage-/Snippet-Erkennung:** Filter auf Content `images`, Platzprüfung, automatische Ermittlung/Aktivierung eines `snippets`-Storages.
- **Weitere Robustheit:** Argument-Validierung, `--version`, `--ip/--gw`, `--bridge`, `--hostname`, SHA-256-Prüfung des Tarballs, Debian-Pakete + Docker-Installation im Gast, Einrichtungscode in der Zusammenfassung, IP-Wechsel-Sync-Service.
- **Jänner-Härtung (2027-01-01):** `--status`/`--update`/`--uninstall` (`--yes`), `$0`-Fallback + leading `--`, Host-RAM-Auto-Begrenzung (verhindert Swap-Thrashing), `--timeout` (Default 60 Min), `--no-renderer` für kleine Hosts, Thin-Pool-Bedarf 9 GB (5 GB ohne Renderer), SHA512-Prüfung des Cloud-Images (mit Neu-Download bei neuer Debian-Build), Zeitzone `Europe/Berlin`, apt-Lock-Retry, OpenSSL-CNF statt `-addext`, Signal-Cleanup, Sync-Service schreibt `.env` erst nach Zertifikatserneuerung und erhält Domain-Origins, Health-Check prüft JSON-Body und aktualisiert die DHCP-IP.

## Rechtliches

- **Lizenz:** AGPL-3.0 (siehe [LICENSE](LICENSE) und [Upstream-LICENSE](https://github.com/OpenGewerk/opengewerk-haustechnik/blob/main/LICENSE)). Der Installer lädt und startet ausschließlich die unveränderten Upstream-Releases von OpenGewerk Haustechnik.
- **Drittkomponenten:** Debian 12 Cloud-Image (Debian-Lizenz), Docker Engine/Compose (Apache-2.0), nginx (BSD-2), OpenGewerk Haustechnik-Images (AGPL-3.0), Chromium/browserless-Renderer und PostgreSQL (jeweilige Open-Source-Lizenzen). Der Installer selbst enthält keine Telemetrie, Tracker, Analytics oder externen Fonts/CDNs; geladen werden nur Release-Pakete, Images und Pakete von den offiziellen Quellen (GitHub, ghcr.io, download.docker.com, deb.debian.org, cdimage.debian.org), jeweils über HTTPS und mit Prüfsummen-/Integritätsprüfung.
- **Datenschutz:** Die Anwendung speichert alle Daten lokal in der VM. Der Installer erzeugt keine personenbezogenen Daten; das selbstsignierte TLS-Zertifikat enthält nur die VM-IP. Für öffentlichen oder gewerblichen Betrieb Impressum, Datenschutzerklärung und ggf. Auftragsverarbeitungsvertrag (AVV) mit dem App-Hersteller/Upstream klären – keine Rechtsberatung.
- **Haftung:** Installation auf eigene Gefahr; vorher Backup/Snapshot der bestehenden VMs/CTs anlegen. Die Upstream-Software ist eine 0.x-Fassung (v0.3.0) und für den Pilotbetrieb gedacht.

## Lizenz

AGPL-3.0 – siehe [LICENSE](LICENSE) und App-Repo [LICENSE](https://github.com/OpenGewerk/opengewerk-haustechnik/blob/main/LICENSE). Der Installer selbst dient der Installation dieser Software.
