# lib/esp-verify.sh -- verify that the target ESP is a mounted vfat partition and matches
# firmware's LoaderDevicePartUUID before any boot file is written.
#
# One implementation, embedded into `lib.mkReconciler`'s ESP-writing tools (reconciler, arm,
# wifi-seal) and exercised directly by `checks/esp-verify-test.sh`.
#
# Why a LoaderDevicePartUUID mismatch is decided from the live partition table instead of
# refusing unconditionally: systemd-boot records LoaderDevicePartUUID once, at boot, as a
# snapshot of the medium it was loaded from, and no installation can refresh it (only a reboot
# can). If a boot medium is rebuilt under a running system and its GPT partition GUID changes,
# refusing every mismatch deadlocks updates until the reboot that the refusal prevents.
# Therefore:
#   - If the recorded partition is still present (even under a non-ESP partition type), refuse.
#   - If more than one (or zero, or a different) EFI System Partition is present, refuse.
#   - Warn and proceed only when the recorded partition is gone and this mounted ESP is the sole
#     EFI System Partition present.

esp_verify() {
  local tool_name="$1"
  local esp="$2"
  # Third argument is a test seam only; production callers pass two arguments so no environment
  # variable can redirect the efivar path.
  local loader_var="${3:-/sys/firmware/efi/efivars/LoaderDevicePartUUID-4a67b082-0a4c-41cf-b6c7-440b29bb8c4f}"
  local fstype mounts fs src loader_raw loader_uuid esp_src esp_uuid
  local partitions line pu pt loader_present esp_count sole_esp

  [ -d "$esp" ] || {
    echo "$tool_name: ESP mount is absent: $esp" >&2
    return 1
  }

  # Access "$esp/." first so an idle systemd automount is triggered before querying mount state.
  stat "$esp/." >/dev/null 2>&1 || true

  # Require BOTH an exact mount point (--mountpoint, not --target) AND that the visible filesystem
  # is FAT (stat -f -c %T prints "msdos"), without relying on findmnt line order.
  fstype="$(stat -f -c %T "$esp" 2>/dev/null || true)"
  if ! findmnt --mountpoint "$esp" >/dev/null 2>&1 || [ "$fstype" != msdos ]; then
    echo "$tool_name: $esp is not a mounted vfat ESP" >&2
    return 1
  fi

  # Absent efivar means firmware did not record a systemd-boot partition (for example, direct
  # kernel boot or non-systemd-boot firmware).
  [ -e "$loader_var" ] || return 0

  if [ ! -r "$loader_var" ]; then
    echo "$tool_name: cannot read $loader_var; refusing" >&2
    return 1
  fi

  # EFI variables begin with 4 attribute bytes followed by UTF-16LE text.
  if ! loader_raw="$(tail -c +5 "$loader_var" 2>/dev/null | LC_ALL=C tr -d '\000\r\n ')"; then
    echo "$tool_name: failed to read $loader_var; refusing" >&2
    return 1
  fi
  loader_uuid="${loader_raw,,}"
  [ -n "$loader_uuid" ] || return 0
  if [[ ! "$loader_uuid" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]]; then
    echo "$tool_name: unparseable LoaderDevicePartUUID '$loader_uuid'; refusing" >&2
    return 1
  fi

  esp_src=""
  mounts="$(findmnt -nro FSTYPE,SOURCE --mountpoint "$esp" 2>/dev/null || true)"
  while IFS=' ' read -r fs src; do
    if [ "$fs" = vfat ] || [ "$fs" = msdos ]; then
      esp_src="$src"
      break
    fi
  done <<< "$mounts"
  esp_uuid=""
  if [ -n "$esp_src" ]; then
    if esp_uuid="$(lsblk -dnro PARTUUID "$esp_src" 2>/dev/null)"; then
      esp_uuid="$(printf '%s\n' "$esp_uuid" | head -n1 | LC_ALL=C tr -d '\r\n ')"
      esp_uuid="${esp_uuid,,}"
    else
      esp_uuid=""
    fi
  fi
  if [ -z "$esp_uuid" ]; then
    echo "$tool_name: firmware reported LoaderDevicePartUUID $loader_uuid, but $esp (${esp_src:-unknown}) has no readable PARTUUID; refusing" >&2
    return 1
  fi
  if [ "$loader_uuid" = "$esp_uuid" ]; then
    return 0
  fi

  # c12a7328-f81f-11d2-ba4b-00a0c93ec93b is the GPT EFI System Partition type GUID; 0xef is its
  # MBR equivalent. Both count towards how many candidate ESPs exist on this system.
  if ! partitions="$(lsblk --noheadings --raw --output PARTUUID,PARTTYPE 2>/dev/null)"; then
    echo "$tool_name: firmware booted a different ESP from $esp ($esp_uuid), and lsblk failed while checking the partition table; refusing" >&2
    return 1
  fi
  loader_present=no
  esp_count=0
  sole_esp=""
  while IFS= read -r line; do
    pu="${line%% *}"
    if [ "$pu" = "$line" ]; then
      pt=""
    else
      pt="${line#* }"
      pt="${pt%% *}"
    fi
    pu="${pu,,}"
    pt="${pt,,}"
    if [ -n "$pu" ] && [ "$pu" = "$loader_uuid" ]; then
      loader_present=yes
    fi
    if [ "$pt" = "c12a7328-f81f-11d2-ba4b-00a0c93ec93b" ] || [ "$pt" = "0xef" ]; then
      esp_count=$((esp_count + 1))
      sole_esp="$pu"
    fi
  done <<< "$partitions"

  if [ "$loader_present" = yes ]; then
    echo "$tool_name: firmware booted a different ESP from $esp ($esp_uuid): partition $loader_uuid is still present; refusing. Start from the installed disk, or unplug the rescue stick and run again." >&2
    return 1
  fi
  if [ "$esp_count" -ne 1 ] || [ "$sole_esp" != "$esp_uuid" ]; then
    echo "$tool_name: firmware booted a different ESP from $esp ($esp_uuid): partition $loader_uuid is gone, but $esp_count EFI System Partition(s) exist; refusing" >&2
    return 1
  fi

  echo "$tool_name: WARNING: firmware LoaderDevicePartUUID $loader_uuid is gone and $esp ($esp_uuid) is the only ESP present; proceeding" >&2
  return 0
}
