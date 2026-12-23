#!/usr/bin/env bash
#
# OpenGewerk Haustechnik – Proxmox VE VM Installer (Vollautomatisch)
#
# Erstellt eine Debian-VM und installiert OpenGewerk Haustechnik (CAFM)
# vollständig automatisch via Cloud-Init User-Data:
#   - Docker Engine + Compose Plugin (offizielles Docker-Repo, >= 28.3.3)
#   - OpenGewerk Haustechnik (Release-Paket, SHA-256 geprüft)
#   - TLS-Zertifikat (selbstsigniert) + nginx als Reverse Proxy auf Port 443
#     (App lauscht nur auf 127.0.0.1:23800 und verlangt HTTPS-Origins)
#   - systemd-Service, der TRUSTED_ORIGINS + Zertifikat bei DHCP-IP-Wechsel aktualisiert
#
# Quelle: https://github.com/OpenGewerk/opengewerk-haustechnik
#
set -Eeuo pipefail

# ---------------------------------------------------------------------------
# Konfiguration
# ---------------------------------------------------------------------------

APP_NAME="OpenGewerk Haustechnik"
APP_SLUG="opengewerk-haustechnik"
APP_REPO="OpenGewerk/opengewerk-haustechnik"
APP_PORT=23800          # interner Port der App (nur 127.0.0.1)
APP_VERSION=""          # leer = neuestes GitHub-Release
APP_FALLBACK_TAG="v0.3.0"

# VM-Ressourcen
VM_CORES=4
VM_MEMORY=8192
VM_DISK=30
VM_STORAGE=""
VM_ID=""
VM_HOSTNAME="opengewerk-haustechnik"
VM_BRIDGE="vmbr0"
STATIC_IP=""
STATIC_GW=""
KEEP_ON_ERROR=0

# Debian Cloud-Init
DEBIAN_RELEASE="bookworm"
DEBIAN_VERSION="12"
CLOUD_IMAGE="debian-${DEBIAN_VERSION}-genericcloud-amd64.qcow2"
CLOUD_URL="https://cdimage.debian.org/cdimage/cloud/${DEBIAN_RELEASE}/latest/${CLOUD_IMAGE}"
IMAGE_DIR="/var/lib/vz/template/iso"

# SSH-Key
SSH_PUB_KEY="${SSH_PUB_KEY:-}"

# Laufzeit-Zustand (für Fehlerbehandlung/Cleanup)
VM_CREATED=0
INSTALL_SUCCESS=0
CLEANUP_DONE=0
USER_DATA_FILE=""
SNIPPET_STORAGE=""
SNIPPET_CUSTOM=""
VM_MAC=""

# Wartezeit auf die Installation (Sekunden)
WAIT_TIMEOUT=2100       # 35 Minuten (Image-Pulls + ClamAV-Start)

# Farben (nur auf Terminal)
if [[ -t 1 ]]; then
  RED=$'\033[0;31m'
  GREEN=$'\033[0;32m'
  YELLOW=$'\033[1;33m'
  CYAN=$'\033[0;36m'
  BOLD=$'\033[1m'
  DIM=$'\033[2m'
  NC=$'\033[0m'
else
  RED=''; GREEN=''; YELLOW=''; CYAN=''; BOLD=''; DIM=''; NC=''
fi

# ---------------------------------------------------------------------------
# Ausgabe-Helfer
# ---------------------------------------------------------------------------

STEP_NO=0
TOTAL_STEPS=8

log_info()  { printf '%s[INFO]%s %s\n' "$GREEN" "$NC" "$*"; }
log_warn()  { printf '%s[WARN]%s %s\n' "$YELLOW" "$NC" "$*"; }
log_error() { printf '%s[ERROR]%s %s\n' "$RED" "$NC" "$*" >&2; }

step() {
  STEP_NO=$((STEP_NO + 1))
  printf '\n%s[%d/%d]%s %s%s%s\n' "${BOLD}${CYAN}" "$STEP_NO" "$TOTAL_STEPS" "$NC" "$BOLD" "$*" "$NC"
}

ok() { printf '  %s✔%s %s\n' "$GREEN" "$NC" "$*"; }

die() {
  log_error "$*"
  exit 1
}

usage() {
  cat <<EOF
${APP_NAME} – Proxmox VE VM Installer (Vollautomatisch)

Erstellt eine Debian-${DEBIAN_VERSION}-VM und installiert ${APP_NAME}
vollständig automatisch (Docker, App, Reverse Proxy).

Usage: $0 [OPTIONEN]

Optionen:
  --id <VMID>           VM-ID (default: nächste freie ID)
  --storage <storage>   Storage für VM-Disks (default: automatisch)
  --cores <n>           vCPUs (default: ${VM_CORES})
  --memory <MB>         RAM in MB (default: ${VM_MEMORY})
  --disk <GB>           Disk-Größe in GB (default: ${VM_DISK})
  --ip <CIDR>           Statische IPv4-Adresse der VM, z. B. 10.0.0.50/24
  --gw <IP>             Gateway für --ip, z. B. 10.0.0.1
  --bridge <br>         Proxmox-Bridge (default: ${VM_BRIDGE})
  --ssh-key <key|datei> SSH Public Key (default: ~/.ssh/id_*.pub)
  --version <tag>       Release-Tag, z. B. v0.3.0 (default: neuestes Release)
  --hostname <name>     VM-Hostname (default: ${VM_HOSTNAME})
  --keep-vm             VM bei Fehler nicht automatisch löschen
  --debug               Debug-Ausgabe (set -x)
  --help, -h            Diese Hilfe

Beispiele:
  bash -c "\$(curl -fsSL https://raw.githubusercontent.com/HatchetMan111/HausTechnikServer/main/install/opengewerk-haustechnik.sh)" -- --disk 30

  ./opengewerk-haustechnik.sh --id 114 --storage local-lvm
  ./opengewerk-haustechnik.sh --id 114 --ip 10.0.0.50/24 --gw 10.0.0.1
EOF
}

# ---------------------------------------------------------------------------
# Fehlerbehandlung & Cleanup
# ---------------------------------------------------------------------------

cleanup_on_failure() {
  if [[ "$VM_CREATED" -eq 1 && "$INSTALL_SUCCESS" -ne 1 ]]; then
    if [[ "$KEEP_ON_ERROR" -eq 1 ]]; then
      log_warn "--keep-vm ist gesetzt: VM ${VM_ID} bleibt zum Untersuchen stehen."
    else
      log_warn "Räume fehlgeschlagene VM ${VM_ID} auf ..."
      qm stop "$VM_ID" --timeout 20 >/dev/null 2>&1 || true
      qm destroy "$VM_ID" --purge >/dev/null 2>&1 || true
      if qm list 2>/dev/null | awk 'NR>1 {print $1}' | grep -qx "$VM_ID"; then
        log_warn "VM ${VM_ID} konnte nicht automatisch entfernt werden."
      else
        log_warn "VM ${VM_ID} und ihre Disks wurden entfernt."
      fi
    fi
  fi
  if [[ "$KEEP_ON_ERROR" -ne 1 && "$INSTALL_SUCCESS" -ne 1 && -n "$USER_DATA_FILE" && -f "$USER_DATA_FILE" ]]; then
    rm -f "$USER_DATA_FILE" || true
  fi
}

on_error() {
  local rc=$?
  local line="$1" cmd="$2"
  [[ "$CLEANUP_DONE" -eq 1 ]] && exit "$rc"
  CLEANUP_DONE=1
  printf '\n' >&2
  log_error "Abbruch in Zeile ${line}: ${cmd} (Exit ${rc})"
  cleanup_on_failure
  exit "$rc"
}
trap 'on_error "$LINENO" "$BASH_COMMAND"' ERR

# ---------------------------------------------------------------------------
# Argument-Parsing
# ---------------------------------------------------------------------------

need_value() {
  if [[ $# -lt 2 || -z "${2:-}" ]]; then
    die "Option $1 benötigt einen Wert."
  fi
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --id)         need_value "$@"; VM_ID="$2"; shift 2 ;;
    --storage)    need_value "$@"; VM_STORAGE="$2"; shift 2 ;;
    --cores)      need_value "$@"; VM_CORES="$2"; shift 2 ;;
    --memory)     need_value "$@"; VM_MEMORY="$2"; shift 2 ;;
    --disk)       need_value "$@"; VM_DISK="$2"; shift 2 ;;
    --ip)         need_value "$@"; STATIC_IP="$2"; shift 2 ;;
    --gw)         need_value "$@"; STATIC_GW="$2"; shift 2 ;;
    --bridge)     need_value "$@"; VM_BRIDGE="$2"; shift 2 ;;
    --ssh-key)    need_value "$@"; SSH_PUB_KEY="$2"; shift 2 ;;
    --version)    need_value "$@"; APP_VERSION="$2"; shift 2 ;;
    --hostname)   need_value "$@"; VM_HOSTNAME="$2"; shift 2 ;;
    --keep-vm|--keep-on-error) KEEP_ON_ERROR=1; shift ;;
    --non-interactive) shift ;;   # akzeptiert für Kompatibilität
    --debug)      set -x; shift ;;
    --help|-h)    usage; exit 0 ;;
    *)            die "Unbekannte Option: $1 (siehe --help)" ;;
  esac
done

# Werte validieren
[[ "$VM_CORES" =~ ^[0-9]+$ ]] && (( VM_CORES >= 1 && VM_CORES <= 128 )) \
  || die "--cores muss zwischen 1 und 128 liegen."
[[ "$VM_MEMORY" =~ ^[0-9]+$ ]] && (( VM_MEMORY >= 4096 && VM_MEMORY <= 1048576 )) \
  || die "--memory muss zwischen 4096 und 1048576 MB liegen."
[[ "$VM_DISK" =~ ^[0-9]+$ ]] && (( VM_DISK >= 20 && VM_DISK <= 4096 )) \
  || die "--disk muss zwischen 20 und 4096 GB liegen."
[[ "$VM_HOSTNAME" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] \
  || die "--hostname muss ein gültiger DNS-Name sein (a-z, 0-9, Bindestrich)."
if [[ -n "$VM_ID" ]]; then
  [[ "$VM_ID" =~ ^[0-9]+$ ]] && (( VM_ID >= 100 && VM_ID <= 999999999 )) \
    || die "--id muss eine VM-ID zwischen 100 und 999999999 sein."
fi
if [[ -n "$STATIC_IP" || -n "$STATIC_GW" ]]; then
  [[ -n "$STATIC_IP" && -n "$STATIC_GW" ]] \
    || die "--ip und --gw müssen zusammen angegeben werden."
  [[ "$STATIC_IP" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/([0-9]|[12][0-9]|3[0-2])$ ]] \
    || die "--ip muss im Format 192.168.1.50/24 angegeben werden."
  [[ "$STATIC_GW" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] \
    || die "--gw muss eine IPv4-Adresse sein (z. B. 192.168.1.1)."
  IFS='.' read -r o1 o2 o3 o4 _ <<< "$STATIC_IP"
  for o in "$o1" "$o2" "$o3" "$o4"; do (( o <= 255 )) || die "--ip enthält ein ungültiges Oktett."; done
  IFS='.' read -r g1 g2 g3 g4 <<< "$STATIC_GW"
  for o in "$g1" "$g2" "$g3" "$g4"; do (( o <= 255 )) || die "--gw enthält ein ungültiges Oktett."; done
fi
if [[ -n "$APP_VERSION" ]]; then
  APP_VERSION="${APP_VERSION#v}"
  [[ "$APP_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+([.-][A-Za-z0-9.]+)?$ ]] \
    || die "--version muss ein Release-Tag wie v0.3.0 sein."
  APP_VERSION="v${APP_VERSION}"
fi

# ---------------------------------------------------------------------------
# Hilfsfunktionen (Host)
# ---------------------------------------------------------------------------

# Öffentlichen SSH-Key laden (Argument darf auch ein Dateipfad sein)
resolve_ssh_key() {
  if [[ -n "$SSH_PUB_KEY" && -f "$SSH_PUB_KEY" ]]; then
    SSH_PUB_KEY=$(head -n 1 "$SSH_PUB_KEY")
  fi
  if [[ -z "$SSH_PUB_KEY" ]]; then
    local keyfile
    for keyfile in "$HOME/.ssh/id_ed25519.pub" "$HOME/.ssh/id_ecdsa.pub" "$HOME/.ssh/id_rsa.pub" \
                   /root/.ssh/id_ed25519.pub /root/.ssh/id_ecdsa.pub /root/.ssh/id_rsa.pub; do
      if [[ -r "$keyfile" && -s "$keyfile" ]]; then
        SSH_PUB_KEY=$(head -n 1 "$keyfile")
        log_info "SSH-Key: $keyfile"
        break
      fi
    done
  fi
  [[ -n "$SSH_PUB_KEY" ]] || die "Kein SSH-Public-Key gefunden. Mit --ssh-key angeben (Key oder Dateipfad)."
  [[ "$SSH_PUB_KEY" =~ ^(ssh-|ecdsa-|sk-ssh-|sk-ecdsa-) ]] || die "--ssh-key sieht nicht wie ein SSH-Public-Key aus."
  # Kommentar am Ende entfernen (YAML-sicher); Typ + Key reichen
  SSH_PUB_KEY=$(awk '{print $1" "$2}' <<< "$SSH_PUB_KEY")
}

storage_available_kib() {
  pvesm status --content images 2>/dev/null \
    | awk -v s="$1" 'NR>1 && $1==s && $3=="active" {print $6; exit}' || true
}

find_images_storage() {
  local s avail_kib required_kib
  required_kib=$(( VM_DISK * 1024 * 1024 ))
  while IFS= read -r s; do
    [[ -n "$s" ]] || continue
    avail_kib=$(storage_available_kib "$s")
    if [[ "$avail_kib" =~ ^[0-9]+$ ]] && (( avail_kib >= required_kib )); then
      printf '%s' "$s"
      return 0
    fi
  done < <(pvesm status --content images 2>/dev/null \
    | awk 'NR>1 && $3=="active" {
        pref = 9
        if ($2=="lvmthin" || $2=="zfspool" || $2=="btrfs") pref = 1
        else if ($2=="lvm") pref = 2
        else if ($2=="dir") pref = 3
        if (pref < 9) print pref, $1
      }' | sort -n -k1,1 | awk '{print $2}')
  return 1
}

storage_path() {
  local storage="$1"
  awk -v s="$storage" '
    $1=="dir:" && $2==s { found=1; next }
    found && $1=="path" { print $2; exit }
    found && /^[a-z]+:/ { exit }
  ' /etc/pve/storage.cfg 2>/dev/null || true
}

find_snippets_storage() {
  local s path
  while IFS= read -r s; do
    [[ -n "$s" ]] || continue
    path=$(storage_path "$s")
    if [[ -n "$path" && -d "$path" ]]; then
      printf '%s' "$s"
      return 0
    fi
  done < <(pvesm status --content snippets 2>/dev/null | awk 'NR>1 && $3=="active" {print $1}')
  return 1
}

# Cloud-Image: vorhandene Datei nutzen, sonst herunterladen
ensure_cloud_image() {
  local path="$1" tmp
  if [[ -s "$path" ]]; then
    return 0
  fi
  mkdir -p "$(dirname "$path")"
  tmp="${path}.part"
  log_info "Lade Cloud-Image herunter (ca. 350 MB) ..."
  if ! curl -fSL --retry 3 --retry-delay 3 -o "$tmp" "$CLOUD_URL"; then
    rm -f "$tmp"
    die "Download des Cloud-Images fehlgeschlagen: $CLOUD_URL"
  fi
  mv "$tmp" "$path"
}

# Release-Tag, Tarball- und SHA-Dateiname ermitteln
resolve_release() {
  local api tag tarball

  if [[ -n "$APP_VERSION" ]]; then
    APP_VERSION_TAG="$APP_VERSION"
  else
    tag=$(curl -fsSL --max-time 20 "https://api.github.com/repos/${APP_REPO}/releases/latest" 2>/dev/null \
      | sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1 || true)
    if [[ -z "$tag" ]]; then
      tag="$APP_FALLBACK_TAG"
      log_warn "GitHub-API nicht erreichbar oder Rate-Limit – Fallback: ${tag}"
      log_warn "Neueste Version ggf. mit --version setzen."
    fi
    APP_VERSION_TAG="$tag"
  fi

  APP_VERSION_NUM="${APP_VERSION_TAG#v}"
  if [[ -z "$APP_VERSION_NUM" || ! "$APP_VERSION_NUM" =~ ^[0-9] ]]; then
    die "Ungültiges Release-Tag: ${APP_VERSION_TAG}"
  fi

  RELEASE_BASE="https://github.com/${APP_REPO}/releases/download/${APP_VERSION_TAG}"

  # Tarball-Name: Konvention prüfen, sonst Release-API fragen
  tarball="${APP_SLUG}-${APP_VERSION_NUM}.tar.gz"
  if ! curl -fsSLI --max-time 20 "${RELEASE_BASE}/${tarball}" >/dev/null 2>&1; then
    api=$(curl -fsSL --max-time 20 "https://api.github.com/repos/${APP_REPO}/releases/tags/${APP_VERSION_TAG}" 2>/dev/null || true)
    tarball=$(printf '%s\n' "$api" \
      | sed -n 's/.*"name"[[:space:]]*:[[:space:]]*"\([^"]*\.tar\.gz\)".*/\1/p' \
      | grep -v '\.sha256$' | head -n 1 || true)
    [[ -n "$tarball" ]] || die "Release-Asset für ${APP_VERSION_TAG} nicht gefunden (${RELEASE_BASE}/${APP_SLUG}-${APP_VERSION_NUM}.tar.gz)."
  fi
  TARBALL_NAME="$tarball"

  # Prüfsumme (optional vorhanden)
  SHA_NAME=""
  if curl -fsSLI --max-time 20 "${RELEASE_BASE}/${TARBALL_NAME}.sha256" >/dev/null 2>&1; then
    SHA_NAME="${TARBALL_NAME}.sha256"
  else
    log_warn "Keine .sha256-Datei im Release gefunden – überspringe Prüfsummen-Check."
  fi
}

# ---------------------------------------------------------------------------
# Gast-Kommunikation (QEMU Guest Agent)
# ---------------------------------------------------------------------------

# Befehl in der VM ausführen; Ausgabe wird in der VM base64-kodiert, damit
# JSON-Escapes/Newlines auf dem Host nicht kaputtgehen.
guest_sh() {
  local script="$1" raw
  raw=$(timeout 12 qm guest exec "$VM_ID" -- /bin/sh -c "($script) 2>/dev/null | base64 -w0" 2>/dev/null || true)
  printf '%s\n' "$raw" \
    | sed -n 's/.*"out-data"[[:space:]]*:[[:space:]]*"\([A-Za-z0-9+/=]*\)".*/\1/p' \
    | head -n 1 | base64 -d 2>/dev/null || true
}

guest_read_file() {
  guest_sh "cat '$1'"
}

get_vm_ip() {
  local ip="" raw=""
  # PVE 9: "qm guest cmd"; PVE 8: "qm agent" (Alias)
  raw=$(timeout 10 qm guest cmd "$VM_ID" network-get-interfaces 2>/dev/null \
    || timeout 10 qm agent "$VM_ID" network-get-interfaces 2>/dev/null || true)
  ip=$(printf '%s\n' "$raw" \
    | sed -n 's/.*"ip-address"[[:space:]]*:[[:space:]]*"\([0-9][0-9.]*\)".*/\1/p' \
    | grep -v '^127\.' | head -n 1 || true)
  if [[ -z "$ip" && -n "$VM_MAC" ]]; then
    ip=$(ip neigh show 2>/dev/null \
      | awk -v mac="$VM_MAC" 'tolower($0) ~ tolower(mac) {print $1}' \
      | grep -E '^[0-9]+(\.[0-9]+){3}$' | head -n 1 || true)
  fi
  printf '%s' "$ip"
}

# ---------------------------------------------------------------------------
# Diagnose bei Fehlern
# ---------------------------------------------------------------------------

print_diagnostics() {
  local state log
  state=$(qm status "$VM_ID" 2>/dev/null | awk '{print $2}' || true)
  log_warn "──────── Diagnose ────────"
  log_warn "VM-Status: ${state:-unbekannt}"
  log=$(guest_read_file /var/log/haustechnik-install.log | tail -n 40 || true)
  if [[ -z "$log" ]]; then
    log=$(guest_sh "tail -n 40 /var/log/cloud-init-output.log" || true)
  fi
  if [[ -n "$log" ]]; then
    printf '%s\n' "$log" | sed 's/^/  | /'
  else
    log_warn "Kein Log abrufbar (Guest-Agent noch nicht bereit)."
    log_warn "Manuell: ssh debian@<IP> 'sudo cat /var/log/haustechnik-install.log'"
  fi
  log_warn "──────────────────────────"
}

abort_install() {
  log_error "$*"
  print_diagnostics
  CLEANUP_DONE=1
  cleanup_on_failure
  exit 1
}

# ===========================================================================
# Schritt 1: Voraussetzungen prüfen
# ===========================================================================

step "Voraussetzungen prüfen"

if [[ $EUID -ne 0 ]]; then
  die "Muss als root auf dem Proxmox-VE-Host laufen (z. B. per sudo)."
fi
command -v qm >/dev/null 2>&1 || die "qm nicht gefunden – bitte auf dem Proxmox-VE-Host ausführen."
command -v pvesm >/dev/null 2>&1 || die "pvesm nicht gefunden – bitte auf dem Proxmox-VE-Host ausführen."
command -v curl >/dev/null 2>&1 || die "curl fehlt auf dem Host."
command -v base64 >/dev/null 2>&1 || die "base64 fehlt auf dem Host."

if ! ip link show "$VM_BRIDGE" >/dev/null 2>&1; then
  die "Bridge '${VM_BRIDGE}' existiert nicht (vorhanden: $(ip -o link show 2>/dev/null | awk -F': ' '{print $2}' | grep -E '^vmbr|^en|^eth' | tr '\n' ' '))."
fi
ok "Proxmox-Host, root-Rechte und Bridge '${VM_BRIDGE}'"

# ===========================================================================
# Schritt 2: Version & Release-Asset ermitteln
# ===========================================================================

step "Release-Version ermitteln"

resolve_release
ok "Version: ${APP_VERSION_TAG} (Asset: ${TARBALL_NAME})"

# ===========================================================================
# Schritt 3: Storage & Speicherplatz prüfen
# ===========================================================================

step "Storage prüfen"

if [[ -z "$VM_STORAGE" ]]; then
  VM_STORAGE=$(find_images_storage || true)
  if [[ -z "$VM_STORAGE" ]]; then
    die "Kein aktives Storage mit genug Platz für ${VM_DISK} GB und Content 'images' gefunden (mit --storage/--disk anpassen)."
  fi
else
  if ! pvesm status --content images 2>/dev/null | awk -v s="$VM_STORAGE" 'NR>1 && $1==s && $3=="active" {found=1} END {exit !found}'; then
    die "Storage '${VM_STORAGE}' ist nicht aktiv oder unterstützt kein Content 'images'."
  fi
  avail_kib=$(storage_available_kib "$VM_STORAGE")
  required_kib=$(( VM_DISK * 1024 * 1024 ))
  if ! [[ "$avail_kib" =~ ^[0-9]+$ ]] || (( avail_kib < required_kib )); then
    die "Zu wenig Platz auf '${VM_STORAGE}': benötigt ${VM_DISK} GB, verfügbar $(( ${avail_kib:-0} / 1024 / 1024 )) GB."
  fi
fi
ok "Storage: ${VM_STORAGE} ($(( $(storage_available_kib "$VM_STORAGE") / 1024 / 1024 )) GB verfügbar)"

if ! SNIPPET_STORAGE=$(find_snippets_storage); then
  # Kein Snippets-Content aktiv: auf 'local' (Dir-Storage) nachrüsten
  local_dir=$(storage_path local)
  if [[ -n "$local_dir" && -d "$local_dir" ]]; then
    log_warn "Kein Storage mit Content 'snippets' – aktiviere 'snippets' auf 'local' ..."
    cur_content=$(awk '
      $1=="dir:" && $2=="local" { found=1; next }
      found && $1=="content" { print $2; exit }
      found && /^[a-z]+:/ { exit }
    ' /etc/pve/storage.cfg 2>/dev/null || true)
    cur_content="${cur_content:-images,rootdir,iso,vztmpl,backup}"
    pvesm set local --content "${cur_content},snippets" >/dev/null 2>&1 || die "Konnte 'snippets' nicht auf 'local' aktivieren."
    SNIPPET_STORAGE="local"
  else
    die "Kein Storage mit Content 'snippets' und kein 'local'-Dir-Storage zum Aktivieren."
  fi
fi
ok "Cloud-Init-Snippets: ${SNIPPET_STORAGE}"

# ===========================================================================
# Schritt 4: SSH-Key & VM-ID
# ===========================================================================

step "SSH-Key & VM-ID bestimmen"

resolve_ssh_key
ok "SSH-Key: ${SSH_PUB_KEY:0:32}…"

if [[ -z "$VM_ID" ]]; then
  VM_ID=$(pvesh get /cluster/nextid 2>/dev/null | tr -d '"[:space:]' || true)
  [[ "$VM_ID" =~ ^[0-9]+$ ]] || die "Nächste freie VM-ID nicht ermittelbar – mit --id angeben."
fi

if [[ -f "/etc/pve/qemu-server/${VM_ID}.conf" || -f "/etc/pve/lxc/${VM_ID}.conf" ]] \
   || qm list 2>/dev/null | awk 'NR>1 {print $1}' | grep -qx "$VM_ID" \
   || { command -v pct >/dev/null 2>&1 && pct list 2>/dev/null | awk 'NR>1 {print $1}' | grep -qx "$VM_ID"; }; then
  die "VM-ID ${VM_ID} ist bereits belegt. Andere ID mit --id wählen."
fi
ok "VM-ID: ${VM_ID} (Name: ${VM_HOSTNAME})"

# ===========================================================================
# Schritt 5: Cloud-Init User-Data erzeugen
# ===========================================================================

step "Cloud-Init User-Data erzeugen"

# --- Gast-Skript: eigentliche Installation in der VM ----------------------
GUEST_INSTALL_SCRIPT=$(cat <<'GUEST_INSTALL_EOF'
#!/bin/bash
# Wird von Cloud-Init in der VM als root ausgeführt.
set -Eeuo pipefail

LOG=/var/log/haustechnik-install.log
STATUS=/etc/haustechnik/install-status
mkdir -p /etc/haustechnik
exec > >(tee -a "$LOG") 2>&1

say() { printf '\n=== %s ===\n' "$*"; }

on_err() {
  local rc=$?
  printf 'failed: %s (Zeile %s, Exit %s)\n' "$1" "$2" "$rc" > "$STATUS" 2>/dev/null || true
  printf 'FEHLER (Exit %s) in Zeile %s: %s\n' "$rc" "$2" "$1" >&2
}
trap 'on_err "$BASH_COMMAND" "$LINENO"' ERR

# shellcheck disable=SC1091
. /etc/haustechnik/install.conf

say "Start $(date -Is) – OpenGewerk Haustechnik ${APP_VERSION_NUM}"

# 1) Data-Disk formatieren und als /var/lib/docker einhängen
#    (Disk-Namen sda/sdb sind bei virtio-scsi nicht garantiert in Reihenfolge,
#     deshalb über die nicht gemountete, leere Disk suchen – niemals die Root-Disk!)
say "Data-Disk vorbereiten"
DATA_DEV=""
root_src=$(findmnt -n -o SOURCE /)
root_disk=$(lsblk -no PKNAME "$root_src" 2>/dev/null | head -n 1 || true)
for name in $(lsblk -dn -o NAME,TYPE 2>/dev/null | awk '$2=="disk"{print $1}'); do
  [ "$name" = "$root_disk" ] && continue
  dev="/dev/$name"
  label=$(blkid -o value -s LABEL "$dev" 2>/dev/null || true)
  fs=$(blkid -o value -s TYPE "$dev" 2>/dev/null || true)
  lines=$(lsblk -n -o NAME "$dev" 2>/dev/null | wc -l)
  if [ "$label" = "haustechnik-data" ] || { [ "$lines" -le 1 ] && [ -z "$fs" ]; }; then
    DATA_DEV="$dev"
    break
  fi
done
if [ -z "$DATA_DEV" ]; then echo "Keine leere Data-Disk gefunden (Root: /dev/${root_disk:-?})" >&2; exit 1; fi
if [ "$(blkid -o value -s LABEL "$DATA_DEV" 2>/dev/null || true)" != "haustechnik-data" ]; then
  mkfs.ext4 -F -L haustechnik-data "$DATA_DEV"
fi
mkdir -p /var/lib/docker
mountpoint -q /var/lib/docker || mount "$DATA_DEV" /var/lib/docker
if ! grep -q "[[:space:]]/var/lib/docker[[:space:]]" /etc/fstab; then
  echo "LABEL=haustechnik-data /var/lib/docker ext4 defaults 0 2" >> /etc/fstab
fi
df -h /var/lib/docker

# 2) Docker Engine + Compose Plugin (offizielles Docker-Repo, >= 28.3.3)
say "Docker Engine installieren"
install -m 0755 -d /etc/apt/keyrings
curl -fsSL --retry 3 https://download.docker.com/linux/debian/gpg -o /etc/apt/keyrings/docker.asc
chmod a+r /etc/apt/keyrings/docker.asc
# shellcheck disable=SC1091
. /etc/os-release
arch=$(dpkg --print-architecture)
echo "deb [arch=$arch signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/debian ${VERSION_CODENAME} stable" > /etc/apt/sources.list.d/docker.list
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin

# containerd legt seine Image-Blobs unter /var/lib/containerd ab – das gehört
# auf die Data-Disk, sonst läuft die 3-GB-System-Disk voll.
say "containerd-Datenverzeichnis auf Data-Disk umstellen"
systemctl stop docker containerd 2>/dev/null || true
mkdir -p /etc/containerd /var/lib/docker/containerd
containerd config default > /etc/containerd/config.toml
sed -i "s|^root = .*|root = '/var/lib/docker/containerd'|" /etc/containerd/config.toml
grep -q "^root = '/var/lib/docker/containerd'" /etc/containerd/config.toml \
  || echo "root = '/var/lib/docker/containerd'" >> /etc/containerd/config.toml
systemctl start containerd
systemctl start docker
systemctl enable docker
usermod -aG docker debian 2>/dev/null || true
rm -rf /var/lib/containerd/* 2>/dev/null || true
docker version --format 'Docker Server: {{.Server.Version}}'
df -h / /var/lib/docker

# 3) Release-Paket laden + Prüfsumme verifizieren
say "OpenGewerk Haustechnik ${APP_VERSION_NUM} herunterladen"
cd /opt
rm -f "/tmp/${TARBALL_NAME}"
curl -fsSL --retry 3 --retry-delay 3 -o "/tmp/${TARBALL_NAME}" "${RELEASE_BASE}/${TARBALL_NAME}"
if [ -n "${SHA_NAME:-}" ]; then
  curl -fsSL --retry 3 --retry-delay 3 -o "/tmp/${SHA_NAME}" "${RELEASE_BASE}/${SHA_NAME}"
  (cd /tmp && sha256sum -c "${SHA_NAME}")
fi
rm -rf /opt/opengewerk-haustechnik
tar --no-same-owner -xzf "/tmp/${TARBALL_NAME}" -C /opt
rm -f "/tmp/${TARBALL_NAME}"
if [ -n "${SHA_NAME:-}" ]; then rm -f "/tmp/${SHA_NAME}"; fi
if [ ! -f /opt/opengewerk-haustechnik/docker/start.sh ]; then
  echo "start.sh fehlt im Release-Paket" >&2
  exit 1
fi

# 4) VM-IP / Origin ermitteln
say "VM-Adresse ermitteln"
IP=""
for _ in $(seq 1 60); do
  IP=$(hostname -I 2>/dev/null | tr ' ' '\n' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | grep -v '^127\.' | head -n 1 || true)
  [ -n "$IP" ] && break
  sleep 2
done
if [ -z "$IP" ]; then echo "Keine IPv4-Adresse gefunden" >&2; exit 1; fi
ORIGIN="https://${IP}"
echo "VM-IP: ${IP} -> Origin: ${ORIGIN}"

# 5) TLS-Zertifikat (selbstsigniert, SAN=IP) + nginx Reverse Proxy
say "TLS-Zertifikat und nginx Reverse Proxy einrichten"
mkdir -p /etc/ssl/opengewerk-haustechnik
if [ ! -f /etc/ssl/opengewerk-haustechnik/haustechnik.crt ]; then
  openssl req -x509 -nodes -newkey rsa:2048 -days 3650 \
    -keyout /etc/ssl/opengewerk-haustechnik/haustechnik.key \
    -out /etc/ssl/opengewerk-haustechnik/haustechnik.crt \
    -subj "/CN=${IP}" -addext "subjectAltName=IP:${IP}" 2>/dev/null \
  || openssl req -x509 -nodes -newkey rsa:2048 -days 3650 \
    -keyout /etc/ssl/opengewerk-haustechnik/haustechnik.key \
    -out /etc/ssl/opengewerk-haustechnik/haustechnik.crt \
    -subj "/CN=${IP}"
  chmod 600 /etc/ssl/opengewerk-haustechnik/haustechnik.key
fi
cat > /etc/nginx/conf.d/opengewerk-haustechnik.conf <<'NGINX'
server {
    listen 80 default_server;
    server_name _;
    return 301 https://$host$request_uri;
}

server {
    listen 443 ssl default_server;
    server_name _;

    ssl_certificate     /etc/ssl/opengewerk-haustechnik/haustechnik.crt;
    ssl_certificate_key /etc/ssl/opengewerk-haustechnik/haustechnik.key;

    client_max_body_size 2m;
    proxy_http_version 1.1;
    proxy_set_header Host $host;
    proxy_set_header X-Forwarded-Proto $scheme;
    proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
    proxy_read_timeout 600s;
    proxy_send_timeout 600s;

    location / {
        proxy_pass http://127.0.0.1:23800;
    }
    location /files/ {
        client_max_body_size 50m;
        proxy_pass http://127.0.0.1:23800;
    }
    location = /sync {
        client_max_body_size 50m;
        proxy_pass http://127.0.0.1:23800;
    }
    location /imports/ {
        client_max_body_size 50m;
        proxy_pass http://127.0.0.1:23800;
    }
    location /fault-reports/photos/ {
        client_max_body_size 50m;
        proxy_pass http://127.0.0.1:23800;
    }
    location /qualifications/certificates/ {
        client_max_body_size 50m;
        proxy_pass http://127.0.0.1:23800;
    }
    location ~ ^/fault-reports/by-label/[^/]+/photo/ {
        client_max_body_size 12m;
        proxy_pass http://127.0.0.1:23800;
    }
}
NGINX
rm -f /etc/nginx/sites-enabled/default
nginx -t
systemctl enable --now nginx
systemctl reload nginx 2>/dev/null || systemctl restart nginx

# 6) App starten (setup.sh erzeugt .env, Secrets und TRUSTED_ORIGINS)
say "OpenGewerk Haustechnik starten"
cd /opt/opengewerk-haustechnik
HAUSTECHNIK_ADDRESS="$ORIGIN" sh docker/start.sh

# 7) Setup-Code für die Ersteinrichtung merken
SETUP_CODE=$(sed -n 's/^SETUP_CODE=//p' docker/.env | head -n 1 | tr -d '\r')
if [ -z "$SETUP_CODE" ]; then echo "SETUP_CODE fehlt in docker/.env" >&2; exit 1; fi
printf '%s\n' "$SETUP_CODE" > /etc/haustechnik/setup-code
chmod 600 /etc/haustechnik/setup-code

# 8) IP-Wechsel-Service aktivieren
systemctl daemon-reload
systemctl enable haustechnik-sync-address.service

printf 'ok %s\n' "$(date -Is)" > "$STATUS"
say "Installation abgeschlossen"
GUEST_INSTALL_EOF
)

# --- Gast-Skript: hält TRUSTED_ORIGINS bei DHCP-IP-Wechsel aktuell ---------
GUEST_SYNC_SCRIPT=$(cat <<'GUEST_SYNC_EOF'
#!/bin/bash
# Hält TRUSTED_ORIGINS in docker/.env auf der aktuellen IPv4-Adresse der VM.
set -euo pipefail
ENV_FILE=/opt/opengewerk-haustechnik/docker/.env
[ -f "$ENV_FILE" ] || exit 0
IP=$(hostname -I 2>/dev/null | tr ' ' '\n' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | grep -v '^127\.' | head -n 1 || true)
[ -n "$IP" ] || exit 0
ORIGIN="https://${IP}"
CURRENT=$(sed -n 's/^TRUSTED_ORIGINS=//p' "$ENV_FILE" | head -n 1 | tr -d '\r')
# Aktuelle IP schon in der Liste (auch neben eigenen Domain-Origins)? nichts tun
if printf '%s' "$CURRENT" | tr ',' '\n' | grep -qx "$ORIGIN"; then exit 0; fi
# Erste IPv4-Origin ersetzen, weitere Origins (z. B. Domain) erhalten
NEW_LIST=""
REPLACED=0
IFS=',' read -r -a PARTS <<< "$CURRENT"
for part in "${PARTS[@]}"; do
  if [ "$REPLACED" -eq 0 ] && printf '%s' "$part" | grep -Eq '^https://[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+(:[0-9]+)?$'; then
    NEW_LIST="${NEW_LIST:+${NEW_LIST},}${ORIGIN}"
    REPLACED=1
  elif [ -n "$part" ]; then
    NEW_LIST="${NEW_LIST:+${NEW_LIST},}${part}"
  fi
done
if [ "$REPLACED" -eq 0 ]; then
  NEW_LIST="${NEW_LIST:+${NEW_LIST},}${ORIGIN}"
fi
echo "TRUSTED_ORIGINS: '${CURRENT}' -> '${NEW_LIST}'"
sed -i "s|^TRUSTED_ORIGINS=.*|TRUSTED_ORIGINS=${NEW_LIST}|" "$ENV_FILE"
# Zertifikat mit neuer IP neu erzeugen und nginx neu laden
openssl req -x509 -nodes -newkey rsa:2048 -days 3650 \
  -keyout /etc/ssl/opengewerk-haustechnik/haustechnik.key \
  -out /etc/ssl/opengewerk-haustechnik/haustechnik.crt \
  -subj "/CN=${IP}" -addext "subjectAltName=IP:${IP}" >/dev/null 2>&1 || true
chmod 600 /etc/ssl/opengewerk-haustechnik/haustechnik.key 2>/dev/null || true
systemctl reload nginx 2>/dev/null || true
for _ in $(seq 1 30); do
  docker info >/dev/null 2>&1 && break
  sleep 2
done
cd /opt/opengewerk-haustechnik
docker compose -f docker/compose.yaml up -d app
GUEST_SYNC_EOF
)

# --- Gast: systemd-Unit ----------------------------------------------------
GUEST_SYNC_UNIT=$(cat <<'GUEST_UNIT_EOF'
[Unit]
Description=OpenGewerk Haustechnik - TRUSTED_ORIGINS an aktuelle VM-IP anpassen
Wants=network-online.target docker.service
After=network-online.target docker.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/haustechnik-sync-address.sh
TimeoutStartSec=240

[Install]
WantedBy=multi-user.target
GUEST_UNIT_EOF
)

GUEST_INSTALL_B64=$(printf '%s' "$GUEST_INSTALL_SCRIPT" | base64 -w0)
GUEST_SYNC_B64=$(printf '%s' "$GUEST_SYNC_SCRIPT" | base64 -w0)
GUEST_UNIT_B64=$(printf '%s' "$GUEST_SYNC_UNIT" | base64 -w0)

SNIPPET_DIR="$(storage_path "$SNIPPET_STORAGE")/snippets"
mkdir -p "$SNIPPET_DIR"
USER_DATA_FILE="${SNIPPET_DIR}/${APP_SLUG}-${VM_ID}.yaml"
SNIPPET_CUSTOM="user=${SNIPPET_STORAGE}:snippets/$(basename "$USER_DATA_FILE")"

if [[ -n "$STATIC_IP" ]]; then
  IPCONFIG="ip=${STATIC_IP},gw=${STATIC_GW}"
else
  IPCONFIG="ip=dhcp"
fi

cat > "$USER_DATA_FILE" <<EOF
#cloud-config
hostname: ${VM_HOSTNAME}
manage_etc_hosts: true

users:
  - name: debian
    gecos: Debian
    groups: [adm, sudo]
    shell: /bin/bash
    sudo: ALL=(ALL) NOPASSWD:ALL
    lock_passwd: true
    ssh_authorized_keys:
      - ${SSH_PUB_KEY}

package_update: true
packages:
  - ca-certificates
  - curl
  - gnupg
  - openssl
  - qemu-guest-agent
  - cloud-guest-utils
  - e2fsprogs
  - nginx-light

write_files:
  - path: /usr/local/sbin/haustechnik-install.sh
    owner: root:root
    permissions: '0755'
    encoding: b64
    content: ${GUEST_INSTALL_B64}
  - path: /usr/local/sbin/haustechnik-sync-address.sh
    owner: root:root
    permissions: '0755'
    encoding: b64
    content: ${GUEST_SYNC_B64}
  - path: /etc/systemd/system/haustechnik-sync-address.service
    owner: root:root
    permissions: '0644'
    encoding: b64
    content: ${GUEST_UNIT_B64}
  - path: /etc/haustechnik/install.conf
    owner: root:root
    permissions: '0644'
    content: |
      APP_VERSION_TAG="${APP_VERSION_TAG}"
      APP_VERSION_NUM="${APP_VERSION_NUM}"
      APP_REPO="${APP_REPO}"
      APP_PORT="${APP_PORT}"
      RELEASE_BASE="${RELEASE_BASE}"
      TARBALL_NAME="${TARBALL_NAME}"
      SHA_NAME="${SHA_NAME}"

runcmd:
  - systemctl enable --now qemu-guest-agent
  - /usr/local/sbin/haustechnik-install.sh
EOF
chmod 0644 "$USER_DATA_FILE"

ok "User-Data: ${USER_DATA_FILE}"
ok "Cloud-Init: ${SNIPPET_CUSTOM}"

# ===========================================================================
# Schritt 6: Cloud-Image
# ===========================================================================

step "Cloud-Image prüfen"

IMAGE_PATH="${IMAGE_DIR}/${CLOUD_IMAGE}"
ensure_cloud_image "$IMAGE_PATH"
ok "Cloud-Image: ${IMAGE_PATH}"

# ===========================================================================
# Schritt 7: VM erstellen & starten
# ===========================================================================

step "VM ${VM_ID} erstellen & starten"

VM_DESC="${APP_NAME} (${APP_VERSION_TAG}) - automatisch installiert am $(date +%Y-%m-%d) mit HausTechnikServer-Installer"

qm create "$VM_ID" \
  --name "$VM_HOSTNAME" \
  --memory "$VM_MEMORY" \
  --cores "$VM_CORES" \
  --net0 "virtio,bridge=${VM_BRIDGE}" \
  --scsihw virtio-scsi-pci \
  --cpu x86-64-v2-AES \
  --ide2 "${VM_STORAGE}:cloudinit" \
  --boot order=scsi0 \
  --ostype l26 \
  --agent enabled=1 \
  --onboot 1 \
  --ciuser debian \
  --nameserver "1.1.1.1 9.9.9.9" \
  --searchdomain local \
  --ipconfig0 "$IPCONFIG" \
  --description "$VM_DESC" >/dev/null
VM_CREATED=1
ok "VM angelegt (${VM_CORES} vCPU, ${VM_MEMORY} MB RAM, ${VM_DISK} GB Data-Disk + 3 GB System)"

log_info "Importiere Cloud-Image als Boot-Disk ..."
IMPORT_OUTPUT=$(qm importdisk "$VM_ID" "$IMAGE_PATH" "$VM_STORAGE" 2>&1) || {
  printf '%s\n' "$IMPORT_OUTPUT" >&2
  die "qm importdisk fehlgeschlagen."
}
# PVE 9: "unused0: successfully imported disk 'local-lvm:vm-117-disk-0'"
# PVE 8: "Successfully imported disk as 'unused0:local-lvm:vm-117-disk-0'"
IMPORTED_VOL=$(printf '%s\n' "$IMPORT_OUTPUT" | sed -n "s/.*successfully imported disk '\([^']*\)'.*/\1/p" | head -n 1 || true)
if [[ -z "$IMPORTED_VOL" ]]; then
  IMPORTED_VOL=$(printf '%s\n' "$IMPORT_OUTPUT" | grep -oE "unused[0-9]+:[^ ']+" | head -n 1 | sed 's/^unused[0-9]*://' || true)
fi
if [[ -z "$IMPORTED_VOL" ]]; then
  IMPORTED_VOL=$(printf '%s\n' "$IMPORT_OUTPUT" | grep -oE "vm-${VM_ID}-disk-[0-9]+(\.qcow2)?" | head -n 1 || true)
  [[ -n "$IMPORTED_VOL" ]] && IMPORTED_VOL="${VM_STORAGE}:${IMPORTED_VOL}"
fi
if [[ -z "$IMPORTED_VOL" ]]; then
  printf '%s\n' "$IMPORT_OUTPUT" >&2
  die "Importierte Disk-ID nicht ermittelbar."
fi
qm set "$VM_ID" --scsi0 "$IMPORTED_VOL" >/dev/null
ok "Boot-Disk importiert: ${IMPORTED_VOL}"

log_info "Füge Data-Disk (${VM_DISK} GB, /var/lib/docker) hinzu ..."
if ! SCSI1_OUT=$(qm set "$VM_ID" --scsi1 "${VM_STORAGE}:${VM_DISK}" 2>&1); then
  printf '%s\n' "$SCSI1_OUT" >&2
  die "Data-Disk konnte nicht angelegt werden."
fi
ok "System-Disk: 3 GB (Cloud-Image) · Data-Disk: ${VM_DISK} GB"

qm set "$VM_ID" --cicustom "$SNIPPET_CUSTOM" >/dev/null
ok "Cloud-Init User-Data zugewiesen"

VM_MAC=$(qm config "$VM_ID" 2>/dev/null | sed -n 's/^net0:.*virtio=\([0-9A-Fa-f:]*\).*/\1/p' | head -n 1 || true)

qm start "$VM_ID" >/dev/null
ok "VM gestartet"

# ===========================================================================
# Schritt 8: Installation abwarten (Health-Check)
# ===========================================================================

step "Installation abwarten (Health-Check)"

log_info "Die VM installiert Docker + App inkl. Image-Downloads – typisch 5–15 Minuten."

start_ts=$(date +%s)
last_print=$start_ts
VM_IP=""

while :; do
  now=$(date +%s)
  elapsed=$(( now - start_ts ))
  if (( elapsed >= WAIT_TIMEOUT )); then
    abort_install "Timeout nach $(( WAIT_TIMEOUT / 60 )) Minuten – Installation nicht rechtzeitig fertig."
  fi

  sleep 10
  now=$(date +%s)
  elapsed=$(( now - start_ts ))

  state=$(qm status "$VM_ID" 2>/dev/null | awk '{print $2}' || true)
  if [[ "$state" != "running" ]]; then
    abort_install "VM ${VM_ID} läuft nicht mehr (Status: ${state:-unbekannt})."
  fi

  if [[ -z "$VM_IP" ]]; then
    VM_IP=$(get_vm_ip)
  fi

  status=""
  http_code="000"
  if [[ -n "$VM_IP" ]]; then
    status=$(guest_read_file /etc/haustechnik/install-status | head -n 1 | tr -d '\r' || true)
    if [[ "$status" == failed:* ]]; then
      abort_install "Installation in der VM fehlgeschlagen: ${status#failed: }"
    fi
    http_code=$(curl -sk -o /dev/null -w '%{http_code}' --max-time 5 "https://${VM_IP}/health" 2>/dev/null || true)
    [[ "$http_code" =~ ^[0-9]{3}$ ]] || http_code="000"
    if [[ "$status" == ok* && "$http_code" == "200" ]]; then
      break
    fi
  fi

  if (( now - last_print >= 30 )); then
    last_print=$now
    if [[ -n "$VM_IP" ]]; then
      printf '  %s⏳ %02d:%02d%s  VM-IP: %s  Health: %s  %s\n' \
        "$DIM" "$((elapsed/60))" "$((elapsed%60))" "$NC" "$VM_IP" "$http_code" "${status:-wartet auf Cloud-Init…}"
    else
      printf '  %s⏳ %02d:%02d%s  warte auf VM-Netzwerk/Cloud-Init…\n' \
        "$DIM" "$((elapsed/60))" "$((elapsed%60))" "$NC"
    fi
  fi
done

INSTALL_SUCCESS=1
DURATION=$(( $(date +%s) - start_ts ))
ok "Health-Check 200 unter https://${VM_IP}/health (nach $((DURATION/60))m $((DURATION%60))s)"

# Einrichtungscode aus der VM holen (für die Zusammenfassung)
SETUP_CODE=""
for _ in 1 2 3 4 5 6; do
  SETUP_CODE=$(guest_read_file /etc/haustechnik/setup-code | tr -d '\r\n' || true)
  [[ -n "$SETUP_CODE" ]] && break
  sleep 2
done
if [[ -z "$SETUP_CODE" ]]; then
  SETUP_CODE=$(guest_sh "sed -n 's/^SETUP_CODE=//p' /opt/opengewerk-haustechnik/docker/.env | head -n 1" | tr -d '\r\n' || true)
fi

# ===========================================================================
# Zusammenfassung
# ===========================================================================

IP_MODE="DHCP"
[[ -n "$STATIC_IP" ]] && IP_MODE="statisch"

printf '\n'
printf '%s════════════════════════════════════════════════════════════════%s\n' "$GREEN" "$NC"
printf '  %s✅ %s – Installation erfolgreich%s\n' "$BOLD" "$APP_NAME" "$NC"
printf '%s════════════════════════════════════════════════════════════════%s\n' "$GREEN" "$NC"
printf '  VM-ID:             %s\n' "$VM_ID"
printf '  Name:              %s\n' "$VM_HOSTNAME"
printf '  IP:                %s (%s)\n' "$VM_IP" "$IP_MODE"
printf '  URL:               %shttps://%s%s (selbstsigniertes TLS-Zertifikat)\n' "$BOLD" "$VM_IP" "$NC"
if [[ -n "$SETUP_CODE" ]]; then
  printf '  Einrichtungscode:  %s%s%s\n' "$BOLD$GREEN" "$SETUP_CODE" "$NC"
else
  printf '  Einrichtungscode:  siehe docker/.env in der VM (SETUP_CODE)\n'
fi
printf '  Version:           %s\n' "$APP_VERSION_TAG"
printf '  SSH:               ssh debian@%s\n' "$VM_IP"
printf '  Logs:              ssh debian@%s '\''sudo cat /var/log/haustechnik-install.log'\''\n' "$VM_IP"
printf '  Storage:           %s\n' "$VM_STORAGE"
printf '  Ressourcen:        %s vCPU · %s MB RAM · %s GB Data-Disk + 3 GB System\n' "$VM_CORES" "$VM_MEMORY" "$VM_DISK"
printf '  Dauer:             %dm %02ds\n' "$((DURATION/60))" "$((DURATION%60))"
printf '  Snippet:           %s\n' "$USER_DATA_FILE"
printf '%s────────────────────────────────────────────────────────────────%s\n' "$DIM" "$NC"
printf '  Nächste Schritte:\n'
printf '  1. %s im Browser öffnen: https://%s\n' "$APP_NAME" "$VM_IP"
printf '  2. Einrichtungscode eingeben (%s)\n' "${SETUP_CODE:-in docker/.env}"
printf '  3. Betreiber, erstes Konto und zweiten Faktor anlegen\n'
printf '     (Zertifikatswarnung bei selbstsigniertem Zertifikat einmal bestätigen)\n'
printf '\n'
if [[ -z "$STATIC_IP" ]]; then
  printf '  %sHinweis:%s Die VM nutzt DHCP. Ändert sich die IP, passt der Service\n' "$YELLOW" "$NC"
  printf '  haustechnik-sync-address.service TRUSTED_ORIGINS + Zertifikat beim nächsten Boot an.\n'
  printf '  Für Produktion: --ip <CIDR> --gw <GW> (statische IP) oder Domain + TLS-Proxy.\n'
else
  printf '  %sHinweis:%s Für Produktion einen Reverse Proxy mit TLS und Domain davor setzen\n' "$YELLOW" "$NC"
  printf '  (Vorlagen im App-Repo unter docker/proxy/). TRUSTED_ORIGINS in docker/.env ergänzen.\n'
fi
printf '\n'
printf '  Deinstallation:\n'
printf '    qm stop %s && qm destroy %s --purge\n' "$VM_ID" "$VM_ID"
printf '    rm -f %s\n' "$USER_DATA_FILE"
printf '%s════════════════════════════════════════════════════════════════%s\n' "$GREEN" "$NC"
printf '\n'
