#!/usr/bin/env bash
#
# OpenGewerk Haustechnik – Proxmox VE VM Installer (Vollautomatisch)
#
# Erstellt eine VM und installiert OpenGewerk Haustechnik (CAFM) vollständig
# automatisch via Cloud-Init User-Data (Docker + App + Service).
# Quelle: https://github.com/OpenGewerk/opengewerk-haustechnik
#
set -Eeuo pipefail

# ---------------------------------------------------------------------------
# Konfiguration
# ---------------------------------------------------------------------------

APP_NAME="OpenGewerk Haustechnik"
APP_SLUG="opengewerk-haustechnik"
APP_REPO="OpenGewerk/opengewerk-haustechnik"
APP_PORT=23800
APP_VERSION=""

# VM-Ressourcen
VM_CORES=4
VM_MEMORY=8192
VM_DISK=30
VM_STORAGE=""
VM_ID=""

# Debian Cloud-Init
DEBIAN_RELEASE="bookworm"
DEBIAN_VERSION="12"
CLOUD_IMAGE="debian-${DEBIAN_VERSION}-genericcloud-amd64.qcow2"
CLOUD_URL="https://cdimage.debian.org/cdimage/cloud/${DEBIAN_RELEASE}/latest/${CLOUD_IMAGE}"

# SSH-Key
SSH_PUB_KEY="${SSH_PUB_KEY:-}"

# Snippets-Verzeichnis auf PVE
SNIPPETS_DIR="/var/lib/vz/snippets"
USER_DATA_FILE="${SNIPPETS_DIR}/opengewerk-haustechnik-${VM_ID:-new}.yaml"

# Farben
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

log_info() { echo -e "${GREEN}[INFO]${NC} $*"; }
log_warn() { echo -e "${YELLOW}[WARN]${NC} $*"; }
log_error() { echo -e "${RED}[ERROR]${NC} $*"; }

# ---------------------------------------------------------------------------
# Fehlerbehandlung
# ---------------------------------------------------------------------------

error_exit() {
  local exit_code=$?
  local cmd_text
  cmd_text=$(echo "$2" | head -c 200)
  log_error "Fehler in Zeile $1: ${cmd_text}"
  log_error "Exit-Code: ${exit_code}"
  exit "$exit_code"
}
trap 'error_exit $LINENO "$BASH_COMMAND"' ERR

# ---------------------------------------------------------------------------
# Argument-Parsing
# ---------------------------------------------------------------------------

while [[ $# -gt 0 ]]; do
  case $1 in
    --id) VM_ID="$2"; shift 2 ;;
    --storage) VM_STORAGE="$2"; shift 2 ;;
    --cores) VM_CORES="$2"; shift 2 ;;
    --memory) VM_MEMORY="$2"; shift 2 ;;
    --disk) VM_DISK="$2"; shift 2 ;;
    --ssh-key) SSH_PUB_KEY="$2"; shift 2 ;;
    --non-interactive) shift ;;  # akzeptiert, aber nicht benötigt (kein interaktiver Modus)
    --debug) set -x; shift ;;
    --help|-h)
      echo "OpenGewerk Haustechnik – Proxmox VE VM Installer (Vollautomatisch)"
      echo ""
      echo "Usage: $0 [OPTIONEN]"
      echo ""
      echo "Optionen:"
      echo "  --id <VMID>         VM-ID (default: nächste freie ID)"
      echo "  --storage <storage> Storage (default: automatisch)"
      echo "  --cores <n>         vCPUs (default: ${VM_CORES})"
      echo "  --memory <MB>       RAM in MB (default: ${VM_MEMORY})"
      echo "  --disk <GB>         Disk in GB (default: ${VM_DISK})"
      echo "  --ssh-key <key>     SSH Public Key"
      echo "  --debug             Debug-Ausgabe"
      echo "  --help, -h          Diese Hilfe"
      exit 0
      ;;
    *) log_error "Unbekannte Option: $1"; exit 1 ;;
  esac
done

# ---------------------------------------------------------------------------
# Root-Check
# ---------------------------------------------------------------------------

if [[ $EUID -ne 0 ]]; then
  log_error "Muss als root auf Proxmox VE Host laufen."
  exit 1
fi

if ! command -v qm &> /dev/null; then
  log_error "qm nicht gefunden. Nur auf PVE-Host."
  exit 1
fi

# ---------------------------------------------------------------------------
# SSH-Key
# ---------------------------------------------------------------------------

if [[ -z "$SSH_PUB_KEY" ]]; then
  for keyfile in ~/.ssh/id_ed25519.pub ~/.ssh/id_rsa.pub /root/.ssh/id_ed25519.pub /root/.ssh/id_rsa.pub; do
    if [[ -f "$keyfile" ]]; then
      SSH_PUB_KEY=$(cat "$keyfile")
      log_info "SSH-Key: $keyfile"
      break
    fi
  done
fi

if [[ -z "$SSH_PUB_KEY" ]]; then
  log_error "Kein SSH-Key. --ssh-key angeben."
  exit 1
fi

# ---------------------------------------------------------------------------
# Hilfsfunktionen
# ---------------------------------------------------------------------------

get_latest_release() {
  curl -fsSL "https://api.github.com/repos/$1/releases/latest" | jq -r '.tag_name' 2>/dev/null || echo ""
}

find_storage() {
  local s
  s=$(pvesm status --content rootdir 2>/dev/null \
    | awk 'NR>1 && ($2=="lvmthin" || $2=="zfspool" || $2=="btrfs") {print $1; exit}')
  if [[ -z "$s" ]]; then
    s=$(pvesm status --content rootdir 2>/dev/null \
      | awk 'NR>1 && ($2=="dir" || $2=="lvm") {print $1; exit}')
  fi
  if [[ -z "$s" ]]; then
    log_error "Kein Storage."
    exit 1
  fi
  echo "$s"
}

check_storage_space() {
  local storage="$1" required_gb="$2" available_kib
  available_kib=$(pvesm status 2>/dev/null | awk -v s="$storage" 'NR>1 && $1==s {print $6; exit}')
  if [[ -z "$available_kib" ]] || ! [[ "$available_kib" =~ ^[0-9]+$ ]]; then
    log_error "Storage nicht ermittelbar."
    return 1
  fi
  local required_kib=$((required_gb * 1024 * 1024))
  if (( available_kib < required_kib )); then
    log_error "Zu wenig Storage auf ${storage}. Benötigt: ${required_gb}GB, Verfügbar: $((available_kib / 1024 / 1024))GB"
    return 1
  fi
}

# ---------------------------------------------------------------------------
# Version & Storage
# ---------------------------------------------------------------------------

if [[ -z "$APP_VERSION" ]]; then
  APP_VERSION=$(get_latest_release "$APP_REPO" || echo "")
  if [[ -z "$APP_VERSION" ]]; then
    APP_VERSION="v0.3.0"
    log_warn "API nicht erreichbar, Fallback: ${APP_VERSION}"
  fi
fi
log_info "Version: ${APP_VERSION}"

if [[ -z "$VM_STORAGE" ]]; then
  VM_STORAGE=$(find_storage)
fi
log_info "Storage: ${VM_STORAGE}"

if ! check_storage_space "$VM_STORAGE" "$VM_DISK"; then
  exit 1
fi

# ---------------------------------------------------------------------------
# VM-ID
# ---------------------------------------------------------------------------

if [[ -z "$VM_ID" ]]; then
  VM_ID=$(pvesh get /cluster/nextid)
fi
log_info "VM-ID: ${VM_ID}"

if ! [[ "$VM_ID" =~ ^[0-9]+$ ]]; then
  log_error "Ungültige VM-ID."
  exit 1
fi

if qm list 2>/dev/null | awk 'NR>1 {print $1}' | grep -q "^${VM_ID}$"; then
  log_error "VM-ID ${VM_ID} belegt."
  exit 1
fi

# User-Data-Dateiname mitfinaler VM-ID
USER_DATA_FILE="${SNIPPETS_DIR}/opengewerk-haustechnik-${VM_ID}.yaml"

# ---------------------------------------------------------------------------
# Cloud-Init User-Data
# ---------------------------------------------------------------------------

log_info "Erstelle User-Data: ${USER_DATA_FILE}"
mkdir -p "$SNIPPETS_DIR"

cat > "$USER_DATA_FILE" <<EOF
#cloud-config
users:
  - name: debian
    sudo: ALL=(ALL) NOPASSWD:ALL
    shell: /bin/bash
    lock_passwd: false
    ssh_authorized_keys:
      - ${SSH_PUB_KEY}

package_update: true
packages:
  - docker.io
  - docker-compose
  - curl
  - jq
  - qemu-guest-agent

runcmd:
  - systemctl enable --now docker
  - systemctl enable --now docker-compose
  - usermod -aG docker debian
  - systemctl enable --now qemu-guest-agent
  - cd /opt
  - curl -fsSL -o haustechnik.tar.gz https://github.com/${APP_REPO}/releases/latest/download/opengewerk-haustechnik-${APP_VERSION}.tar.gz
  - tar --no-same-owner -xzf haustechnik.tar.gz
  - cd opengewerk-haustechnik
  - sh docker/start.sh
  - touch /opt/INSTALL_COMPLETE

final_message: "OpenGewerk Haustechnik Installation abgeschlossen!"
EOF

log_info "User-Data erstellt."

# ---------------------------------------------------------------------------
# Cloud-Init Image
# ---------------------------------------------------------------------------

IMAGE_DIR="/var/lib/vz/template/iso"
IMAGE_PATH="${IMAGE_DIR}/${CLOUD_IMAGE}"
mkdir -p "$IMAGE_DIR"

if [[ ! -f "$IMAGE_PATH" ]]; then
  log_info "Lade Cloud-Init Image..."
  curl -fsSL -o "$IMAGE_PATH" "$CLOUD_URL" || { log_error "Download fehlgeschlagen"; exit 1; }
fi

# ---------------------------------------------------------------------------
# VM erstellen
# ---------------------------------------------------------------------------

log_info "Erstelle VM ${VM_ID}..."

# VM ohne Boot-Disk erstellen (wird durch importdisk gefüllt)
qm create "$VM_ID" \
  --name "$APP_SLUG" \
  --memory "$VM_MEMORY" \
  --cores "$VM_CORES" \
  --net0 virtio,bridge=vmbr0 \
  --scsihw virtio-scsi-pci \
  --ide2 "${VM_STORAGE}:cloudinit" \
  --boot order=scsi0 \
  --ostype l26 \
  --agent enabled=1 \
  --onboot 1 \
  --ipconfig0 ip=dhcp \
  --description "${APP_NAME} – vollautomatisch"

log_info "Importiere Cloud-Init Image als Boot-Disk..."

# Importiere und erfasse die erstellte Disk-ID
IMPORT_OUTPUT=$(qm importdisk "$VM_ID" "$IMAGE_PATH" "$VM_STORAGE" 2>&1)
echo "$IMPORT_OUTPUT"

# Disk-ID aus der Ausgabe extrahieren (z.B. "vm-123-disk-0")
IMPORTED_DISK=$(echo "$IMPORT_OUTPUT" | grep -oP "vm-${VM_ID}-disk-\d+" | head -1)

if [[ -z "$IMPORTED_DISK" ]]; then
  log_error "Konnte importierte Disk-ID nicht ermitteln."
  echo "$IMPORT_OUTPUT"
  exit 1
fi

log_info "Importierte Disk: ${IMPORTED_DISK}"

# Importierte Disk als scsi0 (Boot-Disk) setzen
qm set "$VM_ID" --scsi0 "${VM_STORAGE}:${IMPORTED_DISK}"

# Zusätzliche Data-Disk für App (30GB)
log_info "Füge Data-Disk (${VM_DISK}GB) hinzu..."
qm set "$VM_ID" --scsi1 "${VM_STORAGE}:${VM_DISK}"

# Cloud-Init konfigurieren MIT User-Data
log_info "Konfiguriere Cloud-Init mit User-Data..."
qm set "$VM_ID" \
  --ciuser debian \
  --searchdomain local \
  --nameserver 1.1.1.1 \
  --ipconfig0 ip=dhcp \
  --cicustom "user=local:snippets/$(basename "$USER_DATA_FILE")"

# VM starten
log_info "Starte VM..."
qm start "$VM_ID"

# ---------------------------------------------------------------------------
# Warten auf Installation
# ---------------------------------------------------------------------------

log_info "Warte auf Installation (bis zu 6 Min)..."

INSTALL_DONE=false
VM_IP=""
VM_MAC=$(qm config "$VM_ID" | grep net0 | grep -oP 'virtio=\K[A-F0-9:]+' | head -1)

for i in {1..36}; do
  sleep 10
  
  # IP über QEMU-Agent (wenn verfügbar)
  VM_IP=$(qm agent "$VM_ID" network-get-interfaces --pivot ip-addresses 2>/dev/null \
    | jq -r '.[] | select(."ip-addresses" != null) | ."ip-addresses"[] | select(."ip-address" != null) | ."ip-address"' \
    | grep -v "127.0.0.1" | grep -v ":" | head -1 || echo "")
  
  # Fallback: IP über ARP-Cache
  if [[ -z "$VM_IP" && -n "$VM_MAC" ]]; then
    VM_IP=$(ip neigh | grep -i "$VM_MAC" | awk '{print $1}' | head -1 || echo "")
  fi
  
  if [[ -n "$VM_IP" ]]; then
    # Health-Check
    HTTP_CODE=$(curl -fsS -o /dev/null -w "%{http_code}" "http://${VM_IP}:${APP_PORT}/health" 2>/dev/null || echo "000")
    if [[ "$HTTP_CODE" == "200" ]]; then
      log_info "✅ Installation erfolgreich! (Health: 200, IP: ${VM_IP})"
      INSTALL_DONE=true
      break
    fi
  fi
  
  if [[ $((i % 6)) -eq 0 ]]; then
    echo -n "."
  fi
done
echo ""

# ---------------------------------------------------------------------------
# Zusammenfassung
# ---------------------------------------------------------------------------

# Finale IP-Ermittlung (Agent oder ARP)
if [[ -z "$VM_IP" ]]; then
  VM_IP=$(qm agent "$VM_ID" network-get-interfaces --pivot ip-addresses 2>/dev/null \
    | jq -r '.[] | select(."ip-addresses" != null) | ."ip-addresses"[] | select(."ip-address" != null) | ."ip-address"' \
    | grep -v "127.0.0.1" | grep -v ":" | head -1 || echo "")
fi
if [[ -z "$VM_IP" && -n "$VM_MAC" ]]; then
  VM_IP=$(ip neigh | grep -i "$VM_MAC" | awk '{print $1}' | head -1 || echo "")
fi
[[ -z "$VM_IP" ]] && VM_IP="unbekannt"

echo ""
echo "==================================================="
echo "  ${APP_NAME} – Installation"
echo "==================================================="
echo ""
echo "  VM-ID:      ${VM_ID}"
echo "  Name:       ${APP_SLUG}"
echo "  IP:         ${VM_IP}"
echo "  Port:       ${APP_PORT}"
echo "  Version:    ${APP_VERSION}"
echo "  Storage:    ${VM_STORAGE}"
echo "  Resources:  ${VM_CORES} vCPU, ${VM_MEMORY} MB RAM, ${VM_DISK} GB Disk"
echo ""
if [[ "$INSTALL_DONE" == "true" ]]; then
  echo "  Status:     ✅ ERFOLGREICH"
  echo "  URL:        http://${VM_IP}:${APP_PORT}"
else
  echo "  Status:     ⏳ Läuft noch oder fehlgeschlagen"
  echo "  Log:        ssh debian@${VM_IP} 'cat /var/log/cloud-init-output.log'"
fi
echo "==================================================="

# User-Data Datei nach erfolgreicher Installation optional löschen
# (bleibt zur Referenz)
