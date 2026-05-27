#!/usr/bin/env bash
set -Eeuo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "$ROOT_DIR/utils/logging.sh"; start_log "pbs-service-install"
source "$ROOT_DIR/utils/env-loader.sh"; load_all_env
source "$ROOT_DIR/utils/remote.sh"

: "${BACKUP_USER:=backup}"
: "${BACKUP_PASS:?BACKUP_PASS eksik. Önce Install Menu -> 1 Bootstrap secrets/env çalıştır.}"

PBS_VM="110"
PBS_IP="192.168.50.110"
TMP_REMOTE="/tmp/homelab-pbs-install-remote.sh"
ENV_REMOTE="/tmp/homelab-pbs.env"

sq() { printf "%s" "$1" | sed "s/'/'\\''/g; s/^/'/; s/$/'/"; }

cat > /tmp/homelab-pbs.env <<ENV
BACKUP_USER=$(sq "$BACKUP_USER")
BACKUP_PASS=$(sq "$BACKUP_PASS")
PBS_DATASTORE_NAME=${PBS_DATASTORE_NAME:-pi-pbs-a}
PBS_DATASTORE_PATH=${PBS_DATASTORE_PATH:-/mnt/pi-pbs-a}
PBS_NFS_SOURCE=${PBS_NFS_SOURCE:-192.168.50.99:/srv/pbs-a/datastore}
PBS_ALLOW_LOCAL_DATASTORE_FALLBACK=${PBS_ALLOW_LOCAL_DATASTORE_FALLBACK:-0}
ENV
chmod 600 /tmp/homelab-pbs.env

cat > /tmp/homelab-pbs-install-remote.sh <<'REMOTE'
#!/usr/bin/env bash
set -Eeuo pipefail
export DEBIAN_FRONTEND=noninteractive

log(){ echo "[$(date -Is)] $*"; }
need_env(){ local v="$1"; [[ -n "${!v:-}" ]] || { echo "❌ $v eksik"; exit 1; }; }
need_env BACKUP_USER
need_env BACKUP_PASS
PBS_DATASTORE_NAME="${PBS_DATASTORE_NAME:-pi-pbs-a}"
PBS_DATASTORE_PATH="${PBS_DATASTORE_PATH:-/mnt/pi-pbs-a}"
PBS_NFS_SOURCE="${PBS_NFS_SOURCE:-192.168.50.99:/srv/pbs-a/datastore}"
PBS_ALLOW_LOCAL_DATASTORE_FALLBACK="${PBS_ALLOW_LOCAL_DATASTORE_FALLBACK:-0}"

pbs_url_reachable() {
  local url="$1" code
  code="$(curl -k -sS -o /dev/null -w '%{http_code}' --connect-timeout 5 --max-time 10 "$url" 2>/dev/null || true)"
  case "$code" in
    200|401|403) return 0 ;;
    *) echo "HTTP_CODE=$code for $url"; return 1 ;;
  esac
}

disable_pbs_enterprise_repos() {
  local f base stamp
  mkdir -p /root/homelab-backups/apt-sources
  stamp="$(date +%Y%m%d-%H%M%S)"
  for f in /etc/apt/sources.list /etc/apt/sources.list.d/*; do
    [[ -f "$f" ]] || continue
    base="$(basename "$f")"
    [[ "$base" == *.disabled* || "$base" == *.backup.* || "$base" == *.bak.* ]] && continue
    if grep -Eiq 'enterprise\.proxmox\.com/debian/pbs|pbs-enterprise' "$f" || [[ "$base" =~ pbs.*enterprise|enterprise.*pbs ]]; then
      cp -a "$f" "/root/homelab-backups/apt-sources/${base}.backup.${stamp}" 2>/dev/null || true
      log "Disabling PBS enterprise repo before apt update: $f"
      if [[ "$f" == /etc/apt/sources.list ]]; then
        sed -i -E 's|^[[:space:]]*deb([[:space:]].*enterprise\.proxmox\.com/debian/pbs.*)$|# deb\1|I' "$f" || true
      elif [[ "$f" == *.sources ]]; then
        # Moving the Deb822 file away is more reliable than appending Enabled:no to a multi-stanza file.
        mv -f "$f" "/root/homelab-backups/apt-sources/${base}.disabled.${stamp}" || true
      else
        sed -i -E 's|^[[:space:]]*deb([[:space:]].*enterprise\.proxmox\.com/debian/pbs.*)$|# deb\1|I' "$f" || true
        if grep -Eiq 'enterprise\.proxmox\.com/debian/pbs|pbs-enterprise' "$f"; then
          mv -f "$f" "/root/homelab-backups/apt-sources/${base}.disabled.${stamp}" || true
        fi
      fi
    fi
  done
  # Old backup files inside sources.list.d can still trigger apt warnings; move them out.
  find /etc/apt/sources.list.d -maxdepth 1 -type f \
    \( -name '*.backup.*' -o -name '*.bak.*' -o -name '*.disabled.*' \) \
    -exec mv -f {} /root/homelab-backups/apt-sources/ \; 2>/dev/null || true
  return 0
}

log "PBS enterprise repos en başta kapatılıyor..."
disable_pbs_enterprise_repos

log "PBS root/SSH erişimi BACKUP_PASS ile ayarlanıyor..."
printf 'root:%s\n' "$BACKUP_PASS" | chpasswd
mkdir -p /etc/ssh/sshd_config.d
cat >/etc/ssh/sshd_config.d/99-homelab-root-login.conf <<'SSHCONF'
PermitRootLogin yes
PasswordAuthentication yes
KbdInteractiveAuthentication yes
SSHCONF
systemctl enable --now ssh >/dev/null 2>&1 || systemctl enable --now sshd >/dev/null 2>&1 || true
systemctl restart ssh >/dev/null 2>&1 || systemctl restart sshd >/dev/null 2>&1 || true

log "PBS repo ve paketleri hazırlanıyor..."
apt-get clean || true
rm -rf /var/lib/apt/lists/* || true
apt-get update
apt-get install -y wget curl ca-certificates gnupg lsb-release jq openssh-server sudo nfs-common coreutils || apt-get install -y wget curl ca-certificates gnupg lsb-release jq openssh-server sudo nfs-common
CODENAME="$(. /etc/os-release; echo "${VERSION_CODENAME:-trixie}")"
[[ -n "$CODENAME" ]] || CODENAME="trixie"

wget -qO /usr/share/keyrings/proxmox-archive-keyring.gpg https://enterprise.proxmox.com/debian/proxmox-archive-keyring-trixie.gpg || wget -qO /usr/share/keyrings/proxmox-archive-keyring.gpg https://download.proxmox.com/debian/proxmox-archive-keyring-trixie.gpg
cat >/etc/apt/sources.list.d/proxmox-pbs.sources <<PBSREPO
Types: deb
URIs: http://download.proxmox.com/debian/pbs
Suites: trixie
Components: pbs-no-subscription
Signed-By: /usr/share/keyrings/proxmox-archive-keyring.gpg
PBSREPO

# Re-run after writing no-subscription, in case a package recreated enterprise source.
disable_pbs_enterprise_repos
apt-get clean || true
rm -rf /var/lib/apt/lists/* || true
apt-get update

log "proxmox-backup-server/client kuruluyor..."
apt-get install -y proxmox-backup-server proxmox-backup-client

if ! command -v proxmox-backup-manager >/dev/null 2>&1; then
  echo "❌ proxmox-backup-manager bulunamadı; PBS server kurulumu başarısız."
  dpkg -l | grep -Ei 'proxmox-backup|pbs' || true
  exit 1
fi

log "backup Linux/PAM kullanıcısı hazırlanıyor..."
if ! id "$BACKUP_USER" >/dev/null 2>&1; then useradd -m -s /bin/bash "$BACKUP_USER"; fi
printf '%s:%s\n' "$BACKUP_USER" "$BACKUP_PASS" | chpasswd
usermod -aG sudo "$BACKUP_USER" || true

log "PBS kullanıcı/ACL ayarlanıyor: ${BACKUP_USER}@pam"
proxmox-backup-manager user create "${BACKUP_USER}@pam" --comment "Homelab backup user" 2>/dev/null || proxmox-backup-manager user update "${BACKUP_USER}@pam" --enable true 2>/dev/null || true
proxmox-backup-manager acl update / Admin --auth-id "${BACKUP_USER}@pam" || true

log "NFS datastore mount hazırlanıyor: $PBS_NFS_SOURCE -> $PBS_DATASTORE_PATH"
mkdir -p "$PBS_DATASTORE_PATH"
if ! grep -q "${PBS_NFS_SOURCE} ${PBS_DATASTORE_PATH}" /etc/fstab; then
  echo "${PBS_NFS_SOURCE} ${PBS_DATASTORE_PATH} nfs4 vers=4.2,proto=tcp,hard,noatime,_netdev,noauto,x-systemd.automount,x-systemd.device-timeout=15,x-systemd.mount-timeout=45 0 0" >> /etc/fstab
fi
systemctl daemon-reload

# Do not let a Pi/NFS hiccup freeze the installer for minutes.
if ! mountpoint -q "$PBS_DATASTORE_PATH"; then
  if command -v timeout >/dev/null 2>&1; then
    timeout 45s mount "$PBS_DATASTORE_PATH" || true
  else
    mount "$PBS_DATASTORE_PATH" || true
  fi
fi

if ! mountpoint -q "$PBS_DATASTORE_PATH"; then
  echo "❌ NFS datastore mount olmadı: $PBS_DATASTORE_PATH"
  echo "   Kaynak: $PBS_NFS_SOURCE"
  echo "   Raspberry Pi/NFS export hazır mı kontrol et. Kurulum uzun süre asılı kalmasın diye burada net durduruyorum."
  if [[ "$PBS_ALLOW_LOCAL_DATASTORE_FALLBACK" == "1" ]]; then
    echo "⚠️ PBS_ALLOW_LOCAL_DATASTORE_FALLBACK=1 olduğu için geçici local datastore kullanılacak."
    mkdir -p /backup/datastore/homelab
    PBS_DATASTORE_PATH="/backup/datastore/homelab"
  else
    exit 2
  fi
fi

# Never chown -R a large existing PBS datastore; it can take ages. Touch only the root path.
chown backup:backup "$PBS_DATASTORE_PATH" 2>/dev/null || true
[[ -d "$PBS_DATASTORE_PATH/.chunks" ]] && chown backup:backup "$PBS_DATASTORE_PATH/.chunks" 2>/dev/null || true

log "Datastore hazırlanıyor: ${PBS_DATASTORE_NAME} -> ${PBS_DATASTORE_PATH}"
ensure_datastore_cfg_entry() {
  local name="$1" path="$2" cfg="/etc/proxmox-backup/datastore.cfg"
  mkdir -p /etc/proxmox-backup
  touch "$cfg"
  if grep -Eq "^datastore:[[:space:]]+${name}$" "$cfg"; then
    echo "✅ datastore.cfg içinde mevcut: $name"
    if ! grep -A5 -Eq "^datastore:[[:space:]]+${name}$.*path[[:space:]]+${path}" "$cfg" 2>/dev/null; then
      echo "ℹ️ Mevcut datastore kaydı korunuyor; path değişikliği otomatik yapılmadı."
    fi
    return 0
  fi
  cp "$cfg" "${cfg}.bak.$(date +%Y%m%d-%H%M%S)" || true
  cat >> "$cfg" <<EOF2

datastore: ${name}
        path ${path}
EOF2
  echo "✅ datastore.cfg kaydı eklendi: $name -> $path"
}

if proxmox-backup-manager datastore list --output-format json 2>/dev/null | jq -e --arg n "$PBS_DATASTORE_NAME" '.[]? | select(.name==$n)' >/dev/null 2>&1; then
  echo "✅ Datastore zaten mevcut: $PBS_DATASTORE_NAME"
else
  if [[ -d "$PBS_DATASTORE_PATH/.chunks" ]]; then
    echo "ℹ️ $PBS_DATASTORE_PATH/.chunks zaten var; mevcut PBS datastore yeniden kaydedilecek."
    ensure_datastore_cfg_entry "$PBS_DATASTORE_NAME" "$PBS_DATASTORE_PATH"
  else
    if ! proxmox-backup-manager datastore create "$PBS_DATASTORE_NAME" "$PBS_DATASTORE_PATH"; then
      echo "⚠️ datastore create başarısız oldu; .chunks/var olan yapı varsa datastore.cfg fallback deneniyor."
      ensure_datastore_cfg_entry "$PBS_DATASTORE_NAME" "$PBS_DATASTORE_PATH"
    fi
  fi
fi
systemctl restart proxmox-backup proxmox-backup-proxy || true
sleep 3
proxmox-backup-manager datastore list || true
proxmox-backup-manager acl update "/datastore/${PBS_DATASTORE_NAME}" DatastoreAdmin --auth-id "${BACKUP_USER}@pam" || true

systemctl enable --now proxmox-backup proxmox-backup-proxy
log "PBS 8007 bekleniyor..."
for i in {1..60}; do
  if ss -ltn | grep -q ':8007'; then break; fi
  sleep 2
done
ss -ltn | grep -q ':8007' || { echo "❌ PBS 8007 açılmadı"; systemctl --no-pager --full status proxmox-backup-proxy proxmox-backup || true; exit 1; }
if ! pbs_url_reachable https://127.0.0.1:8007/api2/json/version; then
  echo "❌ PBS API local version endpoint erişilemedi"
  exit 1
fi

proxmox-backup-manager versions || true
proxmox-backup-manager datastore list || true

echo
cat <<DONE
✅ Proxmox Backup Server kuruldu ve doğrulandı.
Web UI: https://192.168.50.110:8007
Login : ${BACKUP_USER}@pam veya root@pam
Şifre : BACKUP_PASS
Datastore: ${PBS_DATASTORE_NAME} -> ${PBS_DATASTORE_PATH}
DONE
REMOTE
chmod +x /tmp/homelab-pbs-install-remote.sh

wait_ssh "$PBS_VM"
scp "${SSH_OPTS[@]}" /tmp/homelab-pbs.env "$SSH_USER@$PBS_IP:$ENV_REMOTE" >/dev/null
scp "${SSH_OPTS[@]}" /tmp/homelab-pbs-install-remote.sh "$SSH_USER@$PBS_IP:$TMP_REMOTE" >/dev/null
ssh "${SSH_OPTS[@]}" "$SSH_USER@$PBS_IP" "chmod +x '$TMP_REMOTE' && sudo bash -c 'set -a; source $ENV_REMOTE; set +a; $TMP_REMOTE; rm -f $ENV_REMOTE'"

rm -f /tmp/homelab-pbs.env /tmp/homelab-pbs-install-remote.sh

pbs_url_reachable() {
  local url="$1" code
  code="$(curl -k -sS -o /dev/null -w '%{http_code}' --connect-timeout 5 --max-time 10 "$url" 2>/dev/null || true)"
  case "$code" in
    200|401|403) return 0 ;;
    *) echo "HTTP_CODE=$code for $url"; return 1 ;;
  esac
}

# Validate from Proxmox side too. 401/403 still means PBS proxy is reachable and asking for auth.
for i in {1..30}; do
  if pbs_url_reachable "https://${PBS_IP}:8007/api2/json/version"; then
    echo "✅ PBS service install tamamlandı: https://${PBS_IP}:8007"
    exit 0
  fi
  sleep 2
done
echo "❌ PBS dış erişim validation başarısız: https://${PBS_IP}:8007"
exit 1
