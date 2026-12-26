#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RDESKCTL="${SCRIPT_DIR}/rdeskctl.sh"

PASS_COUNT=0
FAIL_COUNT=0

SANDBOX="$(mktemp -d)"
cleanup() {
  rm -rf -- "$SANDBOX"
}
trap cleanup EXIT

export RDESK_LIB_DIR="${SANDBOX}/var/lib/rustdesk"
export RDESK_ETC_DIR="${SANDBOX}/etc/rustdesk"
export RDESK_BIN_DIR="${SANDBOX}/usr/local/bin"
export RDESK_SYSTEMD_DIR="${SANDBOX}/etc/systemd/system"
export RDESK_ALLOW_NONROOT="1"
export RDESK_NO_SYSTEMCTL="1"
export RDESK_NO_CHOWN="1"
export RDESK_NO_FIREWALL="1"

pass() {
  PASS_COUNT=$(( PASS_COUNT + 1 ))
  printf '[PASS] %s\n' "$1"
}

fail() {
  FAIL_COUNT=$(( FAIL_COUNT + 1 ))
  printf '[FAIL] %s\n' "$1" >&2
}

assert_eq() {
  local actual="$1"
  local expected="$2"
  local label="$3"
  if [[ "$actual" == "$expected" ]]; then
    pass "$label"
  else
    fail "${label} (expected='${expected}', actual='${actual}')"
  fi
}

assert_contains() {
  local haystack="$1"
  local needle="$2"
  local label="$3"
  if [[ "$haystack" == *"$needle"* ]]; then
    pass "$label"
  else
    fail "${label} (missing '${needle}')"
  fi
}

assert_not_contains() {
  local haystack="$1"
  local needle="$2"
  local label="$3"
  if [[ "$haystack" != *"$needle"* ]]; then
    pass "$label"
  else
    fail "${label} (unexpectedly found '${needle}')"
  fi
}

get_mode() {
  local target="$1"
  if stat -c '%a' "$target" >/dev/null 2>&1; then
    stat -c '%a' "$target"
  else
    stat -f '%Lp' "$target"
  fi
}

decode_reversed_import() {
  local s="$1"
  local rev="" i rem pad=""
  for (( i = ${#s} - 1; i >= 0; i-- )); do
    rev+="${s:i:1}"
  done
  rem=$(( ${#rev} % 4 ))
  if (( rem == 2 )); then
    pad="=="
  elif (( rem == 3 )); then
    pad="="
  fi
  printf '%s%s' "$rev" "$pad" | base64 -d
}

# 1. Syntax & ShellCheck (-x from script dir so sourced file resolves cleanly)
if bash -n "$RDESKCTL" && bash -n "${BASH_SOURCE[0]}"; then
  pass "bash -n syntax check"
else
  fail "bash -n syntax check"
fi

if command -v shellcheck >/dev/null 2>&1; then
  if (cd "$SCRIPT_DIR" && shellcheck -x rdeskctl.sh test_rdeskctl.sh); then
    pass "shellcheck -x zero warnings"
  else
    fail "shellcheck -x reported warnings"
  fi
else
  printf '[SKIP] shellcheck not installed\n'
fi

# Source rdeskctl.sh for direct helper unit tests (trap stays intact)
# shellcheck source=rdeskctl.sh
source "$RDESKCTL"

# 2. Host & exact IP validation (Bash 5.2 / glibc 2.41 safe)
for valid_h in "relay.example.com" "sub-1.my-vps.cn" "localhost" "1.2.3.4" "2001:db8::1" "::1" "[2001:db8::1]" "[::1]"; do
  if is_valid_host "$valid_h"; then
    pass "is_valid_host accepts '${valid_h}'"
  else
    fail "is_valid_host rejected valid host '${valid_h}'"
  fi
done

for bad_h in "" "999.999.999.999" "1.2.3.01" "...." "-bad.example.com" "bad-.example.com" "bad..example.com" "bad host" "bad\"host" "bad\\host" "[not-ipv6]" "2001:db8::1::2" "203.0.113.0/24"; do
  if is_valid_host "$bad_h"; then
    fail "is_valid_host accepted invalid host '${bad_h}'"
  else
    pass "is_valid_host rejects '${bad_h}'"
  fi
done

for valid_ip in "198.51.100.7" "0.0.0.0" "2001:db8::1" "::1" "::ffff:192.0.2.128"; do
  if is_valid_target_ip "$valid_ip"; then
    pass "is_valid_target_ip accepts '${valid_ip}'"
  else
    fail "is_valid_target_ip rejected valid IP '${valid_ip}'"
  fi
done

for bad_ip in "203.0.113.0/24" "2001:db8::/32" "...." "999.1.1.1" "relay.example.com" "[2001:db8::1]" "1:2:3"; do
  if is_valid_target_ip "$bad_ip"; then
    fail "is_valid_target_ip accepted invalid target '${bad_ip}'"
  else
    pass "is_valid_target_ip rejects '${bad_ip}'"
  fi
done

# 3. install --dry-run, option validation & systemd template verification
dry_out="$(bash "$RDESKCTL" install --dry-run \
  --host relay.example.com \
  --version 1.1.16 \
  --single-bw 8 \
  --total-bw 16 \
  --limit-speed 5 \
  --mem-max 64M)"

assert_contains "$dry_out" "ExecStart=${RDESK_BIN_DIR}/hbbs -k _" "dry-run hbbs includes -k _"
assert_contains "$dry_out" "ExecStart=${RDESK_BIN_DIR}/hbbr -k _" "dry-run hbbr includes -k _"
assert_contains "$dry_out" "UMask=0077" "dry-run units set UMask=0077"
assert_not_contains "$dry_out" " -b " "dry-run does not use unsupported -b flag"
assert_not_contains "$dry_out" "BIND=" "dry-run does not set unsupported BIND env"
assert_contains "$dry_out" "MemoryMax=64M" "dry-run MemoryMax=64M"
assert_contains "$dry_out" "MemoryHigh=32M" "dry-run auto MemoryHigh=32M"
assert_contains "$dry_out" "CPUQuota=30%" "dry-run CPUQuota=30%"
assert_contains "$dry_out" "Nice=10" "dry-run Nice=10"
assert_contains "$dry_out" "OOMScoreAdjust=500" "dry-run OOMScoreAdjust=500"
assert_contains "$dry_out" "TasksMax=128" "dry-run TasksMax=128"
assert_contains "$dry_out" "NoNewPrivileges=true" "dry-run NoNewPrivileges=true"
assert_contains "$dry_out" "ProtectSystem=strict" "dry-run ProtectSystem=strict"
assert_contains "$dry_out" "PrivateTmp=true" "dry-run PrivateTmp=true"
assert_contains "$dry_out" "Environment=RUST_LOG=warn" "dry-run RUST_LOG=warn"
assert_contains "$dry_out" "SINGLE_BANDWIDTH=8" "dry-run SINGLE_BANDWIDTH=8"
assert_contains "$dry_out" "TOTAL_BANDWIDTH=16" "dry-run TOTAL_BANDWIDTH=16"
assert_contains "$dry_out" "LIMIT_SPEED=5" "dry-run LIMIT_SPEED=5"
assert_contains "$dry_out" "DOWNGRADE_THRESHOLD=0.66" "dry-run DOWNGRADE_THRESHOLD=0.66"
assert_contains "$dry_out" "DOWNGRADE_START_CHECK=600" "dry-run DOWNGRADE_START_CHECK=600"
assert_contains "$dry_out" "TCP 21115-21117, UDP 21116" "dry-run minimal firewall ports"

if [[ ! -e "$RDESK_ETC_DIR" && ! -e "$RDESK_SYSTEMD_DIR" ]]; then
  pass "dry-run wrote no files"
else
  fail "dry-run unexpectedly created files"
fi

if bash "$RDESKCTL" install --dry-run --host 1.2.3.4 >/dev/null 2>&1; then
  pass "install --dry-run accepts IPv4 --host"
else
  fail "install --dry-run failed for IPv4 --host"
fi

if bash "$RDESKCTL" install --dry-run --host >/dev/null 2>&1; then
  fail "install should reject missing value for --host"
else
  pass "install rejects missing value for --host"
fi

if bash "$RDESKCTL" install --dry-run --mem-max 32M --mem-high 48M >/dev/null 2>&1; then
  fail "install should reject --mem-high > --mem-max"
else
  pass "install rejects --mem-high > --mem-max"
fi

# 4. Prepare sandbox state for export / limit / re-install / backup / restore / block / doctor
mkdir -p "$RDESK_LIB_DIR" "$RDESK_ETC_DIR" "$RDESK_BIN_DIR" "$RDESK_SYSTEMD_DIR"
chmod 0700 "$RDESK_LIB_DIR"
chmod 0750 "$RDESK_ETC_DIR"

TEST_PUB="dGVzdHB1YmtleTEyMzQ1Njc4OTAxMjM0NTY3ODkwMTI="
printf 'FAKE_PRIVATE_KEY_MATERIAL_EXACT' > "${RDESK_LIB_DIR}/id_ed25519"
printf '%s\n' "$TEST_PUB" > "${RDESK_LIB_DIR}/id_ed25519.pub"
chmod 0600 "${RDESK_LIB_DIR}/id_ed25519"
chmod 0644 "${RDESK_LIB_DIR}/id_ed25519.pub"

printf '#!/usr/bin/env bash\nexit 0\n' > "${RDESK_BIN_DIR}/hbbs"
printf '#!/usr/bin/env bash\nexit 0\n' > "${RDESK_BIN_DIR}/hbbr"
chmod 0755 "${RDESK_BIN_DIR}/hbbs" "${RDESK_BIN_DIR}/hbbr"

render_env_content "relay.example.com" 6 12 4 0.66 600 > "${RDESK_ETC_DIR}/server.env"
chmod 0640 "${RDESK_ETC_DIR}/server.env"
render_hbbs_unit "24M" "48M" "30%" > "${RDESK_SYSTEMD_DIR}/rustdesk-hbbs.service"
render_hbbr_unit "24M" "48M" "30%" > "${RDESK_SYSTEMD_DIR}/rustdesk-hbbr.service"

# 5. export: Base64 reverse round-trip, Android config= QR format, Windows CLI
raw_str="$(bash "$RDESKCTL" export --raw)"
assert_not_contains "$raw_str" "config=" "export --raw omits config= prefix"
assert_not_contains "$raw_str" "=" "export --raw strips Base64 = padding"

decoded_json="$(decode_reversed_import "$raw_str")"
expected_json="{\"host\":\"relay.example.com\",\"key\":\"${TEST_PUB}\"}"
assert_eq "$decoded_json" "$expected_json" "export --raw reverses and base64-decodes back to exact JSON"

export_all="$(bash "$RDESKCTL" export)"
assert_contains "$export_all" "config=${expected_json}" "export prints Android config= QR payload"
assert_contains "$export_all" "rustdesk.exe --config ${raw_str}" "export prints Windows one-liner"

# Test graceful --qr fallback without qrencode on PATH
no_qr_bin="${SANDBOX}/no_qr_bin"
mkdir -p "$no_qr_bin"
for cmd in bash tr base64 awk cat dirname mktemp rm grep sed stat; do
  if p="$(command -v "$cmd" 2>/dev/null)"; then
    ln -sf "$p" "${no_qr_bin}/${cmd}"
  fi
done
qr_fallback="$(PATH="$no_qr_bin" bash "$RDESKCTL" export --qr 2>/dev/null)"
assert_eq "$qr_fallback" "config=${expected_json}" "export --qr falls back to plain config= string when qrencode missing"

# 6. limit: atomic update, strict > 0 validation, [Service] placement & re-install preservation
bash "$RDESKCTL" limit \
  --single-bw 10 \
  --total-bw 20 \
  --limit-speed 5 \
  --downgrade-threshold 0.5 \
  --downgrade-start-check 300 \
  --mem-max 64M \
  --cpu-quota 40% >/dev/null

assert_eq "$(env_get SINGLE_BANDWIDTH "${RDESK_ETC_DIR}/server.env")" "10" "limit updates SINGLE_BANDWIDTH"
assert_eq "$(env_get TOTAL_BANDWIDTH "${RDESK_ETC_DIR}/server.env")" "20" "limit updates TOTAL_BANDWIDTH"
assert_eq "$(env_get LIMIT_SPEED "${RDESK_ETC_DIR}/server.env")" "5" "limit updates LIMIT_SPEED"
assert_eq "$(env_get DOWNGRADE_THRESHOLD "${RDESK_ETC_DIR}/server.env")" "0.5" "limit updates DOWNGRADE_THRESHOLD"
assert_eq "$(env_get DOWNGRADE_START_CHECK "${RDESK_ETC_DIR}/server.env")" "300" "limit updates DOWNGRADE_START_CHECK"
assert_eq "$(get_mode "${RDESK_ETC_DIR}/server.env")" "640" "limit preserves 0640 on server.env"
assert_eq "$(unit_get_directive "${RDESK_SYSTEMD_DIR}/rustdesk-hbbr.service" MemoryMax)" "64M" "limit updates hbbr MemoryMax"
assert_eq "$(unit_get_directive "${RDESK_SYSTEMD_DIR}/rustdesk-hbbr.service" MemoryHigh)" "32M" "limit updates hbbr MemoryHigh"
assert_eq "$(unit_get_directive "${RDESK_SYSTEMD_DIR}/rustdesk-hbbr.service" CPUQuota)" "40%" "limit updates hbbr CPUQuota"
assert_eq "$(unit_get_directive "${RDESK_SYSTEMD_DIR}/rustdesk-hbbs.service" MemoryMax)" "64M" "limit updates hbbs MemoryMax"

# Verify repeated install preserves existing limit-tuned values when not explicitly overridden
reinstall_dry="$(bash "$RDESKCTL" install --dry-run)"
assert_contains "$reinstall_dry" "RDESK_HOST=relay.example.com" "re-install preserves existing RDESK_HOST"
assert_contains "$reinstall_dry" "SINGLE_BANDWIDTH=10" "re-install preserves existing SINGLE_BANDWIDTH"
assert_contains "$reinstall_dry" "TOTAL_BANDWIDTH=20" "re-install preserves existing TOTAL_BANDWIDTH"
assert_contains "$reinstall_dry" "LIMIT_SPEED=5" "re-install preserves existing LIMIT_SPEED"
assert_contains "$reinstall_dry" "DOWNGRADE_THRESHOLD=0.5" "re-install preserves existing DOWNGRADE_THRESHOLD"
assert_contains "$reinstall_dry" "DOWNGRADE_START_CHECK=300" "re-install preserves existing DOWNGRADE_START_CHECK"
assert_contains "$reinstall_dry" "MemoryMax=64M" "re-install preserves existing MemoryMax"
assert_contains "$reinstall_dry" "MemoryHigh=32M" "re-install preserves existing MemoryHigh"
assert_contains "$reinstall_dry" "CPUQuota=40%" "re-install preserves existing CPUQuota"

# Verify missing directive is inserted under [Service], not under [Install]
unit_test_file="${SANDBOX}/unit-section-test.service"
cat <<'EOF' > "$unit_test_file"
[Unit]
Description=Test

[Service]
ExecStart=/usr/local/bin/hbbr -k _

[Install]
WantedBy=multi-user.target
EOF
update_unit_directive "$unit_test_file" "MemoryMax" "48M"
section_of_mem="$(awk '/^\[/ { sec=$0 } /^MemoryMax=48M$/ { print sec }' "$unit_test_file")"
assert_eq "$section_of_mem" "[Service]" "update_unit_directive inserts missing directive inside [Service]"

for bad_bw in 0 0.0 -5 abc; do
  if bash "$RDESKCTL" limit --single-bw "$bad_bw" >/dev/null 2>&1; then
    fail "limit should reject --single-bw ${bad_bw}"
  else
    pass "limit rejects --single-bw ${bad_bw}"
  fi
done

if bash "$RDESKCTL" limit --downgrade-start-check 0 >/dev/null 2>&1; then
  fail "limit should reject --downgrade-start-check 0"
else
  pass "limit rejects --downgrade-start-check 0"
fi

if bash "$RDESKCTL" limit --mem-high 128M >/dev/null 2>&1; then
  fail "limit should reject --mem-high exceeding existing MemoryMax"
else
  pass "limit rejects --mem-high exceeding existing MemoryMax"
fi

# 7. backup & restore permissions, byte-exact recovery & path traversal defense
backup_tar="${SANDBOX}/rdesk-backup.tar.gz"
orig_key_sha="$(sha256_of_file "${RDESK_LIB_DIR}/id_ed25519")"
bash "$RDESKCTL" backup "$backup_tar" >/dev/null
assert_eq "$(get_mode "$backup_tar")" "600" "backup archive mode is 0600"

printf 'CORRUPTED\n' > "${RDESK_LIB_DIR}/id_ed25519"
rm -f "${RDESK_ETC_DIR}/server.env"

bash "$RDESKCTL" restore "$backup_tar" >/dev/null
restored_key_sha="$(sha256_of_file "${RDESK_LIB_DIR}/id_ed25519")"
assert_eq "$restored_key_sha" "$orig_key_sha" "restore recovers byte-exact id_ed25519"
assert_eq "$(get_mode "${RDESK_LIB_DIR}/id_ed25519")" "600" "restore enforces 0600 on id_ed25519"
assert_eq "$(get_mode "${RDESK_ETC_DIR}/server.env")" "640" "restore enforces 0640 on server.env"
assert_eq "$(env_get SINGLE_BANDWIDTH "${RDESK_ETC_DIR}/server.env")" "10" "restore recovers server.env values"

evil_dir="${SANDBOX}/evil"
mkdir -p "${evil_dir}/sub"
printf 'x' > "${evil_dir}/evil.txt"
evil_tar="${SANDBOX}/evil.tar.gz"
tar -czf "$evil_tar" -C "${evil_dir}/sub" ../evil.txt 2>/dev/null || true
if [[ -f "$evil_tar" ]]; then
  if bash "$RDESKCTL" restore "$evil_tar" >/dev/null 2>&1; then
    fail "restore should reject tar archive with path traversal"
  else
    pass "restore rejects tar archive with path traversal"
  fi
fi

# 8. block add / dedup / exact IP only / restart notice / list / remove
block_add_out="$(bash "$RDESKCTL" block add 198.51.100.7)"
assert_contains "$block_add_out" "restart hbbr manually" "block add prints manual restart hint when systemctl disabled"
bash "$RDESKCTL" block add 198.51.100.7 >/dev/null
bash "$RDESKCTL" block add --type blacklist 2001:db8::1 >/dev/null

if bash "$RDESKCTL" block add 203.0.113.0/24 >/dev/null 2>&1; then
  fail "block add should reject CIDR 203.0.113.0/24"
else
  pass "block add rejects CIDR 203.0.113.0/24"
fi

if bash "$RDESKCTL" block add "...." >/dev/null 2>&1; then
  fail "block add should reject malformed '....'"
else
  pass "block add rejects malformed '....'"
fi

bl_count="$(wc -l < "${RDESK_LIB_DIR}/blocklist.txt" | tr -d ' ')"
assert_eq "$bl_count" "1" "block add deduplicates entries"

block_list_out="$(bash "$RDESKCTL" block list)"
assert_contains "$block_list_out" "198.51.100.7" "block list displays blocklist IPv4 entry"
assert_contains "$block_list_out" "2001:db8::1" "block list displays blacklist IPv6 entry"

block_rm_out="$(bash "$RDESKCTL" block remove 198.51.100.7)"
assert_contains "$block_rm_out" "restart hbbr manually" "block remove prints manual restart hint when systemctl disabled"
bl_after="$(wc -l < "${RDESK_LIB_DIR}/blocklist.txt" | tr -d ' ')"
assert_eq "$bl_after" "0" "block remove clears last entry cleanly"

# 9. status & doctor checks (private key 0600 auto-fix + detection of missing -k _ in hbbr)
status_out="$(bash "$RDESKCTL" status)"
assert_contains "$status_out" "SINGLE_BANDWIDTH=10 Mb/s" "status prints configured bandwidth limits"

chmod 0644 "${RDESK_LIB_DIR}/id_ed25519"
doctor_fix_out="$(bash "$RDESKCTL" doctor)"
assert_contains "$doctor_fix_out" "fixed to 0600" "doctor tightens loose 0644 private key to 0600"
assert_eq "$(get_mode "${RDESK_LIB_DIR}/id_ed25519")" "600" "doctor left id_ed25519 at mode 0600"

if bash "$RDESKCTL" doctor >/dev/null; then
  pass "doctor passes on valid sandbox config"
else
  fail "doctor failed unexpectedly on valid sandbox config"
fi

sed 's|hbbr -k _|hbbr|' "${RDESK_SYSTEMD_DIR}/rustdesk-hbbr.service" > "${SANDBOX}/hbbr.bad"
mv "${SANDBOX}/hbbr.bad" "${RDESK_SYSTEMD_DIR}/rustdesk-hbbr.service"
if doctor_bad="$(bash "$RDESKCTL" doctor 2>&1)"; then
  fail "doctor should fail when hbbr lacks -k _"
else
  assert_contains "$doctor_bad" "Missing '-k _' in rustdesk-hbbr.service" "doctor flags missing -k _ on hbbr"
fi

# 10. SHA256 verification & realistic single-line compact GitHub Release JSON parsing
sample_file="${SANDBOX}/payload.bin"
printf 'rustdesk-test-payload' > "$sample_file"
good_sha="$(sha256_of_file "$sample_file")"
deb_sha="1111111111111111111111111111111111111111111111111111111111111111"
arm_sha="3333333333333333333333333333333333333333333333333333333333333333"
decoy_sha="9999999999999999999999999999999999999999999999999999999999999999"
bad_sha="0000000000000000000000000000000000000000000000000000000000000000"

if verify_sha256_file "$sample_file" "$good_sha"; then
  pass "verify_sha256_file accepts valid hash"
else
  fail "verify_sha256_file rejected valid hash"
fi

if verify_sha256_file "$sample_file" "$bad_sha" 2>/dev/null; then
  fail "verify_sha256_file accepted wrong hash"
else
  pass "verify_sha256_file rejects wrong hash"
fi

# Realistic single-line compact GitHub API response:
# - .deb asset comes FIRST with a different digest
# - body contains a decoy "assets":[...] string
# - target .zip has nested uploader with decoy digest and reversed field order (digest before name)
compact_release_json="{\"url\":\"https://api.github.com/repos/rustdesk/rustdesk-server/releases/1\",\"tag_name\":\"1.1.16\",\"body\":\"notes with \\\"assets\\\":[{\\\"name\\\":\\\"rustdesk-server-linux-amd64.zip\\\",\\\"digest\\\":\\\"sha256:${decoy_sha}\\\"}]\",\"assets\":[{\"url\":\"https://api.github.com/repos/rustdesk/rustdesk-server/releases/assets/101\",\"id\":101,\"name\":\"rustdesk-server-hbbr_1.1.16_amd64.deb\",\"uploader\":{\"login\":\"rustdesk\",\"name\":\"wrong\"},\"digest\":\"sha256:${deb_sha}\",\"browser_download_url\":\"https://github.com/rustdesk/rustdesk-server/releases/download/1.1.16/rustdesk-server-hbbr_1.1.16_amd64.deb\"},{\"url\":\"https://api.github.com/repos/rustdesk/rustdesk-server/releases/assets/102\",\"id\":102,\"digest\":\"sha256:${good_sha}\",\"uploader\":{\"login\":\"rustdesk\",\"digest\":\"sha256:${decoy_sha}\"},\"name\":\"rustdesk-server-linux-amd64.zip\",\"browser_download_url\":\"https://github.com/rustdesk/rustdesk-server/releases/download/1.1.16/rustdesk-server-linux-amd64.zip\"},{\"url\":\"https://api.github.com/repos/rustdesk/rustdesk-server/releases/assets/103\",\"id\":103,\"name\":\"rustdesk-server-linux-arm64v8.zip\",\"digest\":\"sha256:${arm_sha}\",\"browser_download_url\":\"https://github.com/rustdesk/rustdesk-server/releases/download/1.1.16/rustdesk-server-linux-arm64v8.zip\"}]}"

expected_amd64_url="https://github.com/rustdesk/rustdesk-server/releases/download/1.1.16/rustdesk-server-linux-amd64.zip"
expected_arm64_url="https://github.com/rustdesk/rustdesk-server/releases/download/1.1.16/rustdesk-server-linux-arm64v8.zip"

# Test both default parser (auto) AND pure awk parser explicitly
for parser_mode in auto awk; do
  RDESK_JSON_PARSER="$parser_mode"
  assert_eq "$(extract_release_asset_url "$compact_release_json" "amd64")" \
    "$expected_amd64_url" \
    "compact JSON (${parser_mode}): selects amd64 zip URL"
  assert_eq "$(extract_release_sha256 "$compact_release_json" "rustdesk-server-linux-amd64.zip")" \
    "$good_sha" \
    "compact JSON (${parser_mode}): extracts exact amd64 zip digest (not .deb or decoy)"
  assert_eq "$(extract_release_asset_url "$compact_release_json" "arm64v8")" \
    "$expected_arm64_url" \
    "compact JSON (${parser_mode}): selects arm64v8 zip URL"
  assert_eq "$(extract_release_sha256 "$compact_release_json" "rustdesk-server-linux-arm64v8.zip")" \
    "$arm_sha" \
    "compact JSON (${parser_mode}): extracts exact arm64v8 zip digest"
done
RDESK_JSON_PARSER="auto"

mock_json_body="$(cat <<EOF
{
  "body": "Checksums:\\n${good_sha}  rustdesk-server-linux-amd64.zip\\n"
}
EOF
)"
assert_eq "$(extract_release_sha256 "$mock_json_body" "rustdesk-server-linux-amd64.zip")" \
  "$good_sha" \
  "extract_release_sha256 parses fallback release body checksum"

# 11. uninstall safety guard, preserve keys, and --purge cleanup
if RDESK_LIB_DIR="/etc" bash "$RDESKCTL" uninstall --purge >/dev/null 2>&1; then
  fail "uninstall --purge should refuse unsafe system path /etc"
else
  pass "uninstall --purge refuses unsafe system path /etc"
fi

bash "$RDESKCTL" uninstall >/dev/null
if [[ ! -e "${RDESK_BIN_DIR}/hbbs" && -f "${RDESK_LIB_DIR}/id_ed25519" ]]; then
  pass "uninstall removes binaries while preserving keys"
else
  fail "uninstall did not preserve keys or remove binaries"
fi

bash "$RDESKCTL" uninstall --purge --no-firewall >/dev/null
if [[ ! -e "$RDESK_LIB_DIR" && ! -e "$RDESK_ETC_DIR" ]]; then
  pass "uninstall --purge removes data and config directories"
else
  fail "uninstall --purge left files behind"
fi

printf '\nTotal: %d passed, %d failed\n' "$PASS_COUNT" "$FAIL_COUNT"
if (( FAIL_COUNT > 0 )); then
  exit 1
fi
