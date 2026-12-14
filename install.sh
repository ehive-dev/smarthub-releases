#!/usr/bin/env bash
set -euo pipefail
umask 022

# BEGIN eHive APT index recovery
# Standalone installer. Only repair confirmed, damaged local APT indexes.
ehive_refresh_indexes() {
  command -v python3 >/dev/null || { echo "APT-Reparatur benötigt Python 3." >&2; return 1; }
  python3 -I -S - <<'PY_APT_INDEX' >&2
import fcntl, lzma, os, subprocess, sys, tempfile
from pathlib import Path

lists = Path("/var/lib/apt/lists")
def stop(message):
    sys.exit("APT-Reparatur abgebrochen: " + message)

def lock_lists():
    # APT uses POSIX record locks. Never delete or replace its lock file.
    fd = os.open(lists / "lock", os.O_RDWR | os.O_NOFOLLOW)
    try:
        fcntl.lockf(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        stop("Paketlisten sind gesperrt.")
    return os.fdopen(fd, "r+")

def corrupt(path):
    try:
        with lzma.open(path) as stream:
            while stream.read(256 * 1024):
                pass
    except (EOFError, lzma.LZMAError):
        return True
    return False

def repair():
    config = subprocess.check_output(["apt-config", "shell", "L", "Dir::State::lists/d"], text=True)
    if config.strip() not in ("L='%s/'" % lists, "L='%s'" % lists) or lists.resolve() != lists:
        stop("abweichendes APT-Verzeichnis.")
    with lock_lists():
        fs = os.statvfs(lists)
        if fs.f_flag & os.ST_RDONLY or fs.f_favail == 0:
            stop("Dateisystem schreibgeschützt oder keine freien Inodes.")
        if fs.f_bavail * fs.f_frsize < 64 * 1024**2:
            stop("weniger als 64 MiB frei.")
        dev = lists.stat().st_dev
        disk = Path("/sys/dev/block/%s:%s" % (os.major(dev), os.minor(dev))).resolve()
        errors = Path("/sys/fs/ext4") / disk.name / "errors_count"
        if errors.exists() and errors.read_text().strip() != "0":
            stop("ext4 meldet Dateisystemfehler.")
        bad = [p for p in lists.iterdir() if p.suffix in (".xz", ".lzma")
               and not p.is_symlink() and p.is_file() and corrupt(p)]
        if not bad:
            stop("keine defekte XZ/LZMA-Paketliste gefunden.")
        backup = Path(tempfile.mkdtemp(prefix="ehive-lists-", dir=lists.parent))
        print("Sichere defekte APT-Listen in", backup, flush=True)
        try:
            for p in bad:
                p.rename(backup / p.name)
        except OSError:
            for old in backup.iterdir():
                old.rename(lists / old.name)
            backup.rmdir()
            raise
    # Release the POSIX lock before APT downloads and verifies new indexes.
    try:
        subprocess.run(["apt-get", "--error-on=any", "update"], check=True, stdin=subprocess.DEVNULL)
    finally:
        with lock_lists():
            complete = True
            for old in backup.iterdir():
                new = lists / old.name
                if not os.path.lexists(new):
                    old.rename(new)
                    complete = False
                elif new.is_file() and not new.is_symlink() and not corrupt(new):
                    old.unlink()
                else:
                    complete = False
            if not any(backup.iterdir()):
                backup.rmdir()
    if not complete:
        stop("Paketlisten konnten nicht vollständig ersetzt werden.")
    print("APT-Paketlisten erfolgreich erneuert und geprüft.")

try:
    repair()
except (OSError, subprocess.CalledProcessError) as error:
    stop(str(error))
PY_APT_INDEX
}

ehive_index_retry=0
ehive_apt_get() {
  local error_log rc
  if [[ " $* " == *" install "* && " $* " != *" --no-remove "* ]]; then set -- --no-remove "$@"; fi
  error_log=$(mktemp /tmp/ehive-apt.XXXXXXXX) || return 1
  # Keep stdout separate and show stderr live, including any dpkg prompts.
  if { apt-get "$@" 2>&1 >&3 | tee "$error_log" >&2; } 3>&1; then
    rc=0
  else
    rc=$?
  fi
  if (( rc == 100 && ehive_index_retry == 0 )) &&
     grep -Eq '^E: lzma_read:.*\((9|10)\)' "$error_log" &&
     ! grep -Eiq 'I/O error|Input/output error|Read-only file system|No space left|Eingabe-/Ausgabefehler|Kein Speicherplatz|schreibgeschützt' "$error_log"; then
    ehive_index_retry=1
    rm -f -- "$error_log"
    echo "APT-Lesefehler. Prüfe komprimierte Paketlisten ..." >&2
    ehive_refresh_indexes || return "$rc"
    # The strict refresh already completed an update. Retry other operations once.
    if [[ " $* " == *" update "* ]]; then return 0; fi
    apt-get "$@"
  else
    rm -f -- "$error_log"
    return "$rc"
  fi
}
# END eHive APT index recovery


# smartHub Installer/Updater (DietPi / arm64)
#
# Usage:
#   curl -fsSL https://raw.githubusercontent.com/ehive-dev/smarthub-releases/main/install.sh | sudo bash -s -- [--pre|--stable] [--tag vX.Y.Z] [--repo owner/repo]
#   sudo bash install.sh --pre | --stable | --tag vX.Y.Z | --repo owner/repo
#
# Standard:
#   - APP_NAME="smarthub"
#   - Service: smarthub.service
#   - Port: 3002
#   - Health-Endpoint: /healthz

APP_NAME="smarthub"
UNIT="${APP_NAME}.service"
UNIT_BASE="${APP_NAME}"
UPDATER_UNIT="${UPDATER_UNIT:-smarthub-updater.service}"

# Optional:
#   REPO=ehive-dev/smarthub-releases
#   DPKG_PKG=smarthub
#   PORT=3002
#   HEALTH_PATH=/healthz

REPO="${REPO:-ehive-dev/smarthub-releases}"
CHANNEL="stable"               # stable | pre
TAG="${TAG:-}"
ARCH_REQ="arm64"
DPKG_PKG="${DPKG_PKG:-$APP_NAME}"

# ---------- Helpers: Logging ----------
info(){ printf '\033[1;34m[i]\033[0m %s\n' "$*"; }
ok(){   printf '\033[1;32m[✓]\033[0m %s\n' "$*"; }
warn(){ printf '\033[1;33m[!]\033[0m %s\n' "$*"; }
err(){  printf '\033[1;31m[✗]\033[0m %s\n' "$*" >&2; }

# ---------- Helpers: Basic requirements ----------
need_root(){
  if [[ ${EUID:-$(id -u)} -ne 0 ]]; then
    err "Bitte als root ausführen (sudo)."
    exit 1
  fi
}

need_tools(){
  command -v curl >/dev/null || { ehive_apt_get update -y; ehive_apt_get install -y curl; }
  command -v jq   >/dev/null || { ehive_apt_get update -y; ehive_apt_get install -y jq; }
  command -v ss   >/dev/null 2>&1 || true
  command -v systemctl >/dev/null || { err "systemd/systemctl erforderlich."; exit 1; }
}

unit_exists(){
  systemctl list-unit-files "$1" >/dev/null 2>&1 || systemctl status "$1" >/dev/null 2>&1
}

install_recovery_dropins(){
  # Update archives contain administrator settings and root-only API tokens.
  local backup_dir="/var/lib/smarthub/self-backups/smarthub"
  install -d -m 700 "$backup_dir" /var/lib/smarthub/system-backups
  find "$backup_dir" -maxdepth 1 -type f -name 'smarthub-backup-*.tar.gz' -exec chmod 600 {} +
  install -d -m 755 "/etc/systemd/system/${UNIT}.d"
  {
    printf '%s\n' '[Service]'
    if [[ -x /usr/lib/ehive/node24/bin/node && -f /opt/smarthub/bin/smarthub.bundle.js ]]; then
      printf '%s\n' 'EnvironmentFile=-/etc/default/smarthub' 'WorkingDirectory=/opt/smarthub' \
        'ExecStart=' 'ExecStart=/usr/lib/ehive/node24/bin/node /opt/smarthub/bin/smarthub.bundle.js'
    fi
    printf '%s\n' 'KillMode=control-group' 'TimeoutStopSec=8s' "StateDirectory=${UNIT_BASE}" "LogsDirectory=${UNIT_BASE}"
  } > "/etc/systemd/system/${UNIT}.d/20-smarthub-recovery.conf"

  install -d -m 755 "/etc/systemd/system/${UPDATER_UNIT}.d"
  {
    printf '%s\n' '[Service]' 'Environment=SMU_HOST=127.0.0.1' \
      'Environment=SMU_AUTH_TOKEN_FILE=/var/lib/smarthub/updater-api-token'
    if [[ -x /usr/lib/ehive/node24/bin/node && -f /opt/smarthub/updater-app/app.bundle.js ]]; then
      printf '%s\n' 'WorkingDirectory=/opt/smarthub/updater-app' \
        'ExecStart=' 'ExecStart=/usr/lib/ehive/node24/bin/node /opt/smarthub/updater-app/app.bundle.js'
    fi
    printf '%s\n' 'KillMode=control-group' 'TimeoutStopSec=8s'
  } > "/etc/systemd/system/${UPDATER_UNIT}.d/20-smarthub-rescue-listen.conf"
}

restart_rescue_services(){
  systemctl daemon-reload || true
  systemctl reset-failed "$UNIT" 2>/dev/null || true
  systemctl restart "$UNIT" 2>/dev/null || true

  if unit_exists "$UPDATER_UNIT"; then
    systemctl reset-failed "$UPDATER_UNIT" 2>/dev/null || true
    systemctl restart "$UPDATER_UNIT" 2>/dev/null || true
  fi
  if unit_exists caddy.service; then
    systemctl reset-failed caddy.service 2>/dev/null || true
    systemctl restart caddy.service 2>/dev/null || true
  fi
}

SERVICE_STOPPED_FOR_UPDATE=0
INSTALL_WORK_DIR=""
finish(){
  local rc=$?
  if [[ -n "$INSTALL_WORK_DIR" && -d "$INSTALL_WORK_DIR" && "$INSTALL_WORK_DIR" == */smarthub-install.* ]]; then
    rm -rf -- "$INSTALL_WORK_DIR" 2>/dev/null || true
  fi
  if [[ $rc -ne 0 && "${SERVICE_STOPPED_FOR_UPDATE}" == "1" ]]; then
    warn "Installer fehlgeschlagen nach Service-Stopp; starte SmartHub/Updater/Caddy wieder."
    install_recovery_dropins
    restart_rescue_services
  fi
  exit "$rc"
}
trap finish EXIT

# ---------- GitHub API ----------
api(){
  local url="$1"
  if command -v gh >/dev/null 2>&1 && gh auth status -h github.com >/dev/null 2>&1; then
    gh api "${url#https://api.github.com/}"
    return
  fi
  curl -fsSL -H "Accept: application/vnd.github+json" "$url"
}

trim_one_line(){
  tr -d '\r' | tr -d '\n' | sed 's/[[:space:]]\+$//'
}

get_release_json(){
  if [[ -n "$TAG" ]]; then
    api "https://api.github.com/repos/${REPO}/releases/tags/${TAG}"
  else
    api "https://api.github.com/repos/${REPO}/releases?per_page=25" \
      | jq -c 'if "'"${CHANNEL}"'"=="pre"
               then ([ .[]|select(.draft==false and .prerelease==true) ]|.[0])
               else ([ .[]|select(.draft==false and .prerelease==false) ]|.[0])
               end'
  fi
}

pick_deb_from_release(){
  jq -r --arg arch "$ARCH_REQ" --arg app "$APP_NAME" '
    .assets // [] | map(select(.name | test("^" + $app + "_.*_" + $arch + "\\.deb$"))) | .[0].browser_download_url // empty
  '
}

installed_version(){
  dpkg-query -W -f='${Version}\n' "$DPKG_PKG" 2>/dev/null || true
}

get_port(){
  local p="${PORT:-3002}"
  if [[ -r "/etc/default/${APP_NAME}" ]]; then
    # kann PORT aus /etc/default/${APP_NAME} überschreiben
    # shellcheck disable=SC1090
    . "/etc/default/${APP_NAME}" || true
    p="${PORT:-$p}"
  fi
  echo "$p"
}

get_health_path(){
  local hp="${HEALTH_PATH:-/healthz}"
  if [[ -r "/etc/default/${APP_NAME}" ]]; then
    # shellcheck disable=SC1090
    . "/etc/default/${APP_NAME}" || true
    hp="${HEALTH_PATH:-$hp}"
  fi
  echo "$hp"
}

wait_port(){
  local port="$1"
  command -v ss >/dev/null 2>&1 || return 0
  for _ in {1..60}; do
    ss -ltn 2>/dev/null | grep -q ":${port} " && return 0
    sleep 0.5
  done
  return 1
}

wait_health(){
  local url="$1"
  for _ in {1..30}; do
    curl -fsS "$url" >/dev/null && return 0
    sleep 1
  done
  return 1
}

detect_exec(){
  # Bevorzugt ein gepacktes Binary oder den Node-Einstieg
  if [[ -x "/usr/local/bin/${APP_NAME}" ]]; then
    echo "/usr/local/bin/${APP_NAME}"
  elif command -v "${APP_NAME}" >/dev/null 2>&1; then
    command -v "${APP_NAME}"
  elif [[ -x "/opt/${APP_NAME}/bin/${APP_NAME}" ]]; then
    echo "/opt/${APP_NAME}/bin/${APP_NAME}"
  elif [[ -f "/opt/${APP_NAME}/app.js" ]]; then
    echo "/usr/bin/node /opt/${APP_NAME}/app.js"
  else
    echo "/usr/bin/${APP_NAME}"
  fi
}

# ---------- Robuster Download ----------
download_deb(){
  local url="$1"
  local dest="$2"
  local attempt=1
  local max=5

  while (( attempt <= max )); do
    info "Lade (Versuch ${attempt}/${max}): ${url}"

    # --retry-all-errors: wiederholt auch bei Netzfehlern wie exit 56
    if curl -fL --connect-timeout 10 --max-time 600 --retry 3 --retry-delay 1 --retry-all-errors -o "$dest" "$url"; then
      return 0
    fi

    local rc=$?
    warn "Download fehlgeschlagen (curl exit ${rc})."
    sleep $((attempt * 2))
    attempt=$((attempt+1))
  done

  err "Download endgültig fehlgeschlagen nach ${max} Versuchen."
  exit 1
}

# ---------- CLI-Args ----------
while [[ $# -gt 0 ]]; do
  case "$1" in
    --pre) CHANNEL="pre"; shift ;;
    --stable) CHANNEL="stable"; shift ;;
    --tag) TAG="${2:-}"; shift 2 ;;
    --repo) REPO="${2:-}"; shift 2 ;;
    -h|--help)
      echo "Usage: sudo $0 [--pre|--stable] [--tag vX.Y.Z] [--repo owner/repo]"
      exit 0
      ;;
    *)
      echo "Unknown arg: $1" >&2
      exit 1
      ;;
  esac
done

# ---------- Start ----------
need_root
need_tools

ARCH_SYS="$(dpkg --print-architecture 2>/dev/null || echo unknown)"
if [[ "$ARCH_SYS" != "$ARCH_REQ" ]]; then
  warn "Systemarchitektur '$ARCH_SYS', Release ist für '$ARCH_REQ'."
  exit 1
fi

OLD_VER=$(installed_version || true)
if [[ -n "$OLD_VER" ]]; then
  info "Installiert: ${DPKG_PKG} ${OLD_VER}"
else
  info "Keine bestehende ${DPKG_PKG}-Installation gefunden."
fi

direct_deb_url_for_tag(){
  [[ -n "${TAG:-}" ]] || return 1
  [[ "$TAG" =~ ^v[0-9]+(\.[0-9]+)*$ ]] || return 1
  local ver="${TAG#v}"
  printf 'https://github.com/%s/releases/download/%s/%s_%s_%s.deb\n' "$REPO" "$TAG" "$APP_NAME" "$ver" "$ARCH_REQ"
}


info "Ermittle Release aus ${REPO} (${CHANNEL}${TAG:+, tag=$TAG}) ..."

DEB_URL=""
if [[ -n "$TAG" ]]; then
  DIRECT_URL="$(direct_deb_url_for_tag || true)"
  if [[ -n "$DIRECT_URL" ]]; then
    DEB_URL="$DIRECT_URL"
    info "Nutze direkte Release-URL für Tag ${TAG}."
  fi
fi

if [[ -z "$DEB_URL" ]]; then
  RELEASE_JSON="$(get_release_json)"
  if [[ -z "$RELEASE_JSON" || "$RELEASE_JSON" == "null" ]]; then
    err "Keine passende Release gefunden."
    exit 1
  fi

  TAG_NAME="$(printf '%s' "$RELEASE_JSON" | jq -r '.tag_name')"
  [[ -z "$TAG" ]] && TAG="$TAG_NAME"
  DEB_URL_RAW="$(printf '%s' "$RELEASE_JSON" | pick_deb_from_release || true)"
  DEB_URL="$(printf '%s' "$DEB_URL_RAW" | trim_one_line)"
fi

VER_CLEAN="${TAG#v}"

if [[ -z "$DEB_URL" ]]; then
  err "Kein .deb Asset (arm64) in Release ${TAG} gefunden."
  exit 1
fi

INSTALL_WORK_DIR="$(mktemp -d -t smarthub-install.XXXXX)"
DEB_FILE="${INSTALL_WORK_DIR}/${APP_NAME}_${VER_CLEAN}_${ARCH_REQ}.deb"

info "Lade: ${DEB_URL}"
download_deb "$DEB_URL" "$DEB_FILE"
dpkg-deb --info "$DEB_FILE" >/dev/null 2>&1 || { err "Ungültiges .deb"; exit 1; }
PKG_NAME="$(dpkg-deb -f "$DEB_FILE" Package)"
PKG_VERSION="$(dpkg-deb -f "$DEB_FILE" Version)"
PKG_ARCH="$(dpkg-deb -f "$DEB_FILE" Architecture)"
if [[ "$PKG_NAME" != "$DPKG_PKG" || "$PKG_VERSION" != "$VER_CLEAN" || "$PKG_ARCH" != "$ARCH_REQ" ]]; then
  err "Release-Paket passt nicht zum erwarteten Namen, Tag oder zur Architektur."
  exit 1
fi

# Alte Installationen vor dem Paketwechsel reparieren und wirklich stoppen.
install_recovery_dropins
systemctl daemon-reload || true
if unit_exists "$UNIT"; then
  systemctl kill --kill-who=all "$UNIT" 2>/dev/null || true
  if command -v timeout >/dev/null 2>&1; then
    timeout 25s systemctl stop "$UNIT" 2>/dev/null || true
  else
    systemctl stop "$UNIT" 2>/dev/null || true
  fi
fi
SERVICE_STOPPED_FOR_UPDATE=1

info "Installiere Paket ..."
set +e
dpkg --force-confold -i "$DEB_FILE"
RC=$?
set -e
if [[ $RC -ne 0 ]]; then
  warn "dpkg -i scheiterte — versuche apt --fix-broken"
  ehive_apt_get update -y
  ehive_apt_get --no-remove -f install -y
  dpkg --force-confold -i "$DEB_FILE"
fi
ok "Installiert: ${DPKG_PKG} ${VER_CLEAN}"

### --- systemd: Service + Verzeichnisse ---
# /etc/default nur anlegen, wenn nicht vorhanden
if [[ ! -f /etc/default/${APP_NAME} ]]; then
  install -D -m 644 /dev/null /etc/default/${APP_NAME}
  {
    echo "PORT=${PORT:-3002}"
    echo "# UPDATE_LOG=/var/log/${UNIT_BASE}/update.log"
    echo "# UPDATE_LOCK=/var/lib/${UNIT_BASE}/update.lock"
    echo "HEALTH_PATH=${HEALTH_PATH:-/healthz}"
  } >>/etc/default/${APP_NAME}
fi

# Unit-Datei bereitstellen, falls nicht vorhanden
UNIT_PATH="/etc/systemd/system/${UNIT}"
if [[ ! -e "$UNIT_PATH" && ! -L "$UNIT_PATH" && ! -f "/lib/systemd/system/$UNIT" && ! -f "/usr/lib/systemd/system/$UNIT" ]]; then
  EXEC_BIN="$(detect_exec)"
  install -D -m 644 /dev/null "$UNIT_PATH"
  cat >"$UNIT_PATH" <<UNITFILE
[Unit]
Description=${APP_NAME}
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=root
Group=root
EnvironmentFile=-/etc/default/${APP_NAME}
ExecStart=${EXEC_BIN}
Restart=always
RestartSec=5s
StateDirectory=${UNIT_BASE}
LogsDirectory=${UNIT_BASE}
KillMode=control-group
TimeoutStopSec=8s

[Install]
WantedBy=multi-user.target
UNITFILE
fi

# Drop-in sicherstellen (State/Logs auch wenn Unit aus Paket kommt)
install -d -m 755 "/etc/systemd/system/${UNIT}.d"
cat >"/etc/systemd/system/${UNIT}.d/10-paths.conf" <<UNITDROP
[Service]
StateDirectory=${UNIT_BASE}
LogsDirectory=${UNIT_BASE}
UNITDROP

install_recovery_dropins

# Aktivieren/Starten
systemctl daemon-reload
systemctl enable --now "${UNIT}" || true
systemctl restart "${UNIT}" || true
if unit_exists "$UPDATER_UNIT"; then
  systemctl enable --now "$UPDATER_UNIT" || true
  systemctl restart "$UPDATER_UNIT" || true
fi
if unit_exists caddy.service; then
  systemctl restart caddy.service || true
fi

PORT="$(get_port)"
H_PATH="$(get_health_path)"
URL="http://127.0.0.1:${PORT}${H_PATH}"

info "Warte auf Port :${PORT} ..."
if ! wait_port "$PORT"; then
  err "Port ${PORT} lauscht nicht."
  journalctl -u "${UNIT}" -n 200 --no-pager -o cat || true
  exit 1
fi

info "Prüfe Health ${URL} ..."
if ! wait_health "$URL"; then
  err "Health-Check fehlgeschlagen."
  journalctl -u "${UNIT}" -n 200 --no-pager -o cat || true
  exit 1
fi

NEW_VER=$(installed_version || echo "$VER_CLEAN")
ok "Fertig: ${APP_NAME} ${OLD_VER:+${OLD_VER} → }${NEW_VER} (healthy @ ${URL})"
