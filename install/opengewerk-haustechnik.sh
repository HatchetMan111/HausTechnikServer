#!/usr/bin/env bash
#
# OpenGewerk Haustechnik – Proxmox VE VM Installer
#
# Erstellt eine VM mit Docker und installiert OpenGewerk Haustechnik (CAFM).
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
APP_VERSION="" # wird zur Laufzeit aus GitHub geholt

# VM-Ressourcen (build-/datenintensiv: Docker + PostgreSQL + 5 Services)
VM_CORES=4
VM_MEMORY=8192 # MB
VM_DISK=80 # GB
VM_STORAGE="" # wird automatisch gewählt
VM_ID="" # wird abgefragt oder nextid verwendet

# Debian Cloud-Init (Bookworm = Debian 12)
DEBIAN_RELEASE="bookworm"
DEBIAN_VERSION="12"
CLOUD_IMAGE="debian-${DEBIAN_VERSION}-genericcloud-amd64.qcow2"
CLOUD_URL="https://cdimage.debian.org/cdimage/cloud/${DEBIAN_RELEASE}/latest/${CLOUD_IMAGE}"

# Farben für Output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

log_info() { echo -e "${GREEN}[INFO]${NC} $*"; }
log_warn() { echo -e "${YELLOW}[WARN]${NC} $*"; }
log_error() { echo -e "${RED}[ERROR]${NC} $*"; }

# ---------------------------------------------------------------------------
# Fehlerbehandlung
# ---------------------------------------------------------------------------

error_exit() {
  local exit_code=$?
  local line_number=$1
  local cmd_text
  cmd_text=$(echo "$2" | head -c 200)
  log_error "Fehler in Zeile ${line_number}: ${cmd_text}"
  log_error "Exit-Code: ${exit_code}"
  exit "$exit_code"
}
trap 'error_exit $LINENO "$BASH_COMMAND"' ERR

# ---------------------------------------------------------------------------
# Argument-Parsing ( vor Root-Check, damit --help immer funktioniert)
# ---------------------------------------------------------------------------

NON_INTERACTIVE=false
UPDATE=false

while [[ $# -gt 0 ]]; do
  case $1 in
    --id)
      VM_ID="$2"
      shift 2
      ;;
    --storage)
      VM_STORAGE="$2"
      shift 2
      ;;
    --cores)
      VM_CORES="$2"
      shift 2
      ;;
    --memory)
      VM_MEMORY="$2"
      shift 2
      ;;
    --disk)
      VM_DISK="$2"
      shift 2
      ;;
    --non-interactive)
      NON_INTERACTIVE=true
      shift
      ;;
    --update)
      UPDATE=true
      shift
      ;;
    --debug)
      set -x
      shift
      ;;
    --help|-h)
      echo "OpenGewerk Haustechnik – Proxmox VE VM Installer"
      echo ""
      echo "Usage: $0 [OPTIONEN]"
      echo ""
      echo "Optionen:"
      echo "  --id <VMID>         VM-ID (default: nächste freie ID)"
      echo "  --storage <storage> Storage (default: automatisch)"
      echo "  --cores <n>         vCPUs (default: ${VM_CORES})"
      echo "  --memory <MB>       RAM in MB (default: ${VM_MEMORY})"
      echo "  --disk <GB>         Disk in GB (default: ${VM_DISK})"
      echo "  --non-interactive   Keine interativen Abfragen"
      echo "  --update            Bestehende Installation aktualisieren"
      echo "  --debug             Debug-Ausgabe (set -x)"
      echo "  --help, -h          Diese Hilfe"
      echo ""
      echo "Umgebungsvariablen (für --non-interactive):"
      echo "  VM_ID, VM_STORAGE, VM_CORES, VM_MEMORY, VM_DISK"
      exit 0
      ;;
    *)
      log_error "Unbekannte Option: $1"
      echo "Verwende --help für verfügbare Optionen."
      exit 1
      ;;
  esac
done

# ---------------------------------------------------------------------------
# Root-Check (nach --help)
# ---------------------------------------------------------------------------

if [[ $EUID -ne 0 ]]; then
  log_error "Dieses Script muss als root laufen (Proxmox VE Host)."
  exit 1
fi

if ! command -v qm &> /dev/null; then
  log_error "qm (Proxmox VE) nicht gefunden. Dieses Script läuft nur auf einem PVE-Host."
  exit 1
fi

# ---------------------------------------------------------------------------
# Hilfsfunktionen
# ---------------------------------------------------------------------------

check_cmd() {
  if ! command -v "$1" &> /dev/null; then
    log_error "Benötigtes Kommando '$1' nicht gefunden."
    exit 1
  fi
}

get_latest_release() {
  local repo="$1"
  curl -fsSL "https://api.github.com/repos/${repo}/releases/latest" \
    | jq -r '.tag_name' 2>/dev/null || echo ""
}

find_storage() {
  # Thin-Pools zuerst (lvmthin, zfspool, btrfs) – Text-Ausgabe parsen
  local storage
  storage=$(pvesm status --content rootdir 2>/dev/null \
    | awk 'NR>1 && ($2=="lvmthin" || $2=="zfspool" || $2=="btrfs") {print $1; exit}')

  if [[ -z "$storage" ]]; then
    # Fallback: dir oder lvm
    storage=$(pvesm status --content rootdir 2>/dev/null \
      | awk 'NR>1 && ($2=="dir" || $2=="lvm") {print $1; exit}')
  fi

  if [[ -z "$storage" ]]; then
    log_error "Kein geeigneter Storage gefunden."
    pvesm status
    exit 1
  fi

  echo "$storage"
}

check_storage_space() {
  local storage="$1"
  local required_gb="$2"

  # Available in KiB aus Text-Tabelle extrahieren
  local available_kib
  available_kib=$(pvesm status 2>/dev/null \
    | awk -v s="$storage" 'NR>1 && $1==s {print $6; exit}')

  if [[ -z "$available_kib" ]] || ! [[ "$available_kib" =~ ^[0-9]+$ ]]; then
    log_error "Konnte verfügbaren Storage für ${storage} nicht ermitteln."
    return 1
  fi

  # available_kib ist in KiB, required_gb in GB
  local required_kib=$((required_gb * 1024 * 1024))

  if (( available_kib < required_kib )); then
    local available_gb=$((available_kib / 1024 / 1024))
    log_error "Nicht genug Storage auf ${storage}. Benötigt: ${required_gb}GB, Verfügbar: ${available_gb}GB"
    return 1
  fi
  return 0
}

# ---------------------------------------------------------------------------
# Abhängigkeiten prüfen
# ---------------------------------------------------------------------------

check_cmd curl
check_cmd jq
check_cmd pvesh
check_cmd pvesm
check_cmd pveam
check_cmd qm

# ---------------------------------------------------------------------------
# Version ermitteln
# ---------------------------------------------------------------------------

if [[ -z "$APP_VERSION" ]]; then
  log_info "Ermittle neueste Version von ${APP_REPO}..."
  APP_VERSION=$(get_latest_release "$APP_REPO")
  if [[ -z "$APP_VERSION" ]]; then
    log_warn "Konnte keine Version ermitteln. Fallback: v0.3.0"
    APP_VERSION="v0.3.0"
  fi
  log_info "Version: ${APP_VERSION}"
fi

# ---------------------------------------------------------------------------
# Storage wählen
# ---------------------------------------------------------------------------

if [[ -z "$VM_STORAGE" ]]; then
  log_info "Wähle Storage automatisch..."
  VM_STORAGE=$(find_storage)
  log_info "Storage: ${VM_STORAGE}"
fi

# Storage-Platz prüfen
log_info "Prüfe Storage-Platz auf ${VM_STORAGE}..."
if ! check_storage_space "$VM_STORAGE" "$VM_DISK"; then
  log_error "Ausreichend Storage nicht verfügbar."
  exit 1
fi

# ---------------------------------------------------------------------------
# VM-ID bestimmen
# ---------------------------------------------------------------------------

if [[ -z "$VM_ID" ]]; then
  VM_ID=$(pvesh get /cluster/nextid)
  log_info "Verwende nächste freie VM-ID: ${VM_ID}"
fi

# VM-ID validieren
if ! [[ "$VM_ID" =~ ^[0-9]+$ ]]; then
  log_error "Ungültige VM-ID: ${VM_ID} (muss numerisch sein)"
  exit 1
fi

# Prüfen ob ID bereits belegt (via qm list)
if qm list 2>/dev/null | awk 'NR>1 {print $1}' | grep -q "^${VM_ID}$"; then
  log_error "VM-ID ${VM_ID} ist bereits belegt."
  exit 1
fi

# ---------------------------------------------------------------------------
# Interaktive Abfragen (falls nicht non-interactive)
# ---------------------------------------------------------------------------

if [[ "$NON_INTERACTIVE" == "false" ]]; then
  echo ""
  echo "==================================================="
  echo "  ${APP_NAME} – VM Installation"
  echo "==================================================="
  echo ""
  echo "Konfiguration:"
  echo "  VM-ID:     ${VM_ID}"
  echo "  Storage:   ${VM_STORAGE}"
  echo "  Cores:     ${VM_CORES}"
  echo "  Memory:    ${VM_MEMORY} MB"
  echo "  Disk:      ${VM_DISK} GB"
  echo "  Version:   ${APP_VERSION}"
  echo ""

  read -p "Installation fortsetzen? [J/n] " -n 1 -r
  echo ""
  if [[ $REPLY =~ ^[Nn]$ ]]; then
    log_info "Abgebrochen."
    exit 0
  fi
fi

# ---------------------------------------------------------------------------
# Update-Modus
# ---------------------------------------------------------------------------

if [[ "$UPDATE" == "true" ]]; then
  log_info "Update-Modus aktiviert."
  # TODO: Update-Logik implementieren
  log_warn "Update-Funktionalität wird noch implementiert."
  exit 0
fi

# ---------------------------------------------------------------------------
# Cloud-Init Image herunterladen
# ---------------------------------------------------------------------------

log_info "Prüfe Cloud-Init Image..."
IMAGE_DIR="/var/lib/vz/template/iso"
IMAGE_PATH="${IMAGE_DIR}/${CLOUD_IMAGE}"

mkdir -p "$IMAGE_DIR"

if [[ ! -f "$IMAGE_PATH" ]]; then
  log_info "Lade Cloud-Init Image herunter: ${CLOUD_IMAGE}"
  log_info "URL: ${CLOUD_URL}"
  
  if ! curl -fsSL -o "$IMAGE_PATH" "$CLOUD_URL"; then
    log_error "Download fehlgeschlagen: ${CLOUD_URL}"
    exit 1
  fi
  log_info "Image heruntergeladen: ${IMAGE_PATH}"
else
  log_info "Image bereits vorhanden: ${IMAGE_PATH}"
fi

# ---------------------------------------------------------------------------
# VM erstellen
# ---------------------------------------------------------------------------

log_info "Erstelle VM ${VM_ID}..."

qm create "$VM_ID" \
  --name "$APP_SLUG" \
  --memory "$VM_MEMORY" \
  --cores "$VM_CORES" \
  --net0 virtio,bridge=vmbr0 \
  --scsihw virtio-scsi-pci \
  --scsi0 "${VM_STORAGE}:${VM_DISK}" \
  --ide2 "${VM_STORAGE}:cloudinit" \
  --boot order=scsi0 \
  --ostype l26 \
  --agent enabled=1 \
  --onboot 1 \
  --ipconfig0 ip=dhcp \
  --description "${APP_NAME} – installed by Proxmox VE Installer"

log_info "VM ${VM_ID} erstellt."

# Cloud-Image importieren
log_info "Importiere Cloud-Init Image in VM ${VM_ID}..."
qm importdisk "$VM_ID" "$IMAGE_PATH" "$VM_STORAGE"

# Importiertes Image als Boot-Disk setzen
qm set "$VM_ID" --scsi0 "${VM_STORAGE}:vm-${VM_ID}-disk-0"

# Cloud-Init Konfiguration
log_info "Konfiguriere Cloud-Init..."
qm set "$VM_ID" \
  --ciuser debian \
  --searchdomain local \
  --nameserver 1.1.1.1 \
  --ipconfig0 ip=dhcp

# VM starten
log_info "Starte VM ${VM_ID}..."
qm start "$VM_ID"

# Warten bis VM antwortet
log_info "Warte auf VM-Start..."
for _ in {1..30}; do
  if qm status "$VM_ID" | grep -q "running"; then
    log_info "VM läuft."
    break
  fi
  sleep 5
done

# IP-Adresse ermitteln
log_info "Ermittle IP-Adresse..."
VM_IP=""
for _ in {1..12}; do
  VM_IP=$(qm agent "$VM_ID" network-get-interfaces --pivot ip-addresses 2>/dev/null \
    | jq -r '.[] | select(."ip-addresses" != null) | ."ip-addresses"[] | select(."ip-address" != null) | ."ip-address"' \
    | grep -v "127.0.0.1" | grep -v ":" | head -1 || echo "")
  if [[ -n "$VM_IP" ]]; then
    break
  fi
  sleep 5
done

if [[ -z "$VM_IP" ]]; then
  log_warn "Konnte IP-Adresse nicht automatisch ermitteln."
  log_warn "Bitte manuell prüfen: qm agent ${VM_ID} network-get-interfaces"
else
  log_info "VM-IP: ${VM_IP}"
fi

# ---------------------------------------------------------------------------
# Gast-System konfigurieren (via Cloud-Init / SSH)
# ---------------------------------------------------------------------------

log_info "==================================================="
log_info "VM ${VM_ID} wurde erstellt und gestartet."
log_info "==================================================="
log_info ""
log_info "Nächste Schritte:"
log_info "1. Mit der VM per SSH verbinden (Benutzer: debian)"
log_info "2. Docker installieren:"
log_info "" 
log_info "   curl -fsSL https://get.docker.com | sh"
log_info "   systemctl enable --now docker"
log_info "   usermod -aG docker debian"
log_info ""
log_info "3. OpenGeewerk Haustechnik installieren:"
log_info "   cd /opt"
log_info "   tar --no-same-owner -xzf opengewerk-haustechnik-${APP_VERSION}.tar.gz"
log_info "   cd opengewerk-haustechnik"
log_info "   sh docker/start.sh"
log_info ""
log_info "4. Zugriff: http://${VM_IP}:${APP_PORT}"
log_info ""
log_info "==================================================="
log_info "Zusammenfassung:"
log_info "  VM-ID:     ${VM_ID}"
log_info "  Name:      ${APP_SLUG}"
log_info "  IP:        ${VM_IP:-'(bitte manuell prüfen)'}"
log_info "  Port:      ${APP_PORT}"
log_info "  Version:   ${APP_VERSION}"
log_info "  Storage:   ${VM_STORAGE}"
log_info "  Ressourcen: ${VM_CORES} vCPU, ${VM_MEMORY} MB RAM, ${VM_DISK} GB Disk"
log_info "==================================================="

log_info "Installation der VM abgeschlossen."
log_info "Bitte führe die obigen Schritte im Gast-System aus, um ${APP_NAME} zu installieren."
