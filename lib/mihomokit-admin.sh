#!/usr/bin/env bash
set -euo pipefail

KIT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
if (( EUID != 0 )); then
  printf 'Mihomo setup writes under /etc and installs a package; requesting administrator access.\n'
  exec sudo bash "$KIT_DIR/lib/mihomokit-admin.sh" "$@"
fi

CONFIG_DIR=/etc/mihomo
KIT_STATE="$CONFIG_DIR/kit"
CONFIG="$CONFIG_DIR/config.yaml"
BASE_CONFIG="$KIT_STATE/config.base.yaml"
SUBSCRIPTIONS_CREDENTIAL="$KIT_STATE/subscriptions.cred"
LEGACY_SUBSCRIPTIONS="$KIT_STATE/subscriptions.tsv"
TARGET_USER="${MIHOMOKIT_TARGET_USER:-${SUDO_USER:-root}}"
TARGET_HOME=$(getent passwd "$TARGET_USER" | cut -d: -f6)
[[ -n $TARGET_HOME ]] || TARGET_HOME=/root
USER_KIT_STATE="$TARGET_HOME/.config/mihomokit"
USER_SUBSCRIPTIONS_CREDENTIAL="$USER_KIT_STATE/subscriptions.cred"
RUNTIME_DIR=/run/mihomokit-admin
SUBSCRIPTIONS="$RUNTIME_DIR/subscriptions.tsv"
API_SECRET_FILE="$KIT_STATE/api-secret"
GROUP=PROXY
trap 'rm -f "$SUBSCRIPTIONS" "$RUNTIME_DIR/config.yaml"' EXIT

die() { printf 'Error: %s\n' "$*" >&2; }

ensure_credential_key() {
  command -v systemd-creds >/dev/null || { die 'systemd-creds is required to encrypt subscription URLs.'; return 1; }
  systemd-creds setup >/dev/null || { die 'Could not initialize systemd credential encryption.'; return 1; }
}

encrypt_private_file() {
  local source=$1 destination=$2 name=$3 temp
  ensure_credential_key || return 1
  install -d -m 700 "$(dirname -- "$destination")"
  temp=$(mktemp "$(dirname -- "$destination")/.mihomokit-cred.XXXXXX")
  if ! systemd-creds --name="$name" --with-key=auto encrypt "$source" "$temp"; then
    rm -f "$temp"
    die 'Could not encrypt a private MihomoKit file.'
    return 1
  fi
  chmod 600 "$temp"
  if [[ $TARGET_USER != root ]]; then chown "$TARGET_USER:$(id -gn "$TARGET_USER")" "$temp"; fi
  mv -f "$temp" "$destination"
}

archive_private_file() {
  local source=$1 base destination verify
  [[ -f $source ]] || return 0
  install -d -m 700 "$USER_KIT_STATE/archives"
  if [[ $TARGET_USER != root ]]; then chown "$TARGET_USER:$(id -gn "$TARGET_USER")" "$USER_KIT_STATE/archives"; fi
  chmod 700 "$USER_KIT_STATE/archives"
  base=$(basename -- "$source")
  destination="$USER_KIT_STATE/archives/$base.cred"
  [[ ! -e $destination ]] || destination="$USER_KIT_STATE/archives/$base.$(date +%Y%m%d-%H%M%S).cred"
  encrypt_private_file "$source" "$destination" mihomokit-archive || return 1
  verify=$(mktemp "$RUNTIME_DIR/archive-verify.XXXXXX")
  if ! systemd-creds --name=mihomokit-archive decrypt "$destination" "$verify" || ! cmp -s "$source" "$verify"; then
    rm -f "$verify" "$destination"
    die "Could not verify encrypted archive for $(basename -- "$source")."
    return 1
  fi
  rm -f "$verify"
  printf 'Encrypted private config archive: %s\n' "$destination"
}

sanitize_persistent_config() {
  local temp
  [[ -f $CONFIG ]] || return 0
  if grep -Eq '^proxy-providers:.*(https?://|"url")|^[[:space:]]+url:[[:space:]]*https?://' "$CONFIG"; then
    archive_private_file "$CONFIG" || return 1
  fi
  temp=$(mktemp "$RUNTIME_DIR/config-template.XXXXXX")
  awk '
    skip_provider_map {
      if ($0 ~ /^[[:space:]]/ || $0 ~ /^[[:space:]]*($|#)/) next
      skip_provider_map = 0
    }
    /^proxy-providers:/ {
      print "proxy-providers: __MIHOMO_KIT_PROVIDERS__"
      if ($0 ~ /^proxy-providers:[[:space:]]*$/) skip_provider_map = 1
      next
    }
    /^secret:[[:space:]]*/ { print "secret: __MIHOMO_KIT_SECRET__"; next }
    { print }
  ' "$CONFIG" > "$temp"
  chmod 600 "$temp"
  mv -f "$temp" "$CONFIG"
}

migrate_config_backups() {
  local path
  shopt -s nullglob
  for path in "$CONFIG_DIR"/config.yaml.pre-kit*; do
    [[ -f $path ]] || continue
    archive_private_file "$path" || return 1
    rm -f -- "$path"
  done
  shopt -u nullglob
}

ensure_state() {
  local legacy_plain migrated=false verify inline_providers
  install -d -m 700 "$KIT_STATE" "$CONFIG_DIR/providers" "$RUNTIME_DIR" "$USER_KIT_STATE"
  # The core writes downloaded provider caches as its systemd service user.
  local service_user
  service_user=$(systemctl show mihomo.service -p User --value 2>/dev/null || true)
  if [[ -n $service_user && $service_user != root ]] && id "$service_user" >/dev/null 2>&1; then
    chown -R -P -h "$service_user:$(id -gn "$service_user")" "$CONFIG_DIR/providers"
  fi
  if [[ $TARGET_USER != root ]]; then chown "$TARGET_USER:$(id -gn "$TARGET_USER")" "$USER_KIT_STATE"; fi
  chmod 700 "$USER_KIT_STATE"

  if [[ ! -s $USER_SUBSCRIPTIONS_CREDENTIAL ]]; then
    legacy_plain=$(mktemp "$RUNTIME_DIR/subscriptions-migrate.XXXXXX")
    if [[ -s $LEGACY_SUBSCRIPTIONS ]]; then
      cp -- "$LEGACY_SUBSCRIPTIONS" "$legacy_plain"
      migrated=true
    elif [[ -f $BASE_CONFIG && -f $CONFIG ]]; then
      inline_providers=$(sed -n 's/^proxy-providers:[[:space:]]*//p' "$CONFIG" | head -n 1)
      if [[ -n $inline_providers ]] && jq -e 'type == "object"' >/dev/null 2>&1 <<< "$inline_providers"; then
        jq -r 'to_entries[] | select(.value.url? != null) | [.key, .value.url] | @tsv' <<< "$inline_providers" > "$legacy_plain"
      fi
    fi
    chmod 600 "$legacy_plain"
    encrypt_private_file "$legacy_plain" "$USER_SUBSCRIPTIONS_CREDENTIAL" mihomokit-subscriptions || { rm -f "$legacy_plain"; return 1; }
    verify=$(mktemp "$RUNTIME_DIR/subscriptions-verify.XXXXXX")
    if ! systemd-creds --name=mihomokit-subscriptions decrypt "$USER_SUBSCRIPTIONS_CREDENTIAL" "$verify" || ! cmp -s "$legacy_plain" "$verify"; then
      rm -f "$legacy_plain" "$verify" "$USER_SUBSCRIPTIONS_CREDENTIAL"
      die 'Encrypted subscription migration did not verify; the existing plaintext source was kept.'
      return 1
    fi
    rm -f "$legacy_plain" "$verify"
    if [[ $migrated == true ]]; then rm -f "$LEGACY_SUBSCRIPTIONS"; fi
  fi
  chmod 600 "$USER_SUBSCRIPTIONS_CREDENTIAL"
  if [[ $TARGET_USER != root ]]; then chown "$TARGET_USER:$(id -gn "$TARGET_USER")" "$USER_SUBSCRIPTIONS_CREDENTIAL"; fi

  # An earlier run may have created an encrypted but empty store before
  # the legacy subscriptions were migrated. Recover those entries first.
  if [[ -s $LEGACY_SUBSCRIPTIONS ]]; then
    local existing
    existing=$(mktemp "$RUNTIME_DIR/subscriptions-check.XXXXXX")
    if ! systemd-creds --name=mihomokit-subscriptions decrypt "$USER_SUBSCRIPTIONS_CREDENTIAL" "$existing"; then
      rm -f "$existing"
      die 'Could not read the existing encrypted subscriptions; legacy data was kept.'
      return 1
    fi
    if [[ ! -s $existing ]]; then
      encrypt_private_file "$LEGACY_SUBSCRIPTIONS" "$USER_SUBSCRIPTIONS_CREDENTIAL" mihomokit-subscriptions || { rm -f "$existing"; return 1; }
      if ! systemd-creds --name=mihomokit-subscriptions decrypt "$USER_SUBSCRIPTIONS_CREDENTIAL" "$existing" || ! cmp -s "$LEGACY_SUBSCRIPTIONS" "$existing"; then
        rm -f "$existing"
        die 'Subscription migration verification failed; legacy data was kept.'
        return 1
      fi
    fi
    rm -f "$existing"
  fi
  if [[ -f $LEGACY_SUBSCRIPTIONS ]]; then
    archive_private_file "$LEGACY_SUBSCRIPTIONS" || return 1
    rm -f -- "$LEGACY_SUBSCRIPTIONS"
  fi
  if [[ -e $SUBSCRIPTIONS_CREDENTIAL && ! -L $SUBSCRIPTIONS_CREDENTIAL ]]; then
    archive_private_file "$SUBSCRIPTIONS_CREDENTIAL" || return 1
    rm -f -- "$SUBSCRIPTIONS_CREDENTIAL"
  fi
  ln -sfn "$USER_SUBSCRIPTIONS_CREDENTIAL" "$SUBSCRIPTIONS_CREDENTIAL"
  chmod 700 "$KIT_STATE"
  if [[ -f $BASE_CONFIG ]]; then
    sanitize_persistent_config || return 1
    migrate_config_backups
  fi
}

load_subscriptions() {
  ensure_state || return 1
  systemd-creds --name=mihomokit-subscriptions decrypt "$SUBSCRIPTIONS_CREDENTIAL" "$SUBSCRIPTIONS" || {
    die 'Could not decrypt the saved subscriptions.'
    return 1
  }
  chmod 600 "$SUBSCRIPTIONS"
}

save_subscriptions() {
  encrypt_private_file "$SUBSCRIPTIONS" "$USER_SUBSCRIPTIONS_CREDENTIAL" mihomokit-subscriptions
}

ensure_runtime_support() {
  local dropin=/etc/systemd/system/mihomo.service.d/90-mihomokit-runtime.conf temp
  install -d -m 755 /usr/lib/mihomokit /etc/systemd/system/mihomo.service.d
  install -m 755 "$KIT_DIR/scripts/prepare-config" /usr/lib/mihomokit/prepare-config
  temp=$(mktemp /etc/systemd/system/mihomo.service.d/mihomokit.XXXXXX)
  cat > "$temp" <<'EOF'
[Service]
RuntimeDirectory=mihomokit
RuntimeDirectoryMode=0700
LoadCredential=kit-base:/etc/mihomo/kit/config.base.yaml
LoadCredential=kit-config:/etc/mihomo/config.yaml
LoadCredential=kit-secret:/etc/mihomo/kit/api-secret
LoadCredentialEncrypted=mihomokit-subscriptions:/etc/mihomo/kit/subscriptions.cred
ExecStartPre=
ExecStartPre=/usr/lib/mihomokit/prepare-config
ExecStart=
ExecStart=/usr/bin/mihomo -d /etc/mihomo -f /run/mihomokit/config.yaml
ExecStopPost=/usr/bin/rm -f /run/mihomokit/config.yaml
EOF
  chmod 644 "$temp"
  if [[ ! -f $dropin ]] || ! cmp -s "$temp" "$dropin"; then
    install -m 644 "$temp" "$dropin"
    systemctl daemon-reload
  fi
  rm -f "$temp"
}

is_managed() { [[ -f $BASE_CONFIG && -s $API_SECRET_FILE && ( -s $USER_SUBSCRIPTIONS_CREDENTIAL || -e $LEGACY_SUBSCRIPTIONS ) ]]; }

read_secret() {
  local first second
  while :; do
    read -r -s -p 'Dashboard/API password (input hidden): ' first
    printf '\n'
    read -r -s -p 'Repeat password: ' second
    printf '\n'
    if [[ -z $first ]]; then die 'Password cannot be empty.'; continue; fi
    if [[ $first != "$second" ]]; then die 'Passwords do not match.'; continue; fi
    umask 077
    printf '%s' "$first" > "$API_SECRET_FILE.tmp"
    mv -f "$API_SECRET_FILE.tmp" "$API_SECRET_FILE"
    unset first second
    return 0
  done
}

generate_secret() {
  umask 077
  od -An -N24 -tx1 /dev/urandom | tr -d ' \n' > "$API_SECRET_FILE.tmp"
  chmod 600 "$API_SECRET_FILE.tmp"
  mv -f "$API_SECRET_FILE.tmp" "$API_SECRET_FILE"
}

render_config() {
  ensure_runtime_support || return 1
  ensure_state || return 1
  MIHOMOKIT_RUNTIME_DIR="$RUNTIME_DIR" "$KIT_DIR/scripts/prepare-config"
}

remove_all_mihomo() {
  local answer
  cat <<'EOF'
This removes the Mihomo package, /etc/mihomo (config, subscriptions, provider cache,
Geo data and UI), plus Mihomo systemd unit overrides. Encrypted subscription URLs remain in
the installing user's ~/.config/mihomokit/subscriptions.cred for the next install.
EOF
  read -r -p 'Remove Mihomo and its configuration? [y/N]: ' answer
  if [[ $answer != [yY] ]]; then
    echo 'Removal cancelled; nothing was removed.'
    return 0
  fi
  if systemctl cat mihomo.service >/dev/null 2>&1; then
    systemctl disable --now mihomo.service || { die 'Could not stop/disable Mihomo; files were kept.'; return 0; }
  fi
  if pacman -Q mihomo >/dev/null 2>&1; then
    if ! pacman -Rns mihomo; then
      die 'Package removal was cancelled or failed; /etc/mihomo was kept.'
      return 0
    fi
  fi
  rm -rf -- \
    /etc/mihomo \
    /etc/systemd/system/mihomo.service \
    /etc/systemd/system/mihomo@.service \
    /etc/systemd/system/mihomo.service.d \
    /etc/systemd/system/mihomo@.service.d
  rm -f /usr/lib/mihomokit/prepare-config
  rmdir /usr/lib/mihomokit 2>/dev/null || true
  systemctl daemon-reload
  if [[ -e /etc/mihomo || -e /etc/systemd/system/mihomo.service || -e /etc/systemd/system/mihomo@.service || -e /etc/systemd/system/mihomo.service.d || -e /etc/systemd/system/mihomo@.service.d ]]; then
    die 'Some Mihomo configuration paths remain; inspect them manually.'
    return 1
  fi
  echo 'Mihomo package and its configuration, data, and systemd overrides were removed. The offline kit remains available for reinstall.'
}

prompt_replace_config() {
  ensure_state
  if [[ ! -e $BASE_CONFIG ]]; then
    if [[ -e $CONFIG ]]; then
      archive_private_file "$CONFIG" || return 1
    fi
    install -m 600 "$KIT_DIR/config/config.example.yaml" "$BASE_CONFIG"
    install -m 600 "$BASE_CONFIG" "$CONFIG"
  elif [[ ! -e $CONFIG ]]; then
    install -m 600 "$BASE_CONFIG" "$CONFIG"
  fi
  [[ -s $API_SECRET_FILE ]] || generate_secret
  render_config
  printf 'Managed config template ready. Secret subscriptions are stored encrypted in %s.\n' "$USER_SUBSCRIPTIONS_CREDENTIAL"
}

ensure_managed() {
  if ! is_managed; then prompt_replace_config || return 1; fi
  ensure_state && load_subscriptions
}

list_subscriptions() {
  local index=0 name url
  load_subscriptions || return 1
  if [[ ! -s $SUBSCRIPTIONS ]]; then echo 'No subscriptions configured.'; return; fi
  while IFS=$'\t' read -r name url || [[ -n ${name:-}${url:-} ]]; do
    [[ -n ${name:-} ]] || continue
    ((index+=1))
    printf '%d) %s\n' "$index" "$name"
  done < "$SUBSCRIPTIONS"
}

add_subscription() {
  local name url temp
  ensure_managed
  if ! is_managed; then return 0; fi
  read -r -p 'Provider name (letters, digits, _ or -): ' name
  [[ $name =~ ^[A-Za-z0-9_-]+$ ]] || { die 'Invalid provider name.'; return 0; }
  read -r -p 'Subscription URL (visible while typing): ' url
  [[ $url == https://* || $url == http://* ]] || { die 'URL must start with http:// or https://.'; return 0; }
  [[ $url != *$'\t'* && $url != *$'\n'* ]] || { die 'URL cannot contain tabs or newlines.'; return 0; }
  temp=$(mktemp "$RUNTIME_DIR/subscriptions.XXXXXX")
  awk -F '\t' -v n="$name" '$1!=n' "$SUBSCRIPTIONS" > "$temp"
  printf '%s\t%s\n' "$name" "$url" >> "$temp"
  chmod 600 "$temp"
  mv -f "$temp" "$SUBSCRIPTIONS"
  save_subscriptions || return 1
  render_config
  validate_and_offer_reload "$name"
  echo 'Subscription saved. Mihomo fetches its nodes on startup/config reload; the installer does not send a node-switch command.'
}

remove_subscription() {
  local name choice temp
  ensure_managed
  if ! is_managed; then return 0; fi
  list_subscriptions
  read -r -p 'Enter provider number or name to remove: ' choice
  if [[ $choice =~ ^[0-9]+$ ]]; then
    name=$(awk -F '\t' -v n="$choice" 'NF {i++; if (i==n) {print $1; exit}}' "$SUBSCRIPTIONS")
  else
    name=$choice
  fi
  if [[ -z $name ]] || ! awk -F '\t' -v n="$name" '$1==n {found=1} END {exit !found}' "$SUBSCRIPTIONS"; then
    die 'Provider not found.'; return 0
  fi
  temp=$(mktemp "$RUNTIME_DIR/subscriptions.XXXXXX")
  awk -F '\t' -v n="$name" '$1!=n' "$SUBSCRIPTIONS" > "$temp"
  chmod 600 "$temp"
  mv -f "$temp" "$SUBSCRIPTIONS"
  save_subscriptions || return 1
  render_config
  validate_and_offer_reload
  printf 'Subscription removed: %s. The installer does not send a node-switch command.\n' "$name"
}

validate_and_offer_reload() {
  local refresh_provider=${1:-} secret encoded
  if [[ ! -x /usr/bin/mihomo ]]; then
    echo 'Config saved. Install the core before validating or applying it.'
    return 0
  fi
  if ! /usr/bin/mihomo -t -d "$CONFIG_DIR" -f "$RUNTIME_DIR/config.yaml"; then
    echo 'Config validation failed; fix it before reloading.'
    return 0
  fi
  if systemctl is-active --quiet mihomo.service; then
    if systemctl restart mihomo.service; then
      echo 'Mihomo restarted with the updated config.'
    else
      die 'Config saved, but restart failed; inspect journalctl -u mihomo.'
      return 1
    fi
  else
    echo 'Config is saved and validated; the service is not running.'
  fi
}

set_api_password() {
  local previous answer
  ensure_managed
  if ! is_managed; then return 0; fi
  previous=$(<"$API_SECRET_FILE")
  read_secret
  render_config
  if [[ -x /usr/bin/mihomo ]] && ! /usr/bin/mihomo -t -d "$CONFIG_DIR" -f "$RUNTIME_DIR/config.yaml"; then
    printf '%s' "$previous" > "$API_SECRET_FILE"
    render_config
    return 1
  fi
  if systemctl is-active --quiet mihomo.service; then
    if ! systemctl restart mihomo.service; then
      printf '%s' "$previous" > "$API_SECRET_FILE"
      render_config
      die 'Restart failed; the previous password was restored on disk.'
      return 1
    fi
  fi
  sync_cli_credentials
  echo 'Dashboard/API password updated and synchronized with mihomoctl.'
}

api_call() {
  local secret=$1; shift
  curl --noproxy '*' -fsS --connect-timeout 2 --max-time 15 \
    -H "Authorization: Bearer $secret" -H 'Content-Type: application/json' "$@"
}

provider_node_count() {
  local secret=$1 response
  response=$(curl --noproxy '*' -fsS --connect-timeout 0.5 --max-time 1 \
    -H "Authorization: Bearer $secret" 'http://127.0.0.1:9090/providers/proxies') || return 1
  jq '[.providers[]?.proxies[]? | select(.name != "DIRECT" and .name != "REJECT")] | length' <<< "$response"
}

select_node() {
  local secret group_url response current default_index choice selected encoded http_code
  local -a nodes=()
  [[ -s $API_SECRET_FILE ]] || { die 'Set the Dashboard/API password first.'; return 1; }
  secret=$(<"$API_SECRET_FILE")
  encoded=$(jq -rn --arg x "$GROUP" '$x|@uri')
  group_url="http://127.0.0.1:9090/proxies/$encoded"
  if ! http_code=$(curl --noproxy '*' -sS --connect-timeout 2 --max-time 10 \
      -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $secret" "$group_url"); then
    http_code=000
  fi
  case "$http_code" in
    000) die 'Cannot connect to 127.0.0.1:9090. Check service logs and external-controller in config.yaml.'; return 0 ;;
    401|403) die 'The saved API password does not match the running config. Check menu item 5 and config.yaml.'; return 0 ;;
    404) die 'API is listening, but the PROXY group is missing. Check that the kit config was rendered and loaded.'; return 0 ;;
    2??) ;;
    *) die "Mihomo API returned HTTP $http_code."; return 0 ;;
  esac
  response=$(api_call "$secret" "$group_url") || { die 'API request failed after the listener check.'; return 0; }
  mapfile -t nodes < <(jq -r '.all[]?' <<< "$response")
  ((${#nodes[@]} > 0)) || { die 'No nodes are available yet. Wait for provider updates and try again.'; return 1; }
  current=$(jq -r '.now // ""' <<< "$response")
  default_index=-1
  if [[ -n $current && $current != DIRECT && $current != REJECT ]]; then
    for i in "${!nodes[@]}"; do
      if [[ ${nodes[$i]} == "$current" ]]; then default_index=$i; break; fi
    done
  fi
  if (( default_index < 0 )); then
    for i in "${!nodes[@]}"; do
      if [[ ${nodes[$i]} != DIRECT && ${nodes[$i]} != REJECT ]]; then default_index=$i; break; fi
    done
  fi
  (( default_index < 0 )) && default_index=0
  printf 'Current node: %s\n' "${current:-none}"
  for i in "${!nodes[@]}"; do printf '%d) %s%s\n' "$((i+1))" "${nodes[$i]}" "$([[ $i == "$default_index" ]] && echo ' [default]')"; done
  read -r -p "Select node [$((default_index+1))]: " choice
  choice=${choice:-$((default_index+1))}
  [[ $choice =~ ^[0-9]+$ ]] && ((choice >= 1 && choice <= ${#nodes[@]})) || { die 'Invalid selection.'; return 1; }
  selected=${nodes[$((choice-1))]}
  [[ $selected == "$current" ]] && { echo "Node unchanged: $current"; return 0; }
  api_call "$secret" -X PUT "$group_url" -d "$(jq -nc --arg name "$selected" '{name:$name}')" >/dev/null
  printf 'Selected node: %s\n' "$selected"
}

refresh_providers() {
  local name url secret encoded
  load_subscriptions || return 1
  load_subscriptions || return 1
  if ! systemctl is-active --quiet mihomo.service; then
    die 'Start Mihomo before refreshing subscriptions.'
      return 0
  fi
  [[ -s $SUBSCRIPTIONS ]] || { die 'No managed subscriptions are configured.'; return 1; }
  secret=$(<"$API_SECRET_FILE")
  while IFS=$'\t' read -r name url || [[ -n ${name:-}${url:-} ]]; do
    [[ -n ${name:-} ]] || continue
    encoded=$(jq -rn --arg x "$name" '$x|@uri')
    if api_call "$secret" -X PUT "http://127.0.0.1:9090/providers/proxies/$encoded" >/dev/null; then
      printf 'Refresh requested: %s\n' "$name"
    else
      printf 'Refresh request failed: %s\n' "$name" >&2
    fi
  done < "$SUBSCRIPTIONS"
}

stop_mihomo_and_verify() {
  local state i
  if ! systemctl stop mihomo.service; then
    die 'systemctl stop failed. Current service state follows:'
    systemctl status mihomo.service --no-pager || true
    return 0
  fi
  for i in {1..10}; do
    state=$(systemctl is-active mihomo.service 2>/dev/null || true)
    if [[ $state != active && $state != deactivating ]]; then
      printf 'Mihomo stopped (state: %s).\n' "${state:-unknown}"
      return 0
    fi
    sleep 1
  done
  die 'Mihomo is still active after the stop request. Diagnostic state:'
  systemctl show mihomo.service -p ActiveState -p SubState -p MainPID -p Restart || true
  systemctl status mihomo.service --no-pager || true
  echo 'No force kill was attempted. Check the reported PID/unit before taking further action.'
}

wait_for_api() {
  local secret=$1 i
  for i in {1..30}; do
    if curl --noproxy '*' -fsS --connect-timeout 1 --max-time 2 \
        -H "Authorization: Bearer $secret" 'http://127.0.0.1:9090/version' >/dev/null; then
      return 0
    fi
    sleep 1
  done
  return 1
}

sync_cli_credentials() {
  local secret tmp config_dir
  [[ -n $TARGET_USER && -n $TARGET_HOME ]] || { die 'Could not determine the installing user; CLI credentials were not copied.'; return 1; }
  [[ -s $API_SECRET_FILE ]] || { die 'API secret is missing; CLI credentials were not copied.'; return 1; }
  secret=$(<"$API_SECRET_FILE")
  config_dir="$TARGET_HOME/.config/mihomoctl"
  install -d -o "$TARGET_USER" -g "$(id -gn "$TARGET_USER")" -m 700 "$config_dir"
  tmp=$(mktemp "$config_dir/config.XXXXXX")
  printf 'MIHOMOCTL_SECRET=%q\n' "$secret" > "$tmp"
  chown "$TARGET_USER:$(id -gn "$TARGET_USER")" "$tmp"
  chmod 600 "$tmp"
  mv -f "$tmp" "$config_dir/config"
  unset secret
}

install_cli() {
  [[ -n $TARGET_USER && -n $TARGET_HOME ]] || { die 'Run mihomokit from a normal user account to install the CLI in that user home.'; return 1; }
  install -d -o "$TARGET_USER" -g "$(id -gn "$TARGET_USER")" -m 755 "$TARGET_HOME/.local/bin"
  install -o "$TARGET_USER" -g "$(id -gn "$TARGET_USER")" -m 755 "$KIT_DIR/bin/mihomoctl" "$TARGET_HOME/.local/bin/mihomoctl"
  install -o "$TARGET_USER" -g "$(id -gn "$TARGET_USER")" -m 755 "$KIT_DIR/bin/mihomoctl-init" "$TARGET_HOME/.local/bin/mihomoctl-init"
  install -o "$TARGET_USER" -g "$(id -gn "$TARGET_USER")" -m 755 "$KIT_DIR/bin/mihomokit-node-selector" "$TARGET_HOME/.local/bin/mihomokit-node-selector"
  sync_cli_credentials
  printf 'Installed mihomoctl for %s and synchronized its API credential.\n' "$TARGET_USER"
}

start_service() {
  local secret
  ensure_managed
  if ! is_managed; then return 0; fi
  ensure_runtime_support || return 1
  render_config
  /usr/bin/mihomo -t -d "$CONFIG_DIR" -f "$RUNTIME_DIR/config.yaml" || return 1
  secret=$(<"$API_SECRET_FILE")
  echo 'Starting Mihomo and waiting for the local API (up to 30 seconds)...'
  systemctl enable --now mihomo.service || { die 'Mihomo could not start. Recent service logs:'; journalctl -u mihomo.service -n 30 --no-pager || true; return 1; }
  if ! wait_for_api "$secret"; then
    die 'Mihomo service started, but its authenticated API did not become ready.'
    systemctl status mihomo.service --no-pager -l || true
    journalctl -u mihomo.service -n 30 --no-pager || true
    return 1
  fi
  sync_cli_credentials
  echo 'Mihomo is running, enabled at boot, and the API is ready.'
}

setup_wizard() {
  if pacman -Qq mihomo >/dev/null 2>&1; then
    echo 'Mihomo is already installed. Reusing the installed core and project config flow.'
  else
    install_core
  fi
  ensure_managed || return 1
  set_api_password || return 1
  start_service || return 1
  local answer
  read -r -p 'Add a subscription now? [y/N]: ' answer || answer=''
  if [[ $answer == [yY] ]]; then
    add_subscription
  else
    echo 'Subscription setup skipped. You can add one later from the main menu.'
  fi
  install_cli
  read -r -p 'Download/update the Dashboard UI now? [Y/n]: ' answer
  if [[ $answer != [nN] ]]; then download_ui; fi
  echo 'Initial setup complete.'
}

download_ui() {
  local secret
  if ! systemctl is-active --quiet mihomo.service; then
    die 'Start Mihomo before downloading the dashboard.'
    return 0
  fi
  secret=$(<"$API_SECRET_FILE")
  echo 'Requesting MetaCubeXD from external-ui-url; the Mihomo host needs GitHub access.'
  if curl --noproxy '*' -fsS --connect-timeout 2 --max-time 180 \
      -H "Authorization: Bearer $secret" -X POST 'http://127.0.0.1:9090/upgrade/ui'; then
    echo 'Dashboard download/update completed.'
  else
    echo 'Dashboard download failed. Check connectivity and logs; menu item 11 retries it.'
  fi
}

install_core() {
  local file sha
  ensure_state || return 1
  file=$(jq -er .file "$KIT_DIR/manifest.json")
  sha=$(jq -er .sha256 "$KIT_DIR/manifest.json")
  (cd "$KIT_DIR" && printf '%s  %s\n' "$sha" "$file" | sha256sum -c -)
  pacman -U "$KIT_DIR/$file"
  install -d -m 755 "$CONFIG_DIR"
  for f in GeoIP.dat GeoSite.dat; do
    if [[ -f $KIT_DIR/resources/$f && ! -e $CONFIG_DIR/$f ]]; then install -m 644 "$KIT_DIR/resources/$f" "$CONFIG_DIR/$f"; fi
  done
  if [[ -d $KIT_DIR/resources/ui && ! -e $CONFIG_DIR/ui ]]; then cp -a "$KIT_DIR/resources/ui" "$CONFIG_DIR/ui"; fi
  if is_managed; then
    render_config
  else
    prompt_replace_config
  fi
  echo 'Core and bundled Geo data installed. Encrypted subscriptions are kept in the user config directory.'
  if systemctl is-active --quiet mihomo.service; then
    read -r -p 'The service is running. Restart now to load the updated core? [y/N]: ' answer
    if [[ $answer == [yY] ]]; then
      echo 'Restarting Mihomo briefly interrupts proxy connections and may reapply TUN routes.'
      systemctl restart mihomo.service
    else
      echo 'Updated core will be used after the next service restart.'
    fi
  else
    echo 'This action does not start the service.'
  fi
}

installed_version() {
  pacman -Q mihomo 2>/dev/null | awk 'NR==1 {print $2}'
}

official_repo_version() {
  local info repo version
  info=$(pacman -Si mihomo 2>/dev/null) || return 1
  repo=$(awk -F ': *' '$1=="Repository" {print $2; exit}' <<< "$info")
  version=$(awk -F ': *' '$1=="Version" {print $2; exit}' <<< "$info")
  case "$repo" in core|extra|multilib) printf '%s\t%s\n' "$repo" "$version" ;;
    *) return 1 ;;
  esac
}

check_components() {
  local current official local_file local_version
  ensure_state || return 1
  current=$(installed_version || true)
  official=$(official_repo_version || true)
  local_file=$(jq -er .file "$KIT_DIR/manifest.json")
  local_version=$(pacman -Qp "$KIT_DIR/$local_file" 2>/dev/null | awk 'NR==1 {print $2}' || true)
  printf 'Mihomo installed: %s\n' "${current:-not installed}"
  if [[ -n $official ]]; then
    printf 'Official Arch package: %s (%s)\n' "${official%%$'\t'*}" "${official#*$'\t'}"
  else
    echo 'Official Arch repo package: not available in configured core/extra/multilib repositories'
  fi
  printf 'Project core package: %s\n' "${local_version:-unreadable}"
  printf 'Project manifest version: %s\n' "$(jq -r '.version' "$KIT_DIR/manifest.json")"
  if [[ -f $BASE_CONFIG ]]; then
    if cmp -s "$BASE_CONFIG" "$KIT_DIR/config/config.example.yaml"; then echo 'Managed config template: current'
    else echo 'Managed config template: project has a different template (active config remains untouched)'; fi
  else
    echo 'Managed config template: not initialized'
  fi
  if [[ -f $CONFIG && -x /usr/bin/mihomo ]]; then
    if render_config && /usr/bin/mihomo -t -d "$CONFIG_DIR" -f "$RUNTIME_DIR/config.yaml" >/dev/null 2>&1; then echo 'Runtime config: valid'
    else echo 'Active config: validation failed'; fi
  else
    echo 'Active config: missing or core is not installed'
  fi
  for file in GeoIP.dat GeoSite.dat; do
    if [[ -f $CONFIG_DIR/$file ]]; then printf '%s: installed (%s)\n' "$file" "$(stat -c '%y' "$CONFIG_DIR/$file" | cut -d. -f1)"
    else printf '%s: missing\n' "$file"; fi
  done
  if [[ -x $TARGET_HOME/.local/bin/mihomoctl ]]; then "$TARGET_HOME/.local/bin/mihomoctl" --version || true
  else echo 'mihomoctl: not installed'; fi
  if [[ -f $TARGET_HOME/.config/omarchy/plugins/user.mihomo/manifest.json ]]; then
    printf 'Omarchy plugin: %s\n' "$(jq -r '.version' "$TARGET_HOME/.config/omarchy/plugins/user.mihomo/manifest.json")"
  else echo 'Omarchy plugin: not installed'; fi
  if systemctl is-active --quiet mihomo.service; then
    if [[ -s $API_SECRET_FILE ]]; then
      secret=$(<"$API_SECRET_FILE")
      printf 'Mihomo API: '; curl --noproxy '*' -sS -o /dev/null -w '%{http_code}\n' --connect-timeout 2 -H "Authorization: Bearer $secret" http://127.0.0.1:9090/version || true
    else
      echo 'Mihomo API: secret unavailable'
    fi
  else echo 'Mihomo service: inactive'; fi
}

update_core() {
  local official current file bundle_version answer
  if is_managed; then
    ensure_state || return 1
    ensure_runtime_support || return 1
    render_config || return 1
  fi
  official=$(official_repo_version || true)
  current=$(installed_version || true)
  if [[ -n $official ]]; then
    printf 'Updating from the Arch official repository, version %s.\n' "${official#*$'\t'}"
    echo 'Pacman will perform a full system upgrade to avoid a partial upgrade.'
    pacman -Syu mihomo
    if systemctl is-active --quiet mihomo.service; then
      read -r -p 'The Mihomo service is running. Restart it to load the updated core? [y/N]: ' answer
      if [[ $answer == [yY] ]]; then systemctl restart mihomo.service
      else echo 'The updated core will be loaded after the next service restart.'; fi
    fi
    return
  fi
  file=$(jq -er .file "$KIT_DIR/manifest.json")
  bundle_version=$(pacman -Qp "$KIT_DIR/$file" 2>/dev/null | awk 'NR==1 {print $2}')
  if [[ -n $current && $(vercmp "$bundle_version" "$current") -le 0 ]]; then
    printf 'The bundled package (%s) is not newer than the installed version (%s).\n' "$bundle_version" "$current"
    read -r -p 'Download and verify the latest upstream Arch package into this kit? [y/N]: ' answer
    [[ $answer == [yY] ]] || return 0
    bash "$KIT_DIR/scripts/update-core.sh"
    file=$(jq -er .file "$KIT_DIR/manifest.json")
  fi
  printf 'Installing the project package %s.\n' "$file"
  pacman -U "$KIT_DIR/$file"
  install -d -m 755 "$CONFIG_DIR"
  for file in GeoIP.dat GeoSite.dat; do
    if [[ -f $KIT_DIR/resources/$file ]]; then install -m 644 "$KIT_DIR/resources/$file" "$CONFIG_DIR/$file"; fi
  done
  if systemctl is-active --quiet mihomo.service; then
    read -r -p 'The Mihomo service is running. Restart it to load the updated core? [y/N]: ' answer
    if [[ $answer == [yY] ]]; then systemctl restart mihomo.service
    else echo 'The updated core will be loaded after the next service restart.'; fi
  fi
}

update_geodata() {
  local secret
  [[ -s $API_SECRET_FILE ]] || { die 'Initialize Mihomo credentials first.'; return 1; }
  systemctl is-active --quiet mihomo.service || { die 'Start Mihomo before updating GeoIP/GeoSite.'; return 1; }
  secret=$(<"$API_SECRET_FILE")
  curl --noproxy '*' -fsS --connect-timeout 2 --max-time 180 \
    -H "Authorization: Bearer $secret" -H 'Content-Type: application/json' \
    -X POST --data '{"path":"","payload":""}' \
    http://127.0.0.1:9090/upgrade/geo >/dev/null
  echo 'Mihomo has accepted the Geo database update request.'
}

update_template() {
  local answer backup
  ensure_state
  if [[ -f $BASE_CONFIG ]] && cmp -s "$BASE_CONFIG" "$KIT_DIR/config/config.example.yaml"; then
    echo 'Managed config template is already current.'
    return 0
  fi
  diff -u "${BASE_CONFIG:-/dev/null}" "$KIT_DIR/config/config.example.yaml" || true
  read -r -p 'Back up and replace the managed base template? Active config will remain unchanged. [y/N]: ' answer
  [[ $answer == [yY] ]] || { echo 'Template update cancelled.'; return 0; }
  if [[ -f $BASE_CONFIG ]]; then
    backup="$BASE_CONFIG.backup.$(date +%Y%m%d-%H%M%S)"
    cp -a "$BASE_CONFIG" "$backup"
    echo "Previous template saved to $backup"
  fi
  install -m 600 "$KIT_DIR/config/config.example.yaml" "$BASE_CONFIG"
  echo 'Base template updated. Subscription URLs remain in the encrypted user store.'
}

updates_menu() {
  local action
  while :; do
    printf '\nMihomoKit Updates\n'
    printf '1) Check component versions and API health\n'
    printf '2) Update Mihomo core (official Arch repo first)\n'
    printf '3) Update GeoIP / GeoSite through Mihomo\n'
    printf '4) Update the managed config template (review diff)\n'
    printf '5) Update Dashboard UI\n'
    printf '0) Return\n'
    read -r -p 'Choose: ' action || return 0
    case "$action" in
      1) check_components ;;
      2) update_core ;;
      3) update_geodata ;;
      4) update_template ;;
      5) download_ui ;;
      0) return 0 ;;
      *) die 'Choose a listed menu item.' ;;
    esac
  done
}

subscriptions_menu() {
  local action
  ensure_state || return 1
  while :; do
    printf '\nSubscriptions\n1) Add / update subscription\n2) Remove subscription\n3) List subscriptions\n4) Refresh subscriptions now\n0) Return\n'
    read -r -p 'Choose: ' action || return 0
    case "$action" in
      1) add_subscription ;;
      2) remove_subscription ;;
      3) if is_managed; then list_subscriptions; else echo 'No managed config yet.'; fi ;;
      4) if is_managed; then refresh_providers; else die 'Initialize a managed config first.'; fi ;;
      0) return 0 ;;
      *) die 'Choose a listed menu item.' ;;
    esac
  done
}

manage_menu() {
  local action secret
  ensure_state || return 1
  while :; do
    printf '\nMihomo Management\n1) Show service and API status\n2) Select proxy node manually\n3) Change runtime mode\n4) Toggle runtime TUN\n5) Validate and reload config\n6) Start service and enable at boot\n7) Stop service\n8) Open Dashboard\n0) Return\n'
    read -r -p 'Choose: ' action || return 0
    case "$action" in
      1) systemctl status mihomo.service --no-pager; if systemctl is-active --quiet mihomo.service; then "$TARGET_HOME/.local/bin/mihomoctl" status || true; fi ;;
      2) select_node ;;
      3) read -r -p 'Mode (rule/global/direct): ' mode; case "$mode" in rule|global|direct) "$TARGET_HOME/.local/bin/mihomoctl" mode "$mode";; *) die 'Invalid mode.';; esac ;;
      4) read -r -p 'TUN (on/off): ' tun; case "$tun" in on|off) "$TARGET_HOME/.local/bin/mihomoctl" tun "$tun";; *) die 'Invalid TUN value.';; esac ;;
      5) if is_managed; then render_config && /usr/bin/mihomo -t -d "$CONFIG_DIR" -f "$RUNTIME_DIR/config.yaml" && { systemctl is-active --quiet mihomo.service && systemctl restart mihomo.service || true; }; else die 'Initialize a managed config first.'; fi ;;
      6) start_service ;;
      7) stop_mihomo_and_verify ;;
      8) download_ui ;;
      0) return 0 ;;
      *) die 'Choose a listed menu item.' ;;
    esac
  done
}

case ${1:-help} in
  install) setup_wizard ;;
  install-core) install_core ;;
  subscriptions) subscriptions_menu ;;
  manage) manage_menu ;;
  reset-password) set_api_password ;;
  install-cli) install_cli ;;
  updates) updates_menu ;;
  check) check_components ;;
  update-core) update_core ;;
  update-geo) update_geodata ;;
  update-template) update_template ;;
  update-ui) download_ui ;;
  uninstall) remove_all_mihomo ;;
  help|-h|--help)
    echo 'Privileged MihomoKit operations are invoked by the mihomokit user menu.'
    echo 'Actions: install, subscriptions, manage, reset-password, install-cli, updates, uninstall' ;;
  *) die 'Unknown administrative action.'; exit 2 ;;
esac
