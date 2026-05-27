#!/usr/bin/env bash
set -Eeuo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../utils/env-loader.sh"
source "$SCRIPT_DIR/../utils/logging.sh"
start_log "create-proxmox-users"
require_root
load_all_env

create_linux_user() {
  local user="$1" pass="$2" uid="$3" gid="$4" shell="$5"
  if ! getent group "$user" >/dev/null; then
    groupadd -g "$gid" "$user" 2>/tmp/groupadd-${user}.err || {
      echo "⚠️ Grup $user gid=$gid ile oluşturulamadı; varsayılan gid ile deneniyor."
      cat /tmp/groupadd-${user}.err 2>/dev/null || true
      groupadd "$user" 2>/dev/null || true
    }
  fi
  if ! id "$user" >/dev/null 2>&1; then
    useradd -m -u "$uid" -g "$user" -s "$shell" "$user" 2>/tmp/useradd-${user}.err || {
      echo "❌ Linux user oluşturulamadı: $user"
      cat /tmp/useradd-${user}.err 2>/dev/null || true
      return 1
    }
  else
    echo "✅ Linux user zaten mevcut: $user"
  fi
  echo "$user:$pass" | chpasswd
}

ensure_pve_user() {
  local user="$1" pass="$2" role="$3" pve_user="${user}@pam" err="/tmp/pveum-user-add-${user}.err"

  if pveum user list 2>/dev/null | awk 'NR>1 {print $1}' | grep -qx "$pve_user"; then
    echo "ℹ️ Proxmox user zaten mevcut, create atlandı: $pve_user"
  else
    rm -f "$err"
    if pveum user add "$pve_user" >"$err" 2>&1; then
      echo "✅ Proxmox user oluşturuldu: $pve_user"
    else
      if grep -Eiq "already exists|user .*exists|user '${pve_user}' already exists" "$err" 2>/dev/null || pveum user list 2>/dev/null | awk 'NR>1 {print $1}' | grep -qx "$pve_user"; then
        echo "ℹ️ Proxmox user zaten mevcut, create hatası başarı sayıldı: $pve_user"
      else
        echo "❌ Proxmox user oluşturulamadı: $pve_user"
        cat "$err" 2>/dev/null || true
        return 1
      fi
    fi
  fi

  # Re-runs should still repair password + permissions rather than skipping the whole step.
  echo "$user:$pass" | chpasswd
  pveum user modify "$pve_user" --enable 1 >/dev/null 2>&1 || true
  pveum acl modify / -user "$pve_user" -role "$role"
}

echo "👥 Linux + Proxmox kullanıcıları hazırlanıyor..."
create_linux_user "$MEDIA_USER" "$MEDIA_PASS" "$MEDIA_UID" "$MEDIA_GID" "/usr/sbin/nologin"
create_linux_user "$BACMASTER_USER" "$BACMASTER_PASS" "$BACMASTER_UID" "$BACMASTER_GID" "/bin/bash"
create_linux_user "$TULUMBA_USER" "$TULUMBA_PASS" "$TULUMBA_UID" "$TULUMBA_GID" "/bin/bash"
create_linux_user "$BACKUP_USER" "$BACKUP_PASS" "$BACKUP_UID" "$BACKUP_GID" "/bin/bash"
usermod -aG sudo "$BACMASTER_USER"
usermod -aG sudo "$TULUMBA_USER"

ensure_pve_user "$BACMASTER_USER" "$BACMASTER_PASS" "Administrator"
ensure_pve_user "$TULUMBA_USER" "$TULUMBA_PASS" "PVEAdmin"

echo "✅ Proxmox users tamam."
