#!/usr/bin/env bash
set -Eeuo pipefail

# MrDebian Smart VPN Installer V4 / Network Control System
# Supported: Ubuntu 22.04/24.04 and Debian 11/12.

APP_DIR="/etc/vless-ws"
DB_FILE="${APP_DIR}/users.tsv"
ENV_FILE="${APP_DIR}/server.env"
USAGE_FILE="${APP_DIR}/usage.tsv"
XRAY_CONFIG="/usr/local/etc/xray/config.json"
MANAGER="/usr/local/sbin/vless-manager"
NGINX_SITE="/etc/nginx/sites-available/vless-ws"
WEBROOT="/var/www/vless-ws"
FAIL2BAN_JAIL="/etc/fail2ban/jail.d/mrdebian.local"
XRAY_PORT=10000
XHTTP_PORT=10001
WS_NTLS_PORT=10002
HUP_PORT=10003
XHTTP_NTLS_PORT=10004
XRAY_API_PORT=10085

red='\033[0;31m'
green='\033[0;32m'
yellow='\033[1;33m'
reset='\033[0m'

die() {
  echo -e "${red}RALAT:${reset} $*" >&2
  exit 1
}

need_root() {
  [[ "${EUID}" -eq 0 ]] || die "Jalankan sebagai root."
}

valid_name() {
  [[ "$1" =~ ^[A-Za-z0-9_-]{1,32}$ ]]
}

load_env() {
  [[ -r "${ENV_FILE}" ]] || die "Server belum dipasang. Pilih Install."
  # shellcheck disable=SC1090
  . "${ENV_FILE}"
  XHTTP_PATH="${XHTTP_PATH:-${WS_PATH}-xhttp}"
  WS_NTLS_PATH="${WS_NTLS_PATH:-${WS_PATH}-ntls}"
  HUP_PATH="${HUP_PATH:-${WS_PATH}-hup}"
  XHTTP_NTLS_PATH="${XHTTP_NTLS_PATH:-${WS_PATH}-xhttp-ntls}"
}

install_fail2ban() {
  export DEBIAN_FRONTEND=noninteractive
  apt-get install -y fail2ban python3-systemd ufw
  install -d -m 755 "$(dirname "${FAIL2BAN_JAIL}")"
  local backup="" candidate
  candidate="$(mktemp)"
  if [[ -f "${FAIL2BAN_JAIL}" ]]; then
    backup="$(mktemp)"
    cp -p "${FAIL2BAN_JAIL}" "${backup}"
  fi
  # Backend journal untuk Ubuntu/Debian tanpa /var/log/auth.log.
  # UFW menyekat IP penyerang walaupun port SSH ditukar.
  cat > "${candidate}" <<'EOF'
[sshd]
enabled = true
backend = systemd
banaction = ufw
maxretry = 5
findtime = 10m
bantime = 1h
ignoreip = 127.0.0.1/8 ::1
EOF
  install -m 644 "${candidate}" "${FAIL2BAN_JAIL}"
  rm -f "${candidate}"
  if ! fail2ban-client -t; then
    if [[ -n "${backup}" ]]; then
      cp -p "${backup}" "${FAIL2BAN_JAIL}"
      rm -f "${backup}"
    else
      rm -f "${FAIL2BAN_JAIL}"
    fi
    die "Konfigurasi Fail2ban gagal; fail jail asal dikekalkan."
  fi
  [[ -z "${backup}" ]] || rm -f "${backup}"
  systemctl enable fail2ban
  systemctl restart fail2ban
  echo "Fail2ban SSH aktif: 5 kegagalan dalam 10 minit, sekatan 1 jam."
}

fail2ban_status() {
  command -v fail2ban-client >/dev/null 2>&1 || die "Fail2ban belum dipasang. Jalankan menu fail2ban-install."
  fail2ban-client status sshd
}

install_xray() {
  if ! command -v xray >/dev/null 2>&1; then
    (
      umask 077
      local upstream
      upstream=$(mktemp)
      trap 'rm -f -- "$upstream"' EXIT
      curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fLSs --connect-timeout 15 --max-time 120 \
        https://raw.githubusercontent.com/XTLS/Xray-install/main/install-release.sh -o "$upstream"
      bash -n "$upstream"
      bash "$upstream" install
    )
  fi
}

collect_usage() (
  load_env
  local raw delta merged
  install -d -m 700 "${APP_DIR}"
  touch "${USAGE_FILE}"
  command -v flock >/dev/null 2>&1 || return 0
  exec 9>"${APP_DIR}/usage.lock"
  flock -n 9 || return 0

  raw="$(xray api statsquery --server="127.0.0.1:${XRAY_API_PORT}" \
    -pattern 'user>>>' -reset 2>/dev/null || true)"
  [[ -n "${raw}" ]] || return 0
  delta="$(mktemp)"
  merged="$(mktemp)"
  jq -r '
    reduce (.stat[]? | select(.name | startswith("user>>>"))) as $stat
      ({};
        .[($stat.name | split(">>>")[1])] += ($stat.value // 0)
      )
    | to_entries[]
    | "\(.key)\t\(.value)"
  ' <<<"${raw}" > "${delta}"
  awk -F '\t' '{ total[$1]+=$2 } END { for (u in total) print u "\t" total[u] }' \
    "${USAGE_FILE}" "${delta}" > "${merged}"
  install -m 600 "${merged}" "${USAGE_FILE}"
  rm -f "${delta}" "${merged}"
)

format_bytes() {
  awk -v bytes="${1:-0}" 'BEGIN {
    split("B KB MB GB TB", unit, " "); n=1
    while (bytes >= 1024 && n < 5) { bytes/=1024; n++ }
    if (n == 1) printf "%.0f %s", bytes, unit[n]
    else printf "%.2f %s", bytes, unit[n]
  }'
}

# Keep configuration private while granting the actual systemd service group read access.
xray_config_permissions() {
  local config="$1" service_user service_group
  service_user="$(systemctl show xray.service -p User --value)"
  service_user="${service_user:-root}"
  service_group="$(systemctl show xray.service -p Group --value)"
  if [[ -z "$service_group" ]]; then
    service_group="$(id -gn "$service_user")" || die "Cannot resolve Xray service group."
  fi
  getent group "$service_group" >/dev/null || die "Xray service group not found."
  chown "root:$service_group" "$(dirname "$XRAY_CONFIG")" "$config"
  chmod 750 "$(dirname "$XRAY_CONFIG")"
  chmod 640 "$config"
}

xray_restart_checked() {
  systemctl restart xray
  sleep 3
  if ! systemctl is-active --quiet xray; then
    journalctl -u xray -n 25 --no-pager >&2 || true
    die "Xray service failed; inspect the journal above."
  fi
}

rebuild_xray() {
  load_env
  local clients='[]'
  local name uuid expires
  local config_tmp="${XRAY_CONFIG%.json}.new.json"

  collect_usage || true

  touch "${DB_FILE}"
  while IFS=$'\t' read -r name uuid expires; do
    [[ -n "${name}" && -n "${uuid}" ]] || continue
    clients="$(
      jq -c \
        --arg id "${uuid}" \
        --arg email "${name}" \
        '. + [{"id":$id,"email":$email}]' <<<"${clients}"
    )"
  done < "${DB_FILE}"

  mkdir -p "$(dirname "${XRAY_CONFIG}")"
  jq -n \
    --argjson clients "${clients}" \
    --arg path "${WS_PATH}" \
    --arg xhttp_path "${XHTTP_PATH}" \
    --arg ws_ntls_path "${WS_NTLS_PATH}" \
    --arg hup_path "${HUP_PATH}" \
    --arg xhttp_ntls_path "${XHTTP_NTLS_PATH}" \
    --argjson port "${XRAY_PORT}" \
    --argjson xhttp_port "${XHTTP_PORT}" \
    --argjson ws_ntls_port "${WS_NTLS_PORT}" \
    --argjson hup_port "${HUP_PORT}" \
    --argjson xhttp_ntls_port "${XHTTP_NTLS_PORT}" \
    --argjson api_port "${XRAY_API_PORT}" \
    '{
      log: {loglevel: "warning"},
      api: {tag: "api", services: ["StatsService"]},
      stats: {},
      policy: {levels: {"0": {statsUserUplink: true, statsUserDownlink: true}}},
      inbounds: [{
        tag: "vless-ws",
        listen: "127.0.0.1",
        port: $port,
        protocol: "vless",
        settings: {
          clients: $clients,
          decryption: "none"
        },
        streamSettings: {
          network: "ws",
          security: "none",
          wsSettings: {path: $path}
        }
      }, {
        tag: "vless-xhttp",
        listen: "127.0.0.1",
        port: $xhttp_port,
        protocol: "vless",
        settings: {
          clients: $clients,
          decryption: "none"
        },
        streamSettings: {
          network: "xhttp",
          security: "none",
          xhttpSettings: {path: $xhttp_path, mode: "auto"}
        }
      }, {
        tag: "vless-ws-ntls",
        listen: "127.0.0.1",
        port: $ws_ntls_port,
        protocol: "vless",
        settings: {clients: $clients, decryption: "none"},
        streamSettings: {
          network: "ws", security: "none", wsSettings: {path: $ws_ntls_path}
        }
      }, {
        tag: "vless-httpupgrade",
        listen: "127.0.0.1",
        port: $hup_port,
        protocol: "vless",
        settings: {clients: $clients, decryption: "none"},
        streamSettings: {
          network: "httpupgrade", security: "none",
          httpupgradeSettings: {path: $hup_path}
        }
      }, {
        tag: "vless-xhttp-ntls",
        listen: "127.0.0.1",
        port: $xhttp_ntls_port,
        protocol: "vless",
        settings: {clients: $clients, decryption: "none"},
        streamSettings: {
          network: "xhttp", security: "none",
          xhttpSettings: {path: $xhttp_ntls_path, mode: "auto"}
        }
      }, {
        tag: "api-in",
        listen: "127.0.0.1",
        port: $api_port,
        protocol: "dokodemo-door",
        settings: {address: "127.0.0.1"}
      }],
      routing: {rules: [{type: "field", inboundTag: ["api-in"], outboundTag: "api"}]},
      outbounds: [
        {tag: "direct", protocol: "freedom"},
        {tag: "blocked", protocol: "blackhole"}
      ]
    }' > "${config_tmp}"

  xray run -test -config "${config_tmp}"
  xray_config_permissions "${config_tmp}"
  mv "${config_tmp}" "${XRAY_CONFIG}"
  xray_restart_checked
}

make_link() {
  local uuid="$1"
  local name="$2"
  local encoded_path="${WS_PATH//\//%2F}"
  printf '%s\n' \
    "vless://${uuid}@${CLIENT_ADDRESS}:443?encryption=none&security=tls&sni=${DOMAIN}&type=ws&host=${DOMAIN}&path=${encoded_path}#${name}"
}

make_xhttp_link() {
  local uuid="$1"
  local name="$2"
  local encoded_path="${XHTTP_PATH//\//%2F}"
  printf '%s\n' \
    "vless://${uuid}@${CLIENT_ADDRESS}:443?encryption=none&security=tls&sni=${DOMAIN}&alpn=h2%2Chttp%2F1.1&type=xhttp&host=${DOMAIN}&path=${encoded_path}&mode=packet-up#${name}-XHTTP"
}

make_ws_ntls_link() {
  local uuid="$1" name="$2" encoded_path="${WS_NTLS_PATH//\//%2F}"
  printf '%s\n' \
    "vless://${uuid}@${CLIENT_ADDRESS}:80?encryption=none&security=none&type=ws&host=${DOMAIN}&path=${encoded_path}#${name}-WS-NTLS"
}

make_hup_link() {
  local uuid="$1" name="$2" encoded_path="${HUP_PATH//\//%2F}"
  printf '%s\n' \
    "vless://${uuid}@${CLIENT_ADDRESS}:443?encryption=none&security=tls&sni=${DOMAIN}&type=httpupgrade&host=${DOMAIN}&path=${encoded_path}#${name}-HUP"
}

make_xhttp_ntls_link() {
  local uuid="$1" name="$2" encoded_path="${XHTTP_NTLS_PATH//\//%2F}"
  printf '%s\n' \
    "vless://${uuid}@${CLIENT_ADDRESS}:8080?encryption=none&security=none&type=xhttp&host=${DOMAIN}&path=${encoded_path}&mode=packet-up#${name}-XHTTP-NTLS"
}

add_user() {
  load_env
  local name days uuid expiry expiry_epoch

  read -r -p "Nama pengguna: " name
  valid_name "${name}" || die "Gunakan huruf, nombor, _ atau - sahaja."
  grep -q "^${name}"$'\t' "${DB_FILE}" 2>/dev/null &&
    die "Pengguna ${name} sudah wujud."

  read -r -p "Tempoh akaun dalam hari: " days
  [[ "${days}" =~ ^[1-9][0-9]*$ ]] || die "Bilangan hari tidak sah."
  (( days <= 3650 )) || die "Tempoh maksimum ialah 3650 hari."

  uuid="$(xray uuid)"
  expiry_epoch="$(( $(date +%s) + days * 86400 ))"
  expiry="$(date -u -d "@${expiry_epoch}" +%Y-%m-%d)"
  printf '%s\t%s\t%s\n' "${name}" "${uuid}" "${expiry}" >> "${DB_FILE}"

  rebuild_xray
  echo
  echo -e "${green}======================================${reset}"
  echo -e "${green} CONFIG VLESS WS TLS${reset}"
  echo -e "${green}======================================${reset}"
  echo "Nama       : ${name}"
  echo "Address    : ${CLIENT_ADDRESS}"
  echo "Port       : 443"
  echo "UUID       : ${uuid}"
  echo "Encryption : none"
  echo "Network    : ws"
  echo "WS Host    : ${DOMAIN}"
  echo "WS Path    : ${WS_PATH}"
  echo "TLS        : tls"
  echo "SNI        : ${DOMAIN}"
  echo "Tamat      : ${expiry}"
  echo "======================================"
  echo
  echo "---------- WS TLS ----------"
  make_link "${uuid}" "${name}"
  echo
  echo "---------- XHTTP TLS ----------"
  make_xhttp_link "${uuid}" "${name}"
  echo
  echo "---------- WS NON-TLS ----------"
  make_ws_ntls_link "${uuid}" "${name}"
  echo
  echo "---------- HTTPUPGRADE TLS ----------"
  make_hup_link "${uuid}" "${name}"
  echo
  echo "---------- XHTTP NON-TLS ----------"
  make_xhttp_ntls_link "${uuid}" "${name}"
  echo
  echo "======================================"
}

delete_user() {
  load_env
  local name temp

  read -r -p "Nama pengguna yang mahu dipadam: " name
  valid_name "$name" || die "Nama pengguna tidak sah."
  grep -q "^${name}"$'\t' "${DB_FILE}" 2>/dev/null ||
    die "Pengguna tidak ditemui."

  temp="$(mktemp)"
  awk -F '\t' -v target="${name}" '$1 != target' "${DB_FILE}" > "${temp}"
  install -m 600 "${temp}" "${DB_FILE}"
  rm -f "${temp}"

  rebuild_xray
  echo -e "${green}Pengguna ${name} telah dipadam.${reset}"
}

list_users() {
  load_env
  local today name uuid expiry status recent_activity used used_text
  collect_usage || true
  today="$(date -u +%Y-%m-%d)"
  recent_activity="$(
    journalctl -u xray --since "2 minutes ago" --no-pager -o cat 2>/dev/null ||
      true
  )"

  printf '%-20s %-12s %-12s %s\n' "NAMA" "STATUS" "DIGUNA" "TAMAT"
  printf '%-20s %-12s %-12s %s\n' "----" "------" "------" "-----"
  while IFS=$'\t' read -r name uuid expiry; do
    [[ -n "${name}" ]] || continue
    if [[ "${expiry}" < "${today}" ]]; then
      status="Tamat"
    elif grep -Fq "email: ${name}" <<<"${recent_activity}"; then
      status="Online"
    else
      status="Offline"
    fi
    used="$(awk -F '\t' -v user="${name}" '$1 == user {print $2; exit}' "${USAGE_FILE}")"
    used_text="$(format_bytes "${used:-0}")"
    printf '%-20s %-12s %-12s %s\n' "${name}" "${status}" "${used_text}" "${expiry}"
  done < "${DB_FILE}"
}

purge_expired() {
  load_env
  local today temp before after
  today="$(date -u +%Y-%m-%d)"
  temp="$(mktemp)"
  before="$(wc -l < "${DB_FILE}")"

  awk -F '\t' -v today="${today}" '$3 >= today' "${DB_FILE}" > "${temp}"
  install -m 600 "${temp}" "${DB_FILE}"
  rm -f "${temp}"
  after="$(wc -l < "${DB_FILE}")"

  if [[ "${before}" != "${after}" ]]; then
    rebuild_xray
  fi
}

valid_domain() {
  local label
  [[ ${#1} -le 253 && "$1" == *.* && "$1" != *..* && "$1" != *. ]] || return 1
  local -a labels
  IFS=. read -r -a labels <<< "$1"
  for label in "${labels[@]}"; do
    [[ ${#label} -le 63 && "${label}" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?$ ]] || return 1
  done
  [[ "${labels[-1]}" =~ ^[A-Za-z]{2,}$ ]]
}

install_renewal_hook() {
  install -d -m 755 /etc/letsencrypt/renewal-hooks/deploy
  cat > /etc/letsencrypt/renewal-hooks/deploy/vless-nginx <<'EOF'
#!/usr/bin/env bash
set -e
nginx -t
systemctl reload nginx
EOF
  chmod 755 /etc/letsencrypt/renewal-hooks/deploy/vless-nginx
}

issue_certificate() {
  local email
  local -a args=(certonly --webroot -w "${WEBROOT}" -d "${DOMAIN}"
    --cert-name "${DOMAIN}" --non-interactive --agree-tos)
  if [[ "${1:-}" == renew ]]; then args+=(--force-renewal); else args+=(--keep-until-expiring); fi
  read -r -p "Email Let's Encrypt (boleh kosong): " email
  if [[ -n "${email}" ]]; then
    args+=(--email "${email}")
  else
    args+=(--register-unsafely-without-email)
  fi
  certbot "${args[@]}"
}

manage_certificate() {
  load_env
  local choice confirm
  md_head 'CERTIFICATE CENTER'
  md_info 'DOMAIN' "$DOMAIN"
  md_cert_info "$DOMAIN"
  md_section 'TLS MANAGEMENT'
  md_item 1 'Install / reissue if due'
  md_item 2 'Renew existing certificate if due'
  md_item 3 'Force renewal (rate limits apply)'
  md_item 0 'Back'
  md_rule
  read -r -p ' MRDEBIAN > Select: ' choice || return 0
  case "$choice" in
    1|01)
      if ! md_dns "$DOMAIN" || ! issue_certificate; then md_fail 'Certificate issuance failed.'; return 0; fi ;;
    2|02)
      if ! certbot renew --cert-name "$DOMAIN"; then md_fail 'Renewal failed. Check DNS or install first.'; return 0; fi ;;
    3|03)
      md_warn "Let's Encrypt rate limits apply."
      read -r -p ' Force renewal now? [y/N]: ' confirm || return 0
      [[ "$confirm" =~ ^[Yy]$ ]] || return 0
      if ! md_dns "$DOMAIN" || ! issue_certificate renew; then md_fail 'Forced renewal failed.'; return 0; fi ;;
    0|00) return 0 ;;
    *) md_warn 'Invalid choice'; return 0 ;;
  esac
  install_renewal_hook
  if nginx -t && systemctl reload nginx; then
    md_ok 'Nginx reloaded. Current certificate status:'
    md_cert_info "$DOMAIN"
  else md_fail 'Nginx reload failed. Check configuration.'; fi
}

change_domain() (
  load_env
  local old_domain="${DOMAIN}" new_domain new_address backup config key confirm
  md_head 'DOMAIN MANAGEMENT'
  md_info 'CURRENT' "$old_domain"
  md_warn 'Existing accounts and UUIDs will be retained.'
  read -r -p "Domain baharu [${DOMAIN}]: " new_domain
  new_domain="${new_domain:-${DOMAIN}}"
  new_domain="${new_domain,,}"
  valid_domain "${new_domain}" || die "Format domain tidak sah."
  new_address="${CLIENT_ADDRESS}"
  [[ "${CLIENT_ADDRESS}" != "${old_domain}" ]] || new_address="${new_domain}"
  read -r -p "Address klien/CDN [${new_address}]: " CLIENT_ADDRESS
  CLIENT_ADDRESS="${CLIENT_ADDRESS:-${new_address}}"
  [[ "${CLIENT_ADDRESS}" =~ ^[A-Za-z0-9.-]+$ ]] || die "Address klien tidak sah."
  md_section 'NEW DOMAIN & TLS'
  md_dns "$new_domain" || { md_fail 'DNS check failed. Original domain retained.'; return 0; }
  md_info 'NEW CLIENT' "$CLIENT_ADDRESS"
  read -r -p ' Apply new domain and certificate? [y/N]: ' confirm || return 0
  [[ "$confirm" =~ ^[Yy]$ ]] || return 0
  DOMAIN="${new_domain}"
  # Nginx sedia ada mempunyai default server port 80 untuk cabaran ACME.
  if ! issue_certificate; then
    echo "SSL gagal. Domain dan konfigurasi asal dikekalkan." >&2
    return 0
  fi
  backup="$(mktemp -d "${APP_DIR}/domain-backup.XXXXXX")"
  cp -p "${ENV_FILE}" "${backup}/server.env"
  cp -p "${NGINX_SITE}" "${backup}/nginx"
  rollback_domain() {
    cp -p "${backup}/server.env" "${ENV_FILE}"
    cp -p "${backup}/nginx" "${NGINX_SITE}"
    nginx -t && systemctl reload nginx || true
    echo "Perubahan gagal; konfigurasi asal dipulihkan. Backup: ${backup}" >&2
  }
  trap 'rollback_domain' ERR
  config="$(cat "${NGINX_SITE}")"
  printf '%s\n' "${config//"${old_domain}"/"${DOMAIN}"}" > "${NGINX_SITE}"
  nginx -t
  # Simpan semua tetapan laluan menggunakan shell quoting yang selamat.
  for key in DOMAIN CLIENT_ADDRESS WS_PATH XRAY_PORT XHTTP_PATH WS_NTLS_PATH HUP_PATH XHTTP_NTLS_PATH; do
    printf '%s=%q\n' "${key}" "${!key}"
  done > "${ENV_FILE}"
  chmod 600 "${ENV_FILE}"
  systemctl reload nginx
  trap - ERR
  install_renewal_hook
  md_ok "Domain changed to ${DOMAIN}"
  md_cert_info "$DOMAIN"
  echo "Akaun/UUID dikekalkan. Ambil pautan baharu melalui menu link."
  echo "Backup konfigurasi asal: ${backup}"
)

update_manager() {
  load_env
  if [[ "$(readlink -f "$0")" != "$(readlink -f "${MANAGER}")" ]]; then
    bash -n "$0"
    if [[ -f "$MANAGER" ]]; then cp -p -- "$MANAGER" "$MANAGER.bak.$(date +%s)"; fi
    install -m 700 "$0" "${MANAGER}"
  fi
  ln -sfn "${MANAGER}" /usr/local/bin/menu
  install_renewal_hook
  if [[ -f "$XRAY_CONFIG" ]]; then
    xray_config_permissions "$XRAY_CONFIG"
    xray_restart_checked
  fi
  install_fail2ban
  echo "Menu dikemas kini. Jalankan: menu"
}

show_user_link() {
  load_env
  local name row uuid expiry link_choice
  read -r -p "Nama pengguna: " name
  row="$(awk -F '\t' -v target="${name}" '$1 == target {print; exit}' "${DB_FILE}")"
  [[ -n "${row}" ]] || die "Pengguna tidak ditemui."
  IFS=$'\t' read -r name uuid expiry <<<"${row}"
  echo "======================================"
  echo "Nama       : ${name}"
  echo "Address    : ${CLIENT_ADDRESS}"
  echo "Port       : 443"
  echo "UUID       : ${uuid}"
  echo "Encryption : none"
  echo "Network    : ws"
  echo "WS Host    : ${DOMAIN}"
  echo "WS Path    : ${WS_PATH}"
  echo "TLS        : tls"
  echo "SNI        : ${DOMAIN}"
  echo "Tamat      : ${expiry}"
  echo "======================================"
  echo
  echo "Pilih link yang mahu disalin:"
  echo " 1. WS TLS"
  echo " 2. XHTTP TLS"
  echo " 3. WS non-TLS"
  echo " 4. HTTPUpgrade TLS"
  echo " 5. XHTTP non-TLS"
  read -r -p "Pilihan: " link_choice
  echo
  echo "========== SALIN LINK DI BAWAH =========="
  echo
  case "${link_choice}" in
    1) make_link "${uuid}" "${name}" ;;
    2) make_xhttp_link "${uuid}" "${name}" ;;
    3) make_ws_ntls_link "${uuid}" "${name}" ;;
    4) make_hup_link "${uuid}" "${name}" ;;
    5) make_xhttp_ntls_link "${uuid}" "${name}" ;;
    *) die "Pilihan link tidak sah." ;;
  esac
  echo
  echo "========== TAMAT LINK =========="
  echo
  echo "======================================"
}


# MRDEBIAN SMART VPN / V4 - terminal interface and deployment helpers.
MD_VERSION=4.0.1
MD_C='' MD_G='' MD_Y='' MD_R='' MD_D='' MD_B='' MD_N=''
MD_WIDTH=36 MD_STAGE=0 MD_LOG=''
md_init() {
  local cols=36
  if [[ -t 1 && ${TERM:-dumb} != dumb ]]; then
    cols=$(tput cols 2>/dev/null || printf '36')
    [[ "$cols" =~ ^[0-9]+$ ]] || cols=36
    if [[ -z ${NO_COLOR:-} ]]; then
      MD_C=$'\033[38;5;45m' MD_G=$'\033[38;5;84m' MD_Y=$'\033[38;5;220m'
      MD_R=$'\033[38;5;203m' MD_D=$'\033[90m' MD_B=$'\033[1m' MD_N=$'\033[0m'
    fi
  fi
  (( cols < 22 )) && cols=22
  (( cols > 48 )) && cols=48
  MD_WIDTH=$((cols-2))
}
md_rule() {
  local line
  printf -v line '%*s' "$MD_WIDTH" ''
  printf ' %s%s%s\n' "$MD_D" "${line// /-}" "$MD_N"
}
md_head() {
  md_init
  printf '\n %s%sM R D E B I A N%s\n' "$MD_C" "$MD_B" "$MD_N"
  printf ' %sNETWORK CONTROL SYSTEM%s\n' "$MD_B" "$MD_N"
  printf ' %sV%s / %s%s\n' "$MD_D" "$MD_VERSION" "$1" "$MD_N"
  md_rule
}
md_section() {
  printf '\n %s%s%s%s\n' "$MD_C" "$MD_B" "$1" "$MD_N"
  md_rule
}
md_info() { printf ' %s%-12s%s %s\n' "$MD_D" "$1" "$MD_N" "$2"; }
md_ok() { printf ' %s[ OK ]%s %s\n' "$MD_G" "$MD_N" "$1"; }
md_warn() { printf ' %s[ !! ]%s %s\n' "$MD_Y" "$MD_N" "$1"; }
md_fail() { printf ' %s[FAIL]%s %s\n' "$MD_R" "$MD_N" "$1" >&2; }
md_item() { printf ' %s[%02d]%s %s\n' "$MD_C" "$1" "$MD_N" "$2"; }
md_meter() {
  local label="$1" pct="$2" i bar='' rest='' color="$MD_G" filled
  [[ "$pct" =~ ^[0-9]+$ ]] || { md_info "$label" 'N/A'; return 0; }
  (( pct > 100 )) && pct=100
  if (( pct >= 90 )); then color="$MD_R"; elif (( pct >= 75 )); then color="$MD_Y"; fi
  filled=$(((pct*12+50)/100))
  for ((i=0;i<12;i++)); do
    if ((i<filled)); then bar+='#'; else rest+='-'; fi
  done
  printf ' %s%-7s%s [%s%s%s%s%s] %3d%%\n' "$MD_D" "$label" "$MD_N" "$color" "$bar" "$MD_D" "$rest" "$MD_N" "$pct"
}
md_progress() {
  local n="$1" i bar='' empty=''
  for ((i=0;i<18;i++)); do
    if ((i<n*2)); then bar+='='; else empty+='-'; fi
  done
  printf ' %s[%s%s]%s %d%% (%d/9)\n' "$MD_C" "$bar" "$empty" "$MD_N" "$((n*100/9))" "$n"
}
md_step() {
  MD_STAGE="$1"
  printf '\n %s%s[%02d/09] %s%s\n' "$MD_C" "$MD_B" "$1" "$2" "$MD_N"
  md_progress "$(($1-1))"
}
md_done() { md_ok "$2"; md_progress "$1"; }
md_run() {
  local rc
  if "$@" >> "$MD_LOG" 2>&1; then
    return 0
  else
    rc=$?
    md_fail "Command failed (exit $rc). See $MD_LOG"
    tail -n 18 "$MD_LOG" >&2 || true
    return "$rc"
  fi
}
md_error() {
  local code="$1" line="$2"
  md_fail "Deployment stopped at stage $MD_STAGE (line $line, exit $code)"
  if [[ -n "$MD_LOG" && -r "$MD_LOG" ]]; then
    printf ' Log: %s\n' "$MD_LOG" >&2
    tail -n 12 "$MD_LOG" >&2 || true
  fi
  printf ' Partial changes may remain. Review before retrying.\n' >&2
}
md_service() {
  local svc="$1" title="$2" state
  state=$(systemctl is-active "$svc" 2>/dev/null) || true
  if [[ "$state" == active ]]; then md_ok "$title / ACTIVE"
  else md_warn "$title / ${state:-UNKNOWN}"; fi
}
md_cert_info() {
  local domain="$1" cert expires
  if ! valid_domain "$domain"; then md_info 'TLS' 'Not configured'; return 0; fi
  cert="/etc/letsencrypt/live/$domain/fullchain.pem"
  if [[ ! -r "$cert" ]] || ! command -v openssl >/dev/null; then
    md_warn 'TLS certificate unavailable'; return 0
  fi
  expires=$(openssl x509 -noout -enddate -in "$cert" 2>/dev/null) || expires='Unknown'
  md_info 'TLS EXPIRES' "${expires#notAfter=}"
  if ! openssl x509 -checkend 0 -noout -in "$cert" >/dev/null 2>&1; then
    md_warn 'TLS expired or invalid'
  elif ! openssl x509 -checkend 1209600 -noout -in "$cert" >/dev/null 2>&1; then
    md_warn 'TLS expires within 14 days'
  else
    md_ok 'TLS certificate valid by date'
  fi
}
md_dns() {
  local domain="$1" addresses public answer
  addresses=$(getent ahostsv4 "$domain" | awk '!seen[$1]++ {print $1}') || true
  [[ -n "$addresses" ]] || { md_fail "No IPv4 DNS record for $domain"; return 1; }
  md_info 'DOMAIN' "$domain"
  while IFS= read -r answer; do md_info 'DNS A' "$answer"; done <<< "$addresses"
  public=$(curl -4fsS --connect-timeout 3 --max-time 6 https://api.ipify.org 2>/dev/null) || public=''
  if [[ -n "$public" ]]; then
    md_info 'PUBLIC IPv4' "$public"
    if [[ "$addresses" == "$public" ]]; then
      md_ok 'DNS A matches public IPv4'
    else
      md_warn 'DNS differs from detected public IP (NAT/proxy possible).'
      read -r -p ' Confirm correct DNS and inbound 80/443? [y/N]: ' answer || return 1
      [[ "$answer" =~ ^[Yy]$ ]] || return 1
    fi
  else
    md_warn 'Public IPv4 could not be detected; verify the DNS A record.'
    read -r -p ' Confirm DNS points to this VPS? [y/N]: ' answer || return 1
    [[ "$answer" =~ ^[Yy]$ ]] || return 1
  fi
  md_info 'ACME' 'Check A/AAAA and TCP 80'
}
md_panel() {
  local domain='' total=0 valid=0 expired=0 traffic=0 mem disk
  md_head 'SMART CONSOLE'
  md_info 'NODE' "$(hostname)"
  md_info 'CPU / LOAD' "$(nproc) vCPU / $(cut -d' ' -f1 /proc/loadavg)"
  md_info 'UPTIME' "$(uptime -p 2>/dev/null || uptime)"
  mem=$(awk '/^MemTotal:/{t=$2} /^MemAvailable:/{a=$2} END{if(t>0)printf "%.0f",100*(t-a)/t}' /proc/meminfo)
  disk=$(df -P / | awk 'NR==2 {gsub(/%/,"",$5);print $5}')
  md_meter RAM "$mem"
  md_meter DISK "$disk"
  if [[ ! -r "$ENV_FILE" ]]; then
    md_warn 'VPN not configured'
    return 0
  fi
  domain=$(awk -F= '$1=="DOMAIN"{print substr($0,8);exit}' "$ENV_FILE" | tr -d "'\"")
  md_section 'NETWORK & ACCOUNTS'
  md_info 'DOMAIN' "${domain:-Unknown}"
  if [[ -r "$DB_FILE" ]]; then
    read -r total valid expired < <(awk -F '\t' -v today="$(date -u +%F)" 'NF>=3&&$1!="" {n++;if($3>=today)v++;else e++} END{print n+0,v+0,e+0}' "$DB_FILE")
    md_info 'ACCOUNTS' "$total / $valid valid / $expired expired"
  else md_info 'ACCOUNTS' 'Unavailable'; fi
  if [[ -r "$USAGE_FILE" ]]; then
    traffic=$(awk -F '\t' '{s+=$2} END{printf "%.0f",s+0}' "$USAGE_FILE")
    md_info 'TRAFFIC' "$(format_bytes "$traffic") recorded"
  else md_info 'TRAFFIC' 'Not yet recorded'; fi
  md_section 'SERVICE HEALTH'
  md_service xray 'XRAY CORE'
  md_service nginx 'NGINX'
  md_service fail2ban 'FAIL2BAN'
  if command -v ufw >/dev/null && LC_ALL=C ufw status 2>/dev/null | grep -q '^Status: active'; then md_ok 'FIREWALL / ACTIVE'; else md_warn 'FIREWALL / not confirmed active'; fi
  md_cert_info "$domain"
}
md_preflight() {
  local answer virt
  md_head 'SMART DEPLOYMENT'
  need_root
  if command -v pveversion >/dev/null 2>&1 || [[ -e /etc/pve/.version || -d /etc/pve/nodes ]]; then
    die 'Proxmox host detected. Use a dedicated guest VPS, not the host.'
  fi
  [[ -r /etc/os-release ]] || die 'Cannot identify operating system.'
  . /etc/os-release
  case "${ID:-}:${VERSION_ID:-}" in
    debian:11|debian:12|ubuntu:22.04|ubuntu:24.04) ;;
    *) die 'Supported OS: Debian 11/12 or Ubuntu 22.04/24.04.' ;;
  esac
  [[ -d /run/systemd/system ]] || die 'Systemd is required.'
  [[ ! -e "$ENV_FILE" && ! -e "$MANAGER" ]] || die 'Existing MrDebian installation. Use the update command instead.'
  md_ok 'Root privileges / verified'
  md_ok "${PRETTY_NAME:-$ID} / supported"
  md_ok 'Systemd / detected'
  md_ok 'Existing MrDebian configuration / not found'
  virt=$(systemd-detect-virt 2>/dev/null) || true
  md_info 'VIRTUAL' "${virt:-unknown}"
  if [[ "$virt" == lxc || "$virt" == openvz ]]; then
    md_warn 'Container: confirm firewall capabilities and dedicated inbound ports.'
  fi
  if command -v ss >/dev/null && [[ -n "$(ss -H -ltn '( sport = :80 or sport = :443 or sport = :8080 )' 2>/dev/null)" ]]; then
    md_warn 'Existing web listeners detected. This installer may replace their configuration.'
  fi
  md_warn 'Dedicated fresh VPS only. Nginx, Xray and UFW will be configured.'
  read -r -p ' Begin deployment? [y/N]: ' answer || return 1
  [[ "$answer" =~ ^[Yy]$ ]] || return 1
}

install_server() {
  local email confirm ssh_port first_account started=$SECONDS
  if ! md_preflight; then printf ' Deployment cancelled.\n'; return 0; fi
  umask 077
  MD_LOG=$(mktemp /var/log/mrdebian-install.XXXXXXXX.log)
  trap 'md_error "$?" "$LINENO"' ERR
  export DEBIAN_FRONTEND=noninteractive
  md_info 'LOG' "$MD_LOG"
  md_step 1 'UPDATE PACKAGE INDEX'
  md_run apt-get update
  md_done 1 'Package index updated'
  md_step 2 'INSTALL DEPENDENCIES'
  md_run apt-get install -y curl ca-certificates unzip nginx certbot jq ufw iproute2 openssl cron
  md_done 2 'Dependencies installed'
  md_step 3 'NETWORK CONFIGURATION'
  read -r -p " Masukkan domain VPN : " DOMAIN
  DOMAIN="${DOMAIN,,}"
  valid_domain "$DOMAIN" || die 'Format domain tidak sah. Contoh: vpn.example.com'
  md_dns "$DOMAIN" || die 'DNS not confirmed. Correct DNS and retry.'

  read -r -p " Email SSL (optional): " email
  read -r -p " WS path [/vless]    : " WS_PATH
  WS_PATH="${WS_PATH:-/vless}"
  [[ "$WS_PATH" =~ ^/[A-Za-z0-9._~/-]+$ && "$WS_PATH" != *..* && "$WS_PATH" != *//* && "$WS_PATH" != */ ]] || die 'Invalid WS path. Use /vless or a safe non-root path.'

  read -r -p " Client [${DOMAIN}]: " CLIENT_ADDRESS
  CLIENT_ADDRESS="${CLIENT_ADDRESS:-${DOMAIN}}"
  [[ "$CLIENT_ADDRESS" =~ ^[A-Za-z0-9.-]+$ ]] || die 'Invalid client address.'
  md_section 'DEPLOYMENT REVIEW'
  md_info 'DOMAIN' "$DOMAIN"
  md_info 'CLIENT' "$CLIENT_ADDRESS"
  md_info 'WS PATH' "$WS_PATH"
  md_info 'ENGINE' 'Xray + Nginx'
  md_info 'TLS' "Let's Encrypt"
  md_info 'PORTS' '80 / 443 / 8080'
  md_warn 'Non-TLS transports do not provide TLS encryption.'
  md_warn 'Check SSH access and provider firewall before proceeding.'
  read -r -p " Start deployment? [y/N]: " confirm
  if [[ ! "$confirm" =~ ^[Yy]$ ]]; then
    trap - ERR
    md_warn 'Cancelled. Dependencies already installed.'
    return 0
  fi
  md_done 3 'Network settings confirmed'
  md_step 4 'DEPLOY XRAY CORE'
  install_xray >> "$MD_LOG" 2>&1
  command -v xray >/dev/null || die 'Xray executable missing after installation.'
  md_done 4 'Xray Core installed'
  md_step 5 'CONFIGURE NGINX & NETWORK'

  install -d -m 700 "${APP_DIR}"
  install -d -m 755 "${WEBROOT}"
  touch "${DB_FILE}" "${USAGE_FILE}"
  chmod 600 "${DB_FILE}" "${USAGE_FILE}"

  cat > "${ENV_FILE}" <<EOF
DOMAIN='${DOMAIN}'
CLIENT_ADDRESS='${CLIENT_ADDRESS}'
WS_PATH='${WS_PATH}'
XRAY_PORT='${XRAY_PORT}'
XHTTP_PATH='${WS_PATH}-xhttp'
WS_NTLS_PATH='${WS_PATH}-ntls'
HUP_PATH='${WS_PATH}-hup'
XHTTP_NTLS_PATH='${WS_PATH}-xhttp-ntls'
EOF
  chmod 600 "${ENV_FILE}"

  cat > "${WEBROOT}/index.html" <<'EOF'
<!doctype html>
<html lang="en">
<head><meta charset="utf-8"><title>Welcome</title></head>
<body><h1>Welcome</h1></body>
</html>
EOF

  rm -f /etc/nginx/sites-enabled/default
  cat > "${NGINX_SITE}" <<EOF
server {
    listen 8080;
    listen [::]:8080;
    server_name ${DOMAIN};

    location ^~ ${WS_PATH}-xhttp-ntls {
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_request_buffering off;
        proxy_buffering off;
        proxy_read_timeout 300s;
        proxy_send_timeout 300s;
        proxy_pass http://127.0.0.1:${XHTTP_NTLS_PORT};
    }

    location / { return 404; }
}

server {
    listen 80 default_server;
    listen [::]:80 default_server;
    server_name ${DOMAIN};
    root ${WEBROOT};

    location /.well-known/acme-challenge/ {
        try_files \$uri =404;
    }

    location / {
        try_files \$uri \$uri/ =404;
    }
}
EOF
  ln -sfn "${NGINX_SITE}" /etc/nginx/sites-enabled/vless-ws
  nginx -t
  systemctl enable --now nginx
  systemctl reload nginx

  md_done 5 'Initial Nginx configuration active'
  md_step 6 'PROVISION TLS CERTIFICATE'
  if LC_ALL=C ufw status 2>/dev/null | grep -q '^Status: active'; then
    ufw allow 80/tcp >/dev/null
  fi
  local certbot_args=(
    certonly --webroot
    -w "${WEBROOT}"
    -d "${DOMAIN}"
    --cert-name "${DOMAIN}"
    --keep-until-expiring
    --non-interactive
    --agree-tos
  )
  if [[ -n "${email}" ]]; then
    certbot_args+=(--email "${email}")
  else
    certbot_args+=(--register-unsafely-without-email)
  fi
  md_run certbot "${certbot_args[@]}"
  md_done 6 'TLS certificate available'
  md_step 7 'ACTIVATE VPN SERVICES'

  cat > "${NGINX_SITE}" <<EOF
server {
    listen 80 default_server;
    listen [::]:80 default_server;
    server_name ${DOMAIN};

    location /.well-known/acme-challenge/ {
        root ${WEBROOT};
    }

    location = ${WS_PATH}-ntls {
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_read_timeout 300s;
        proxy_send_timeout 300s;
        proxy_pass http://127.0.0.1:${WS_NTLS_PORT};
    }

    location / {
        return 301 https://\$host\$request_uri;
    }
}

server {
    listen 8080;
    listen [::]:8080;
    server_name ${DOMAIN};

    location ^~ ${WS_PATH}-xhttp-ntls {
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_request_buffering off;
        proxy_buffering off;
        proxy_read_timeout 300s;
        proxy_send_timeout 300s;
        proxy_pass http://127.0.0.1:${XHTTP_NTLS_PORT};
    }

    location / { return 404; }
}

server {
    listen 443 ssl http2 default_server;
    listen [::]:443 ssl http2 default_server;
    server_name ${DOMAIN};

    ssl_certificate /etc/letsencrypt/live/${DOMAIN}/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/${DOMAIN}/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;

    root ${WEBROOT};
    index index.html;

    location / {
        try_files \$uri \$uri/ =404;
    }

    location = ${WS_PATH} {
        proxy_redirect off;
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_read_timeout 300s;
        proxy_send_timeout 300s;
        proxy_pass http://127.0.0.1:${XRAY_PORT};
    }

    location = ${WS_PATH}-ntls {
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_read_timeout 300s;
        proxy_send_timeout 300s;
        proxy_pass http://127.0.0.1:${WS_NTLS_PORT};
    }

    location = ${WS_PATH}-hup {
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_read_timeout 300s;
        proxy_send_timeout 300s;
        proxy_pass http://127.0.0.1:${HUP_PORT};
    }

    location ^~ ${WS_PATH}-xhttp {
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_request_buffering off;
        proxy_buffering off;
        proxy_read_timeout 300s;
        proxy_send_timeout 300s;
        proxy_pass http://127.0.0.1:${XHTTP_PORT};
    }
}
EOF

  cp -f "$0" "${MANAGER}"
  chmod 700 "${MANAGER}"
  ln -sfn "${MANAGER}" /usr/local/bin/menu
  install_renewal_hook

  cat > /etc/cron.d/vless-expiry <<EOF
15 0 * * * root ${MANAGER} purge >/dev/null 2>&1
* * * * * root ${MANAGER} collect >/dev/null 2>&1
EOF
  chmod 644 /etc/cron.d/vless-expiry

  rebuild_xray
  nginx -t
  systemctl enable xray nginx
  xray_restart_checked
  systemctl reload nginx

  systemctl enable --now cron
  md_done 7 'VPN services and scheduled jobs configured'
  md_step 8 'FIREWALL & SSH PROTECTION'
  ssh_port="${SSH_CONNECTION:-}"
  ssh_port="${ssh_port##* }"
  if [[ "$ssh_port" =~ ^[0-9]+$ ]]; then ufw allow "$ssh_port/tcp" >/dev/null; fi
  if command -v sshd >/dev/null; then
    while IFS= read -r ssh_port; do
      if [[ "$ssh_port" =~ ^[0-9]+$ ]]; then ufw allow "$ssh_port/tcp" >/dev/null; fi
    done < <(sshd -T 2>/dev/null | awk '$1=="port"{print $2}')
  fi
  ufw allow OpenSSH >/dev/null
  ufw allow 80/tcp >/dev/null
  ufw allow 443/tcp >/dev/null
  ufw allow 8080/tcp >/dev/null
  ufw --force enable >/dev/null
  install_fail2ban >> "$MD_LOG" 2>&1
  md_done 8 'Firewall and SSH protection configured'
  md_step 9 'VERIFY DEPLOYMENT'
  local service
  for service in xray nginx fail2ban cron; do
    md_service "$service" "$service"
    systemctl is-active --quiet "$service" || die "Service check failed: $service"
  done
  nginx -t
  openssl x509 -checkend 0 -noout -in "/etc/letsencrypt/live/$DOMAIN/fullchain.pem" >/dev/null || die 'TLS certificate invalid.'
  LC_ALL=C openssl x509 -checkhost "$DOMAIN" -noout -in "/etc/letsencrypt/live/$DOMAIN/fullchain.pem" | grep -Fq 'does match certificate' || die 'TLS hostname mismatch.'
  md_run curl --noproxy '*' --resolve "$DOMAIN:443:127.0.0.1" --max-time 10 -fsS "https://$DOMAIN/" -o /dev/null
  md_done 9 'Local service and HTTPS checks passed'
  trap - ERR
  md_section 'DEPLOYMENT COMPLETE'
  md_info 'DOMAIN' "$DOMAIN"
  md_info 'ELAPSED' "$((SECONDS-started)) seconds"
  md_info 'CONSOLE' 'menu'
  md_cert_info "$DOMAIN"
  md_warn 'Verify public HTTPS and VPN connection from an external client.'
  read -r -p " Create first VPN account? [Y/n]: " first_account || return 0
  if [[ ! "$first_account" =~ ^[Nn]$ ]]; then add_user; fi
}

menu() {
  local choice
  while true; do
    if [[ -t 1 && ${TERM:-dumb} != dumb ]]; then clear || true; fi
    md_panel
    md_section 'MANAGEMENT'
    if [[ ! -f "$ENV_FILE" ]]; then
      md_item 1 'Install new VPN server'
      md_item 0 'Exit'
    else
      printf ' %sACCOUNT CONTROL%s\n' "$MD_D" "$MD_N"
      md_item 1 'Create account'
      md_item 2 'Delete account'
      md_item 3 'Account overview & usage'
      md_item 4 'Connection links'
      md_item 5 'Purge expired accounts'
      printf '\n %sNETWORK & SECURITY%s\n' "$MD_D" "$MD_N"
      md_item 6 'Restart VPN services'
      md_item 7 'Install / change domain + TLS'
      md_item 8 'Install / renew SSL certificate'
      md_item 9 'SSH security / Fail2ban'
      md_item 10 'System & service status'
      md_item 0 'Exit'
    fi
    md_rule
    read -r -p " MRDEBIAN > Select: " choice || return 0
    if [[ "$choice" =~ ^0[0-9]$ ]]; then choice="${choice:1}"; fi
    if [[ ! -f "$ENV_FILE" ]]; then
      case "$choice" in
        1) install_server ;;
        0) return 0 ;;
        *) md_warn 'Invalid choice' ;;
      esac
    else
      case "$choice" in
        1) add_user ;;
        2) delete_user ;;
        3) list_users ;;
        4) show_user_link ;;
        5) purge_expired; md_ok 'Expired accounts cleanup completed' ;;
        6) collect_usage || true; systemctl restart xray nginx; md_ok 'Services restarted' ;;
        7) change_domain ;;
        8) manage_certificate ;;
        9) fail2ban_status ;;
        10) md_panel ;;
        0) return 0 ;;
        *) md_warn 'Invalid choice' ;;
      esac
    fi
    read -r -p ' Press Enter to return...' _ || return 0
  done
}

case "${1:-}" in
  --version|-V) printf 'MrDebian Smart Installer %s\n' "$MD_VERSION"; exit 0 ;;
  --help|-h) printf 'MrDebian V%s\nUsage: bash install.sh [install|menu|update|status|domain|ssl|add|delete|list|link|purge|collect|rebuild|fail2ban-install|fail2ban-status]\n' "$MD_VERSION"; exit 0 ;;
esac
need_root
default_action=menu
if [[ ! -e "$ENV_FILE" && "$(basename "$0")" != menu && "$(basename "$0")" != vless-manager ]]; then
  default_action=install
fi
case "${1:-$default_action}" in
  install) install_server ;;
  add) add_user ;;
  delete) delete_user ;;
  list) list_users ;;
  link) show_user_link ;;
  purge) purge_expired ;;
  collect) collect_usage ;;
  rebuild) rebuild_xray ;;
  domain) change_domain ;;
  ssl) manage_certificate ;;
  update) update_manager ;;
  fail2ban-install) install_fail2ban ;;
  fail2ban-status) fail2ban_status ;;
  status) md_panel ;;
  menu) menu ;;
  *) die "Arahan: $0 [install|add|delete|list|link|purge|collect|rebuild|domain|ssl|update|fail2ban-install|fail2ban-status|status|menu]" ;;
esac

