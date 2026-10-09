#!/usr/bin/env bash
set -Eeuo pipefail

# VLESS WebSocket TLS Manager — pemasangan dari VPS kosong.
# Sokongan: Ubuntu 22.04/24.04 dan Debian 11/12.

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
    bash <(curl -fsSL \
      https://github.com/XTLS/Xray-install/raw/main/install-release.sh) install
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

  install -d -m 755 "$(dirname "${XRAY_CONFIG}")"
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
  mv "${config_tmp}" "${XRAY_CONFIG}"
  systemctl restart xray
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
  [[ "${1:-}" != renew ]] || args+=(--force-renewal)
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
  echo "Domain SSL: ${DOMAIN}"
  echo "Pastikan DNS menunjuk ke VPS dan port 80 boleh dicapai."
  if ! issue_certificate renew; then
    echo "Sijil gagal dikeluarkan. Konfigurasi domain dikekalkan." >&2
    return 0
  fi
  install_renewal_hook
  nginx -t
  systemctl reload nginx
  echo "Sijil SSL berjaya dipasang/diperbaharui."
}

change_domain() (
  load_env
  local old_domain="${DOMAIN}" new_domain new_address backup config key
  read -r -p "Domain baharu [${DOMAIN}]: " new_domain
  new_domain="${new_domain:-${DOMAIN}}"
  valid_domain "${new_domain}" || die "Format domain tidak sah."
  new_address="${CLIENT_ADDRESS}"
  [[ "${CLIENT_ADDRESS}" != "${old_domain}" ]] || new_address="${new_domain}"
  read -r -p "Address klien/CDN [${new_address}]: " CLIENT_ADDRESS
  CLIENT_ADDRESS="${CLIENT_ADDRESS:-${new_address}}"
  [[ "${CLIENT_ADDRESS}" =~ ^[A-Za-z0-9.-]+$ ]] || die "Address klien tidak sah."
  echo "Pastikan DNS ${new_domain} menunjuk ke VPS dan port 80 boleh dicapai."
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
  echo "Domain dan SSL berjaya ditukar kepada ${DOMAIN}."
  echo "Akaun/UUID dikekalkan. Ambil pautan baharu melalui menu link."
  echo "Backup konfigurasi asal: ${backup}"
)

update_manager() {
  load_env
  if [[ "$(readlink -f "$0")" != "$(readlink -f "${MANAGER}")" ]]; then
    install -m 700 "$0" "${MANAGER}"
  fi
  ln -sfn "${MANAGER}" /usr/local/bin/menu
  install_renewal_hook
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

install_server() {
  need_root
  local email

  [[ -r /etc/os-release ]] || die "Sistem operasi tidak dapat dikenal pasti."
  # shellcheck disable=SC1091
  . /etc/os-release
  case "${ID:-}" in
    ubuntu|debian) ;;
    *) die "Hanya Ubuntu dan Debian disokong." ;;
  esac

  read -r -p "Masukkan domain untuk TLS: " DOMAIN
  [[ "${DOMAIN}" =~ ^[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]] ||
    die "Format domain tidak sah."

  read -r -p "Email Let's Encrypt (boleh kosong): " email
  read -r -p "WS Path [/vless]: " WS_PATH
  WS_PATH="${WS_PATH:-/vless}"
  [[ "${WS_PATH}" == /* ]] || die "WS Path mesti bermula dengan /."

  read -r -p "Address klien/CDN [${DOMAIN}]: " CLIENT_ADDRESS
  CLIENT_ADDRESS="${CLIENT_ADDRESS:-${DOMAIN}}"

  echo "Pastikan DNS ${DOMAIN} sudah menunjuk ke IP VPS."
  read -r -p "Teruskan pemasangan? [y/N]: " confirm
  [[ "${confirm}" =~ ^[Yy]$ ]] || die "Pemasangan dibatalkan."

  export DEBIAN_FRONTEND=noninteractive
  apt-get update
  apt-get install -y curl ca-certificates unzip nginx certbot jq ufw
  install_xray

  install -d -m 700 "${APP_DIR}"
  install -d -m 755 "${WEBROOT}"
  touch "${DB_FILE}"
  chmod 600 "${DB_FILE}"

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

  local certbot_args=(
    certonly --webroot
    -w "${WEBROOT}"
    -d "${DOMAIN}"
    --non-interactive
    --agree-tos
  )
  if [[ -n "${email}" ]]; then
    certbot_args+=(--email "${email}")
  else
    certbot_args+=(--register-unsafely-without-email)
  fi
  certbot "${certbot_args[@]}"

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
  systemctl restart xray
  systemctl reload nginx

  ufw allow OpenSSH >/dev/null
  ufw allow 80/tcp >/dev/null
  ufw allow 443/tcp >/dev/null
  ufw allow 8080/tcp >/dev/null
  ufw --force enable >/dev/null
  install_fail2ban

  echo -e "${green}Pemasangan TLS berjaya.${reset}"
  echo "Jalankan menu menggunakan: menu"
  echo "Atau gunakan: vless-manager"
  add_user
}

menu() {
  while true; do
    clear
    echo "======================================"
    echo " VLESS WebSocket TLS Manager"
    echo "======================================"
    if [[ ! -f "${ENV_FILE}" ]]; then
      echo " 1. Install server dari kosong"
      echo " 0. Keluar"
    else
      echo " 1. Add User"
      echo " 2. Delete User"
      echo " 3. List User"
      echo " 4. Papar Link User"
      echo " 5. Padam Akaun Tamat Tempoh"
      echo " 6. Restart Service"
      echo " 7. Tukar Domain + Pasang SSL"
      echo " 8. Pasang / Perbaharui Sijil SSL"
      echo " 9. Status Fail2ban SSH"
      echo " 0. Keluar"
    fi
    echo "======================================"
    read -r -p "Pilihan: " choice

    if [[ ! -f "${ENV_FILE}" ]]; then
      case "${choice}" in
        1) install_server ;;
        0) exit 0 ;;
        *) echo "Pilihan tidak sah." ;;
      esac
    else
      case "${choice}" in
        1) add_user ;;
        2) delete_user ;;
        3) list_users ;;
        4) show_user_link ;;
        5) purge_expired; echo "Pembersihan selesai." ;;
        6)
          collect_usage || true
          systemctl restart xray nginx
          echo "Servis telah dimulakan semula."
          ;;
        7) change_domain ;;
        8) manage_certificate ;;
        9) fail2ban_status ;;
        0) exit 0 ;;
        *) echo "Pilihan tidak sah." ;;
      esac
    fi
    read -r -p "Tekan Enter untuk kembali ke menu..." _
  done
}

need_root
case "${1:-menu}" in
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
  menu) menu ;;
  *) die "Arahan: $0 [install|add|delete|list|link|purge|collect|rebuild|domain|ssl|update|fail2ban-install|fail2ban-status|menu]" ;;
esac

