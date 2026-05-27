#!/usr/bin/env bash
set -Eeuo pipefail

STORAGE_CFG="/etc/pve/storage.cfg"
BACKUP_DIR="/root/homelab-backups/storage"
mkdir -p "$BACKUP_DIR"

echo
echo "🧩 Proxmox local + Homelab NVMe storage normalize ediliyor..."

if [[ ! -f "$STORAGE_CFG" ]]; then
  echo "❌ $STORAGE_CFG bulunamadı. Bu script Proxmox host üzerinde çalışmalı."
  exit 1
fi

cp "$STORAGE_CFG" "$BACKUP_DIR/storage.cfg.backup.before-v245-r4-storage.$(date +%F-%H%M%S)" || true

# Disabled/legacy dir: local bloğunu kaldır.
awk '
BEGIN { skip=0 }
$0=="dir: local" { skip=1; next }
skip && NF==0 { skip=0; next }
!skip { print }
' "$STORAGE_CFG" > /tmp/storage.cfg.new
cat /tmp/storage.cfg.new > "$STORAGE_CFG"

# Fresh BTRFS kurulumlarında local storage farklı isimlerle gelebiliyor.
# Homelab scriptleri klasik local:iso/... beklediği için normalize ediyoruz.
sed -i \
  -e 's/^btrfs: local-system$/btrfs: local/' \
  -e 's/^btrfs: local-btrfs$/btrfs: local/' \
  "$STORAGE_CFG"

storage_exists() {
  local s="$1"
  pvesm status 2>/dev/null | awk '{print $1}' | grep -qx "$s"
}

zpool_exists() {
  zpool list -H -o name 2>/dev/null | grep -qx "$1"
}

importable_zpool_exists() {
  local pool="$1"
  zpool import 2>/dev/null | awk -v p="$pool" '$1=="pool:" && $2==p {found=1} END{exit found?0:1}'
}

ensure_zfs_storage_from_pool() {
  local storage="$1" pool="${2:-$1}"
  if storage_exists "$storage"; then
    echo "✅ $storage Proxmox storage mevcut."
    return 0
  fi
  if ! zpool_exists "$pool" && importable_zpool_exists "$pool"; then
    echo "ℹ️ ZFS pool '$pool' diskte mevcut ama import edilmemiş; import deneniyor."
    zpool import -f "$pool" || true
  fi
  if zpool_exists "$pool"; then
    echo "ℹ️ ZFS pool '$pool' mevcut; Proxmox storage '$storage' ekleniyor/doğrulanıyor."
    pvesm add zfspool "$storage" -pool "$pool" -content images,rootdir -sparse 1 2>/tmp/pvesm-add-${storage}.err || {
      if grep -qi 'already exists' /tmp/pvesm-add-${storage}.err 2>/dev/null; then
        true
      else
        cat /tmp/pvesm-add-${storage}.err 2>/dev/null || true
      fi
    }
    storage_exists "$storage" && { echo "✅ $storage storage hazır."; return 0; }
  fi
  return 1
}

dev_from_any_path() {
  local p="$1" real pk
  real="$(readlink -f "$p" 2>/dev/null || true)"
  [[ -b "$real" ]] || return 1
  # If a partition is supplied, return its parent disk.
  pk="$(lsblk -no PKNAME "$real" 2>/dev/null | head -n1 || true)"
  if [[ -n "$pk" ]]; then
    echo "/dev/$pk"
  else
    echo "$real"
  fi
}

root_parent_disk() {
  local root_src pk
  root_src="$(findmnt -no SOURCE / 2>/dev/null || true)"
  [[ -n "$root_src" ]] || return 0
  pk="$(lsblk -no PKNAME "$root_src" 2>/dev/null | head -n1 || true)"
  [[ -n "$pk" ]] && echo "/dev/$pk"
}

is_root_disk() {
  local dev="$1" rootdisk
  rootdisk="$(root_parent_disk || true)"
  [[ -n "$rootdisk" && "$(readlink -f "$dev")" == "$(readlink -f "$rootdisk")" ]]
}

disk_has_children() {
  local dev="$1"
  # Only bare disk without partitions/holders should be auto-used for fresh creation.
  [[ "$(lsblk -n "$dev" 2>/dev/null | wc -l)" -gt 1 ]]
}

disk_is_mounted_or_claimed() {
  local dev="$1" name
  name="$(basename "$dev")"

  # Mounted filesystems under this disk?
  if lsblk -nr -o NAME,MOUNTPOINT "$dev" 2>/dev/null | awk '$2!="" {found=1} END{exit found?0:1}'; then
    return 0
  fi

  # Existing ZFS/LVM/md signatures?
  if wipefs -n "$dev" 2>/dev/null | grep -Eiq 'zfs_member|LVM2_member|linux_raid_member|crypto_LUKS'; then
    return 0
  fi

  # Kernel holders, e.g. dm/md
  if [[ -d "/sys/block/$name/holders" ]] && find "/sys/block/$name/holders" -mindepth 1 -maxdepth 1 | grep -q .; then
    return 0
  fi

  return 1
}

looks_like_mld_m500_text() {
  # User sometimes writes MDL, device reports MLD. Accept both plus plain M500 NVMe.
  grep -Eiq '(MLD|MDL)[[:space:]_-]*M500|M500[[:space:]_-]*NVMe|M500_NVMe' <<<"$*"
}

emit_candidate() {
  local dev="$1" source="$2" model="${3:-unknown}" serial="${4:-unknown}" size="${5:-unknown}"
  [[ -b "$dev" ]] || return 1
  [[ "$(basename "$dev")" == nvme*n1 ]] || return 1
  echo "$dev|$model|$serial|$size|$source"
  return 0
}

find_mld_m500_by_id() {
  local p dev size base
  shopt -s nullglob
  for p in /dev/disk/by-id/nvme-* /dev/disk/by-id/wwn-*; do
    [[ -e "$p" ]] || continue
    base="$(basename "$p")"
    looks_like_mld_m500_text "$base" || continue
    dev="$(dev_from_any_path "$p" || true)"
    [[ -n "$dev" ]] || continue
    size="$(lsblk -dn -o SIZE "$dev" 2>/dev/null | head -n1 || true)"
    emit_candidate "$dev" "by-id:$base" "$base" "unknown" "${size:-unknown}" && return 0
  done
  return 1
}

find_mld_m500_sysfs() {
  local b dev model serial size txt
  for b in /sys/block/nvme*n1; do
    [[ -d "$b" ]] || continue
    dev="/dev/$(basename "$b")"
    model="$(cat "$b/device/model" 2>/dev/null | xargs || true)"
    serial="$(cat "$b/device/serial" 2>/dev/null | xargs || true)"
    size="$(lsblk -dn -o SIZE "$dev" 2>/dev/null | head -n1 || true)"
    txt="$model $serial $(basename "$dev")"
    looks_like_mld_m500_text "$txt" || continue
    emit_candidate "$dev" "sysfs" "${model:-unknown}" "${serial:-unknown}" "${size:-unknown}" && return 0
  done
  return 1
}

find_mld_m500_lsblk() {
  local line NAME MODEL SERIAL SIZE TYPE dev
  while IFS= read -r line; do
    NAME="" MODEL="" SERIAL="" SIZE="" TYPE=""
    # shellcheck disable=SC2086
    eval "$line"
    [[ "${TYPE:-}" == "disk" ]] || continue
    [[ "${NAME:-}" == nvme*n1 ]] || continue
    dev="/dev/$NAME"
    looks_like_mld_m500_text "${MODEL:-} ${SERIAL:-} ${NAME:-}" || continue
    emit_candidate "$dev" "lsblk" "${MODEL:-unknown}" "${SERIAL:-unknown}" "${SIZE:-unknown}" && return 0
  done < <(lsblk -dn -P -o NAME,MODEL,SERIAL,SIZE,TYPE 2>/dev/null)
  return 1
}

find_mld_m500_nvme_cli() {
  command -v nvme >/dev/null 2>&1 || return 1
  local line dev size txt
  # Human output is good enough here because this is only an additional fallback.
  while IFS= read -r line; do
    looks_like_mld_m500_text "$line" || continue
    dev="$(awk '{print $1}' <<<"$line")"
    [[ -b "$dev" ]] || continue
    size="$(lsblk -dn -o SIZE "$dev" 2>/dev/null | head -n1 || true)"
    txt="$(sed 's/[[:space:]][[:space:]]*/ /g' <<<"$line")"
    emit_candidate "$dev" "nvme-list" "$txt" "unknown" "${size:-unknown}" && return 0
  done < <(nvme list 2>/dev/null | grep -E '^/dev/nvme' || true)
  return 1
}

find_safe_1tb_nvme_fallback() {
  # Last-resort safety net: only one unused ~1TB NVMe disk, not root, not claimed.
  # This fallback is intentionally conservative and will NOT wipe disks with existing children/signatures.
  local line NAME SIZE TYPE dev count=0 candidate="" size_gib sectors
  while IFS= read -r line; do
    NAME="" MODEL="" SERIAL="" SIZE="" TYPE=""
    # shellcheck disable=SC2086
    eval "$line"
    [[ "${TYPE:-}" == "disk" ]] || continue
    [[ "${NAME:-}" == nvme*n1 ]] || continue
    dev="/dev/$NAME"
    is_root_disk "$dev" && continue
    disk_has_children "$dev" && continue
    disk_is_mounted_or_claimed "$dev" && continue
    sectors="$(blockdev --getsize64 "$dev" 2>/dev/null || echo 0)"
    size_gib=$(( sectors / 1024 / 1024 / 1024 ))
    if (( size_gib >= 850 && size_gib <= 1100 )); then
      count=$((count+1))
      candidate="$dev|${MODEL:-unknown}|${SERIAL:-unknown}|${SIZE:-unknown}|fallback-single-unused-1tb-nvme"
    fi
  done < <(lsblk -dn -P -o NAME,MODEL,SERIAL,SIZE,TYPE 2>/dev/null)
  [[ "$count" -eq 1 ]] || return 1
  echo "$candidate"
}

find_mld_m500_nvme() {
  local found=""
  found="$(find_mld_m500_by_id || true)"      && [[ -n "$found" ]] && { echo "$found"; return 0; }
  found="$(find_mld_m500_sysfs || true)"      && [[ -n "$found" ]] && { echo "$found"; return 0; }
  found="$(find_mld_m500_lsblk || true)"      && [[ -n "$found" ]] && { echo "$found"; return 0; }
  found="$(find_mld_m500_nvme_cli || true)"   && [[ -n "$found" ]] && { echo "$found"; return 0; }
  found="$(find_safe_1tb_nvme_fallback || true)" && [[ -n "$found" ]] && { echo "$found"; return 0; }
  return 1
}

show_nvme_debug() {
  echo
  echo "===== NVMe debug ====="
  echo "-- pvesm status --"; pvesm status 2>/dev/null || true
  echo "-- zpool list --"; zpool list 2>/dev/null || true
  echo "-- lsblk -dn -P --"; lsblk -dn -P -o NAME,MODEL,SERIAL,SIZE,TYPE 2>/dev/null || true
  echo "-- /dev/disk/by-id M500/MLD/MDL --"; find -L /dev/disk/by-id -maxdepth 1 -type l 2>/dev/null | grep -Ei 'MLD|MDL|M500|nvme' | sort || true
  echo "-- sysfs nvme model/serial --"
  for b in /sys/block/nvme*n1; do
    [[ -d "$b" ]] || continue
    printf '%s model=%s serial=%s\n' "/dev/$(basename "$b")" "$(cat "$b/device/model" 2>/dev/null | xargs || true)" "$(cat "$b/device/serial" 2>/dev/null | xargs || true)"
  done
  if command -v nvme >/dev/null 2>&1; then echo "-- nvme list --"; nvme list 2>/dev/null || true; fi
  echo "======================"
}

create_nvme_vm_two() {
  local storage="${MEDIA_VM_STORAGE:-nvme-vm-two}"
  local chia_storage="${CHIA_VM_STORAGE:-nvme-vm-two}"
  local dev="" model="" serial="" size="" source="" ans=""

  echo
  echo "💽 v2.4.5-r4 dedicated storage kontrolü: nvme-vm-two"
  echo "Hedef: MLD/MDL M500 NVMe -> ZFS pool + Proxmox storage 'nvme-vm-two'"
  echo "Kullanım: VM106 docker-media 512G, VM107 chia-farmer kalan güvenli alan."

  # Most important idempotency rule: if the storage already exists, never scan/wipe anything.
  if storage_exists "nvme-vm-two"; then
    echo "✅ nvme-vm-two Proxmox storage zaten mevcut; disk tarama/wipe tamamen atlandı."
    return 0
  fi

  if [[ "$storage" != "nvme-vm-two" || "$chia_storage" != "nvme-vm-two" ]]; then
    echo "ℹ️ MEDIA_VM_STORAGE/CHIA_VM_STORAGE override edilmiş: MEDIA=$storage CHIA=$chia_storage"
    echo "   nvme-vm-two otomatik oluşturma yine denenir; VM scriptleri override değerlerine uyar."
  fi

  if zpool_exists "nvme-vm-two" || importable_zpool_exists "nvme-vm-two"; then
    echo "ℹ️ ZFS pool nvme-vm-two mevcut/import edilebilir; Proxmox storage'a ekleniyor."
    ensure_zfs_storage_from_pool "nvme-vm-two" "nvme-vm-two" && return 0
  fi

  local found
  found="$(find_mld_m500_nvme || true)"
  if [[ -z "$found" ]]; then
    echo "❌ MLD/MDL M500 NVMe bulunamadı; nvme-vm-two oluşturulamadı."
    echo "   v2.4.5 artık VM106/VM107 için nvme-vm-two bekler. Storage hazır olmadan pipeline devam etmemeli."
    show_nvme_debug
    return 1
  fi

  IFS='|' read -r dev model serial size source <<<"$found"
  echo "✅ Aday bulundu: $dev / model=$model / serial=$serial / size=$size / source=$source"

  if is_root_disk "$dev"; then
    echo "❌ Güvenlik freni: $dev root/boot diski gibi görünüyor. Wipe edilmeyecek."
    show_nvme_debug
    return 1
  fi

  explicit_m500=0
  [[ "$source" != fallback-* ]] && explicit_m500=1

  if [[ "$explicit_m500" -eq 0 ]]; then
    # Fallback path is only safe when the disk is completely unused.
    if disk_has_children "$dev" || disk_is_mounted_or_claimed "$dev"; then
      echo "❌ Fallback aday $dev üzerinde partition/imza/claim var; otomatik wipe edilmeyecek."
      echo "   MLD/MDL M500 gerçek adı algılanamadığı için yanlış diski silmemek adına duruyorum."
      lsblk "$dev" || true
      wipefs -n "$dev" || true
      return 1
    fi
  else
    # User-approved r4 behavior: if the device is explicitly detected as MLD/MDL M500 and is not root,
    # wipe it without an extra prompt. This finally makes nvme-vm-two deterministic on fresh installs.
    if disk_has_children "$dev"; then
      echo "⚠️ $dev üzerinde partition/child device var; r4 politikası gereği MLD/MDL M500 olduğu için silinecek."
      lsblk "$dev" || true
    fi
    if disk_is_mounted_or_claimed "$dev"; then
      echo "⚠️ $dev üzerinde mevcut imza/claim var; r4 politikası gereği MLD/MDL M500 olduğu için silinecek."
      wipefs -n "$dev" || true
    fi
  fi

  echo
  echo "⚠️ AUTO-WIPE: $dev diski MLD/MDL M500 hedefi olarak seçildi ve nvme-vm-two için SİLİNECEK."
  echo "   model=$model serial=$serial size=$size source=$source"
  echo "   Bu davranış v2.4.5-r4'te özellikle onaysız hale getirildi."

  apt-get update -y >/dev/null 2>&1 || true
  apt-get install -y gdisk zfsutils-linux nvme-cli >/dev/null 2>&1 || true

  echo "🧹 Disk imzaları temizleniyor: $dev"
  zpool export nvme-vm-two 2>/dev/null || true
  wipefs -a "$dev" || true
  sgdisk --zap-all "$dev" || true
  partprobe "$dev" 2>/dev/null || true
  sleep 2

  echo "🧊 ZFS pool oluşturuluyor: nvme-vm-two -> $dev"
  zpool create -f -o ashift=12 -O compression=lz4 -O atime=off nvme-vm-two "$dev"
  pvesm add zfspool nvme-vm-two -pool nvme-vm-two -content images,rootdir -sparse 1 || true

  storage_exists "nvme-vm-two" || { echo "❌ nvme-vm-two pvesm doğrulaması başarısız."; show_nvme_debug; return 1; }
  echo "✅ nvme-vm-two storage hazır."
}

echo
echo "💽 Ana VM storage kontrolü: nvme-vm"
if ensure_zfs_storage_from_pool "nvme-vm" "nvme-vm"; then
  echo "✅ nvme-vm import/register kontrolü tamam."
else
  echo "ℹ️ nvme-vm şu anda hazır değil. Fresh kurulumda VM101 scripti 2TB NVMe üzerinde nvme-vm pool/storage oluşturacak."
  echo "   Bu durum tek başına normalize aşamasını durdurmaz."
fi

create_nvme_vm_two

# Eski hatalı apt backup dosyalarını sources.list.d dışına taşı; apt warninglerini susturur.
APT_BACKUP_DIR="/root/homelab-backups/apt-sources"
mkdir -p "$APT_BACKUP_DIR"
find /etc/apt/sources.list.d -maxdepth 1 -type f \
  \( -name '*.backup.*' -o -name '*.bak.*' \) \
  -exec mv -f {} "$APT_BACKUP_DIR/" \; 2>/dev/null || true

echo
echo "===== Yeni storage.cfg ====="
cat "$STORAGE_CFG"

echo
echo "===== Proxmox storage durumu ====="
pvesm status || true

echo
echo "✅ local + nvme-vm-two storage normalize tamamlandı."
