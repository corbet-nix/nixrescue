#!/usr/bin/env bash
# Table-driven test of lib/esp-verify.sh: mounted FAT check and LoaderDevicePartUUID identity.
# Run by checks/esp-verify.nix with the library path as $1 (and optional mkReconciler.nix as $2).
set -euo pipefail
lib=${1:?usage: esp-verify-test.sh <lib/esp-verify.sh> [lib/mkReconciler.nix]}
reconciler=${2:-}
if [ -z "$reconciler" ] && [ -f "$(dirname "$lib")/mkReconciler.nix" ]; then
  reconciler="$(dirname "$lib")/mkReconciler.nix"
fi
# shellcheck source=/dev/null
. "$lib"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

esp="$work/esp"
mkdir -p "$esp"
bin="$work/bin"
mkdir -p "$bin"

export REAL_STAT
REAL_STAT="$(command -v stat)"
export STUB_MOUNTS=""
export STUB_STAT_FSTYPE=""
export STUB_AUTOMOUNT_FILE=""
export STUB_AUTOMOUNT_TRANSITION="no"
export STUB_ESP_PARTUUID=""
export STUB_ESP_LSBLK_RC=0
export STUB_PARTITIONS=""
export STUB_LSBLK_RC=0

cat > "$bin/findmnt" <<'EOF'
#!/usr/bin/env bash
# Enforce --mountpoint so a regression back to --target fails immediately.
case " $* " in *" --mountpoint "*) ;; *) exit 2 ;; esac
if [ -n "$STUB_AUTOMOUNT_FILE" ] && [ -f "$STUB_AUTOMOUNT_FILE" ] \
  && [ "$(cat "$STUB_AUTOMOUNT_FILE")" = idle ]; then
  case " $* " in
    *" FSTYPE,SOURCE "*)
      printf 'autofs systemd-1\n'
      exit 0
      ;;
    *" FSTYPE "*)
      printf 'autofs\n'
      exit 0
      ;;
    *" SOURCE "*)
      printf 'systemd-1\n'
      exit 0
      ;;
    *)
      exit 0
      ;;
  esac
fi
[ -n "$STUB_MOUNTS" ] || exit 1
case " $* " in
  *" FSTYPE,SOURCE "*)
    printf '%s\n' "$STUB_MOUNTS"
    ;;
  *" FSTYPE "*)
    while IFS=' ' read -r fs _src; do
      [ -n "$fs" ] && printf '%s\n' "$fs"
    done <<< "$STUB_MOUNTS"
    ;;
  *" SOURCE "*)
    while IFS=' ' read -r _fs src; do
      [ -n "$src" ] && printf '%s\n' "$src"
    done <<< "$STUB_MOUNTS"
    ;;
  *)
    exit 0
    ;;
esac
EOF

cat > "$bin/stat" <<'EOF'
#!/usr/bin/env bash
case " $* " in
  *" -f "*|*" -fc "*|*" -fc%"*)
    if [ -n "$STUB_AUTOMOUNT_FILE" ] && [ -f "$STUB_AUTOMOUNT_FILE" ] \
      && [ "$(cat "$STUB_AUTOMOUNT_FILE")" = idle ]; then
      printf 'autofs\n'
    else
      printf '%s\n' "$STUB_STAT_FSTYPE"
    fi
    exit 0
    ;;
esac
for arg in "$@"; do
  case "$arg" in
    */.)
      if [ -n "$STUB_AUTOMOUNT_FILE" ] && [ -f "$STUB_AUTOMOUNT_FILE" ] \
        && [ "$(cat "$STUB_AUTOMOUNT_FILE")" = idle ] \
        && [ "$STUB_AUTOMOUNT_TRANSITION" = yes ]; then
        printf 'mounted\n' > "$STUB_AUTOMOUNT_FILE"
        exit 0
      fi
      ;;
  esac
done
exec "$REAL_STAT" "$@"
EOF

cat > "$bin/lsblk" <<'EOF'
#!/usr/bin/env bash
case " $* " in
  *" PARTUUID,PARTTYPE "*)
    [ -n "$STUB_PARTITIONS" ] && printf '%s\n' "$STUB_PARTITIONS" || true
    exit "${STUB_LSBLK_RC:-0}"
    ;;
  *" PARTUUID "*)
    [ -n "$STUB_ESP_PARTUUID" ] && printf '%s\n' "$STUB_ESP_PARTUUID" || true
    exit "${STUB_ESP_LSBLK_RC:-0}"
    ;;
  *)
    exit 2
    ;;
esac
EOF

chmod +x "$bin/findmnt" "$bin/stat" "$bin/lsblk"
export PATH="$bin:$PATH"

write_efivar() {
  local path="$1" text="$2" i ch
  printf '\007\000\000\000' > "$path"
  for ((i = 0; i < ${#text}; i++)); do
    ch="${text:i:1}"
    printf '%s\000' "$ch" >> "$path"
  done
  printf '\000\000' >> "$path"
}

ESP_GUID="c12a7328-f81f-11d2-ba4b-00a0c93ec93b"
DATA_GUID="ebd0a0a2-b9e5-4433-87c0-68b6b72699c7"
LOADER_UUID="1111aaaa-1111-4111-8111-11111111bbbb"
ESP_UUID="2222aaaa-2222-4bbb-8ccc-222222ddeeff"
OTHER_UUID="3333cccc-3333-4333-8333-33333333dddd"

fail=0
case_no=0

reset_stubs() {
  STUB_MOUNTS="vfat /dev/nvme0n1p1"
  STUB_STAT_FSTYPE="msdos"
  STUB_AUTOMOUNT_FILE=""
  STUB_AUTOMOUNT_TRANSITION="no"
  STUB_ESP_PARTUUID="$ESP_UUID"
  STUB_ESP_LSBLK_RC=0
  STUB_PARTITIONS="$ESP_UUID $ESP_GUID"
  STUB_LSBLK_RC=0
  rm -f "$work/efivar" "$work/automount"
}

run_case() {
  local want_rc="$1" desc="$2" target="$3" var="$4" want_err="$5"
  local err="" rc=0
  case_no=$((case_no + 1))
  err="$(esp_verify "test-tool" "$target" "$var" 2>&1)" || rc=$?
  if [ "$rc" -ne "$want_rc" ]; then
    echo "FAIL case $case_no: $desc (expected rc=$want_rc, got rc=$rc)" >&2
    echo "  stderr: $err" >&2
    fail=1
    return
  fi
  if [ "$want_err" = "__EMPTY__" ]; then
    if [ -n "$err" ]; then
      echo "FAIL case $case_no: $desc (expected empty stderr, got: $err)" >&2
      fail=1
      return
    fi
  elif [ -n "$want_err" ]; then
    case "$err" in
      *"$want_err"*) ;;
      *)
        echo "FAIL case $case_no: $desc (stderr missing '$want_err')" >&2
        echo "  stderr: $err" >&2
        fail=1
        return
        ;;
    esac
  fi
  echo "ok $case_no: $desc"
}

# 1. Absent ESP directory -> refused.
reset_stubs
run_case 1 "absent ESP directory is refused" "$work/missing" "$work/efivar" "ESP mount is absent"

# 2. Unmounted ESP directory even when stat reports msdos -> refused.
reset_stubs
STUB_MOUNTS=""
STUB_STAT_FSTYPE="msdos"
run_case 1 "unmounted ESP directory is refused even if stat says msdos" "$esp" "$work/efivar" "is not a mounted vfat ESP"

# 3. Non-vfat filesystem (zfs) at ESP -> refused.
reset_stubs
STUB_MOUNTS="zfs solid/boot"
STUB_STAT_FSTYPE="zfs"
run_case 1 "non-vfat filesystem at ESP is refused" "$esp" "$work/efivar" "is not a mounted vfat ESP"

# 4. Non-vfat stacked on top of vfat -> refused (stat reports tmpfs).
reset_stubs
STUB_MOUNTS=$'vfat /dev/nvme0n1p1\ntmpfs tmpfs'
STUB_STAT_FSTYPE="tmpfs"
run_case 1 "non-vfat stacked on top of vfat is refused" "$esp" "$work/efivar" "is not a mounted vfat ESP"

# 5. Idle automount that remains autofs -> refused.
reset_stubs
STUB_AUTOMOUNT_FILE="$work/automount"
STUB_AUTOMOUNT_TRANSITION="no"
printf 'idle\n' > "$STUB_AUTOMOUNT_FILE"
run_case 1 "idle automount remaining autofs is refused" "$esp" "$work/efivar" "is not a mounted vfat ESP"

# 6. Idle automount that mounts vfat/msdos on "$esp/." access -> passes.
reset_stubs
STUB_AUTOMOUNT_FILE="$work/automount"
STUB_AUTOMOUNT_TRANSITION="yes"
printf 'idle\n' > "$STUB_AUTOMOUNT_FILE"
run_case 0 "idle automount triggered by esp/. passes" "$esp" "$work/efivar" "__EMPTY__"

# 7. Healthy vfat ESP with absent LoaderDevicePartUUID efivar -> passes.
reset_stubs
run_case 0 "healthy vfat ESP without LoaderDevicePartUUID passes" "$esp" "$work/efivar" "__EMPTY__"

# 8. Healthy vfat ESP stacked over autofs with matching uppercase hex-letter UTF-16LE UUID -> passes cleanly.
reset_stubs
STUB_MOUNTS=$'autofs systemd-1\nvfat /dev/nvme0n1p1'
STUB_STAT_FSTYPE="msdos"
write_efivar "$work/efivar" "${ESP_UUID^^}"
run_case 0 "vfat stacked over autofs with matching uppercase hex UUID passes" "$esp" "$work/efivar" "__EMPTY__"

# 9. Healthy vfat ESP stacked with autofs in reversed findmnt order -> passes cleanly (no tail trick).
reset_stubs
STUB_MOUNTS=$'vfat /dev/nvme0n1p1\nautofs systemd-1'
STUB_STAT_FSTYPE="msdos"
write_efivar "$work/efivar" "${ESP_UUID^^}"
run_case 0 "vfat and autofs in reversed findmnt order passes" "$esp" "$work/efivar" "__EMPTY__"

# 10. Unreadable LoaderDevicePartUUID -> refused (skipped when running as root).
if [ "$(id -u)" -ne 0 ]; then
  reset_stubs
  write_efivar "$work/efivar" "$ESP_UUID"
  chmod 000 "$work/efivar"
  run_case 1 "unreadable LoaderDevicePartUUID is refused" "$esp" "$work/efivar" "cannot read"
  chmod 600 "$work/efivar"
else
  echo "skip: unreadable LoaderDevicePartUUID (running as root)"
fi

# 11. Empty LoaderDevicePartUUID (4-byte header + NULs only) -> passes.
reset_stubs
write_efivar "$work/efivar" ""
run_case 0 "empty LoaderDevicePartUUID passes" "$esp" "$work/efivar" "__EMPTY__"

# 12. Unparseable LoaderDevicePartUUID -> refused.
reset_stubs
write_efivar "$work/efivar" "not-a-uuid"
run_case 1 "unparseable LoaderDevicePartUUID is refused" "$esp" "$work/efivar" "unparseable LoaderDevicePartUUID"

# 13. Readable LoaderDevicePartUUID but mounted ESP has empty PARTUUID -> refused.
reset_stubs
STUB_ESP_PARTUUID=""
write_efivar "$work/efivar" "$LOADER_UUID"
run_case 1 "mounted ESP with unreadable PARTUUID is refused" "$esp" "$work/efivar" "no readable PARTUUID"

# 14. Mismatch where loader partition is still present (rescue stick still plugged in) -> refused with plain guidance.
reset_stubs
STUB_PARTITIONS="$ESP_UUID $ESP_GUID"$'\n'"$LOADER_UUID $DATA_GUID"
write_efivar "$work/efivar" "$LOADER_UUID"
run_case 1 "mismatch with loader partition still present is refused with guidance" "$esp" "$work/efivar" "Start from the installed disk, or unplug the rescue stick and run again."

# 15. Mismatch where lsblk fails completely -> refused (never satisfies sole-ESP fallback).
reset_stubs
STUB_PARTITIONS=""
STUB_LSBLK_RC=1
write_efivar "$work/efivar" "$LOADER_UUID"
run_case 1 "mismatch with failed lsblk is refused" "$esp" "$work/efivar" "lsblk failed"

# 16. Mismatch where lsblk exits non-zero after printing a partial sole matching ESP -> refused.
reset_stubs
STUB_PARTITIONS="$ESP_UUID $ESP_GUID"
STUB_LSBLK_RC=64
write_efivar "$work/efivar" "$LOADER_UUID"
run_case 1 "mismatch with partial lsblk output is refused" "$esp" "$work/efivar" "lsblk failed"

# 17. Mismatch where loader partition is gone, 2 ESPs exist -> refused.
reset_stubs
STUB_PARTITIONS="$ESP_UUID $ESP_GUID"$'\n'"$OTHER_UUID $ESP_GUID"
write_efivar "$work/efivar" "$LOADER_UUID"
run_case 1 "mismatch with two ESPs present is refused" "$esp" "$work/efivar" "2 EFI System Partition(s)"

# 18. Mismatch where loader partition is gone, 0 ESPs exist -> refused.
reset_stubs
STUB_PARTITIONS=" "
write_efivar "$work/efivar" "$LOADER_UUID"
run_case 1 "mismatch with zero ESPs present is refused" "$esp" "$work/efivar" "0 EFI System Partition(s)"

# 19. Mismatch where loader partition is gone, 1 ESP exists with a different PARTUUID -> refused.
reset_stubs
STUB_PARTITIONS="$OTHER_UUID $ESP_GUID"
write_efivar "$work/efivar" "$LOADER_UUID"
run_case 1 "mismatch with sole ESP carrying a different PARTUUID is refused" "$esp" "$work/efivar" "1 EFI System Partition(s)"

# 20. Mismatch where loader partition is gone and mounted ESP is the sole GPT ESP -> warns and passes.
reset_stubs
STUB_PARTITIONS="$ESP_UUID $ESP_GUID"
write_efivar "$work/efivar" "$LOADER_UUID"
run_case 0 "mismatch with gone loader partition and sole GPT ESP warns and passes" "$esp" "$work/efivar" "WARNING: firmware LoaderDevicePartUUID $LOADER_UUID is gone and $esp ($ESP_UUID)"

# 21. Same sole-ESP fallback when the sole ESP has MBR type 0xef -> warns and passes.
reset_stubs
STUB_PARTITIONS="$ESP_UUID 0xef"
write_efivar "$work/efivar" "$LOADER_UUID"
run_case 0 "mismatch with gone loader partition and sole MBR 0xef ESP warns and passes" "$esp" "$work/efivar" "WARNING: firmware LoaderDevicePartUUID $LOADER_UUID is gone and $esp ($ESP_UUID)"

# 22. Verify mkReconciler.nix runs esp_verify again directly after flock -w 300 9.
if [ -n "$reconciler" ]; then
  case_no=$((case_no + 1))
  if grep -A1 -F 'flock -w 300 9' "$reconciler" | grep -qF 'esp_verify "nixrescue-reconcile-${name}" "$esp"'; then
    echo "ok $case_no: mkReconciler.nix re-verifies ESP directly after acquiring flock"
  else
    echo "FAIL case $case_no: mkReconciler.nix does not call esp_verify directly after flock -w 300 9" >&2
    fail=1
  fi
fi

if [ "$fail" -ne 0 ]; then
  echo "esp-verify: FAILED" >&2
  exit 1
fi
echo "esp-verify: all $case_no tests PASSED"
