#!/usr/bin/env bash
set -euo pipefail

readonly RDESKCTL_VERSION="1.1.0"
readonly GITHUB_REPO="rustdesk/rustdesk-server"
readonly DEFAULT_FALLBACK_VERSION="1.1.16"

RDESK_USER="${RDESK_USER:-rustdesk}"
RDESK_GROUP="${RDESK_GROUP:-rustdesk}"
RDESK_LIB_DIR="${RDESK_LIB_DIR:-/var/lib/rustdesk}"
RDESK_ETC_DIR="${RDESK_ETC_DIR:-/etc/rustdesk}"
RDESK_BIN_DIR="${RDESK_BIN_DIR:-/usr/local/bin}"
RDESK_SYSTEMD_DIR="${RDESK_SYSTEMD_DIR:-/etc/systemd/system}"

# Sandbox testing toggles (default 0 / auto for production)
RDESK_ALLOW_NONROOT="${RDESK_ALLOW_NONROOT:-0}"
RDESK_NO_SYSTEMCTL="${RDESK_NO_SYSTEMCTL:-0}"
RDESK_NO_CHOWN="${RDESK_NO_CHOWN:-0}"
RDESK_NO_FIREWALL="${RDESK_NO_FIREWALL:-0}"
RDESK_JSON_PARSER="${RDESK_JSON_PARSER:-auto}"

# Default tuning for low-memory VPS (~200 MB free)
DEFAULT_SINGLE_BW="6"
DEFAULT_TOTAL_BW="12"
DEFAULT_LIMIT_SPEED="4"
DEFAULT_DOWNGRADE_THRESHOLD="0.66"
DEFAULT_DOWNGRADE_START_CHECK="600"
DEFAULT_MEM_MAX="48M"
DEFAULT_CPU_QUOTA="30%"
DEFAULT_NICE="10"
DEFAULT_OOM_SCORE="500"
DEFAULT_TASKS_MAX="128"

declare -a CLEANUP_PATHS=()

cleanup_temps() {
  local p
  if (( ${#CLEANUP_PATHS[@]} > 0 )); then
    for p in "${CLEANUP_PATHS[@]}"; do
      if [[ -n "$p" && "$p" != "/" && ( -e "$p" || -L "$p" ) ]]; then
        rm -rf -- "$p"
      fi
    done
  fi
}

register_cleanup() {
  CLEANUP_PATHS+=("$1")
}

log_info() {
  printf '[INFO] %s\n' "$1"
}

log_warn() {
  printf '[WARN] %s\n' "$1" >&2
}

die() {
  printf '[ERR] %s\n' "$1" >&2
  exit 1
}

require_cmd() {
  if ! command -v "$1" >/dev/null 2>&1; then
    die "Missing required command: $1"
  fi
}

require_opt_arg() {
  local opt="$1"
  local argc="$2"
  if (( argc < 2 )); then
    die "Option ${opt} requires a value"
  fi
}

require_root() {
  if [[ "$RDESK_ALLOW_NONROOT" == "1" ]]; then
    return 0
  fi
  if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    die "This command must be run as root (use sudo)."
  fi
}

systemctl_enabled() {
  [[ "$RDESK_NO_SYSTEMCTL" != "1" ]] && command -v systemctl >/dev/null 2>&1
}

run_systemctl() {
  if systemctl_enabled; then
    systemctl "$@"
  fi
}

chown_if_allowed() {
  local owner="$1"
  local target="$2"
  if [[ "$RDESK_NO_CHOWN" == "1" ]]; then
    return 0
  fi
  chown "$owner" "$target"
}

file_mode() {
  local target="$1"
  if stat -c '%a' "$target" >/dev/null 2>&1; then
    stat -c '%a' "$target"
  else
    stat -f '%Lp' "$target"
  fi
}

is_positive_number() {
  local val="${1:-}"
  local re='^([0-9]+(\.[0-9]+)?|\.[0-9]+)$'
  if [[ ! "$val" =~ $re ]]; then
    return 1
  fi
  awk -v v="$val" 'BEGIN { exit !(v + 0 > 0) }'
}

is_positive_int() {
  local val="${1:-}"
  local re='^[1-9][0-9]*$'
  [[ "$val" =~ $re ]]
}

is_valid_mem() {
  local val="${1:-}"
  local re='^[1-9][0-9]*[MG]$'
  [[ "$val" =~ $re ]]
}

is_valid_cpu_quota() {
  local val="${1:-}"
  local re='^[1-9][0-9]*%$'
  [[ "$val" =~ $re ]]
}

mem_to_mb() {
  local mem="$1"
  local unit="${mem: -1}"
  local num="${mem%?}"
  if [[ "$unit" == "G" ]]; then
    printf '%s' $(( num * 1024 ))
  else
    printf '%s' $(( num ))
  fi
}

calc_mem_high() {
  local mem_max="$1"
  local mb high
  mb="$(mem_to_mb "$mem_max")"
  high=$(( mb / 2 ))
  if (( high < 8 )); then
    high=8
  fi
  if (( high > mb )); then
    high="$mb"
  fi
  printf '%sM' "$high"
}

is_valid_ipv4() {
  local ip="${1:-}"
  local re='^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$'
  [[ "$ip" =~ $re ]] || return 1

  local IFS='.'
  local -a octets=()
  read -r -a octets <<< "$ip"
  (( ${#octets[@]} == 4 )) || return 1

  local o
  for o in "${octets[@]}"; do
    if (( ${#o} == 0 || ${#o} > 3 )); then
      return 1
    fi
    if (( ${#o} > 1 )) && [[ "$o" == 0* ]]; then
      return 1
    fi
    if (( 10#$o > 255 )); then
      return 1
    fi
  done
  return 0
}

validate_ipv6_groups() {
  local part="$1"
  if [[ -z "$part" ]]; then
    printf '0'
    return 0
  fi
  if [[ "$part" == :* || "$part" == *: || "$part" == *::* ]]; then
    return 1
  fi
  local IFS=':'
  local -a groups=()
  read -r -a groups <<< "$part"
  local hex_re='^[0-9a-fA-F]+$'
  local g
  for g in "${groups[@]}"; do
    if (( ${#g} < 1 || ${#g} > 4 )) || [[ ! "$g" =~ $hex_re ]]; then
      return 1
    fi
  done
  printf '%s' "${#groups[@]}"
}

is_valid_ipv6() {
  local ip="${1:-}"
  local chars_re='^[0-9a-fA-F:.]+$'
  [[ -n "$ip" && "$ip" == *:* && "$ip" =~ $chars_re ]] || return 1

  local work="$ip"
  if [[ "$work" == *.* ]]; then
    local v4_tail="${work##*:}"
    is_valid_ipv4 "$v4_tail" || return 1
    # Replace validated trailing IPv4 with two 16-bit groups
    work="${work%:*}:0:0"
  fi

  local pure_re='^[0-9a-fA-F:]+$'
  [[ "$work" =~ $pure_re ]] || return 1
  [[ "$work" != *:::* ]] || return 1

  local without_dc="${work//::/}"
  local dc_count=$(( (${#work} - ${#without_dc}) / 2 ))
  if (( dc_count > 1 )); then
    return 1
  fi

  local left="" right=""
  if (( dc_count == 1 )); then
    left="${work%%::*}"
    right="${work#*::}"
  else
    left="$work"
    right=""
  fi

  local left_cnt right_cnt total
  left_cnt="$(validate_ipv6_groups "$left")" || return 1
  right_cnt="$(validate_ipv6_groups "$right")" || return 1
  total=$(( left_cnt + right_cnt ))

  if (( dc_count == 0 )); then
    (( total == 8 ))
  else
    (( total <= 7 ))
  fi
}

is_valid_domain() {
  local d="${1:-}"
  if (( ${#d} == 0 || ${#d} > 253 )); then
    return 1
  fi
  local chars_re='^[A-Za-z0-9.-]+$'
  [[ "$d" =~ $chars_re ]] || return 1
  [[ "$d" != .* && "$d" != *. && "$d" != *..* ]] || return 1

  local IFS='.'
  local -a labels=()
  read -r -a labels <<< "$d"
  (( ${#labels[@]} >= 1 )) || return 1

  local lbl
  for lbl in "${labels[@]}"; do
    if (( ${#lbl} < 1 || ${#lbl} > 63 )); then
      return 1
    fi
    if [[ "$lbl" == -* || "$lbl" == *- ]]; then
      return 1
    fi
  done

  # Final label must contain at least one letter so invalid numeric strings (e.g. 999.999.999.999) fail
  local last_lbl="${labels[${#labels[@]} - 1]}"
  local alpha_re='[A-Za-z]'
  [[ "$last_lbl" =~ $alpha_re ]]
}

is_valid_host() {
  local val="${1:-}"
  [[ -n "$val" ]] || return 1

  if [[ "$val" == \[*\] ]]; then
    local inner="${val#\[}"
    inner="${inner%\]}"
    is_valid_ipv6 "$inner"
    return $?
  fi

  is_valid_ipv4 "$val" || is_valid_ipv6 "$val" || is_valid_domain "$val"
}

is_valid_target_ip() {
  local val="${1:-}"
  is_valid_ipv4 "$val" || is_valid_ipv6 "$val"
}

is_safe_purge_dir() {
  local dir="${1:-}"
  if [[ -z "$dir" || "$dir" != /* ]]; then
    return 1
  fi
  while [[ "$dir" != "/" && "$dir" == */ ]]; do
    dir="${dir%/}"
  done
  if [[ "$dir" == */.. || "$dir" == */../* || "$dir" == "/.." ]]; then
    return 1
  fi
  case "$dir" in
    /|/bin|/boot|/dev|/etc|/home|/lib|/lib64|/mnt|/opt|/proc|/root|/run|/sbin|/srv|/sys|/tmp|/usr|/usr/local|/usr/local/bin|/var|/var/lib)
      return 1
      ;;
  esac
  return 0
}

detect_arch() {
  local m
  m="$(uname -m)"
  case "$m" in
    x86_64|amd64)       printf 'amd64' ;;
    aarch64|arm64)      printf 'arm64v8' ;;
    armv7l|armv7|armhf) printf 'armv7' ;;
    i386|i686)          printf 'i386' ;;
    *) die "Unsupported architecture: $m" ;;
  esac
}

reverse_string() {
  local s="$1"
  local out=""
  local i
  for (( i = ${#s} - 1; i >= 0; i-- )); do
    out+="${s:i:1}"
  done
  printf '%s' "$out"
}

encode_import_config() {
  local host="$1"
  local key="$2"
  local json b64
  json="$(printf '{"host":"%s","key":"%s"}' "$host" "$key")"
  b64="$(printf '%s' "$json" | base64 | tr -d '\r\n=')"
  reverse_string "$b64"
}

format_android_qr_payload() {
  local host="$1"
  local key="$2"
  printf 'config={"host":"%s","key":"%s"}' "$host" "$key"
}

sha256_of_file() {
  local file="$1"
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$file" | awk '{print tolower($1)}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$file" | awk '{print tolower($1)}'
  else
    die "Missing sha256sum or shasum"
  fi
}

verify_sha256_file() {
  local file="$1"
  local expected
  expected="$(printf '%s' "$2" | tr '[:upper:]' '[:lower:]')"
  local hex_re='^[0-9a-f]+$'
  if (( ${#expected} != 64 )) || [[ ! "$expected" =~ $hex_re ]]; then
    log_warn "Invalid SHA256 format: $expected"
    return 1
  fi
  if [[ ! -f "$file" ]]; then
    log_warn "File not found for SHA256 check: $file"
    return 1
  fi
  local actual
  actual="$(sha256_of_file "$file")"
  if [[ "$actual" != "$expected" ]]; then
    log_warn "SHA256 mismatch for $file (expected: $expected, actual: $actual)"
    return 1
  fi
  return 0
}

env_get() {
  local key="$1"
  local file="$2"
  if [[ ! -f "$file" ]]; then
    return 0
  fi
  awk -F= -v k="$key" '
    /^[ \t]*#/ || /^[ \t]*$/ { next }
    $1 == k {
      sub(/^[^=]*=/, "", $0)
      sub(/\r$/, "", $0)
      val = $0
    }
    END { printf "%s", val }
  ' "$file"
}

atomic_write_file() {
  local dest="$1"
  local mode="$2"
  local owner="$3"
  local content="$4"
  local dir tmp
  dir="$(dirname "$dest")"
  mkdir -p "$dir"
  tmp="$(mktemp "${dir}/.rdeskctl.tmp.XXXXXX")"
  register_cleanup "$tmp"
  printf '%s' "$content" > "$tmp"
  chmod "$mode" "$tmp"
  if [[ -n "$owner" ]]; then
    chown_if_allowed "$owner" "$tmp"
  fi
  mv -f "$tmp" "$dest"
}

atomic_copy_file() {
  local src="$1"
  local dest="$2"
  local mode="$3"
  local owner="$4"
  local dir tmp
  dir="$(dirname "$dest")"
  mkdir -p "$dir"
  tmp="$(mktemp "${dir}/.rdeskctl.copy.XXXXXX")"
  register_cleanup "$tmp"
  cp -- "$src" "$tmp"
  chmod "$mode" "$tmp"
  if [[ -n "$owner" ]]; then
    chown_if_allowed "$owner" "$tmp"
  fi
  mv -f "$tmp" "$dest"
}

render_env_content() {
  local host="$1"
  local single_bw="$2"
  local total_bw="$3"
  local limit_speed="$4"
  local downgrade_threshold="$5"
  local downgrade_start_check="$6"

  cat <<EOF
# Managed by rdeskctl.sh
RDESK_HOST=${host}
SINGLE_BANDWIDTH=${single_bw}
TOTAL_BANDWIDTH=${total_bw}
LIMIT_SPEED=${limit_speed}
DOWNGRADE_THRESHOLD=${downgrade_threshold}
DOWNGRADE_START_CHECK=${downgrade_start_check}
EOF
}

render_hbbs_unit() {
  local mem_high="$1"
  local mem_max="$2"
  local cpu_quota="$3"

  cat <<EOF
[Unit]
Description=RustDesk ID/Rendezvous Server (hbbs)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${RDESK_USER}
Group=${RDESK_GROUP}
WorkingDirectory=${RDESK_LIB_DIR}
UMask=0077
Environment=RUST_LOG=warn
EnvironmentFile=${RDESK_ETC_DIR}/server.env
ExecStart=${RDESK_BIN_DIR}/hbbs -k _
Restart=on-failure
RestartSec=5s
MemoryHigh=${mem_high}
MemoryMax=${mem_max}
CPUQuota=${cpu_quota}
Nice=${DEFAULT_NICE}
OOMScoreAdjust=${DEFAULT_OOM_SCORE}
TasksMax=${DEFAULT_TASKS_MAX}
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
ReadWritePaths=${RDESK_LIB_DIR}
PrivateTmp=true
LimitNOFILE=4096

[Install]
WantedBy=multi-user.target
EOF
}

render_hbbr_unit() {
  local mem_high="$1"
  local mem_max="$2"
  local cpu_quota="$3"

  cat <<EOF
[Unit]
Description=RustDesk Relay Server (hbbr)
After=network-online.target rustdesk-hbbs.service
Wants=network-online.target

[Service]
Type=simple
User=${RDESK_USER}
Group=${RDESK_GROUP}
WorkingDirectory=${RDESK_LIB_DIR}
UMask=0077
Environment=RUST_LOG=warn
EnvironmentFile=${RDESK_ETC_DIR}/server.env
ExecStart=${RDESK_BIN_DIR}/hbbr -k _
Restart=on-failure
RestartSec=5s
MemoryHigh=${mem_high}
MemoryMax=${mem_max}
CPUQuota=${cpu_quota}
Nice=${DEFAULT_NICE}
OOMScoreAdjust=${DEFAULT_OOM_SCORE}
TasksMax=${DEFAULT_TASKS_MAX}
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
ReadWritePaths=${RDESK_LIB_DIR}
PrivateTmp=true
LimitNOFILE=4096

[Install]
WantedBy=multi-user.target
EOF
}

ensure_system_user() {
  if [[ "$RDESK_NO_CHOWN" == "1" ]]; then
    return 0
  fi
  if ! id -u "$RDESK_USER" >/dev/null 2>&1; then
    local nologin_bin="/usr/sbin/nologin"
    if [[ ! -x "$nologin_bin" ]]; then
      nologin_bin="/sbin/nologin"
    fi
    if [[ ! -x "$nologin_bin" ]]; then
      nologin_bin="/bin/false"
    fi
    useradd --system --no-create-home --home-dir "$RDESK_LIB_DIR" --shell "$nologin_bin" "$RDESK_USER"
    log_info "Created system user: $RDESK_USER"
  fi
}

ensure_directories() {
  mkdir -p "$RDESK_LIB_DIR" "$RDESK_ETC_DIR" "$RDESK_BIN_DIR" "$RDESK_SYSTEMD_DIR"
  chmod 0700 "$RDESK_LIB_DIR"
  chown_if_allowed "${RDESK_USER}:${RDESK_GROUP}" "$RDESK_LIB_DIR"
  chmod 0750 "$RDESK_ETC_DIR"
  chown_if_allowed "root:${RDESK_GROUP}" "$RDESK_ETC_DIR"
}

enforce_privkey_mode() {
  local key_priv="${RDESK_LIB_DIR}/id_ed25519"
  if [[ -f "$key_priv" ]]; then
    local mode
    mode="$(file_mode "$key_priv")"
    if [[ "$mode" != "600" ]]; then
      chmod 0600 "$key_priv"
      log_info "Tightened ${key_priv} permissions from ${mode} to 0600"
    fi
    chown_if_allowed "${RDESK_USER}:${RDESK_GROUP}" "$key_priv"
  fi
}

fetch_release_json() {
  local version="$1"
  local url
  require_cmd curl
  if [[ -z "$version" || "$version" == "latest" ]]; then
    url="https://api.github.com/repos/${GITHUB_REPO}/releases/latest"
  else
    version="${version#v}"
    url="https://api.github.com/repos/${GITHUB_REPO}/releases/tags/${version}"
  fi
  curl -fsSL -H "Accept: application/vnd.github+json" -H "User-Agent: rdeskctl/${RDESKCTL_VERSION}" "$url"
}

# Pure POSIX awk parser (mawk/gawk/BusyBox awk safe) that splits top-level
# "assets":[{...},...] objects even in single-line compact JSON with nested objects.
extract_release_assets_awk() {
  local json="$1"
  printf '%s\n' "$json" | awk '
    function json_top_str(obj, target_key,    len, j, ch, ins, es, d, ad, st, cur_key, expect, got_key, val) {
      len = length(obj)
      ins = 0; es = 0; d = 0; ad = 0; st = 0
      cur_key = ""; expect = 0; got_key = 0
      for (j = 1; j <= len; j++) {
        ch = substr(obj, j, 1)
        if (ins) {
          if (es) {
            es = 0
          } else if (ch == "\\") {
            es = 1
          } else if (ch == "\"") {
            ins = 0
            if (d == 1 && ad == 0) {
              if (expect) {
                if (cur_key == target_key) {
                  val = substr(obj, st, j - st)
                  gsub(/\\\//, "/", val)
                  gsub(/[\t\r\n]/, " ", val)
                  return val
                }
                expect = 0
                cur_key = ""
              } else if (!got_key) {
                cur_key = substr(obj, st, j - st)
                got_key = 1
              }
            }
          }
          continue
        }
        if (ch == "\"") {
          ins = 1
          st = j + 1
          continue
        }
        if (ch == " " || ch == "\t" || ch == "\n" || ch == "\r") continue
        if (ch == ":") {
          if (d == 1 && ad == 0 && got_key) {
            expect = 1
          }
          continue
        }
        if (ch == ",") {
          if (d == 1 && ad == 0) {
            cur_key = ""; expect = 0; got_key = 0
          }
          continue
        }
        if (ch == "{") {
          if (d == 1 && ad == 0 && expect && cur_key == target_key) return ""
          d++; continue
        }
        if (ch == "}") {
          if (d > 0) d--; continue
        }
        if (ch == "[") {
          if (d == 1 && ad == 0 && expect && cur_key == target_key) return ""
          ad++; continue
        }
        if (ch == "]") {
          if (ad > 0) ad--; continue
        }
        if (d == 1 && ad == 0 && expect) {
          if (cur_key == target_key) return ""
          expect = 0
          cur_key = ""
        }
      }
      return ""
    }

    {
      if (NR > 1) s = s "\n" $0
      else s = $0
    }

    END {
      n = length(s)
      in_str = 0; esc = 0; obj_depth = 0; arr_depth = 0
      last_key = ""; expect_val_for = ""; in_assets = 0
      asset_start = 0; str_start = 0

      for (i = 1; i <= n; i++) {
        c = substr(s, i, 1)
        if (in_str) {
          if (esc) {
            esc = 0
          } else if (c == "\\") {
            esc = 1
          } else if (c == "\"") {
            in_str = 0
            if (obj_depth == 1 && arr_depth == 0) {
              last_key = substr(s, str_start, i - str_start)
            }
          }
          continue
        }
        if (c == "\"") {
          in_str = 1
          str_start = i + 1
          continue
        }
        if (c == " " || c == "\t" || c == "\n" || c == "\r") continue
        if (c == ":") {
          if (obj_depth == 1 && arr_depth == 0) {
            expect_val_for = last_key
          }
          continue
        }
        if (c == "[") {
          arr_depth++
          if (obj_depth == 1 && arr_depth == 1 && expect_val_for == "assets") {
            in_assets = 1
          }
          expect_val_for = ""
          continue
        }
        if (c == "]") {
          if (in_assets && obj_depth == 1 && arr_depth == 1) {
            in_assets = 0
          }
          if (arr_depth > 0) arr_depth--
          expect_val_for = ""
          continue
        }
        if (c == "{") {
          obj_depth++
          if (in_assets && obj_depth == 2 && arr_depth == 1) {
            asset_start = i
          }
          expect_val_for = ""
          continue
        }
        if (c == "}") {
          if (in_assets && obj_depth == 2 && arr_depth == 1 && asset_start > 0) {
            asset_obj = substr(s, asset_start, i - asset_start + 1)
            aname = json_top_str(asset_obj, "name")
            aurl  = json_top_str(asset_obj, "browser_download_url")
            adig  = json_top_str(asset_obj, "digest")
            if (aname != "" || aurl != "") {
              printf "%s\t%s\t%s\n", aname, aurl, adig
            }
            asset_start = 0
          }
          if (obj_depth > 0) obj_depth--
          expect_val_for = ""
          continue
        }
        if (c == ",") {
          if (obj_depth == 1 && arr_depth == 0) {
            last_key = ""
            expect_val_for = ""
          }
          continue
        }
        if (obj_depth == 1 && arr_depth == 0) {
          expect_val_for = ""
        }
      }
    }
  '
}

extract_release_assets_tsv() {
  local json="$1"
  local parser="$RDESK_JSON_PARSER"

  if [[ "$parser" == "jq" || ( "$parser" == "auto" && -n "$(command -v jq 2>/dev/null || true)" ) ]]; then
    if printf '%s' "$json" | jq -r '.assets[]? | [(.name // ""), (.browser_download_url // ""), (.digest // "")] | @tsv' 2>/dev/null; then
      return 0
    fi
  fi

  if [[ "$parser" == "python3" || ( "$parser" == "auto" && -n "$(command -v python3 2>/dev/null || true)" ) ]]; then
    if printf '%s' "$json" | python3 -c '
import json, sys
data = json.load(sys.stdin)
for a in data.get("assets") or []:
    if isinstance(a, dict):
        name = str(a.get("name") or "").replace("\t", " ").replace("\n", " ")
        url = str(a.get("browser_download_url") or "").replace("\t", " ").replace("\n", " ")
        dig = str(a.get("digest") or "").replace("\t", " ").replace("\n", " ")
        sys.stdout.write(f"{name}\t{url}\t{dig}\n")
' 2>/dev/null; then
      return 0
    fi
  fi

  extract_release_assets_awk "$json"
}

extract_release_asset_url() {
  local json="$1"
  local arch="$2"
  local tsv
  tsv="$(extract_release_assets_tsv "$json")"

  printf '%s\n' "$tsv" | awk -F'\t' -v arch="$arch" '
    {
      name = $1
      url  = $2
      if (url == "") next
      if (exact == "" && name == "rustdesk-server-linux-" arch ".zip") {
        exact = url
      }
      if (fallback == "" && name ~ ("linux-" arch "\\.zip$")) {
        fallback = url
      }
    }
    END {
      if (exact != "") printf "%s", exact
      else if (fallback != "") printf "%s", fallback
    }
  '
}

extract_sha256_from_lines() {
  local text="$1"
  local asset_name="$2"
  printf '%s\n' "$text" | awk -v name="$asset_name" '
    !found && index($0, name) > 0 {
      line = $0
      while (match(line, /[0-9a-fA-F]+/)) {
        if (RLENGTH == 64) {
          hash = tolower(substr(line, RSTART, 64))
          found = 1
          break
        }
        line = substr(line, RSTART + RLENGTH)
      }
    }
    END {
      if (found) {
        printf "%s", hash
      }
    }
  '
}

extract_release_sha256() {
  local json="$1"
  local asset_name="$2"
  local hash="" tsv

  # Strategy 1: Exact asset object match in "assets" array ("digest": "sha256:<64 hex>")
  tsv="$(extract_release_assets_tsv "$json")"
  hash="$(printf '%s\n' "$tsv" | awk -F'\t' -v name="$asset_name" '
    !found && $1 == name {
      d = $3
      if (match(d, /^sha256:[0-9a-fA-F]+$/) && RLENGTH == 71) {
        hash = tolower(substr(d, 8, 64))
        found = 1
      }
    }
    END {
      if (found) printf "%s", hash
    }
  ')"
  if [[ -n "$hash" ]]; then
    printf '%s' "$hash"
    return 0
  fi

  # Strategy 2: Fallback to checksum line inside release body mentioning asset_name
  local expanded
  expanded="$(printf '%s\n' "$json" | awk '{ gsub(/\\r\\n/, "\n"); gsub(/\\n/, "\n"); print }')"
  hash="$(extract_sha256_from_lines "$expanded" "$asset_name")"
  if [[ -n "$hash" ]]; then
    printf '%s' "$hash"
    return 0
  fi

  return 1
}

extract_checksum_asset_url() {
  local json="$1"
  local tsv
  tsv="$(extract_release_assets_tsv "$json")"
  printf '%s\n' "$tsv" | awk -F'\t' '
    !found && $2 != "" {
      low = tolower($1)
      if (index(low, "sha256") > 0 || index(low, "checksum") > 0) {
        url = $2
        found = 1
      }
    }
    END {
      if (found) printf "%s", url
    }
  '
}

extract_zip_archive() {
  local zip_file="$1"
  local out_dir="$2"
  if command -v unzip >/dev/null 2>&1; then
    unzip -q -o "$zip_file" -d "$out_dir"
  elif command -v python3 >/dev/null 2>&1; then
    python3 -m zipfile -e "$zip_file" "$out_dir"
  else
    die "Missing unzip (or python3) to extract release archive"
  fi
}

download_and_extract_binaries() {
  local version="$1"
  local sha_override="$2"
  local work_dir="$3"
  local arch json asset_url asset_name expected_sha checksum_url checksum_body zip_path extract_dir

  arch="$(detect_arch)"
  log_info "Querying GitHub release metadata (${GITHUB_REPO}, arch=${arch})..."
  json="$(fetch_release_json "$version")" || die "Failed to fetch release metadata from GitHub API"

  asset_url="$(extract_release_asset_url "$json" "$arch")"
  if [[ -z "$asset_url" ]]; then
    die "Could not find linux-${arch}.zip asset in release"
  fi
  asset_name="${asset_url##*/}"

  if [[ -n "$sha_override" ]]; then
    expected_sha="$sha_override"
  else
    expected_sha="$(extract_release_sha256 "$json" "$asset_name" || true)"
    if [[ -z "$expected_sha" ]]; then
      checksum_url="$(extract_checksum_asset_url "$json")"
      if [[ -n "$checksum_url" ]]; then
        checksum_body="$(curl -fsSL "$checksum_url" || true)"
        expected_sha="$(extract_sha256_from_lines "$checksum_body" "$asset_name")"
      fi
    fi
  fi

  if [[ -z "$expected_sha" ]]; then
    die "Could not obtain SHA256 for ${asset_name} from release metadata; pass --sha256 <hash> to verify explicitly."
  fi

  zip_path="${work_dir}/${asset_name}"
  log_info "Downloading ${asset_name}..."
  curl -fSL -o "$zip_path" "$asset_url" || die "Download failed: $asset_url"

  log_info "Verifying SHA256..."
  if ! verify_sha256_file "$zip_path" "$expected_sha"; then
    die "SHA256 verification failed for ${asset_name}"
  fi

  extract_dir="${work_dir}/extract"
  mkdir -p "$extract_dir"
  extract_zip_archive "$zip_path" "$extract_dir"

  local hbbs_src hbbr_src
  hbbs_src="$(find "$extract_dir" -type f -name hbbs | awk 'NR == 1 { p = $0 } END { printf "%s", p }')"
  hbbr_src="$(find "$extract_dir" -type f -name hbbr | awk 'NR == 1 { p = $0 } END { printf "%s", p }')"
  if [[ -z "$hbbs_src" || -z "$hbbr_src" ]]; then
    die "Archive did not contain both hbbs and hbbr binaries"
  fi

  cp -- "$hbbs_src" "${work_dir}/hbbs"
  cp -- "$hbbr_src" "${work_dir}/hbbr"
  chmod 0755 "${work_dir}/hbbs" "${work_dir}/hbbr"
}

atomic_install_binary() {
  local src="$1"
  local dest="$2"
  atomic_copy_file "$src" "$dest" "0755" "root:root"
}

configure_firewall() {
  if [[ "$RDESK_NO_FIREWALL" == "1" ]]; then
    log_info "Firewall edits skipped (RDESK_NO_FIREWALL=1)."
    return 0
  fi

  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q '^Status: active'; then
    log_info "Configuring ufw (TCP 21115-21117, UDP 21116)..."
    ufw allow 21115:21117/tcp comment 'rustdesk-server' >/dev/null
    ufw allow 21116/udp comment 'rustdesk-hbbs-udp' >/dev/null
    return 0
  fi

  if command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
    log_info "Configuring firewalld (TCP 21115-21117, UDP 21116)..."
    firewall-cmd --permanent --add-port=21115-21117/tcp >/dev/null
    firewall-cmd --permanent --add-port=21116/udp >/dev/null
    firewall-cmd --reload >/dev/null
    return 0
  fi

  log_warn "No active ufw/firewalld detected; skipped automatic firewall edits to avoid colliding with existing nftables/iptables rules."
  log_info "Ensure these minimal ports are allowed: TCP 21115-21117, UDP 21116 (do NOT open 21118/21119)."
}

remove_firewall_rules() {
  if [[ "$RDESK_NO_FIREWALL" == "1" ]]; then
    log_info "Firewall rule removal skipped (RDESK_NO_FIREWALL=1)."
    return 0
  fi

  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q '^Status: active'; then
    ufw delete allow 21115:21117/tcp >/dev/null 2>&1 || true
    ufw delete allow 21116/udp >/dev/null 2>&1 || true
    log_info "Removed ufw rules (TCP 21115-21117, UDP 21116)."
    return 0
  fi

  if command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
    firewall-cmd --permanent --remove-port=21115-21117/tcp >/dev/null 2>&1 || true
    firewall-cmd --permanent --remove-port=21116/udp >/dev/null 2>&1 || true
    firewall-cmd --reload >/dev/null 2>&1 || true
    log_info "Removed firewalld rules (TCP 21115-21117, UDP 21116)."
    return 0
  fi

  log_info "No active ufw/firewalld detected; skipped automatic firewall cleanup."
}

wait_for_pubkey() {
  local pub="${RDESK_LIB_DIR}/id_ed25519.pub"
  local i
  for (( i = 0; i < 20; i++ )); do
    if [[ -s "$pub" ]]; then
      return 0
    fi
    sleep 0.5
  done
  return 1
}

update_unit_directive() {
  local file="$1"
  local key="$2"
  local val="$3"
  local dir tmp
  dir="$(dirname "$file")"
  tmp="$(mktemp "${dir}/.rdeskctl.unit.XXXXXX")"
  register_cleanup "$tmp"

  awk -v k="$key" -v v="$val" '
    BEGIN { replaced = 0; in_service = 0 }
    /^\[Service\][ \t]*$/ {
      in_service = 1
      print
      next
    }
    /^\[/ {
      if (in_service && !replaced) {
        print k "=" v
        replaced = 1
      }
      in_service = 0
      print
      next
    }
    in_service && $0 ~ "^" k "=" {
      print k "=" v
      replaced = 1
      next
    }
    { print }
    END {
      if (in_service && !replaced) {
        print k "=" v
      }
    }
  ' "$file" > "$tmp"

  chmod 0644 "$tmp"
  chown_if_allowed "root:root" "$tmp"
  mv -f "$tmp" "$file"
}

unit_get_directive() {
  local file="$1"
  local key="$2"
  if [[ ! -f "$file" ]]; then
    return 0
  fi
  awk -F= -v k="$key" '
    $1 == k {
      sub(/^[^=]*=/, "", $0)
      sub(/\r$/, "", $0)
      val = $0
    }
    END { printf "%s", val }
  ' "$file"
}

cmd_install() {
  local host=""
  local version="latest"
  local sha_override=""
  local single_bw=""
  local total_bw=""
  local limit_speed=""
  local downgrade_threshold=""
  local downgrade_start_check=""
  local mem_max=""
  local mem_high=""
  local cpu_quota=""
  local set_host="0"
  local set_single_bw="0"
  local set_total_bw="0"
  local set_limit_speed="0"
  local set_downgrade_threshold="0"
  local set_downgrade_start_check="0"
  local set_mem_max="0"
  local set_mem_high="0"
  local no_firewall="0"
  local dry_run="0"

  while (( $# > 0 )); do
    case "$1" in
      --host) require_opt_arg "$1" "$#"; host="$2"; set_host="1"; shift 2 ;;
      --version) require_opt_arg "$1" "$#"; version="$2"; shift 2 ;;
      --sha256) require_opt_arg "$1" "$#"; sha_override="$2"; shift 2 ;;
      --single-bw) require_opt_arg "$1" "$#"; single_bw="$2"; set_single_bw="1"; shift 2 ;;
      --total-bw) require_opt_arg "$1" "$#"; total_bw="$2"; set_total_bw="1"; shift 2 ;;
      --limit-speed) require_opt_arg "$1" "$#"; limit_speed="$2"; set_limit_speed="1"; shift 2 ;;
      --downgrade-threshold) require_opt_arg "$1" "$#"; downgrade_threshold="$2"; set_downgrade_threshold="1"; shift 2 ;;
      --downgrade-start-check) require_opt_arg "$1" "$#"; downgrade_start_check="$2"; set_downgrade_start_check="1"; shift 2 ;;
      --mem-max) require_opt_arg "$1" "$#"; mem_max="$2"; set_mem_max="1"; shift 2 ;;
      --mem-high) require_opt_arg "$1" "$#"; mem_high="$2"; set_mem_high="1"; shift 2 ;;
      --no-firewall) no_firewall="1"; shift ;;
      --dry-run) dry_run="1"; shift ;;
      -h|--help)
        cat <<'EOF'
Usage: rdeskctl.sh install [options]
  --host <domain-or-ip>          Server host for client export
  --version <ver>                Release tag (default: latest, e.g. 1.1.16)
  --sha256 <hex>                 Explicit SHA256 override for release zip
  --single-bw <Mb/s>             hbbr SINGLE_BANDWIDTH (>0, default: 6)
  --total-bw <Mb/s>              hbbr TOTAL_BANDWIDTH (>0, default: 12)
  --limit-speed <Mb/s>           hbbr LIMIT_SPEED (>0, default: 4)
  --downgrade-threshold <ratio>  hbbr DOWNGRADE_THRESHOLD (>0, default: 0.66)
  --downgrade-start-check <sec>  hbbr DOWNGRADE_START_CHECK (>0, default: 600)
  --mem-max <size>               Per-service systemd MemoryMax (default: 48M)
  --mem-high <size>              Per-service systemd MemoryHigh (default: half of MemoryMax)
  --no-firewall                  Skip firewall configuration
  --dry-run                      Print rendered config and units without writing
EOF
        return 0
        ;;
      *) die "Unknown install option: $1" ;;
    esac
  done

  # Preserve existing tuned settings on re-install when options are not explicitly passed
  local env_file="${RDESK_ETC_DIR}/server.env"
  local existing_unit=""
  if [[ -f "${RDESK_SYSTEMD_DIR}/rustdesk-hbbr.service" ]]; then
    existing_unit="${RDESK_SYSTEMD_DIR}/rustdesk-hbbr.service"
  elif [[ -f "${RDESK_SYSTEMD_DIR}/rustdesk-hbbs.service" ]]; then
    existing_unit="${RDESK_SYSTEMD_DIR}/rustdesk-hbbs.service"
  fi

  local cur=""
  if [[ "$set_host" == "0" && -f "$env_file" ]]; then
    host="$(env_get "RDESK_HOST" "$env_file")"
  fi
  if [[ "$set_single_bw" == "0" ]]; then
    cur="$(env_get "SINGLE_BANDWIDTH" "$env_file")"
    if is_positive_number "$cur"; then single_bw="$cur"; else single_bw="$DEFAULT_SINGLE_BW"; fi
  fi
  if [[ "$set_total_bw" == "0" ]]; then
    cur="$(env_get "TOTAL_BANDWIDTH" "$env_file")"
    if is_positive_number "$cur"; then total_bw="$cur"; else total_bw="$DEFAULT_TOTAL_BW"; fi
  fi
  if [[ "$set_limit_speed" == "0" ]]; then
    cur="$(env_get "LIMIT_SPEED" "$env_file")"
    if is_positive_number "$cur"; then limit_speed="$cur"; else limit_speed="$DEFAULT_LIMIT_SPEED"; fi
  fi
  if [[ "$set_downgrade_threshold" == "0" ]]; then
    cur="$(env_get "DOWNGRADE_THRESHOLD" "$env_file")"
    if is_positive_number "$cur"; then downgrade_threshold="$cur"; else downgrade_threshold="$DEFAULT_DOWNGRADE_THRESHOLD"; fi
  fi
  if [[ "$set_downgrade_start_check" == "0" ]]; then
    cur="$(env_get "DOWNGRADE_START_CHECK" "$env_file")"
    if is_positive_int "$cur"; then downgrade_start_check="$cur"; else downgrade_start_check="$DEFAULT_DOWNGRADE_START_CHECK"; fi
  fi

  if [[ "$set_mem_max" == "0" ]]; then
    cur="$(unit_get_directive "$existing_unit" "MemoryMax")"
    if is_valid_mem "$cur"; then mem_max="$cur"; else mem_max="$DEFAULT_MEM_MAX"; fi
  fi
  if [[ "$set_mem_high" == "0" ]]; then
    if [[ "$set_mem_max" == "0" && -n "$existing_unit" ]]; then
      cur="$(unit_get_directive "$existing_unit" "MemoryHigh")"
      if is_valid_mem "$cur" && (( $(mem_to_mb "$cur") <= $(mem_to_mb "$mem_max") )); then
        mem_high="$cur"
      fi
    fi
  fi

  cur="$(unit_get_directive "$existing_unit" "CPUQuota")"
  if is_valid_cpu_quota "$cur"; then
    cpu_quota="$cur"
  else
    cpu_quota="$DEFAULT_CPU_QUOTA"
  fi

  if [[ -n "$host" ]] && ! is_valid_host "$host"; then
    die "Invalid --host value: $host"
  fi
  is_positive_number "$single_bw" || die "--single-bw must be > 0"
  is_positive_number "$total_bw" || die "--total-bw must be > 0"
  is_positive_number "$limit_speed" || die "--limit-speed must be > 0"
  is_positive_number "$downgrade_threshold" || die "--downgrade-threshold must be > 0"
  is_positive_int "$downgrade_start_check" || die "--downgrade-start-check must be an integer > 0"
  is_valid_mem "$mem_max" || die "--mem-max must match ^[1-9][0-9]*[MG]$ (e.g. 48M)"
  if [[ -z "$mem_high" ]]; then
    mem_high="$(calc_mem_high "$mem_max")"
  else
    is_valid_mem "$mem_high" || die "--mem-high must match ^[1-9][0-9]*[MG]$ (e.g. 24M)"
  fi

  local high_mb max_mb
  high_mb="$(mem_to_mb "$mem_high")"
  max_mb="$(mem_to_mb "$mem_max")"
  if (( high_mb > max_mb )); then
    die "--mem-high (${mem_high}) cannot exceed --mem-max (${mem_max})"
  fi

  local env_content hbbs_unit hbbr_unit
  env_content="$(render_env_content "$host" "$single_bw" "$total_bw" "$limit_speed" "$downgrade_threshold" "$downgrade_start_check")"
  hbbs_unit="$(render_hbbs_unit "$mem_high" "$mem_max" "$cpu_quota")"
  hbbr_unit="$(render_hbbr_unit "$mem_high" "$mem_max" "$cpu_quota")"

  if [[ "$dry_run" == "1" ]]; then
    local arch display_ver
    arch="$(detect_arch)"
    display_ver="$version"
    if [[ "$display_ver" == "latest" ]]; then
      display_ver="latest (current baseline ${DEFAULT_FALLBACK_VERSION})"
    fi
    printf '=== DRY RUN ===\n'
    printf 'Target arch: %s | Version: %s\n' "$arch" "$display_ver"
    printf 'Paths: bin=%s lib=%s etc=%s systemd=%s\n' "$RDESK_BIN_DIR" "$RDESK_LIB_DIR" "$RDESK_ETC_DIR" "$RDESK_SYSTEMD_DIR"
    if [[ "$no_firewall" == "0" ]]; then
      printf 'Firewall ports: TCP 21115-21117, UDP 21116 (21118/21119 excluded)\n'
    else
      printf 'Firewall: skipped (--no-firewall)\n'
    fi
    printf '\n--- %s/server.env ---\n%s\n' "$RDESK_ETC_DIR" "$env_content"
    printf '\n--- %s/rustdesk-hbbs.service ---\n%s\n' "$RDESK_SYSTEMD_DIR" "$hbbs_unit"
    printf '\n--- %s/rustdesk-hbbr.service ---\n%s\n' "$RDESK_SYSTEMD_DIR" "$hbbr_unit"
    return 0
  fi

  require_root
  ensure_system_user
  ensure_directories

  local work_dir
  work_dir="$(mktemp -d)"
  register_cleanup "$work_dir"
  download_and_extract_binaries "$version" "$sha_override" "$work_dir"

  if systemctl_enabled; then
    systemctl stop rustdesk-hbbr.service rustdesk-hbbs.service 2>/dev/null || true
  fi

  atomic_install_binary "${work_dir}/hbbs" "${RDESK_BIN_DIR}/hbbs"
  atomic_install_binary "${work_dir}/hbbr" "${RDESK_BIN_DIR}/hbbr"

  atomic_write_file "${RDESK_ETC_DIR}/server.env" "0640" "root:${RDESK_GROUP}" "${env_content}"$'\n'
  atomic_write_file "${RDESK_SYSTEMD_DIR}/rustdesk-hbbs.service" "0644" "root:root" "${hbbs_unit}"$'\n'
  atomic_write_file "${RDESK_SYSTEMD_DIR}/rustdesk-hbbr.service" "0644" "root:root" "${hbbr_unit}"$'\n'

  if [[ "$no_firewall" == "0" ]]; then
    configure_firewall
  fi

  if systemctl_enabled; then
    run_systemctl daemon-reload
    run_systemctl enable rustdesk-hbbs.service rustdesk-hbbr.service
    run_systemctl start rustdesk-hbbs.service
    if ! wait_for_pubkey; then
      log_warn "id_ed25519.pub not yet visible after 10s; starting hbbr anyway."
    fi
    enforce_privkey_mode
    run_systemctl start rustdesk-hbbr.service
  else
    enforce_privkey_mode
  fi

  log_info "Install complete. Existing keys in ${RDESK_LIB_DIR} were preserved."
  if [[ -z "$host" ]]; then
    log_info "Next: run '$0 export --host <your-domain-or-ip>' to print client config."
  else
    log_info "Next: run '$0 export' to print Android/Windows import strings."
  fi
}

cmd_upgrade() {
  local version="latest"
  local sha_override=""

  while (( $# > 0 )); do
    case "$1" in
      --version) require_opt_arg "$1" "$#"; version="$2"; shift 2 ;;
      --sha256) require_opt_arg "$1" "$#"; sha_override="$2"; shift 2 ;;
      -h|--help)
        printf 'Usage: rdeskctl.sh upgrade [--version <ver>] [--sha256 <hex>]\n'
        return 0
        ;;
      *) die "Unknown upgrade option: $1" ;;
    esac
  done

  require_root
  [[ -x "${RDESK_BIN_DIR}/hbbs" && -x "${RDESK_BIN_DIR}/hbbr" ]] \
    || die "hbbs/hbbr not found in ${RDESK_BIN_DIR}; run install first."

  local work_dir backup_dir
  work_dir="$(mktemp -d)"
  register_cleanup "$work_dir"
  backup_dir="${work_dir}/rollback"
  mkdir -p "$backup_dir"

  download_and_extract_binaries "$version" "$sha_override" "$work_dir"

  cp -a -- "${RDESK_BIN_DIR}/hbbs" "${backup_dir}/hbbs"
  cp -a -- "${RDESK_BIN_DIR}/hbbr" "${backup_dir}/hbbr"

  if systemctl_enabled; then
    systemctl stop rustdesk-hbbr.service rustdesk-hbbs.service 2>/dev/null || true
  fi

  local failed="0"
  if ! atomic_install_binary "${work_dir}/hbbs" "${RDESK_BIN_DIR}/hbbs" \
    || ! atomic_install_binary "${work_dir}/hbbr" "${RDESK_BIN_DIR}/hbbr"; then
    failed="1"
  fi

  if [[ "$failed" == "0" ]] && systemctl_enabled; then
    if ! systemctl start rustdesk-hbbs.service || ! systemctl start rustdesk-hbbr.service; then
      failed="1"
    else
      sleep 2
      if ! systemctl is-active --quiet rustdesk-hbbs.service \
        || ! systemctl is-active --quiet rustdesk-hbbr.service; then
        failed="1"
      fi
    fi
  fi

  if [[ "$failed" == "1" ]]; then
    log_warn "Upgrade failed; rolling back previous hbbs/hbbr binaries..."
    atomic_install_binary "${backup_dir}/hbbs" "${RDESK_BIN_DIR}/hbbs"
    atomic_install_binary "${backup_dir}/hbbr" "${RDESK_BIN_DIR}/hbbr"
    if systemctl_enabled; then
      systemctl restart rustdesk-hbbs.service rustdesk-hbbr.service 2>/dev/null || true
    fi
    die "Upgrade aborted and rolled back. Keys in ${RDESK_LIB_DIR} were not touched."
  fi

  log_info "Upgrade succeeded. Keys in ${RDESK_LIB_DIR} were not modified."
}

read_proc_rss_mb() {
  local pid="$1"
  if [[ -r "/proc/${pid}/status" ]]; then
    awk '/^VmRSS:/ { printf "%.1f MB", $2 / 1024; found=1 } END { if (!found) printf "n/a" }' "/proc/${pid}/status"
  else
    printf 'n/a'
  fi
}

print_service_status() {
  local svc="$1"
  local unit_file="${RDESK_SYSTEMD_DIR}/${svc}.service"
  local state="n/a" pid="0" rss="n/a" mem_max mem_high
  mem_max="$(unit_get_directive "$unit_file" "MemoryMax")"
  mem_high="$(unit_get_directive "$unit_file" "MemoryHigh")"

  if systemctl_enabled; then
    state="$(systemctl is-active "${svc}.service" 2>/dev/null || true)"
    if [[ "$state" == "active" ]]; then
      pid="$(systemctl show -p MainPID --value "${svc}.service" 2>/dev/null || printf '0')"
      if [[ "$pid" =~ ^[1-9][0-9]*$ ]]; then
        rss="$(read_proc_rss_mb "$pid")"
      fi
    fi
  fi

  printf '%-15s state=%-10s pid=%-7s rss=%-10s mem=%s/%s\n' \
    "$svc" "${state:-unknown}" "$pid" "$rss" "${mem_high:-unset}" "${mem_max:-unset}"
}

cmd_status() {
  local env_file="${RDESK_ETC_DIR}/server.env"
  printf '=== Services ===\n'
  print_service_status "rustdesk-hbbs"
  print_service_status "rustdesk-hbbr"

  printf '\n=== Limits (%s) ===\n' "$env_file"
  if [[ -f "$env_file" ]]; then
    printf 'RDESK_HOST=%s\n' "$(env_get "RDESK_HOST" "$env_file")"
    printf 'SINGLE_BANDWIDTH=%s Mb/s\n' "$(env_get "SINGLE_BANDWIDTH" "$env_file")"
    printf 'TOTAL_BANDWIDTH=%s Mb/s\n' "$(env_get "TOTAL_BANDWIDTH" "$env_file")"
    printf 'LIMIT_SPEED=%s Mb/s\n' "$(env_get "LIMIT_SPEED" "$env_file")"
    printf 'DOWNGRADE_THRESHOLD=%s\n' "$(env_get "DOWNGRADE_THRESHOLD" "$env_file")"
    printf 'DOWNGRADE_START_CHECK=%s s\n' "$(env_get "DOWNGRADE_START_CHECK" "$env_file")"
  else
    printf '(missing %s)\n' "$env_file"
  fi

  if command -v ss >/dev/null 2>&1; then
    local ss_out
    ss_out="$(ss -tuln 2>/dev/null || true)"
    if [[ -n "$ss_out" ]]; then
      printf '\n=== Listening Ports (21115-21119) ===\n'
      printf '%s\n' "$ss_out" | awk 'NR==1 || $5 ~ /:(21115|21116|21117|21118|21119)$/'
    fi
  fi
}

cmd_doctor() {
  local fails=0
  local warns=0
  local env_file="${RDESK_ETC_DIR}/server.env"
  local hbbs_unit="${RDESK_SYSTEMD_DIR}/rustdesk-hbbs.service"
  local hbbr_unit="${RDESK_SYSTEMD_DIR}/rustdesk-hbbr.service"
  local key_re='(^|[[:space:]])-k[[:space:]]+_([[:space:]]|$)'

  doc_ok()   { printf '[OK]   %s\n' "$1"; }
  doc_warn() { printf '[WARN] %s\n' "$1"; warns=$(( warns + 1 )); }
  doc_fail() { printf '[FAIL] %s\n' "$1"; fails=$(( fails + 1 )); }

  # 1. Binaries
  local bin
  for bin in hbbs hbbr; do
    if [[ -x "${RDESK_BIN_DIR}/${bin}" ]]; then
      doc_ok "Binary present: ${RDESK_BIN_DIR}/${bin}"
    else
      doc_fail "Binary missing or not executable: ${RDESK_BIN_DIR}/${bin}"
    fi
  done

  # 2. Unit files, -k _ enforcement, UMask=0077, and resource isolation
  local u exec_line mem_max mem_high oom umask_val
  for u in "$hbbs_unit" "$hbbr_unit"; do
    if [[ ! -f "$u" ]]; then
      doc_fail "Unit file missing: $u"
      continue
    fi
    exec_line="$(unit_get_directive "$u" "ExecStart")"
    if [[ "$exec_line" =~ $key_re ]]; then
      doc_ok "Key enforcement (-k _) set in $(basename "$u")"
    else
      doc_fail "Missing '-k _' in $(basename "$u") ExecStart (open relay risk)"
    fi
    umask_val="$(unit_get_directive "$u" "UMask")"
    if [[ "$umask_val" == "0077" ]]; then
      doc_ok "UMask=0077 set in $(basename "$u")"
    else
      doc_warn "UMask is '${umask_val:-unset}' in $(basename "$u") (expected 0077)"
    fi
    mem_max="$(unit_get_directive "$u" "MemoryMax")"
    mem_high="$(unit_get_directive "$u" "MemoryHigh")"
    oom="$(unit_get_directive "$u" "OOMScoreAdjust")"
    if [[ -n "$mem_max" && -n "$mem_high" && "$oom" == "500" ]]; then
      doc_ok "Resource isolation in $(basename "$u"): MemoryHigh=${mem_high}, MemoryMax=${mem_max}, OOMScoreAdjust=${oom}"
    else
      doc_warn "Incomplete cgroup/OOM settings in $(basename "$u") (MemoryHigh=${mem_high:-unset}, MemoryMax=${mem_max:-unset}, OOMScoreAdjust=${oom:-unset})"
    fi
  done

  # 3. Live process checks (if systemd active)
  if systemctl_enabled; then
    local svc pid cmdline rss
    for svc in rustdesk-hbbs rustdesk-hbbr; do
      if systemctl is-active --quiet "${svc}.service"; then
        pid="$(systemctl show -p MainPID --value "${svc}.service" 2>/dev/null || printf '0')"
        rss="$(read_proc_rss_mb "$pid")"
        doc_ok "Service ${svc} active (PID ${pid}, RSS ${rss})"
        if [[ -r "/proc/${pid}/cmdline" ]]; then
          cmdline="$(tr '\0' ' ' < "/proc/${pid}/cmdline")"
          if [[ "$cmdline" =~ $key_re ]]; then
            doc_ok "Live process ${svc} verified with '-k _'"
          else
            doc_fail "Live process ${svc} is running WITHOUT '-k _'"
          fi
        fi
      else
        doc_fail "Service ${svc} is not active"
      fi
    done
  else
    doc_warn "systemctl disabled/unavailable; skipped live process checks"
  fi

  # 4. Keys & directory permissions
  if [[ -d "$RDESK_LIB_DIR" ]]; then
    local lib_mode
    lib_mode="$(file_mode "$RDESK_LIB_DIR")"
    if [[ "$lib_mode" == "700" ]]; then
      doc_ok "Data directory mode is 700 (${RDESK_LIB_DIR})"
    else
      doc_warn "Data directory ${RDESK_LIB_DIR} mode is ${lib_mode} (expected 700)"
    fi
  else
    doc_fail "Data directory missing: ${RDESK_LIB_DIR}"
  fi

  if [[ -s "${RDESK_LIB_DIR}/id_ed25519" && -s "${RDESK_LIB_DIR}/id_ed25519.pub" ]]; then
    doc_ok "Ed25519 keypair present in ${RDESK_LIB_DIR}"
    local priv_mode
    priv_mode="$(file_mode "${RDESK_LIB_DIR}/id_ed25519")"
    if [[ "$priv_mode" == "600" ]]; then
      doc_ok "Private key mode is 600 (${RDESK_LIB_DIR}/id_ed25519)"
    else
      if chmod 0600 "${RDESK_LIB_DIR}/id_ed25519" 2>/dev/null; then
        doc_warn "Private key ${RDESK_LIB_DIR}/id_ed25519 mode was ${priv_mode}; fixed to 0600"
      else
        doc_fail "Private key ${RDESK_LIB_DIR}/id_ed25519 mode is ${priv_mode} (expected 0600; run with sudo to fix)"
      fi
    fi
  else
    doc_fail "Missing id_ed25519 / id_ed25519.pub in ${RDESK_LIB_DIR}"
  fi

  # 5. server.env bandwidth variables (> 0)
  if [[ -f "$env_file" ]]; then
    local env_mode
    env_mode="$(file_mode "$env_file")"
    if [[ "$env_mode" == "640" || "$env_mode" == "600" ]]; then
      doc_ok "Environment file mode is ${env_mode} (${env_file})"
    else
      doc_warn "Environment file ${env_file} mode is ${env_mode} (expected 640)"
    fi
    local var val
    for var in SINGLE_BANDWIDTH TOTAL_BANDWIDTH LIMIT_SPEED DOWNGRADE_THRESHOLD; do
      val="$(env_get "$var" "$env_file")"
      if is_positive_number "$val"; then
        doc_ok "${var}=${val}"
      else
        doc_fail "${var} is missing or not > 0 (value='${val}'; 0 falls back to hbbr default)"
      fi
    done
    val="$(env_get "DOWNGRADE_START_CHECK" "$env_file")"
    if is_positive_int "$val"; then
      doc_ok "DOWNGRADE_START_CHECK=${val}"
    else
      doc_fail "DOWNGRADE_START_CHECK is missing or not an integer > 0 (value='${val}')"
    fi
  else
    doc_fail "Environment file missing: ${env_file}"
  fi

  # 6. Listening ports
  if systemctl_enabled && command -v ss >/dev/null 2>&1; then
    local ss_out
    ss_out="$(ss -tuln 2>/dev/null || true)"
    if [[ -n "$ss_out" ]]; then
      local spec proto port
      for spec in "tcp:21115" "tcp:21116" "udp:21116" "tcp:21117"; do
        proto="${spec%%:*}"
        port="${spec##*:}"
        if printf '%s\n' "$ss_out" | awk -v pr="$proto" -v pt=":${port}" 'tolower($1) ~ "^" pr && $5 ~ pt "$" { found=1 } END { exit !found }'; then
          doc_ok "Listening on ${port}/${proto}"
        else
          doc_fail "Not listening on ${port}/${proto}"
        fi
      done
      for port in 21118 21119; do
        if printf '%s\n' "$ss_out" | awk -v pt=":${port}" '$5 ~ pt "$" { found=1 } END { exit !found }'; then
          doc_warn "WebSocket port ${port} is listening (normally unneeded)"
        fi
      done
    else
      doc_warn "ss -tuln returned no output; skipped port checks"
    fi
  fi

  # 7. Firewall status
  if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q '^Status: active'; then
    doc_ok "Firewall active: ufw"
  elif command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
    doc_ok "Firewall active: firewalld"
  else
    doc_warn "No active ufw/firewalld detected (verify nftables/iptables manually)"
  fi

  printf '\nSummary: %d failed, %d warnings\n' "$fails" "$warns"
  if (( fails > 0 )); then
    return 1
  fi
  return 0
}

cmd_limit() {
  local env_file="${RDESK_ETC_DIR}/server.env"
  local hbbs_unit="${RDESK_SYSTEMD_DIR}/rustdesk-hbbs.service"
  local hbbr_unit="${RDESK_SYSTEMD_DIR}/rustdesk-hbbr.service"

  if (( $# == 0 )); then
    cmd_status
    return 0
  fi

  local host single_bw total_bw limit_speed downgrade_threshold downgrade_start_check
  local mem_max="" mem_high="" cpu_quota=""
  local env_changed="0" unit_changed="0"

  host="$(env_get "RDESK_HOST" "$env_file")"
  single_bw="$(env_get "SINGLE_BANDWIDTH" "$env_file")"
  total_bw="$(env_get "TOTAL_BANDWIDTH" "$env_file")"
  limit_speed="$(env_get "LIMIT_SPEED" "$env_file")"
  downgrade_threshold="$(env_get "DOWNGRADE_THRESHOLD" "$env_file")"
  downgrade_start_check="$(env_get "DOWNGRADE_START_CHECK" "$env_file")"

  single_bw="${single_bw:-$DEFAULT_SINGLE_BW}"
  total_bw="${total_bw:-$DEFAULT_TOTAL_BW}"
  limit_speed="${limit_speed:-$DEFAULT_LIMIT_SPEED}"
  downgrade_threshold="${downgrade_threshold:-$DEFAULT_DOWNGRADE_THRESHOLD}"
  downgrade_start_check="${downgrade_start_check:-$DEFAULT_DOWNGRADE_START_CHECK}"

  while (( $# > 0 )); do
    case "$1" in
      --host) require_opt_arg "$1" "$#"; host="$2"; env_changed="1"; shift 2 ;;
      --single-bw) require_opt_arg "$1" "$#"; single_bw="$2"; env_changed="1"; shift 2 ;;
      --total-bw) require_opt_arg "$1" "$#"; total_bw="$2"; env_changed="1"; shift 2 ;;
      --limit-speed) require_opt_arg "$1" "$#"; limit_speed="$2"; env_changed="1"; shift 2 ;;
      --downgrade-threshold) require_opt_arg "$1" "$#"; downgrade_threshold="$2"; env_changed="1"; shift 2 ;;
      --downgrade-start-check) require_opt_arg "$1" "$#"; downgrade_start_check="$2"; env_changed="1"; shift 2 ;;
      --mem-max) require_opt_arg "$1" "$#"; mem_max="$2"; unit_changed="1"; shift 2 ;;
      --mem-high) require_opt_arg "$1" "$#"; mem_high="$2"; unit_changed="1"; shift 2 ;;
      --cpu-quota) require_opt_arg "$1" "$#"; cpu_quota="$2"; unit_changed="1"; shift 2 ;;
      -h|--help)
        cat <<'EOF'
Usage: rdeskctl.sh limit [options]
  --host <domain-or-ip>
  --single-bw <Mb/s>             (>0)
  --total-bw <Mb/s>              (>0)
  --limit-speed <Mb/s>           (>0)
  --downgrade-threshold <ratio>  (>0)
  --downgrade-start-check <sec>  (integer >0)
  --mem-max <size>               (e.g. 48M, 64M)
  --mem-high <size>              (e.g. 24M; auto-half if only --mem-max set)
  --cpu-quota <pct>              (e.g. 30%)
EOF
        return 0
        ;;
      *) die "Unknown limit option: $1" ;;
    esac
  done

  require_root

  if [[ -n "$host" ]] && ! is_valid_host "$host"; then
    die "Invalid --host value: $host"
  fi
  is_positive_number "$single_bw" || die "--single-bw must be > 0"
  is_positive_number "$total_bw" || die "--total-bw must be > 0"
  is_positive_number "$limit_speed" || die "--limit-speed must be > 0"
  is_positive_number "$downgrade_threshold" || die "--downgrade-threshold must be > 0"
  is_positive_int "$downgrade_start_check" || die "--downgrade-start-check must be an integer > 0"

  if [[ -n "$mem_max" ]]; then
    is_valid_mem "$mem_max" || die "--mem-max must match ^[1-9][0-9]*[MG]$"
    if [[ -z "$mem_high" ]]; then
      mem_high="$(calc_mem_high "$mem_max")"
    fi
  fi
  if [[ -n "$mem_high" ]]; then
    is_valid_mem "$mem_high" || die "--mem-high must match ^[1-9][0-9]*[MG]$"
    local effective_max="$mem_max"
    if [[ -z "$effective_max" && -f "$hbbr_unit" ]]; then
      effective_max="$(unit_get_directive "$hbbr_unit" "MemoryMax")"
    fi
    if [[ -n "$effective_max" ]] && is_valid_mem "$effective_max"; then
      if (( $(mem_to_mb "$mem_high") > $(mem_to_mb "$effective_max") )); then
        die "--mem-high (${mem_high}) cannot exceed MemoryMax (${effective_max})"
      fi
    fi
  fi
  if [[ -n "$cpu_quota" ]]; then
    is_valid_cpu_quota "$cpu_quota" || die "--cpu-quota must match ^[1-9][0-9]*%$"
  fi

  if [[ "$env_changed" == "1" ]]; then
    local env_content
    env_content="$(render_env_content "$host" "$single_bw" "$total_bw" "$limit_speed" "$downgrade_threshold" "$downgrade_start_check")"
    atomic_write_file "$env_file" "0640" "root:${RDESK_GROUP}" "${env_content}"$'\n'
    log_info "Updated ${env_file}"
  fi

  if [[ "$unit_changed" == "1" ]]; then
    local u
    for u in "$hbbs_unit" "$hbbr_unit"; do
      [[ -f "$u" ]] || die "Unit file missing: $u"
      if [[ -n "$mem_high" ]]; then
        update_unit_directive "$u" "MemoryHigh" "$mem_high"
      fi
      if [[ -n "$mem_max" ]]; then
        update_unit_directive "$u" "MemoryMax" "$mem_max"
      fi
      if [[ -n "$cpu_quota" ]]; then
        update_unit_directive "$u" "CPUQuota" "$cpu_quota"
      fi
    done
    log_info "Updated systemd unit limits"
  fi

  if systemctl_enabled; then
    if [[ "$unit_changed" == "1" ]]; then
      run_systemctl daemon-reload
      run_systemctl restart rustdesk-hbbs.service rustdesk-hbbr.service
    elif [[ "$env_changed" == "1" ]]; then
      run_systemctl restart rustdesk-hbbr.service
    fi
  fi
}

cmd_export() {
  local host=""
  local mode="all"

  while (( $# > 0 )); do
    case "$1" in
      --host) require_opt_arg "$1" "$#"; host="$2"; shift 2 ;;
      --qr) mode="qr"; shift ;;
      --raw) mode="raw"; shift ;;
      -h|--help)
        printf 'Usage: rdeskctl.sh export [--host <domain-or-ip>] [--qr | --raw]\n'
        return 0
        ;;
      *) die "Unknown export option: $1" ;;
    esac
  done

  local pub_file="${RDESK_LIB_DIR}/id_ed25519.pub"
  if [[ ! -r "$pub_file" ]]; then
    if [[ "$RDESK_ALLOW_NONROOT" != "1" && "${EUID:-$(id -u)}" -ne 0 ]]; then
      die "Public key not readable: ${pub_file} (try running with sudo)"
    fi
    die "Public key not readable: ${pub_file}"
  fi

  if [[ -z "$host" ]]; then
    host="$(env_get "RDESK_HOST" "${RDESK_ETC_DIR}/server.env")"
  fi
  if [[ -z "$host" ]]; then
    die "Host not configured. Pass --host <domain-or-ip> or set RDESK_HOST in ${RDESK_ETC_DIR}/server.env"
  fi
  is_valid_host "$host" || die "Invalid host: $host"

  local pub_key
  pub_key="$(tr -d '\r\n ' < "$pub_file")"
  local key_re='^[A-Za-z0-9+/=]+$'
  if [[ -z "$pub_key" || ! "$pub_key" =~ $key_re ]]; then
    die "Invalid public key content in ${pub_file}"
  fi

  local import_str qr_payload
  import_str="$(encode_import_config "$host" "$pub_key")"
  qr_payload="$(format_android_qr_payload "$host" "$pub_key")"

  case "$mode" in
    raw)
      printf '%s\n' "$import_str"
      ;;
    qr)
      if command -v qrencode >/dev/null 2>&1; then
        qrencode -t ANSIUTF8 "$qr_payload"
      else
        printf '%s\n' "$qr_payload"
        log_warn "qrencode not installed; printed plain Android scan string (install qrencode to render terminal QR)."
      fi
      ;;
    all)
      printf 'Host: %s\n' "$host"
      printf 'Key:  %s\n\n' "$pub_key"
      printf '[1] Clipboard Import String (Settings -> Network -> Import Server Config):\n%s\n\n' "$import_str"
      printf '[2] Android QR Payload:\n%s\n' "$qr_payload"
      if command -v qrencode >/dev/null 2>&1; then
        qrencode -t ANSIUTF8 "$qr_payload"
      else
        printf '(Tip: install qrencode to render this as a scannable terminal QR code.)\n'
      fi
      printf '\n[3] Windows One-Liner:\nrustdesk.exe --config %s\n' "$import_str"
      ;;
  esac
}

cmd_backup() {
  local out_file="${1:-}"
  if [[ "$out_file" == "-h" || "$out_file" == "--help" ]]; then
    printf 'Usage: rdeskctl.sh backup [output.tar.gz]\n'
    return 0
  fi

  require_root
  if [[ -z "$out_file" ]]; then
    out_file="./rustdesk-backup-$(date +%Y%m%d-%H%M%S).tar.gz"
  fi
  if [[ -d "$out_file" ]]; then
    die "Backup output path is a directory: $out_file"
  fi

  local key_priv="${RDESK_LIB_DIR}/id_ed25519"
  local key_pub="${RDESK_LIB_DIR}/id_ed25519.pub"
  local env_file="${RDESK_ETC_DIR}/server.env"

  [[ -f "$key_priv" ]] || die "Missing private key: $key_priv"
  [[ -f "$key_pub" ]]  || die "Missing public key: $key_pub"
  [[ -f "$env_file" ]] || die "Missing env file: $env_file"

  local stage_dir out_dir tmp_tar
  stage_dir="$(mktemp -d)"
  register_cleanup "$stage_dir"
  chmod 0700 "$stage_dir"

  cp -- "$key_priv" "${stage_dir}/id_ed25519"
  cp -- "$key_pub" "${stage_dir}/id_ed25519.pub"
  cp -- "$env_file" "${stage_dir}/server.env"
  chmod 0600 "${stage_dir}/id_ed25519"
  chmod 0644 "${stage_dir}/id_ed25519.pub"
  chmod 0640 "${stage_dir}/server.env"

  out_dir="$(dirname "$out_file")"
  mkdir -p "$out_dir"
  tmp_tar="$(mktemp "${out_dir}/.rdeskctl.backup.XXXXXX")"
  register_cleanup "$tmp_tar"

  tar -czf "$tmp_tar" -C "$stage_dir" id_ed25519 id_ed25519.pub server.env
  chmod 0600 "$tmp_tar"
  mv -f "$tmp_tar" "$out_file"
  log_info "Backup written (mode 0600): $out_file"
}

cmd_restore() {
  local archive="${1:-}"
  if [[ -z "$archive" || "$archive" == "-h" || "$archive" == "--help" ]]; then
    printf 'Usage: rdeskctl.sh restore <backup.tar.gz>\n'
    if [[ -n "$archive" ]]; then
      return 0
    else
      exit 1
    fi
  fi

  require_root
  [[ -f "$archive" ]] || die "Backup archive not found: $archive"

  local members
  members="$(tar -tzf "$archive")" || die "Failed to read tar archive: $archive"

  if printf '%s\n' "$members" | grep -Eq '(^/|(^|/)\.\.(/|$))'; then
    die "Unsafe path detected in archive: $archive"
  fi

  local req
  for req in id_ed25519 id_ed25519.pub server.env; do
    if ! printf '%s\n' "$members" | grep -Fxq "$req"; then
      die "Backup archive missing required file: $req"
    fi
  done

  ensure_system_user
  ensure_directories

  local stage_dir
  stage_dir="$(mktemp -d)"
  register_cleanup "$stage_dir"
  chmod 0700 "$stage_dir"
  if tar --version 2>/dev/null | grep -qi 'gnu tar'; then
    tar --no-same-owner --no-same-permissions -xzf "$archive" -C "$stage_dir" id_ed25519 id_ed25519.pub server.env
  else
    tar -xzf "$archive" -C "$stage_dir" id_ed25519 id_ed25519.pub server.env
  fi

  for req in id_ed25519 id_ed25519.pub server.env; do
    if [[ ! -f "${stage_dir}/${req}" || -L "${stage_dir}/${req}" ]]; then
      die "Extracted member is not a regular file: ${req}"
    fi
  done

  atomic_copy_file "${stage_dir}/id_ed25519" "${RDESK_LIB_DIR}/id_ed25519" "0600" "${RDESK_USER}:${RDESK_GROUP}"
  atomic_copy_file "${stage_dir}/id_ed25519.pub" "${RDESK_LIB_DIR}/id_ed25519.pub" "0644" "${RDESK_USER}:${RDESK_GROUP}"
  atomic_copy_file "${stage_dir}/server.env" "${RDESK_ETC_DIR}/server.env" "0640" "root:${RDESK_GROUP}"

  if systemctl_enabled && [[ -f "${RDESK_SYSTEMD_DIR}/rustdesk-hbbs.service" ]]; then
    run_systemctl restart rustdesk-hbbs.service rustdesk-hbbr.service
  fi

  log_info "Restored keys and server.env from $archive"
}

restart_hbbr_for_list_change() {
  local list_type="$1"
  if systemctl_enabled; then
    if systemctl is-active --quiet rustdesk-hbbr.service 2>/dev/null; then
      run_systemctl restart rustdesk-hbbr.service
      log_info "Restarted rustdesk-hbbr.service to reload ${list_type}.txt"
    else
      log_info "rustdesk-hbbr.service is not active; ${list_type}.txt will take effect on next start."
    fi
  else
    log_info "systemctl disabled/unavailable; restart hbbr manually to reload ${list_type}.txt."
  fi
}

cmd_block() {
  local action="${1:-}"
  if [[ -z "$action" || "$action" == "-h" || "$action" == "--help" ]]; then
    cat <<'EOF'
Usage:
  rdeskctl.sh block list [--type blocklist|blacklist|all]
  rdeskctl.sh block add <ip> [--type blocklist|blacklist]
  rdeskctl.sh block remove <ip> [--type blocklist|blacklist]
EOF
    if [[ -n "$action" ]]; then
      return 0
    else
      exit 1
    fi
  fi
  shift

  local target="" list_type=""
  case "$action" in
    add|remove) list_type="blocklist" ;;
    list)       list_type="all" ;;
    *)          die "Unknown block action: $action (use add, remove, or list)" ;;
  esac

  while (( $# > 0 )); do
    case "$1" in
      --type) require_opt_arg "$1" "$#"; list_type="$2"; shift 2 ;;
      -h|--help)
        cmd_block --help
        return 0
        ;;
      -*) die "Unknown block option: $1" ;;
      *)
        if [[ "$action" == "list" ]]; then
          die "Unexpected argument for 'block list': $1"
        fi
        if [[ -n "$target" ]]; then
          die "Multiple IP arguments provided: $target and $1"
        fi
        target="$1"
        shift
        ;;
    esac
  done

  if [[ "$action" == "list" ]]; then
    case "$list_type" in
      blocklist|blacklist|all) ;;
      *) die "Invalid --type: $list_type (use blocklist, blacklist, or all)" ;;
    esac
    local t f
    for t in blocklist blacklist; do
      if [[ "$list_type" == "all" || "$list_type" == "$t" ]]; then
        f="${RDESK_LIB_DIR}/${t}.txt"
        printf '=== %s (%s) ===\n' "$t" "$f"
        if [[ -s "$f" ]]; then
          cat "$f"
        else
          printf '(empty)\n'
        fi
      fi
    done
    return 0
  fi

  [[ -n "$target" ]] || die "Missing IP argument for 'block ${action}'"
  is_valid_target_ip "$target" || die "Invalid IP address (hbbr expects exact IPv4 or IPv6, not CIDR): $target"

  case "$list_type" in
    blocklist|blacklist) ;;
    *) die "Invalid --type: $list_type (use blocklist or blacklist)" ;;
  esac

  require_root
  mkdir -p "$RDESK_LIB_DIR"
  local file="${RDESK_LIB_DIR}/${list_type}.txt"
  local tmp
  tmp="$(mktemp "${RDESK_LIB_DIR}/.rdeskctl.list.XXXXXX")"
  register_cleanup "$tmp"

  if [[ "$action" == "add" ]]; then
    if [[ -f "$file" ]]; then
      if grep -Fxq -- "$target" "$file"; then
        rm -f -- "$tmp"
        log_info "Entry already in ${list_type}.txt: $target"
        return 0
      fi
      cat -- "$file" > "$tmp"
    fi
    printf '%s\n' "$target" >> "$tmp"
    chmod 0640 "$tmp"
    chown_if_allowed "${RDESK_USER}:${RDESK_GROUP}" "$tmp"
    mv -f "$tmp" "$file"
    log_info "Added ${target} to ${list_type}.txt"
    restart_hbbr_for_list_change "$list_type"
  else
    if [[ ! -f "$file" ]]; then
      rm -f -- "$tmp"
      log_info "List file does not exist: $file"
      return 0
    fi
    if ! grep -Fxq -- "$target" "$file"; then
      rm -f -- "$tmp"
      log_info "Entry not found in ${list_type}.txt: $target"
      return 0
    fi
    grep -Fxv -- "$target" "$file" > "$tmp" || true
    chmod 0640 "$tmp"
    chown_if_allowed "${RDESK_USER}:${RDESK_GROUP}" "$tmp"
    mv -f "$tmp" "$file"
    log_info "Removed ${target} from ${list_type}.txt"
    restart_hbbr_for_list_change "$list_type"
  fi
}

cmd_uninstall() {
  local purge="0"
  local no_firewall="0"
  while (( $# > 0 )); do
    case "$1" in
      --purge) purge="1"; shift ;;
      --no-firewall) no_firewall="1"; shift ;;
      -h|--help)
        printf 'Usage: rdeskctl.sh uninstall [--purge] [--no-firewall]\n'
        return 0
        ;;
      *) die "Unknown uninstall option: $1" ;;
    esac
  done

  require_root

  if [[ "$purge" == "1" ]]; then
    is_safe_purge_dir "$RDESK_LIB_DIR" || die "Refusing to purge unsafe RDESK_LIB_DIR: ${RDESK_LIB_DIR}"
    is_safe_purge_dir "$RDESK_ETC_DIR" || die "Refusing to purge unsafe RDESK_ETC_DIR: ${RDESK_ETC_DIR}"
  fi

  if systemctl_enabled; then
    systemctl stop rustdesk-hbbr.service rustdesk-hbbs.service 2>/dev/null || true
    systemctl disable rustdesk-hbbr.service rustdesk-hbbs.service 2>/dev/null || true
  fi

  rm -f -- "${RDESK_SYSTEMD_DIR}/rustdesk-hbbs.service" "${RDESK_SYSTEMD_DIR}/rustdesk-hbbr.service"
  if systemctl_enabled; then
    run_systemctl daemon-reload
  fi

  rm -f -- "${RDESK_BIN_DIR}/hbbs" "${RDESK_BIN_DIR}/hbbr"

  if [[ "$purge" == "1" ]]; then
    if [[ "$no_firewall" == "0" ]]; then
      remove_firewall_rules
    fi
    rm -rf -- "$RDESK_LIB_DIR" "$RDESK_ETC_DIR"
    if [[ "$RDESK_NO_CHOWN" != "1" ]] && id -u "$RDESK_USER" >/dev/null 2>&1; then
      userdel "$RDESK_USER" 2>/dev/null || true
    fi
    log_info "Uninstalled and purged binaries, units, keys, and config."
  else
    log_info "Uninstalled binaries and systemd units."
    log_info "Preserved keys and config in ${RDESK_LIB_DIR} and ${RDESK_ETC_DIR} (use --purge to remove)."
  fi
}

usage() {
  cat <<EOF
rdeskctl.sh ${RDESKCTL_VERSION} - Minimal native RustDesk server manager (zero Docker)

Usage: rdeskctl.sh <command> [options]

Commands:
  install    Download verified hbbs/hbbr, configure systemd limits & firewall
  upgrade    Verify SHA256, swap binaries with auto-rollback (keeps keys)
  status     Show service status, RSS memory, cgroup limits, ports
  doctor     Audit key enforcement (-k _), limits, permissions, ports
  limit      Atomically update server.env bandwidth and systemd MemoryMax
  export     Print clipboard import string, Android QR payload, Windows CLI
  backup     Archive id_ed25519*, server.env with 0600 permissions
  restore    Restore keys and server.env from backup archive
  block      Manage hbbr blocklist.txt / blacklist.txt (add|remove|list)
  uninstall  Stop services and remove binaries/units (--purge deletes keys & firewall rules)
EOF
}

main() {
  local cmd="${1:-}"
  if [[ -z "$cmd" || "$cmd" == "-h" || "$cmd" == "--help" ]]; then
    usage
    return 0
  fi
  shift

  case "$cmd" in
    install)   cmd_install "$@" ;;
    upgrade)   cmd_upgrade "$@" ;;
    status)    cmd_status "$@" ;;
    doctor)    cmd_doctor "$@" ;;
    limit)     cmd_limit "$@" ;;
    export)    cmd_export "$@" ;;
    backup)    cmd_backup "$@" ;;
    restore)   cmd_restore "$@" ;;
    block)     cmd_block "$@" ;;
    uninstall) cmd_uninstall "$@" ;;
    *) die "Unknown command: $cmd (run '$0 --help')" ;;
  esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  trap cleanup_temps EXIT
  main "$@"
fi
