#!/usr/bin/env bash
set -euo pipefail
[[ $EUID == 0 && -n ${SUDO_USER:-} && $SUDO_USER != root ]] || { echo '请通过 sudo 运行此脚本。' >&2; exit 1; }
for command in systemd-creds jq getent; do command -v "$command" >/dev/null || { echo "缺少 $command"; exit 1; }; done
user=$SUDO_USER
home=$(getent passwd "$user" | cut -d: -f6)
[[ -n $home ]] || exit 1
store="$home/.config/mihomokit/subscriptions.cred"
[[ -f $store && $(readlink -f /etc/mihomo/kit/subscriptions.cred) == "$store" ]] || { echo '凭据路径与预期不同，未修改任何文件。'; exit 1; }
work=$(mktemp -d /run/mihomokit-recover.XXXXXX)
trap 'rm -rf -- "$work"' EXIT
count_entries() {
  awk -F '\t' 'NF == 0 {next} NF != 2 || $1 !~ /^[A-Za-z0-9_-]+$/ || $2 !~ /^https?:\/\// {bad=1; next} {n++} END {if (bad) exit 1; print n+0}' "$1"
}
systemd-creds --name=mihomokit-subscriptions decrypt "$store" "$work/current"
current=$(count_entries "$work/current") || { echo '现有订阅格式异常，未修改。'; exit 1; }
if (( current > 0 )); then
  echo "现有凭据包含 $current 个订阅，未修改。请先检查服务是否已重启。"
  exit 0
fi
shopt -s nullglob
archives=("$home"/.config/mihomokit/archives/*)
files=()
for archive in "${archives[@]}"; do
  [[ -f $archive ]] || continue
  case ${archive##*/} in
    subscriptions.tsv*.cred|config.yaml*.cred|subscriptions.cred*.cred) ;;
    *) continue ;;
  esac
  rm -f -- "$work/archive" "$work/candidate"
  if ! systemd-creds --name=mihomokit-archive decrypt "$archive" "$work/archive" 2>/dev/null; then continue; fi
  case ${archive##*/} in
    subscriptions.tsv*) cp "$work/archive" "$work/candidate" ;;
    subscriptions.cred*) systemd-creds --name=mihomokit-subscriptions decrypt "$work/archive" "$work/candidate" 2>/dev/null || continue ;;
    config.yaml*)
      sed -n 's/^proxy-providers:[[:space:]]*//p' "$work/archive" | head -n 1 | \
        jq -er 'to_entries[] | select(.value.url? != null) | [.key,.value.url] | @tsv' > "$work/candidate" 2>/dev/null || continue
      ;;
  esac
  count=$(count_entries "$work/candidate") || continue
  (( count > 0 )) || continue
  index=${#files[@]}
  cp "$work/candidate" "$work/choice.$index"
  files+=("$work/choice.$index")
  echo "$((index+1))) ${archive##*/}  ($count 个订阅)"
done
if (( ${#files[@]} == 0 )); then
  echo '没有找到可恢复的订阅归档。未修改现有凭据。'
  exit 1
fi
read -r -p '输入要恢复的编号，直接回车取消 ' choice
[[ $choice =~ ^[1-9][0-9]*$ ]] && (( choice <= ${#files[@]} )) || { echo '已取消。'; exit 0; }
systemd-creds --name=mihomokit-subscriptions --with-key=auto encrypt "${files[choice-1]}" "$work/restored.cred"
systemd-creds --name=mihomokit-subscriptions decrypt "$work/restored.cred" "$work/verify"
cmp -s "${files[choice-1]}" "$work/verify" || { echo '验证失败，未修改。'; exit 1; }
temp=$(mktemp "${store%/*}/.subscriptions.XXXXXX")
install -m 600 "$work/restored.cred" "$temp"
chown "$user:$(id -gn "$user")" "$temp"
mv -fT "$temp" "$store"
echo '加密订阅已恢复并验证。正在重启 Mihomo。'
systemctl restart mihomo.service
systemctl is-active mihomo.service
