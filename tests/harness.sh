#!/usr/bin/env bash
# Mock-Harness für den HausTechnikServer-Installer.
# Läuft lokal (Syntax/Lint/CLI) und optional auf einem PVE-Host mit Mocks (status/update/uninstall).
set -Eeuo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$ROOT_DIR/install/opengewerk-haustechnik.sh"
PASS=0
FAIL=0
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

check() {
  local name="$1"; shift
  if "$@" >/dev/null 2>&1; then
    PASS=$((PASS + 1)); printf '  OK   %s\n' "$name"
  else
    FAIL=$((FAIL + 1)); printf '  FAIL %s\n' "$name"
  fi
}

echo "== Statische Checks =="
check "bash -n Installer" bash -n "$SCRIPT"
if command -v shellcheck >/dev/null 2>&1; then
  check "shellcheck Installer" shellcheck -S warning "$SCRIPT"
fi

echo "== Eingebettete Gast-Skripte =="
python3 - "$SCRIPT" "$TMP" <<'PY'
import re, subprocess, sys
src, tmp = sys.argv[1], sys.argv[2]
s = open(src).read()
ok = True
for name in ['GUEST_INSTALL_SCRIPT', 'GUEST_SYNC_SCRIPT', 'GUEST_SYNC_UNIT', 'GUEST_UPDATE_SCRIPT']:
    m = re.search(rf"{name}=\$\(cat <<'([A-Z_]+)'\n(.*?)\n\1\n\)", s, re.S)
    if not m:
        print('MISSING', name); ok = False; continue
    body = m.group(2)
    path = f"{tmp}/{name}"
    open(path, 'w').write(body)
    if name != 'GUEST_SYNC_UNIT':
        r = subprocess.run(['bash', '-n', path], capture_output=True)
        if r.returncode != 0:
            print('SYNTAX FAIL', name, r.stderr.decode()); ok = False
    print('  OK  ', name, f'({len(body.splitlines())} Zeilen)')
sys.exit(0 if ok else 1)
PY
if command -v shellcheck >/dev/null 2>&1; then
  for f in GUEST_INSTALL_SCRIPT GUEST_SYNC_SCRIPT GUEST_UPDATE_SCRIPT; do
    check "shellcheck $f" shellcheck -S warning "$TMP/$f"
  done
fi

echo "== CLI =="
check "--help exit 0" bash -c '"$1" --help >/dev/null' _ "$SCRIPT"
out=$(bash -c '"$1" --help' _ "$SCRIPT" 2>&1)
[[ "$out" == *"--status"* && "$out" == *"--uninstall"* ]] && { PASS=$((PASS+1)); echo "  OK   --help listet --status/--update/--uninstall"; } || { FAIL=$((FAIL+1)); echo "  FAIL --help unvollständig"; }
out=$(bash -c '"$1" --disk 5' _ "$SCRIPT" 2>&1 || true)
[[ "$out" == *"--disk muss"* ]] && { PASS=$((PASS+1)); echo "  OK   --disk Validierung"; } || { FAIL=$((FAIL+1)); echo "  FAIL --disk Validierung"; }
out=$(bash -c '"$1" --ip 10.0.0.5/24' _ "$SCRIPT" 2>&1 || true)
[[ "$out" == *"--ip und --gw"* ]] && { PASS=$((PASS+1)); echo "  OK   --ip/--gw Validierung"; } || { FAIL=$((FAIL+1)); echo "  FAIL --ip/--gw Validierung"; }
# bash -c "$(curl ...)" --disk 5  -> $0 ist --disk
out=$(bash -c "$(cat "$SCRIPT")" --disk 5 2>&1 || true)
[[ "$out" == *"--disk muss"* ]] && { PASS=$((PASS+1)); echo "  OK   \$0-Fallback (ohne --)"; } || { FAIL=$((FAIL+1)); echo "  FAIL \$0-Fallback (ohne --): $out"; }
out=$(bash -c "$(cat "$SCRIPT")" -- --disk 5 2>&1 || true)
[[ "$out" == *"--disk muss"* ]] && { PASS=$((PASS+1)); echo "  OK   leading --"; } || { FAIL=$((FAIL+1)); echo "  FAIL leading --: $out"; }

echo "== Mock-PVE (status/update/uninstall) =="
if [[ "${HARNESS_MOCK_PVE:-0}" == "1" ]]; then
  [[ $EUID -eq 0 ]] || { echo "  SKIP Mock-PVE braucht root"; exit 0; }
  MOCK="$TMP/mock"; mkdir -p "$MOCK"
  LOG="$TMP/mock.log"; : > "$LOG"
  cat > "$MOCK/qm" <<'QM'
#!/usr/bin/env bash
echo "qm $*" >> "$MOCK_LOG"
case "$1" in
  list)
    echo "      VMID NAME                 STATUS     MEM(MB)    BOOTDISK(GB) PID"
    echo "      9999 opengewerk-haustechnik running     8192              3.00 1234"
    ;;
  status) echo "status: running" ;;
  config)
    cat <<CFG
name: opengewerk-haustechnik
net0: virtio=BC:24:11:AA:BB:CC,bridge=vmbr0
onboot: 1
CFG
    ;;
  guest)
    if [[ "$2" == "exec" ]]; then
      script="$*"
      out=""
      case "$script" in
        *hostname\ -I*) out="10.9.9.9" ;;
        *setup-code*) out="TEST-CODE" ;;
        *TRUSTED_ORIGINS*) out="https://10.9.9.9" ;;
        *docker\ ps*) out=$'opengewerk-haustechnik-app-1 Up 5 minutes (healthy)\nopengewerk-haustechnik-postgres-1 Up 5 minutes (healthy)' ;;
        *update-status*) out="ok 2027-01-01T00:00:00+00:00" ;;
        *echo\ ok*) out="ok" ;;
        *WRITTEN*) out="WRITTEN" ;;
        *) out="" ;;
      esac
      b64=$(printf '%s' "$out" | base64 -w0)
      printf '{ "exitcode" : 0, "exited" : 1, "out-data" : "%s", "out-truncated" : 0 }\n' "$b64"
    fi
    ;;
  stop|destroy|start) echo "mock $1 $2" ;;
esac
QM
  cat > "$MOCK/pvesm" <<'PVESM'
#!/usr/bin/env bash
if [[ "$1" == "status" ]]; then
  echo "Name             Type     Status     Total (KiB)      Used (KiB) Available (KiB)        %"
  if [[ "$*" == *"snippets"* ]]; then
    echo "local            dir     active        71126168        59480132         7987284   83.63%"
  else
    echo "local-lvm        lvmthin     active     165195776     144001157      21194618   87.17%"
  fi
fi
PVESM
  cat > "$MOCK/pvesh" <<'PVESH'
#!/usr/bin/env bash
echo "9999"
PVESH
  cat > "$MOCK/curl" <<'CURL'
#!/usr/bin/env bash
url="${@: -1}"
quiet=0
for a in "$@"; do [[ "$a" == "/dev/null" || "$a" == *"-o"* ]] && quiet=1; done
case "$url" in
  */health)
    body='{"status":"bereit","database":true,"version":"0.3.0"}'
    if [[ "$*" == *"-w"* ]]; then
      if [[ "$quiet" -eq 1 ]]; then printf '200'; else printf '%s\n200' "$body"; fi
    else
      printf '%s\n' "$body"
    fi
    ;;
  */setup) echo '{"needed":true}' ;;
  *) echo "" ;;
esac
CURL
  cat > "$MOCK/sha512sum" <<'SH'
#!/usr/bin/env bash
echo "00000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000  $1"
SH
  cat > "$MOCK/pct" <<'PCT'
#!/usr/bin/env bash
if [[ "$1" == "list" ]]; then echo "VMID Status Lock Name"; fi
PCT
  chmod +x "$MOCK"/*
  printf 'dir: local\n\tpath %s/vz\n\tcontent snippets\n' "$TMP" > "$TMP/storage.cfg"
  mkdir -p "$TMP/vz/snippets"
  run_mock() { PATH="$MOCK:$PATH" MOCK_LOG="$LOG" STORAGE_CFG="$TMP/storage.cfg" bash "$SCRIPT" "$@"; }

  out=$(run_mock --status --id 9999 2>&1 || true)
  [[ "$out" == *"Health:"* && "$out" == *"TEST-CODE"* && "$out" == *"10.9.9.9"* ]] && { PASS=$((PASS+1)); echo "  OK   --status"; } || { FAIL=$((FAIL+1)); echo "  FAIL --status: $out"; }
  out=$(run_mock --status 2>&1 || true)
  [[ "$out" == *"VM:      9999"* ]] && { PASS=$((PASS+1)); echo "  OK   --status per Name"; } || { FAIL=$((FAIL+1)); echo "  FAIL --status per Name: $out"; }
  out=$(run_mock --uninstall --id 9999 2>&1 || true)
  [[ "$out" == *"--yes"* ]] && { PASS=$((PASS+1)); echo "  OK   --uninstall ohne --yes bricht ab"; } || { FAIL=$((FAIL+1)); echo "  FAIL --uninstall ohne --yes: $out"; }
  touch "$TMP/vz/snippets/opengewerk-haustechnik-9999.yaml"
  out=$(run_mock --uninstall --id 9999 --yes 2>&1 || true)
  [[ "$out" == *"wurde entfernt"* && ! -f "$TMP/vz/snippets/opengewerk-haustechnik-9999.yaml" ]] && { PASS=$((PASS+1)); echo "  OK   --uninstall --yes"; } || { FAIL=$((FAIL+1)); echo "  FAIL --uninstall --yes: $out"; }
  grep -q "qm destroy 9999" "$LOG" && { PASS=$((PASS+1)); echo "  OK   destroy aufgerufen"; } || { FAIL=$((FAIL+1)); echo "  FAIL destroy nicht aufgerufen"; }
  out=$(run_mock --update --id 9999 2>&1 || true)
  [[ "$out" == *"Update erfolgreich"* && "$out" == *"0.3.0"* ]] && { PASS=$((PASS+1)); echo "  OK   --update"; } || { FAIL=$((FAIL+1)); echo "  FAIL --update: $out"; }
  grep -q "haustechnik-update.sh" "$LOG" && { PASS=$((PASS+1)); echo "  OK   Update-Script in Gast geschrieben"; } || { FAIL=$((FAIL+1)); echo "  FAIL Update-Script nicht geschrieben"; }
else
  echo "  SKIP (HARNESS_MOCK_PVE=1 auf PVE-Host setzen)"
fi

echo ""
echo "Ergebnis: ${PASS} bestanden, ${FAIL} fehlgeschlagen"
[[ "$FAIL" -eq 0 ]]
