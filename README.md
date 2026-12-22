# OpenGewerk Haustechnik – Proxmox VE Installer (Vollautomatisch)

Installer für [OpenGewerk Haustechnik](https://github.com/OpenGewerk/opengewerk-haustechnik) – Open-Source-CAFM für technisches Gebäudemanagement – auf Proxmox VE als **VM** mit **vollautomatischer Installation**.

## Was das Script tut

1. Erstellt eine VM (4 vCPU, 8 GB RAM, 30 GB Disk)
2. Lädt Debian 12 Cloud-Init Image
3. Konfiguriert Cloud-Init mit User-Data (SSH-Key + Auto-Install-Script)
4. Startet die VM
5. **Installiert automatisch im Gast:**
   - Docker Engine + Compose
   - QEMU Guest Agent
   - OpenGewerk Haustechnik (Release-Paket)
   - Startet die Anwendung via `docker/start.sh`
6. Wartet auf Health-Check und berichtet Status

## Voraussetzung

- Proxmox VE Host (root-Zugang)
- SSH-Key auf dem Host (`~/.ssh/id_ed25519.pub` oder `--ssh-key`)
- Ausreichend Storage (mind. 30 GB frei)

## Verwendung

### One-Liner

```bash
bash -c "$(curl -fsSL https://raw.githubusercontent.com/HatchetMan111/HausTechnikServer/main/install/opengewerk-haustechnik.sh)" -- --disk 30
```

### Mit Optionen

```bash
# Mit fester VM-ID
curl -fsSL https://raw.githubusercontent.com/HatchetMan111/HausTechnikServer/main/install/opengewerk-haustechnik.sh -o /tmp/install.sh
chmod +x /tmp/install.sh
/tmp/install.sh --id 100 --disk 30

# Mit eigenem SSH-Key
/tmp/install.sh --id 100 --ssh-key "ssh-ed25519 AAAA... user@host"
```

## Optionen

| Option | Beschreibung | Default |
|--------|-------------|---------|
| `--id <VMID>` | VM-ID | nächste freie ID |
| `--storage <storage>` | Storage | automatisch |
| `--cores <n>` | vCPUs | 4 |
| `--memory <MB>` | RAM | 8192 |
| `--disk <GB>` | Disk | 30 |
| `--ssh-key <key>` | SSH Public Key | aus ~/.ssh/ |
| `--debug` | Debug-Ausgabe | aus |
| `--help` | Hilfe | – |

## Ablauf nach dem Start

```
PVE-Host                    VM (Debian 12)
----------                  -------------
1. VM erstellen     -->     2. Cloud-Init bootet
3. User-Data            --> 4. SSH-Key gesetzt
                            5. Docker installiert
                            6. App heruntergeladen
                            7. docker/start.sh ausgeführt
8. Health-Check     <--     9. HTTP 200 auf /health
```

## Ressourcen-Empfehlung

| Lastprofil | vCPU | RAM | Disk |
|------------|------|-----|------|
| Test | 4 | 8192 MB | 30 GB |
| Produktion | 4 | 8192 MB | 80 GB |

## Nach erfolgreicher Installation

- **URL:** `http://<VM-IP>:23800`
- **SSH:** `ssh debian@<VM-IP>` (mit deinem Public Key)
- **Logs:** `ssh debian@<VM-IP> 'cat /var/log/cloud-init-output.log'`
- **Ersteinrichtung:** Browser öffnet Ersteinrichtung mit Einrichtungscode aus `docker/.env`

## Deinstallation

```bash
qm stop <VMID>
qm destroy <VMID> --purge
rm /var/lib/vz/snippets/opengewerk-haustechnik-<VMID>.yaml
```

## Sicherheitshinweis

- Vor Installation: Backup/Snapshot bestehender VMs
- VM nutzt DHCP – für Produktion statische IP setzen
- Port 23800 nur im LAN, kein Internet-Export
- Reverse Proxy mit TLS empfohlen

## Tests

- [x] `bash -n` Syntax-Check
- [x] `shellcheck -S warning`
- [x] Cloud-Init User-Data via Snippets
- [x] Vollautomatische Installation (Docker + App)
- [x] Health-Check Verifizierung
- [ ] Live-Test auf ProxSmartHome (ausstehend)

## Lizenz

AGPL-3.0 – siehe App-Repo LICENSE.
