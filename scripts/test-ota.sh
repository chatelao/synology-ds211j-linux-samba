#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
OTA_TOTP_SRC="${REPO_ROOT}/br2-external/package/ds211j-ota/src/ota-totp.c"
OTA_CTL="${REPO_ROOT}/br2-external/board/synology/ds211j/rootfs_overlay/usr/local/sbin/ota-ctl"
OTA_CGI="${REPO_ROOT}/br2-external/board/synology/ds211j/rootfs_overlay/srv/ota/www/cgi-bin/ota.cgi"

WORK_DIR=$(mktemp -d)
cleanup() {
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT

pass() {
  echo "[OTA-TEST] PASS: $*"
}

fail() {
  echo "[OTA-TEST] FAIL: $*" >&2
  exit 1
}

assert_eq() {
  local actual="$1"
  local expected="$2"
  local msg="$3"
  if [ "$actual" != "$expected" ]; then
    fail "${msg} (expected='${expected}', actual='${actual}')"
  fi
}

# 1. Compile ota-totp.c with strict warnings as errors
OTA_TOTP_BIN="${WORK_DIR}/ota-totp"
gcc -std=c99 -Wall -Wextra -Werror -O2 "$OTA_TOTP_SRC" -o "$OTA_TOTP_BIN"
pass "Compiled ota-totp.c with -std=c99 -Wall -Wextra -Werror -O2"

# 2. Test all 6 RFC 6238 SHA-1 TOTP test vectors (6-digit truncation)
# RFC 6238 secret: ASCII "12345678901234567890" -> Base32 GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ
RFC_SECRET_FILE="${WORK_DIR}/rfc6238.secret"
printf 'GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ\n' > "$RFC_SECRET_FILE"

RFC_VECTORS=(
  "59:287082"
  "1111111109:081804"
  "1111111111:050471"
  "1234567890:005924"
  "2000000000:279037"
  "20000000000:353130"
)

for entry in "${RFC_VECTORS[@]}"; do
  ts="${entry%%:*}"
  expected="${entry##*:}"
  actual=$("$OTA_TOTP_BIN" generate "$RFC_SECRET_FILE" "$ts")
  assert_eq "$actual" "$expected" "RFC 6238 SHA-1 TOTP vector at T=${ts}"
done
pass "All 6 RFC 6238 SHA-1 TOTP test vectors matched"

# Helper to avoid crossing a 30-second TOTP step boundary mid-phase
wait_for_window() {
  local min_rem="$1"
  local now rem
  now=$(date +%s)
  rem=$((30 - (now % 30)))
  if [ "$rem" -lt "$min_rem" ]; then
    sleep "$rem"
  fi
}

pick_bad_totp() {
  local prev="$1"
  local curr="$2"
  local next="$3"
  local bad="000000"
  while [ "$bad" = "$prev" ] || [ "$bad" = "$curr" ] || [ "$bad" = "$next" ]; do
    bad=$(printf '%06d' $(( (10#$bad + 1) % 1000000 )))
  done
  printf '%s' "$bad"
}

# 3. Test ota-totp verify and replay protection
VERIFY_SECRET_FILE="${WORK_DIR}/verify.secret"
VERIFY_REPLAY_FILE="${WORK_DIR}/verify.last_step"
printf 'JBSWY3DPEHPK3PXP\n' > "$VERIFY_SECRET_FILE"

wait_for_window 5
NOW=$(date +%s)
V_PREV=$("$OTA_TOTP_BIN" generate "$VERIFY_SECRET_FILE" $((NOW - 30)))
V_CURR=$("$OTA_TOTP_BIN" generate "$VERIFY_SECRET_FILE" "$NOW")
V_NEXT=$("$OTA_TOTP_BIN" generate "$VERIFY_SECRET_FILE" $((NOW + 30)))
V_BAD=$(pick_bad_totp "$V_PREV" "$V_CURR" "$V_NEXT")

if "$OTA_TOTP_BIN" verify "$VERIFY_SECRET_FILE" "$V_BAD" "$VERIFY_REPLAY_FILE"; then
  fail "ota-totp verify accepted wrong code (${V_BAD})"
fi
if "$OTA_TOTP_BIN" verify "$VERIFY_SECRET_FILE" "12345" "$VERIFY_REPLAY_FILE"; then
  fail "ota-totp verify accepted non-6-digit code"
fi
if ! "$OTA_TOTP_BIN" verify "$VERIFY_SECRET_FILE" "$V_CURR" "$VERIFY_REPLAY_FILE"; then
  fail "ota-totp verify rejected valid current code"
fi
assert_eq "$(cat "$VERIFY_REPLAY_FILE")" "$((NOW / 30))" "Replay state recorded expected step"

if "$OTA_TOTP_BIN" verify "$VERIFY_SECRET_FILE" "$V_CURR" "$VERIFY_REPLAY_FILE"; then
  fail "ota-totp verify allowed immediate replay of same step"
fi
if "$OTA_TOTP_BIN" verify "$VERIFY_SECRET_FILE" "$V_PREV" "$VERIFY_REPLAY_FILE"; then
  fail "ota-totp verify allowed older step after newer step was recorded"
fi
if ! "$OTA_TOTP_BIN" verify "$VERIFY_SECRET_FILE" "$V_NEXT" "$VERIFY_REPLAY_FILE"; then
  fail "ota-totp verify rejected next step (+30s)"
fi
pass "ota-totp verify & replay protection verified"

# 4. End-to-end sandboxed ota-ctl + ota.cgi tests
export OTA_CONF_DIR="${WORK_DIR}/etc_ota"
export OTA_RUN_DIR="${WORK_DIR}/run"
export OTA_STAGE_DIR="${WORK_DIR}/var_ota"
export OTA_TOTP_BIN

mkdir -p "$OTA_CONF_DIR" "$OTA_RUN_DIR" "$OTA_STAGE_DIR"

CGI_STATUS=""
CGI_BODY=""
run_cgi() {
  local method="$1"
  local target="${2:-}"
  local pass_hdr="${3:-}"
  local totp_hdr="${4:-}"
  local sig_hdr="${5:-}"
  local body_file="${6:-/dev/null}"
  local raw_out="${WORK_DIR}/cgi_raw.out"

  REQUEST_METHOD="$method" \
  HTTP_X_OTA_TARGET="$target" \
  HTTP_X_OTA_PASS="$pass_hdr" \
  HTTP_X_OTA_TOTP="$totp_hdr" \
  HTTP_X_OTA_SIG="$sig_hdr" \
  "$OTA_CGI" < "$body_file" > "$raw_out"

  CGI_STATUS=$(awk 'NR==1 { sub(/\r$/, ""); print $2; exit }' "$raw_out")
  CGI_BODY=$(awk 'BEGIN { body=0 } /^\r?$/ { body=1; next } body { sub(/\r$/, ""); print }' "$raw_out")
}

# 4a. GET before provisioning + POST returning 503
run_cgi "GET"
assert_eq "$CGI_STATUS" "200" "GET before provisioning should return 200"
printf '%s\n' "$CGI_BODY" | grep -q '"configured":false' \
  || fail "GET before provisioning did not report configured:false (${CGI_BODY})"

run_cgi "POST" "firmware" "anything" "000000" "AAAA"
assert_eq "$CGI_STATUS" "503" "POST before provisioning should return 503"
pass "Unprovisioned GET (200, configured:false) and POST (503) verified"

# 4b. Provision via ota-ctl init with password + TOTP secret + ECDSA public key
EC_PRIV="${WORK_DIR}/ota_ec_priv.pem"
EC_PUB="${WORK_DIR}/ota_ec_pub.pem"
openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "$EC_PRIV" 2>/dev/null
openssl pkey -in "$EC_PRIV" -pubout -out "$EC_PUB" 2>/dev/null

OTA_PASS="OtaCiTestPass#2026"
OTA_SECRET="JBSWY3DPEHPK3PXP"
INIT_URI=$("$OTA_CTL" init --pass "$OTA_PASS" --secret "$OTA_SECRET" --pubkey "$EC_PUB")
printf '%s\n' "$INIT_URI" | grep -q "^otpauth://totp/DS211j:admin?secret=${OTA_SECRET}&issuer=DS211j$" \
  || fail "Unexpected otpauth URI from ota-ctl init: ${INIT_URI}"

CTL_STATUS=$("$OTA_CTL" status)
printf '%s\n' "$CTL_STATUS" | grep -q 'pass.hash:   present' || fail "ota-ctl status missing pass.hash"
printf '%s\n' "$CTL_STATUS" | grep -q 'totp.secret: present' || fail "ota-ctl status missing totp.secret"
printf '%s\n' "$CTL_STATUS" | grep -q 'pubkey.pem:  present' || fail "ota-ctl status missing pubkey.pem"
printf '%s\n' "$CTL_STATUS" | grep -q 'tls.pem:     present' || fail "ota-ctl status missing tls.pem"
printf '%s\n' "$CTL_STATUS" | grep -q 'uboot_armed: no' || fail "ota-ctl status unexpected uboot_armed"
pass "Provisioning with ota-ctl init (password + TOTP + ECDSA P-256 pubkey) verified"

# 4c. GET after provisioning
run_cgi "GET"
assert_eq "$CGI_STATUS" "200" "GET after provisioning should return 200"
printf '%s\n' "$CGI_BODY" | grep -q '"configured":true' \
  || fail "GET after provisioning did not report configured:true (${CGI_BODY})"
printf '%s\n' "$CGI_BODY" | grep -q '"uboot_armed":false' \
  || fail "GET after provisioning did not report uboot_armed:false (${CGI_BODY})"
pass "Provisioned GET (200, configured:true) verified"

# Prepare signed firmware payload
FW_BIN="${WORK_DIR}/firmware.bin"
FW_SIG="${WORK_DIR}/firmware.sig"
printf 'DS211J_CI_FIRMWARE_IMAGE_V1_%s\n' "$(date +%s)" > "$FW_BIN"
openssl dgst -sha256 -sign "$EC_PRIV" -out "$FW_SIG" "$FW_BIN"
FW_SIG_B64=$(openssl base64 -A -in "$FW_SIG")
FW_SHA256=$(sha256sum "$FW_BIN" | awk '{print $1}')
BAD_SIG_B64=$(printf 'INVALID_ECDSA_SIGNATURE_DATA' | openssl base64 -A)

# 4d. POST with bad password (401) and bad TOTP (401)
NOW=$(date +%s)
TOTP_PREV=$("$OTA_TOTP_BIN" generate "${OTA_CONF_DIR}/totp.secret" $((NOW - 30)))
TOTP_CURR=$("$OTA_TOTP_BIN" generate "${OTA_CONF_DIR}/totp.secret" "$NOW")
TOTP_NEXT=$("$OTA_TOTP_BIN" generate "${OTA_CONF_DIR}/totp.secret" $((NOW + 30)))
TOTP_BAD=$(pick_bad_totp "$TOTP_PREV" "$TOTP_CURR" "$TOTP_NEXT")

run_cgi "POST" "firmware" "WrongPassword!" "$TOTP_CURR" "$FW_SIG_B64" "$FW_BIN"
assert_eq "$CGI_STATUS" "401" "POST with bad password should return 401"

run_cgi "POST" "firmware" "$OTA_PASS" "$TOTP_BAD" "$FW_SIG_B64" "$FW_BIN"
assert_eq "$CGI_STATUS" "401" "POST with bad TOTP should return 401"
pass "Bad password (401) and bad TOTP (401) rejected"

# 4e. Anchor 30s window for firmware signature/upload/replay/disarmed-uboot phase
wait_for_window 8
NOW=$(date +%s)
TOTP_PREV=$("$OTA_TOTP_BIN" generate "${OTA_CONF_DIR}/totp.secret" $((NOW - 30)))
TOTP_CURR=$("$OTA_TOTP_BIN" generate "${OTA_CONF_DIR}/totp.secret" "$NOW")
TOTP_NEXT=$("$OTA_TOTP_BIN" generate "${OTA_CONF_DIR}/totp.secret" $((NOW + 30)))

# POST with valid TOTP + invalid signature -> 403 and staged files removed
run_cgi "POST" "firmware" "$OTA_PASS" "$TOTP_PREV" "$BAD_SIG_B64" "$FW_BIN"
assert_eq "$CGI_STATUS" "403" "POST with invalid ECDSA signature should return 403"
[ ! -e "${OTA_STAGE_DIR}/staging/upload.bin" ] || fail "Temp upload.bin was not removed after 403"
[ ! -e "${OTA_STAGE_DIR}/staging/upload.sig" ] || fail "Temp upload.sig was not removed after 403"
[ ! -e "${OTA_STAGE_DIR}/staged-firmware.bin" ] || fail "staged-firmware.bin must not exist after 403"
pass "Invalid ECDSA signature rejected (403) and staging files cleaned up"

# POST with valid TOTP + valid signature for firmware -> 200, staged file & .sha256 verified
run_cgi "POST" "firmware" "$OTA_PASS" "$TOTP_CURR" "$FW_SIG_B64" "$FW_BIN"
assert_eq "$CGI_STATUS" "200" "POST with valid firmware and signature should return 200 (${CGI_BODY})"
cmp -s "$FW_BIN" "${OTA_STAGE_DIR}/staged-firmware.bin" \
  || fail "staged-firmware.bin content mismatch"
assert_eq "$(cat "${OTA_STAGE_DIR}/staged-firmware.sha256")" "${FW_SHA256}  staged-firmware.bin" \
  "staged-firmware.sha256 mismatch"
run_cgi "GET"
assert_eq "$CGI_STATUS" "200" "GET after firmware staging should return 200"
printf '%s\n' "$CGI_BODY" | grep -q "\"sha256\":\"${FW_SHA256}\"" \
  || fail "GET after firmware staging missing expected sha256 (${CGI_BODY})"
pass "Valid firmware OTA upload staged (200) and SHA-256 verified"

# POST replaying exact same TOTP code -> 401
run_cgi "POST" "firmware" "$OTA_PASS" "$TOTP_CURR" "$FW_SIG_B64" "$FW_BIN"
assert_eq "$CGI_STATUS" "401" "POST replaying same TOTP code should return 401"
pass "TOTP replay via CGI rejected (401)"

# POST for uboot while disarmed -> 403
run_cgi "POST" "uboot" "$OTA_PASS" "$TOTP_NEXT" "$FW_SIG_B64" "$FW_BIN"
assert_eq "$CGI_STATUS" "403" "POST for uboot while disarmed should return 403"
pass "Disarmed U-Boot OTA upload rejected (403)"

# Reset replay state before armed U-Boot phase: all 3 steps (-1, 0, +1) in the
# current 30s window were consumed above, so resetting avoids a 60s sleep in CI.
rm -f "${OTA_RUN_DIR}/ota.last_step"

# 4f. ota-ctl arm-uboot 60 + invalid .kwb (400) + valid .kwb (200, arm token consumed)
wait_for_window 6
NOW=$(date +%s)
TOTP_PREV=$("$OTA_TOTP_BIN" generate "${OTA_CONF_DIR}/totp.secret" $((NOW - 30)))
TOTP_CURR=$("$OTA_TOTP_BIN" generate "${OTA_CONF_DIR}/totp.secret" "$NOW")
TOTP_NEXT=$("$OTA_TOTP_BIN" generate "${OTA_CONF_DIR}/totp.secret" $((NOW + 30)))

"$OTA_CTL" arm-uboot 60 >/dev/null
CTL_STATUS=$("$OTA_CTL" status)
grep -q 'uboot_armed: yes' <<<"$CTL_STATUS" || fail "ota-ctl status did not report uboot_armed: yes"

BAD_KWB="${WORK_DIR}/bad.kwb"
BAD_KWB_SIG="${WORK_DIR}/bad_kwb.sig"
printf 'NOT_A_KIRKWOOD_KWB_HEADER_0123456789\n' > "$BAD_KWB"
openssl dgst -sha256 -sign "$EC_PRIV" -out "$BAD_KWB_SIG" "$BAD_KWB"
BAD_KWB_SIG_B64=$(openssl base64 -A -in "$BAD_KWB_SIG")

run_cgi "POST" "uboot" "$OTA_PASS" "$TOTP_PREV" "$BAD_KWB_SIG_B64" "$BAD_KWB"
assert_eq "$CGI_STATUS" "400" "POST with invalid .kwb magic should return 400"
[ ! -e "${OTA_STAGE_DIR}/staging/upload.bin" ] || fail "Temp upload.bin was not removed after 400"
[ ! -e "${OTA_STAGE_DIR}/staged-uboot.bin" ] || fail "staged-uboot.bin must not exist after 400"
[ -s "${OTA_RUN_DIR}/allow-uboot-ota" ] || fail "U-Boot arm token should still exist after failed 400 upload"
pass "Invalid .kwb rejected (400) and arm token preserved"

GOOD_KWB="${WORK_DIR}/good.kwb"
GOOD_KWB_SIG="${WORK_DIR}/good_kwb.sig"
printf '\x5a\x00\x00\x00\x00\x00\x00\x00\x01\x00\x00\x00\x00\x00\x00\x00DS211J_UBOOT_KWB\n' > "$GOOD_KWB"
openssl dgst -sha256 -sign "$EC_PRIV" -out "$GOOD_KWB_SIG" "$GOOD_KWB"
GOOD_KWB_SIG_B64=$(openssl base64 -A -in "$GOOD_KWB_SIG")
GOOD_KWB_SHA256=$(sha256sum "$GOOD_KWB" | awk '{print $1}')

run_cgi "POST" "uboot" "$OTA_PASS" "$TOTP_CURR" "$GOOD_KWB_SIG_B64" "$GOOD_KWB"
assert_eq "$CGI_STATUS" "200" "POST with valid .kwb should return 200 (${CGI_BODY})"
cmp -s "$GOOD_KWB" "${OTA_STAGE_DIR}/staged-uboot.bin" \
  || fail "staged-uboot.bin content mismatch"
assert_eq "$(cat "${OTA_STAGE_DIR}/staged-uboot.sha256")" "${GOOD_KWB_SHA256}  staged-uboot.bin" \
  "staged-uboot.sha256 mismatch"
[ ! -e "${OTA_RUN_DIR}/allow-uboot-ota" ] || fail "U-Boot arm token was not consumed after 200"
pass "Valid .kwb U-Boot OTA staged (200) and arm token consumed"

# 4g. Rate-limit lockout (429) after 5 consecutive auth failures
# Note: previous 200 response cleared ota.fail; 5 failures * sleep 2 = ~10s.
for attempt in 1 2 3 4 5; do
  run_cgi "POST" "firmware" "BadPass_${attempt}" "$TOTP_NEXT" "$FW_SIG_B64" "$FW_BIN"
  assert_eq "$CGI_STATUS" "401" "Auth failure #${attempt} should return 401"
done

run_cgi "POST" "firmware" "$OTA_PASS" "$TOTP_NEXT" "$FW_SIG_B64" "$FW_BIN"
assert_eq "$CGI_STATUS" "429" "6th request after 5 auth failures should return 429"
printf '%s\n' "$CGI_BODY" | grep -q 'Too many failed authentication attempts' \
  || fail "429 body missing expected lockout message (${CGI_BODY})"
pass "Rate-limit lockout (429) after 5 consecutive auth failures verified"

echo "[OTA-TEST] ALL OTA TESTS PASSED."
