#!/bin/sh
set -eu

PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
export PATH

OTA_CONF_DIR="${OTA_CONF_DIR:-/etc/ota}"
OTA_RUN_DIR="${OTA_RUN_DIR:-/run}"
OTA_STAGE_DIR="${OTA_STAGE_DIR:-/var/lib/ota}"
OTA_TOTP_BIN="${OTA_TOTP_BIN:-/usr/local/bin/ota-totp}"

OTA_ETC="${OTA_CONF_DIR}"
PASS_FILE="${OTA_ETC}/pass.hash"
TOTP_FILE="${OTA_ETC}/totp.secret"
PUBKEY_FILE="${OTA_ETC}/pubkey.pem"

OTA_VAR="${OTA_STAGE_DIR}"
STAGING_DIR="${OTA_VAR}/staging"
STAGE_BIN="${STAGING_DIR}/upload.bin"
STAGE_SIG="${STAGING_DIR}/upload.sig"

FAIL_FILE="${OTA_RUN_DIR}/ota.fail"
REPLAY_FILE="${OTA_RUN_DIR}/ota.last_step"
UBOOT_ARM_FILE="${OTA_RUN_DIR}/allow-uboot-ota"

json_escape() {
  printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g' | tr -d '\r\n'
}

send_json() {
  status_line="$1"
  json_body="$2"
  printf 'Status: %s\r\nContent-Type: application/json\r\nCache-Control: no-store\r\n\r\n%s\n' \
    "$status_line" "$json_body"
}

is_uint() {
  case "$1" in
    ''|*[!0-9]*) return 1 ;;
    *) return 0 ;;
  esac
}

is_configured() {
  [ -s "$PASS_FILE" ] && [ -s "$TOTP_FILE" ] && [ -s "$PUBKEY_FILE" ]
}

check_uboot_armed() {
  now_ts="$1"
  if [ ! -s "$UBOOT_ARM_FILE" ]; then
    return 1
  fi
  exp_ts=$(tr -d ' \t\r\n' < "$UBOOT_ARM_FILE" 2>/dev/null || printf '')
  if ! is_uint "$exp_ts"; then
    return 1
  fi
  if [ "$now_ts" -le "$exp_ts" ]; then
    printf '%s' "$((exp_ts - now_ts))"
    return 0
  fi
  return 1
}

staged_json_entry() {
  t="$1"
  bin_path="${OTA_VAR}/staged-${t}.bin"
  sha_path="${OTA_VAR}/staged-${t}.sha256"
  if [ -f "$bin_path" ]; then
    sha_val=""
    if [ -s "$sha_path" ]; then
      sha_val=$(awk '{print $1}' "$sha_path" 2>/dev/null || printf '')
    fi
    if [ -z "$sha_val" ]; then
      sha_val=$(sha256sum "$bin_path" | awk '{print $1}')
    fi
    sz_val=$(wc -c < "$bin_path" | tr -d ' ')
    printf '{"size":%s,"sha256":"%s"}' "$sz_val" "$(json_escape "$sha_val")"
  else
    printf 'null'
  fi
}

handle_get() {
  now_ts=$(date +%s)
  host_val=$(hostname 2>/dev/null || cat /proc/sys/kernel/hostname 2>/dev/null || printf 'ds211j')
  kern_val=$(uname -r 2>/dev/null || printf 'unknown')

  cfg_bool="false"
  if is_configured; then
    cfg_bool="true"
  fi

  uboot_bool="false"
  uboot_rem=0
  if rem_tmp=$(check_uboot_armed "$now_ts"); then
    uboot_bool="true"
    uboot_rem="$rem_tmp"
  fi

  fw_json=$(staged_json_entry "firmware")
  ub_json=$(staged_json_entry "uboot")

  send_json "200 OK" "$(printf \
    '{"hostname":"%s","kernel":"%s","configured":%s,"uboot_armed":%s,"uboot_arm_expires_in":%s,"staged":{"firmware":%s,"uboot":%s}}' \
    "$(json_escape "$host_val")" \
    "$(json_escape "$kern_val")" \
    "$cfg_bool" \
    "$uboot_bool" \
    "$uboot_rem" \
    "$fw_json" \
    "$ub_json")"
}

record_auth_failure() {
  fail_msg="$1"
  cur_count="$2"
  new_count=$((cur_count + 1))
  fail_ts=$(date +%s)
  tmp_fail="${FAIL_FILE}.tmp.$$"
  printf '%s %s\n' "$new_count" "$fail_ts" > "$tmp_fail"
  chmod 0600 "$tmp_fail"
  mv -f "$tmp_fail" "$FAIL_FILE"
  sleep 2
  send_json "401 Unauthorized" "{\"error\":\"$(json_escape "$fail_msg")\"}"
  exit 0
}

verify_password() {
  candidate="$1"
  if [ -z "$candidate" ] || [ ! -r "$PASS_FILE" ]; then
    return 1
  fi
  IFS=: read -r salt expected_hex < "$PASS_FILE" || return 1
  if [ -z "$salt" ] || [ -z "$expected_hex" ]; then
    return 1
  fi
  actual_hex=$(printf '%s:%s' "$salt" "$candidate" | openssl dgst -sha256 2>/dev/null | awk '{print $NF}')
  if [ -z "$actual_hex" ] || [ "${#actual_hex}" -ne "${#expected_hex}" ]; then
    return 1
  fi
  [ "$actual_hex" = "$expected_hex" ]
}

handle_post() {
  now_ts=$(date +%s)
  fail_count=0

  # 1. Rate limit / lockout check (5 failures -> 429 for 300s)
  if [ -f "$FAIL_FILE" ]; then
    raw_count=""
    raw_ts=""
    read -r raw_count raw_ts < "$FAIL_FILE" || true
    if is_uint "$raw_count" && is_uint "$raw_ts"; then
      if [ "$raw_count" -ge 5 ]; then
        elapsed=$((now_ts - raw_ts))
        if [ "$elapsed" -ge 0 ] && [ "$elapsed" -lt 300 ]; then
          retry_after=$((300 - elapsed))
          send_json "429 Too Many Requests" \
            "{\"error\":\"Too many failed authentication attempts. Locked out.\",\"retry_after\":${retry_after}}"
          exit 0
        fi
        rm -f "$FAIL_FILE"
        fail_count=0
      else
        fail_count="$raw_count"
      fi
    else
      rm -f "$FAIL_FILE"
    fi
  fi

  # 2. Check provisioning
  if ! is_configured; then
    send_json "503 Service Unavailable" '{"error":"OTA server is not provisioned. Run ota-ctl init first."}'
    exit 0
  fi

  # 3. Verify password
  ota_pass="${HTTP_X_OTA_PASS:-}"
  if ! verify_password "$ota_pass"; then
    record_auth_failure "Invalid OTA password" "$fail_count"
  fi

  # 4. Verify TOTP with replay protection
  ota_totp="${HTTP_X_OTA_TOTP:-}"
  if [ -z "$ota_totp" ] || ! "$OTA_TOTP_BIN" verify "$TOTP_FILE" "$ota_totp" "$REPLAY_FILE"; then
    record_auth_failure "Invalid or replayed TOTP code" "$fail_count"
  fi

  # 5. Validate target and U-Boot arming
  target="${HTTP_X_OTA_TARGET:-firmware}"
  case "$target" in
    firmware) ;;
    uboot)
      if ! check_uboot_armed "$now_ts" >/dev/null; then
        send_json "403 Forbidden" '{"error":"U-Boot OTA is not armed. Run ota-ctl arm-uboot via SSH first."}'
        exit 0
      fi
      ;;
    *)
      send_json "400 Bad Request" '{"error":"Invalid X-OTA-Target (expected firmware or uboot)"}'
      exit 0
      ;;
  esac

  # 6. Stream raw POST body directly to staging file (no RAM buffering)
  mkdir -p "$STAGING_DIR"
  rm -f "$STAGE_BIN" "$STAGE_SIG"
  cat > "$STAGE_BIN"

  if [ ! -s "$STAGE_BIN" ]; then
    rm -f "$STAGE_BIN"
    send_json "400 Bad Request" '{"error":"Empty upload payload"}'
    exit 0
  fi

  # 7. Decode and verify cryptographic signature
  sig_b64=$(printf '%s' "${HTTP_X_OTA_SIG:-}" | tr -d ' \t\r\n')
  if [ -z "$sig_b64" ]; then
    rm -f "$STAGE_BIN"
    send_json "403 Forbidden" '{"error":"Missing X-OTA-Sig header"}'
    exit 0
  fi

  if ! printf '%s' "$sig_b64" | openssl base64 -d -A > "$STAGE_SIG" 2>/dev/null || [ ! -s "$STAGE_SIG" ]; then
    rm -f "$STAGE_BIN" "$STAGE_SIG"
    send_json "403 Forbidden" '{"error":"Malformed base64 signature"}'
    exit 0
  fi

  if ! openssl dgst -sha256 -verify "$PUBKEY_FILE" -signature "$STAGE_SIG" "$STAGE_BIN" >/dev/null 2>&1; then
    rm -f "$STAGE_BIN" "$STAGE_SIG"
    send_json "403 Forbidden" '{"error":"Cryptographic signature verification failed"}'
    exit 0
  fi

  # 8. If target is uboot, verify Kirkwood .kwb magic header
  if [ "$target" = "uboot" ]; then
    bin_size=$(wc -c < "$STAGE_BIN" | tr -d ' ')
    magic_b0=$(dd if="$STAGE_BIN" bs=1 count=1 2>/dev/null | od -An -tx1 | tr -d ' \t\r\n')
    magic_b8=$(dd if="$STAGE_BIN" bs=1 skip=8 count=1 2>/dev/null | od -An -tx1 | tr -d ' \t\r\n')
    kwb_ok=0
    if [ "$bin_size" -ge 16 ]; then
      case "$magic_b0" in
        5a|8b|78)
          case "$magic_b8" in
            00|01) kwb_ok=1 ;;
          esac
          ;;
      esac
    fi
    if [ "$kwb_ok" -ne 1 ]; then
      rm -f "$STAGE_BIN" "$STAGE_SIG"
      send_json "400 Bad Request" '{"error":"Invalid Kirkwood .kwb magic header"}'
      exit 0
    fi
  fi

  # 9. Stage verified artifact, record SHA-256, clear fail state, consume uboot arm
  final_bin="${OTA_VAR}/staged-${target}.bin"
  final_sha="${OTA_VAR}/staged-${target}.sha256"

  mv -f "$STAGE_BIN" "$final_bin"
  rm -f "$STAGE_SIG"
  chmod 0644 "$final_bin"

  sha_hex=$(sha256sum "$final_bin" | awk '{print $1}')
  printf '%s  staged-%s.bin\n' "$sha_hex" "$target" > "$final_sha"
  chmod 0644 "$final_sha"

  rm -f "$FAIL_FILE"
  if [ "$target" = "uboot" ]; then
    rm -f "$UBOOT_ARM_FILE"
    next_steps="Staged verified U-Boot .kwb. Inspect via SSH and flash carefully after verification."
  else
    next_steps="Staged verified firmware image at ${final_bin}. Apply via SSH maintenance procedure."
  fi

  final_size=$(wc -c < "$final_bin" | tr -d ' ')
  send_json "200 OK" "$(printf \
    '{"status":"staged","target":"%s","size":%s,"sha256":"%s","path":"%s","next_steps":"%s"}' \
    "$(json_escape "$target")" \
    "$final_size" \
    "$(json_escape "$sha_hex")" \
    "$(json_escape "$final_bin")" \
    "$(json_escape "$next_steps")")"
}

case "${REQUEST_METHOD:-GET}" in
  GET)
    handle_get
    ;;
  POST)
    handle_post
    ;;
  *)
    send_json "405 Method Not Allowed" '{"error":"Only GET and POST are supported"}'
    ;;
esac
