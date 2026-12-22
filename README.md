# OpenGewerk Haustechnik – Proxmox VE Installer

Installer für [OpenGewerk Haustechnik](https://github.com/OpenGewerk/opengewerk-haustechnik) – Open-Source-CAFM für technisches Gebäudemanagement – auf Proxmox VE als **VM**.

## Was das Script tut

1. Erstellt eine VM mit 4 vCPU, 8 GB RAM, 80 GB Disk
2. Lädt Debian 12 Cloud-Init Image herunter
3. Importiert das Image in die VM
4. Startet die VM mit DHCP-Netzwerk
5. Gibt Instructions für die Installation von Docker und OpenGewerk Haustechnik im Gast-System aus

## Voraussetzung

- Proxmox VE Host (root-Zugang)
- `qm`, `pvesh`, `pvesm`, `pveam` müssen verfügbar sein
- Ausreichend Storage (mind. 80 GB frei)

## Verwendung

### One-Liner

```bash
bash -c "$(curl -fsSL https://raw.githubusercontent.com/HatchetMan111/HausTechnikServer/main/install/opengewerk-haustechnik.sh)"
```

### Lokal

```bash
# Als root auf dem PVE-Host:
curl -fsSL -o /tmp/install.sh https://raw.githubusercontent.com/HatchetMan111/HausTechnikServer/main/install/opengewerk-haustechnik.sh
chmod +x /tmp/install.sh
/tmp/install.sh
```

### Mit Optionen

```bash
# Non-interaktiv mit fester VM-ID:
/tmp/install.sh --id 100 --non-interactive

# Mit eigener Storage und Ressourcen:
/tmp/install.sh --id 100 --storage local-lvm --cores 4 --memory 8192 --disk 80
```

## Optionen

| Option | Beschreibung | Default |
|--------|-------------|---------|
| `--id <VMID>` | VM-ID | nächste freie ID |
| `--storage <storage>` | Storage | automatisch (Thin-Pool zuerst) |
| `--cores <n>` | vCPUs | 4 |
| `--memory <MB>` | RAM in MB | 8192 |
| `--disk <GB>` | Disk in GB | 80 |
| `--non-interactive` | Keine Abfragen | aus |
| `--update` | Update-Modus | aus |
| `--debug` | Debug-Ausgabe | aus |
| `--help` | Hilfe | – |

## Ressourcen-Empfehlung

| Lastprofil | vCPU | RAM | Disk |
|------------|------|-----|------|
| OpenGewerk Haustechnik (Docker + PostgreSQL + 5 Services) | 4 | 8192 MB | 80 GB |

## Nach der VM-Erstellung

Das Script erstellt die VM und startet sie. Die eigentliche App-Installation erfolgt im Gast-System:

```bash
# 1. SSH in die VM (Benutzer: debian, IP aus der Summary)

# 2. Docker installieren
curl -fsSL https://get.docker.com | sh
systemctl enable --now docker
usermod -aG docker debian

# 3. OpenGewerk Haustechnik herunterladen und starten
cd /opt
# Release-Paket von https://github.com/OpenGewerk/opengewerk-haustechnik/releases/latest herunterladen
tar --no-same-owner -xzf opengewerk-haustechnik-<version>.tar.gz
cd opengewerk-haustechnik
sh docker/start.sh

# 4. Browser öffnen: http://<VM-IP>:23800
```

## Deinstallation

```bash
# VM stoppen und löschen
qm shutdown <VMID>
qm destroy <VMID>

# Cloud-Init Image löschen (optional)
rm /var/lib/vz/template/iso/debian-12.7-genericcloud-amd64.qcow2
```

## Sicherheitshinweis

- Vor Installation: Backup/Snapshot der bestehenden VMs/CTs
- Die VM läuft mit DHCP – für produktiven Einsatz statische IP setzen
- Port 23800 nur im LAN erreichbar machen, kein Internet-Export
- Reverse Proxy mit TLS empfohlen (siehe [Betriebs-Doku](https://github.com/OpenGewerk/opengewerk-haustechnik/blob/main/docs/betrieb.md))

## Bekannte Stolpersteine

- **Docker in VM**: Funktioniert out-of-the-box (im Gegensatz zu unprivileged LXC)
- **PostgreSQL 19**: Wird vom Start-Script automatisch mitgezogen
- **Docker-Socket**: Der Updater-Service mountet `/var/run/docker.sock` – in VM kein Problem
- **Port 23800**: Nicht Standard, im Firewall berücksichtigen

## Tests

- [x] `bash -n` Syntax-Check
- [x] `shellcheck -S warning`
- [x] `--help` Ausgabe
- [ ] Live-Test auf ProxSmartHome (ausstehend)
- [ ] Reboot-Test (ausstehend)
- [ ] Update-Test (ausstehend)

## Lizenz

AGPL-3.0 – siehe [LICENSE](https://github.com/OpenGewerk/opengewerk-haustechnik/blob/main/LICENSE) des App-Repos.
